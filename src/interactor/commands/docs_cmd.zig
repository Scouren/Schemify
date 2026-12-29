//! The docs page's commands: the page's interaction state (`Page`: the selected block, the prose
//! block open in the text editor, the field being typed in) and one transaction per edit (a var's
//! name, expression, unit, limits or note, a prose block's text, an added, moved or deleted block),
//! so one undo each.
//!
//! The page's rows are the active document's `doc_blocks`; its nodes are `docs.b.<row>…` (the
//! presenter writes them, `rowOf` reads the row back). The helpers read only the document; the arms
//! write `Editor.page`, the tab's `docs` flag and the frame's requests. What is typed is kept as it
//! is typed: the window applies it when the keyboard leaves the field (`app/focus.zig`), and Escape
//! drops it (`drop`). ponytail: the cache write-back (`amend`, frame steps 16 and 18) is not here:
//! the plugin host gives no function hash (`host_port.Port`). Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const work_cmd = @import("work_cmd.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Document = doc.Document;
const Op = doc.Op;
const DocHandle = doc.open.DocHandle;

/// Which way a block moves.
const Toward = enum { earlier, later };

/// The page's prefix of a block's node id.
const BLOCK = "docs.b.";

/// A field of a block, by the last segment of its node's id: the text editor of a prose block, or
/// one of a var row.
pub const What = enum { edit, name, expr, unit, min, max, doc };

const Field = struct { row: u32, what: What };

/// The fields of a var row that are attributes of it, with what the page calls them.
pub const ATTRS = [_]struct { What, []const u8 }{
    .{ .unit, "Unit" }, .{ .min, "Min" }, .{ .max, "Max" }, .{ .doc, "Note" },
};

/// The page's interaction state (owner: the editor).
pub const Page = struct {
    /// The document the state belongs to; another active document resets it.
    doc: ?DocHandle = null,
    /// The selected block row: the target of insert (after it), move and delete.
    sel: ?u32 = null,
    /// The prose block open in the text editor: its row.
    editing: ?u32 = null,
    /// The field typed in last, and its text so far (`gpa`-owned; the open text editor's from the
    /// start).
    field: ?Field = null,
    typed: std.ArrayList(u8) = .empty,
    /// The block just added, opened for typing once the document has it.
    fresh: ?u32 = null,
    /// The node id lent to `dialogs.focus_next`.
    focus: [40]u8 = undefined,

    /// Frees the text.
    pub fn deinit(p: *Page, gpa: Allocator) void {
        p.typed.deinit(gpa);
        p.* = undefined;
    }

    /// Resets the state when the shown document changes.
    pub fn follow(p: *Page, h: DocHandle) void {
        if (p.doc != null and p.doc.?.eql(h)) return;
        p.doc = h;
        p.sel = null;
        p.fresh = null;
        p.close();
        assert(p.doc.?.eql(h));
    }

    /// Opens block `row` in the editor with `text`.
    pub fn open(p: *Page, gpa: Allocator, row: u32, text: []const u8) Allocator.Error!void {
        p.close();
        p.fresh = null;
        try p.typed.appendSlice(gpa, text);
        p.sel = row;
        p.editing = row;
        assert(p.editing.? == row);
    }

    /// Closes the editor, or forgets what was typed in a field, without applying.
    pub fn close(p: *Page) void {
        p.editing = null;
        p.field = null;
        p.typed.clearRetainingCapacity();
        assert(p.editing == null);
    }
};

/// The block row a page node id names (`docs.b.<row>…`).
fn rowOf(node: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, node, BLOCK)) return null;
    const rest = node[BLOCK.len..];
    const end = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

/// The field a page node id names (`docs.b.<row>.<field>`).
fn whatOf(node: []const u8) ?What {
    const dot = std.mem.lastIndexOfScalar(u8, node, '.') orelse return null;
    return std.meta.stringToEnum(What, node[dot + 1 ..]);
}

/// The node id of the prose editor of block `row` (written to `buf`).
pub fn editorId(buf: []u8, row: u32) []const u8 {
    assert(buf.len >= 32);
    const id = std.fmt.bufPrint(buf, BLOCK ++ "{d}.edit", .{row});
    return id catch @panic("a row id fits 32 bytes");
}

/// The kind of block `row`, if it exists.
pub fn kindOf(d: *const Document, row: u32) ?format.RecordKind {
    const kinds = d.doc_blocks.items(.kind);
    return if (row < kinds.len) kinds[row] else null;
}

/// The verbatim text of prose block `row` (lines joined by `\n`), in `a`.
pub fn proseText(a: Allocator, d: *const Document, row: u32) Allocator.Error![]u8 {
    assert(kindOf(d, row) == .prose);
    const span = d.doc_blocks.items(.verbatim)[row];
    var out: std.ArrayList(u8) = .empty;
    for (d.pool.lines.items[span.start..span.end()], 0..) |l, i| {
        if (i > 0) try out.append(a, '\n');
        try out.appendSlice(a, d.strings.get(l));
    }
    return out.items;
}

/// The edit target of block `row`; null past the table.
fn target(d: *const Document, row: u32) ?doc.Target {
    const kind = kindOf(d, row) orelse return null;
    const key = d.strings.get(d.doc_blocks.items(.fields)[row][0]);
    assert(key.len > 0); // every block has its id or name
    return .{ .kind = kind, .key = key };
}

/// Ops setting field `what` of var `row` to `text` (an attribute's blank text removes it). Empty
/// when nothing changes or `row` is not a var.
fn varOps(
    a: Allocator,
    d: *const Document,
    row: u32,
    what: What,
    text: []const u8,
) Allocator.Error![]Op {
    const t = target(d, row) orelse return &.{};
    const want = std.mem.trim(u8, text, " \t\r\n");
    if (t.kind != .@"var") return &.{};
    const b = &d.doc_blocks;
    const attrs = b.items(.attrs)[row];
    const at: u32 = switch (what) {
        .edit => return &.{},
        .name => 0,
        .expr => 1,
        .unit, .min, .max, .doc => {
            const key = @tagName(what);
            const old = d.pool.findAttr(&d.strings, attrs, key);
            if (want.len == 0) {
                if (old == null) return &.{};
                return one(a, .{ .remove_attr = .{ .target = t, .key = key } });
            }
            if (old) |v| if (v.len > 0 and std.mem.eql(u8, d.strings.get(v[0]), want)) return &.{};
            const values = try a.dupe([]const u8, &.{want});
            return one(a, .{ .set_attr = .{ .target = t, .key = key, .values = values } });
        },
    };
    if (want.len == 0) return &.{};
    if (std.mem.eql(u8, d.strings.get(b.items(.fields)[row][at]), want)) return &.{};
    var ops: std.ArrayList(Op) = .empty;
    if (what == .expr and d.pool.findAttr(&d.strings, attrs, "cached") != null) {
        try ops.append(a, .{ .remove_attr = .{ .target = t, .key = "cached" } });
    }
    try ops.append(a, .{ .set_field = .{ .target = t, .index = at, .value = want } });
    assert(ops.items.len <= 2); // the stale cache of an expression, then the field
    return ops.items;
}

/// Why var `row` cannot be named `name`, or null: a name is a word, each once in a cell.
fn nameRefusal(d: *const Document, row: u32, name: []const u8) ?[]const u8 {
    if (name.len == 0) return "a variable has a name";
    for (name, 0..) |c, i| {
        const letter = std.ascii.isAlphabetic(c) or c == '_';
        if (!letter and !(i > 0 and std.ascii.isDigit(c))) {
            return "a variable's name is letters, digits and _, a letter first";
        }
    }
    const kinds = d.doc_blocks.items(.kind);
    for (kinds, d.doc_blocks.items(.fields), 0..) |kind, f, r| {
        if (kind != .@"var" or r == row) continue;
        if (std.mem.eql(u8, d.strings.get(f[0]), name)) return "another variable has that name";
    }
    return null;
}

/// Ops replacing prose `row`'s text (an all-blank text deletes the block). Empty when nothing
/// changes or `row` is not prose.
fn proseOps(a: Allocator, d: *const Document, row: u32, text: []const u8) Allocator.Error![]Op {
    const t = target(d, row) orelse return &.{};
    if (t.kind != .prose) return &.{};
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return one(a, .{ .delete = t });
    if (std.mem.eql(u8, try proseText(a, d, row), text)) return &.{};
    var rec = try d.record(a, .{ .table = .doc_blocks, .row = row });
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (it.peek() == null and l.len == 0) break; // `str::lines`: no empty last line
        try lines.append(a, std.mem.trimEnd(u8, l, " \t\r"));
    }
    rec.verbatim = lines.items;
    assert(rec.verbatim.len > 0); // a non-blank text has a line
    return one(a, .{ .put = .{ .target = t, .rec = rec } });
}

/// The row a new block goes to: after the selection, else at the end.
fn insertRow(d: *const Document, sel: ?u32) u32 {
    const n: u32 = @intCast(d.doc_blocks.len);
    const row = if (sel) |s| @min(s +| 1, n) else n;
    assert(row <= n);
    return row;
}

/// The op inserting a new, empty prose block at `row`.
fn addProse(a: Allocator, row: u32) Allocator.Error![]Op {
    const rec = try doc.RecordBuf.init(.prose).field(a, doc.NEW_ID);
    return one(a, .{ .insert = .{ .rec = try rec.verbatimLine(a, ""), .at = row } });
}

/// The op inserting a new var `v<k>` (the first free name) with value 0 at `row`.
fn addVar(a: Allocator, d: *const Document, row: u32) Allocator.Error![]Op {
    const kinds = d.doc_blocks.items(.kind);
    const fields = d.doc_blocks.items(.fields);
    var k: usize = 1;
    const name = while (k <= kinds.len + 1) : (k += 1) { // n names taken leave one free
        const n = try std.fmt.allocPrint(a, "v{d}", .{k});
        const taken = for (kinds, fields) |kind, f| {
            if (kind == .@"var" and std.mem.eql(u8, d.strings.get(f[0]), n)) break true;
        } else false;
        if (!taken) break n;
    } else unreachable;
    assert(row <= kinds.len);
    const rec = try (try doc.RecordBuf.init(.@"var").field(a, name)).field(a, "0");
    return one(a, .{ .insert = .{ .rec = rec, .at = row } });
}

/// The op moving block `row` one place; none at the edge or for a stale row.
fn moveBlock(a: Allocator, d: *const Document, row: u32, toward: Toward) Allocator.Error![]Op {
    const t = target(d, row) orelse return &.{};
    const to = switch (toward) {
        .earlier => std.math.sub(u32, row, 1) catch return &.{},
        .later => row +| 1,
    };
    if (to >= d.doc_blocks.len) return &.{};
    assert(to != row);
    return one(a, .{ .reorder = .{ .target = t, .to = to } });
}

/// The op deleting block `row`; none for a stale row.
fn deleteBlock(a: Allocator, d: *const Document, row: u32) Allocator.Error![]Op {
    const t = target(d, row) orelse return &.{};
    return one(a, .{ .delete = t });
}

fn one(a: Allocator, op: Op) Allocator.Error![]Op {
    const ops = try a.alloc(Op, 1);
    ops[0] = op;
    return ops;
}

/// Steps the page to the active document, and opens the block just added there for typing.
pub fn follow(e: *Editor) void {
    const h, _ = e.active() orelse return;
    const p = &e.page;
    p.follow(h);
    const row = p.fresh orelse return;
    p.fresh = null;
    const kind = kindOf(e.project.doc(h) orelse return, row) orelse return; // it was refused
    p.close();
    if (kind == .prose) p.editing = row;
    keyboard(e, row, if (kind == .prose) .edit else .name);
}

/// Gives the keyboard to field `what` of block `row`.
fn keyboard(e: *Editor, row: u32, what: What) void {
    const id = std.fmt.bufPrint(&e.page.focus, BLOCK ++ "{d}.{t}", .{ row, what });
    e.dialogs.focus_next = id catch @panic("a row id fits 40 bytes");
}

/// Escape in a field of the page: what was typed is dropped, the editor closes.
pub fn drop(e: *Editor) void {
    e.page.close();
    e.flags.ui_stale = true;
}

/// Typing in a field of the page (`field.typed` on `docs.b.<row>.<field>`): keeps the text. Returns
/// whether `node` is one.
pub fn typed(e: *Editor, node: []const u8, text: []const u8) Allocator.Error!bool {
    const row = rowOf(node) orelse return false;
    const what = whatOf(node) orelse return false;
    if (what == .edit and e.page.editing != row) return false;
    e.page.field = .{ .row = row, .what = what };
    e.page.typed.clearRetainingCapacity();
    try e.page.typed.appendSlice(e.gpa, text);
    if (what == .edit) e.flags.ui_stale = true; // its preview follows
    return true;
}

/// Commits `text` as field `what` of var `row`, or says why not. Returns the field to write in
/// next: after its name its value, else the same one.
fn setVar(
    e: *Editor,
    reqs: *apply.Reqs,
    h: DocHandle,
    d: *const Document,
    at: Field,
    text: []const u8,
) Allocator.Error!What {
    e.page.sel = at.row;
    const a = e.frame.allocator();
    if (at.what == .name) {
        const name = std.mem.trim(u8, text, " \t\r\n");
        if (nameRefusal(d, at.row, name)) |why| {
            try e.sayf("{s}: {s}", .{ name, why });
            return .name;
        }
    }
    try apply.commit(e, reqs, h, "edit variable", try varOps(a, d, at.row, at.what, text));
    return if (at.what == .name) .expr else at.what;
}

/// Runs docs command `cmd`. Returns whether anything visible changed.
// tidy: allow-fn(missing-assertion) the switch's `else` is the check: `arms.run` routes docs only
pub fn run(
    e: *Editor,
    reqs: *apply.Reqs,
    cmd: Cmd,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!bool {
    const h, _ = e.active() orelse return false;
    const d = e.project.doc(h) orelse return false;
    e.page.follow(h);
    const a = e.frame.allocator();
    const row = rowOf(node) orelse (std.fmt.parseInt(u32, arg, 10) catch null);
    switch (cmd) {
        .docs_select => e.page.sel = row,
        .docs_edit => {
            const r = row orelse return false;
            e.page.sel = r;
            if (kindOf(d, r) == .prose) {
                try e.page.open(e.gpa, r, try proseText(a, d, r));
                keyboard(e, r, .edit);
            }
        },
        // Entered in a field, or left there with what was typed.
        .docs_var_ok => {
            const text = if (node.len > 0) arg else try a.dupe(u8, e.page.typed.items);
            const at: Field = if (rowOf(node)) |r|
                .{ .row = r, .what = whatOf(node) orelse .expr }
            else
                e.page.field orelse return false;
            e.page.close();
            const next = try setVar(e, reqs, h, d, at, text);
            // Enter keeps the keyboard on the page: the canvas's keys edit the drawing.
            if (node.len > 0) keyboard(e, at.row, next);
        },
        .docs_prose_ok => if (e.page.editing) |r| {
            const text = if (arg.len > 0) arg else try a.dupe(u8, e.page.typed.items);
            e.page.close();
            try apply.commit(e, reqs, h, "edit text", try proseOps(a, d, r, text));
        },
        .docs_add_prose, .docs_add_var => {
            const at = insertRow(d, e.page.sel);
            const add = cmd == .docs_add_prose;
            const ops = if (add) try addProse(a, at) else try addVar(a, d, at);
            try apply.commit(e, reqs, h, if (add) "add text" else "add variable", ops);
            e.page.sel = at;
            e.page.fresh = at;
            work_cmd.show(e, .docs);
        },
        .docs_up, .docs_down => {
            const r = e.page.sel orelse return selectFirst(e);
            const toward: Toward = if (cmd == .docs_up) .earlier else .later;
            const ops = try moveBlock(a, d, r, toward);
            if (ops.len > 0) e.page.sel = if (toward == .earlier) r - 1 else r + 1;
            try apply.commit(e, reqs, h, "move block", ops);
        },
        .docs_delete => {
            const r = e.page.sel orelse return selectFirst(e);
            e.page.sel = null;
            e.page.close();
            try apply.commit(e, reqs, h, "delete block", try deleteBlock(a, d, r));
        },
        .add_graph => {
            const at = insertRow(d, e.page.sel);
            var rec = try doc.RecordBuf.init(.prose).field(a, doc.NEW_ID);
            for ([_][]const u8{ "```plot", "v(out)", "```" }) |l| rec = try rec.verbatimLine(a, l);
            const op = try one(a, .{ .insert = .{ .rec = rec, .at = at } });
            try apply.commit(e, reqs, h, "add graph", op);
            work_cmd.show(e, .docs);
        },
        else => unreachable,
    }
    return true;
}

fn selectFirst(e: *Editor) Allocator.Error!bool {
    try e.say("select a docs block first");
    return true;
}
