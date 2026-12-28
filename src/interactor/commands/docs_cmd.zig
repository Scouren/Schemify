//! The docs page's commands: the page's interaction state (`Page`: the selected block, the prose
//! block open in the text editor) and one transaction per edit (a var's expression, a prose block's
//! text, an added, moved or deleted block), so one undo each.
//!
//! The page's rows are the active document's `doc_blocks`; its nodes are `docs.b.<row>…` (the
//! presenter writes them, `rowOf` reads the row back). The helpers read only the document; the arms
//! write `Editor.page`, the tab's `docs` flag and the frame's requests. ponytail: the focus-follow
//! (`sync_page`: focus leaving the editor applies, Escape cancels) and its cache write-back
//! (`amend`, frame steps 16 and 18) are not here: the view reports no page focus and the plugin
//! host gives no function hash (`host_port.Port`), so the editor applies with Enter
//! (`docs.prose_ok`) and a hidden page or another document drops it. Allocation failure is the only
//! error.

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

/// The page's interaction state (owner: the editor).
pub const Page = struct {
    /// The document the state belongs to; another active document resets it.
    doc: ?DocHandle = null,
    /// The selected block row: the target of insert (after it), move and delete.
    sel: ?u32 = null,
    /// The prose block open in the text editor: its row.
    editing: ?u32 = null,
    /// The text typed so far (`gpa`-owned; empty while `editing` is null).
    typed: std.ArrayList(u8) = .empty,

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
        p.editing = null;
        p.typed.clearRetainingCapacity();
        assert(p.doc.?.eql(h));
    }

    /// Opens block `row` in the editor with `text`.
    pub fn open(p: *Page, gpa: Allocator, row: u32, text: []const u8) Allocator.Error!void {
        p.typed.clearRetainingCapacity();
        try p.typed.appendSlice(gpa, text);
        p.sel = row;
        p.editing = row;
        assert(p.editing.? == row);
    }

    /// Closes the editor without applying.
    pub fn close(p: *Page) void {
        p.editing = null;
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

/// Ops setting var `row`'s expression to `expr`. Empty when nothing changes or `row` is not a var.
fn varOps(a: Allocator, d: *const Document, row: u32, expr: []const u8) Allocator.Error![]Op {
    const t = target(d, row) orelse return &.{};
    const want = std.mem.trim(u8, expr, " \t\r\n");
    if (t.kind != .@"var" or want.len == 0) return &.{};
    const b = &d.doc_blocks;
    if (std.mem.eql(u8, d.strings.get(b.items(.fields)[row][1]), want)) return &.{};
    var ops: std.ArrayList(Op) = .empty;
    try ops.append(a, .{ .set_field = .{ .target = t, .index = 1, .value = want } });
    if (d.pool.findAttr(&d.strings, b.items(.attrs)[row], "cached") != null) {
        try ops.append(a, .{ .remove_attr = .{ .target = t, .key = "cached" } });
    }
    assert(ops.items.len <= 2); // the expression, then at most its stale cache
    return ops.items;
}

/// Ops replacing prose `row`'s text (an all-blank text deletes the block). Empty when nothing
/// changes or `row` is not prose.
fn proseOps(a: Allocator, d: *const Document, row: u32, text: []const u8) Allocator.Error![]Op {
    const t = target(d, row) orelse return &.{};
    if (t.kind != .prose) return &.{};
    if (std.mem.eql(u8, try proseText(a, d, row), text)) return &.{};
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return one(a, .{ .delete = t });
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

/// The op inserting a new prose block at `row`.
fn addProse(a: Allocator, row: u32) Allocator.Error![]Op {
    const rec = try doc.RecordBuf.init(.prose).field(a, doc.NEW_ID);
    const text = "New text: markdown with $inline$ and $$display$$ math.";
    return one(a, .{ .insert = .{ .rec = try rec.verbatimLine(a, text), .at = row } });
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

/// Steps the page to the active document.
pub fn follow(e: *Editor) void {
    const h, _ = e.active() orelse return;
    e.page.follow(h);
}

/// Typing in the prose editor (`field.typed` on `docs.b.<row>.edit`): keeps the text. Returns
/// whether `node` is the editor.
pub fn typed(e: *Editor, node: []const u8, text: []const u8) Allocator.Error!bool {
    const row = e.page.editing orelse return false;
    var buf: [32]u8 = undefined;
    if (!std.mem.eql(u8, node, editorId(&buf, row))) return false;
    e.page.typed.clearRetainingCapacity();
    try e.page.typed.appendSlice(e.gpa, text);
    return true;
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
            if (kindOf(d, r) == .prose) try e.page.open(e.gpa, r, try proseText(a, d, r));
        },
        .docs_var_ok => {
            const r = rowOf(node) orelse return false;
            e.page.sel = r;
            try apply.commit(e, reqs, h, "edit variable", try varOps(a, d, r, arg));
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
