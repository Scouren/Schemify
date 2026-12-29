//! The shell panes' commands: `explorer.file` shows a project file read-only in a text tab,
//! `explorer.pick` selects what an outline or Search row names, `explorer.menu` is the menu of a
//! row, `search.query` searches the project's own cells.
//!
//! Disk reads leave as `Out.pane_reads` rows; the app (`app/answers.zig`) reads and answers with
//! `showFile` (the file's bytes) or `searchWith` (the unopened cells' bytes). Allocation failure
//! is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const panes = @import("../../entity/panes/panes.zig");
const selection = @import("../../entity/selection/selection.zig");
const text = @import("../../entity/text/text.zig");
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const opening = @import("opening.zig");
const text_tab = @import("text_tab.zig");
const work_cmd = @import("work_cmd.zig");
const router = @import("../../router/dialog.zig");
const choose_pick = @import("choose_pick.zig");
const rename = @import("rename.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Project = doc.project.Project;
const Document = doc.Document;
const ObjKey = selection.ObjKey;

/// Bytes of a project file a text tab shows at most.
const FILE_SHOWN_MAX = 256 * 1024;
/// Outline and net rows listed at most.
pub const OUTLINE_MAX = panes.explorer.OUTLINE_MAX;

/// A disk read a shell pane asks the platform for (strings `gpa`-owned).
pub const PaneRead = union(enum(u8)) {
    /// Project file `rel` for `explorer.file`: answer with `showFile`.
    file: []u8,
    /// The unopened project cells (`unopenedCells`) for Search's query: answer with
    /// `searchWith`.
    search: []u8,
};

/// One unopened cell's bytes as the platform read them (null: unreadable).
pub const CellText = struct { row: u32, bytes: ?[]const u8 };

/// Runs `explorer.file`, `explorer.pick`, `explorer.menu` or `search.query` from row `node` (`arg`:
/// the typed text, or what the menu's row does). Returns true (the pane or the status changed).
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(node.len < 1 << 16);
    switch (cmd) {
        .search_query => try readRequest(e, .search, arg),
        .explorer_file => try file(e, node),
        .explorer_pick => try pick(e, node),
        .explorer_menu => if (arg.len == 0) try openMenu(e, node) else try fromMenu(e, arg),
        else => unreachable,
    }
    e.flags.ui_stale = true;
    return true;
}

/// Opens the menu of row `node` at the pointer. An outline or net row is picked first: its menu is
/// about the selection.
fn openMenu(e: *Editor, node: []const u8) Allocator.Error!void {
    const cell = opening.rowOf(e, node) orelse if (node_id.suffixIndex(node, "search.cell.")) |r|
        (if (r < e.project.cells.rows.len) @as(u32, @intCast(r)) else null)
    else
        null;
    var m: router.RowMenu = if (cell) |r| .{ .cell = r } else .new;
    const d = if (e.active()) |act| e.project.doc(act[0]) else null;
    if (d) |x| if (picked(x, node)) |what| {
        const name = try e.dialogs.strings().dupe(u8, what[1]);
        m = if (std.mem.eql(u8, what[0], "net")) .{ .net = name } else .{ .part = name };
        try pick(e, node);
    };
    e.dialogs.showAt(.{ .row_menu = m }, "dialog.ctx", e.window_at);
}

/// What the menu of a cell row does (`explorer.menu.<word>_<row>`).
const Word = enum { open, insert, rename, copy, delete, path, folder };

fn fromMenu(e: *Editor, arg: []const u8) Allocator.Error!void {
    const cut = std.mem.lastIndexOfScalar(u8, arg, '_') orelse arg.len;
    const word = std.meta.stringToEnum(Word, arg[0..cut]) orelse return;
    const row = std.fmt.parseInt(u32, arg[@min(cut + 1, arg.len)..], 10) catch return;
    if (row >= e.project.cells.rows.len) return e.say("the list changed: click again");
    const a = e.frame.allocator();
    switch (word) {
        .open => try opening.openCell(e, row, .open, null),
        .insert => _ = try choose_pick.run(e, .insert, .{ .cell = row }),
        .delete => _ = try choose_pick.run(e, .delete, .{ .cell = row }),
        .rename, .copy => if (rename.own(e, row)) {
            try rename.ask(e, (try opening.cellFile(e, a, row)).path.?, word == .copy);
        },
        .path, .folder => {
            const source = e.project.techSource(row) orelse row;
            const path = (try opening.cellFile(e, a, source)).path orelse
                return e.say("a built-in part has no file");
            if (word == .path) {
                if (e.out.clip) |old| e.gpa.free(old);
                e.out.clip = null;
                e.out.clip = try e.gpa.dupe(u8, path);
                return e.sayf("copied the path of {s}", .{std.fs.path.basename(path)});
            }
            const dir: std.Uri.Component = .{ .raw = std.fs.path.dirname(path).? };
            const url = try std.fmt.allocPrint(e.gpa, "file://{f}", .{
                std.fmt.alt(dir, .formatPath),
            });
            errdefer e.gpa.free(url);
            try e.out.urls.append(e.gpa, url);
        },
    }
}

/// The relative path of index row `row` in its library: `<dir>/<stem>.<kind>`.
pub fn cellRel(w: *Writer, p: *const Project, row: u32) Writer.Error!void {
    assert(p.cells.rows.len < 1 << 22);
    assert(row < p.cells.rows.len);
    const c = p.cells.rows.slice();
    const dir = p.strings.get(c.items(.dir)[row]);
    const stem = p.strings.get(c.items(.stem)[row]);
    const ext = @tagName(c.items(.kind)[row]);
    if (dir.len > 0) try w.print("{s}/", .{dir});
    try w.print("{s}.{s}", .{ stem, ext });
}

/// The named nets of `d`: port then label texts, first use first, ≤ `OUTLINE_MAX`, as
/// slices of `buf`.
pub fn nets(d: *const Document, buf: *[OUTLINE_MAX][]const u8) []const []const u8 {
    var n: usize = 0;
    for ([_]*const doc.schematic.Placed{ &d.ports, &d.labels }) |placed| {
        for (placed.items(.text)) |sym| {
            const name = d.strings.get(sym);
            if (n == OUTLINE_MAX or name.len == 0) continue;
            const seen = for (buf[0..n]) |x| {
                if (std.mem.eql(u8, x, name)) break true;
            } else false;
            if (seen) continue;
            buf[n] = name;
            n += 1;
        }
    }
    assert(n <= OUTLINE_MAX);
    return buf[0..n];
}

/// What an outline row names in `d`: `(field, name)` for an exact search (`name` an
/// instance, `net` a net); null for another node or a stale row.
fn picked(d: *const Document, node: []const u8) ?[2][]const u8 {
    assert(node.len < 1 << 16);
    if (node_id.suffixIndex(node, "explorer.inst.")) |i| {
        const names = d.instances.items(.name);
        if (i >= names.len) return null;
        return .{ "name", d.strings.get(names[i]) };
    }
    const i = node_id.suffixIndex(node, "explorer.net.") orelse return null;
    var buf: [OUTLINE_MAX][]const u8 = undefined;
    const all = nets(d, &buf);
    return if (i < all.len) .{ "net", all[i] } else null;
}

/// A document search: `field` (`name`, `cell`, `net`, `text`, `*`, or an instance
/// attribute key) and the value, matched whole (`exact`) or as a substring.
pub const Query = struct { field: []const u8, value: []const u8, exact: bool };

/// Keys of the objects of `d` with a field matching `q`, sorted and distinct. O(objects + attribute
/// lines).
pub fn find(arena: Allocator, d: *const Document, q: Query) Allocator.Error![]ObjKey {
    assert(q.value.len > 0); // an empty search matches everything
    var out: std.ArrayList(ObjKey) = .empty;
    const s = &d.strings;
    const inst = d.instances.slice();
    const cols = .{ inst.items(.id), inst.items(.name), inst.items(.cell), inst.items(.attrs) };
    for (cols[0], cols[1], cols[2], cols[3]) |id, nm, cl, sp| {
        var hit = (wants(q, "name") and match(q, s.get(nm))) or
            (wants(q, "cell") and match(q, s.get(cl)));
        for (sp.start..sp.end()) |ai| {
            const k = s.get(d.pool.attr_key.items[ai]);
            const vals = d.pool.values(@intCast(ai));
            if (vals.len == 0) continue;
            const named = std.mem.eql(u8, q.field, k) and
                !std.mem.eql(u8, k, "name") and !std.mem.eql(u8, k, "at");
            const any = std.mem.eql(u8, q.field, "*") and doc.schematic.isOverride(k);
            hit = hit or ((named or any) and match(q, s.get(vals[0])));
        }
        if (hit) try out.append(arena, .init(.instances, @backingInt(id)));
    }
    const placed = [_]struct { doc.TableId, *const doc.schematic.Placed, []const u8 }{
        .{ .labels, &d.labels, "net" }, .{ .ports, &d.ports, "net" }, .{ .texts, &d.texts, "text" },
    };
    for (placed) |p| {
        if (!wants(q, p[2])) continue;
        for (p[1].items(.id), p[1].items(.text)) |id, t| {
            if (match(q, s.get(t))) try out.append(arena, .init(p[0], @backingInt(id)));
        }
    }
    std.mem.sort(ObjKey, out.items, {}, ObjKey.lessThan);
    const keys = dedup(out.items);
    assert(std.sort.isSorted(ObjKey, keys, {}, ObjKey.lessThan));
    return keys;
}

/// The project library's cells no tab has open, by index row ascending.
pub fn unopenedCells(arena: Allocator, p: *const Project) Allocator.Error![]u32 {
    var out: std.ArrayList(u32) = .empty;
    for (p.cells.rows.items(.lib), 0..) |lib, r| {
        if (lib == 0 and p.openHandle(@intCast(r)) == null) try out.append(arena, @intCast(r));
    }
    assert(out.items.len <= p.cells.rows.len);
    return out.items;
}

/// Runs Search's `query` over the project's own cells: an open cell's text from its
/// document, an unopened one's from `texts` (rows ascending; what the platform read).
pub fn searchWith(e: *Editor, query: []const u8, texts: []const CellText) Allocator.Error!void {
    for (texts[0..texts.len -| 1], texts[@min(1, texts.len)..]) |a, b| assert(a.row < b.row);
    var arena = e.find_arena.promote(e.gpa);
    defer e.find_arena = arena.state;
    e.find = .{};
    _ = arena.reset(.retain_capacity);
    const a = arena.allocator();
    const p = &e.project;
    var cells: std.ArrayList(panes.find.Cell) = .empty;
    for (p.cells.rows.items(.lib), 0..) |lib, r| {
        if (lib != 0) continue;
        const row: u32 = @intCast(r);
        var rel: Writer.Allocating = .init(a);
        cellRel(&rel.writer, p, row) catch return error.OutOfMemory;
        const bytes: ?[]const u8 = if (p.openHandle(row)) |h| blk: {
            const d = p.doc(h) orelse break :blk null;
            break :blk try d.canonical(a);
        } else for (texts) |t| {
            if (t.row == row) break t.bytes;
        } else null;
        try cells.append(a, .{ .row = row, .rel = rel.written(), .text = bytes });
    }
    try e.find.run(a, query, cells.items);
    e.flags.ui_stale = true;
    assert(e.find.hits.items.len <= panes.find.HITS_MAX);
}

/// Opens project file `rel` (from `Out.pane_reads`) read-only in a text tab with `bytes`
/// (cut at `FILE_SHOWN_MAX`, invalid UTF-8 replaced), or the read's error text.
pub fn showFile(e: *Editor, rel: []const u8, bytes: []const u8) Allocator.Error!void {
    assert(inside(rel));
    const gpa = e.gpa;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    text.utf8.appendLossy(gpa, bytes[0..@min(bytes.len, FILE_SHOWN_MAX)], &body) catch
        return error.OutOfMemory;
    const base = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| i + 1 else 0;
    const key = try std.mem.replaceOwned(u8, gpa, rel, "/", "_");
    defer gpa.free(key);
    const root = e.session.root;
    const path = try std.fmt.allocPrint(gpa, "{s}/.schemify/text/file-{s}", .{ root, key });
    defer gpa.free(path);
    try text_tab.open(e, rel[base..], path, body.items);
}

fn file(e: *Editor, node: []const u8) Allocator.Error!void {
    assert(node.len < 1 << 16);
    assert(e.explorer.tree.dirs.len <= panes.explorer.FOLDERS_MAX);
    const k = node_id.suffixIndex(node, "explorer.file.") orelse
        return e.say("explorer.file: answers a click on a file row");
    var buf: [4096]u8 = undefined;
    var w: Writer = .fixed(&buf);
    const found = e.explorer.tree.file(k, &w) catch false; // a path past 4 KiB: a stale row
    if (!found) return e.say("explorer.file: the list changed: click again");
    const rel = w.buffered();
    if (!inside(rel)) {
        const shown = text.unicode.DebugStr{ .s = rel };
        return e.sayf("explorer.file: {f} is not a project file", .{shown});
    }
    try readRequest(e, .file, rel);
}

/// `explorer.pick` from row `node`: a Search hit or cell row opens its cell unless shown
/// (the pump reads an unopened one; the hit selects once it shows), then a hit or an
/// outline row selects by an exact search. A cell row's arrow folds its hits.
fn pick(e: *Editor, node: []const u8) Allocator.Error!void {
    assert(node.len < 1 << 16);
    assert(e.find.hits.items.len <= panes.find.HITS_MAX);
    const hit: ?panes.find.Hit = if (node_id.suffixIndex(node, "search.hit.")) |k|
        (if (k < e.find.hits.items.len) e.find.hits.items[k] else null)
    else
        null;
    if (hit == null and std.mem.endsWith(u8, node, ".arrow")) {
        const name = node[0 .. node.len - ".arrow".len];
        const r = node_id.suffixIndex(name, "search.cell.") orelse return;
        var arena = e.find_arena.promote(e.gpa);
        defer e.find_arena = arena.state;
        return e.find.fold(arena.allocator(), @intCast(r));
    }
    const by_hit: ?[2][]const u8 = if (hit) |x| switch (x.kind) {
        .part, .value => .{ "name", x.name },
        .net => .{ "net", x.name },
        .text => .{ "text", x.name },
        .cell, .param => null,
    } else null;
    const row: ?usize = if (hit) |h| h.row else node_id.suffixIndex(node, "search.cell.");
    if (row) |r| {
        if (r >= e.project.cells.rows.len) return e.say("the list changed: click again");
        const shown = if (e.active()) |a| a[0] else null;
        const h = e.project.openHandle(@intCast(r));
        if (shown == null or h == null or !h.?.eql(shown.?)) {
            return opening.openCell(e, @intCast(r), .open, by_hit);
        }
    }
    const h, _ = e.active() orelse return;
    const d = e.project.doc(h) orelse return;
    const what = by_hit orelse (if (hit == null) picked(d, node) else null) orelse return;
    try selectNamed(e, h, what[0], what[1]);
}

/// Selects the objects of `h` whose `field` matches `value` whole, says how many, and brings them
/// into sight, on the schematic where they are.
pub fn selectNamed(
    e: *Editor,
    h: doc.open.DocHandle,
    field: []const u8,
    value: []const u8,
) Allocator.Error!void {
    assert(value.len > 0);
    const d = e.project.doc(h) orelse return;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const q: Query = .{ .field = field, .value = value, .exact = true };
    const keys = try find(arena.allocator(), d, q);
    switch (keys.len) {
        0 => try e.sayf("{s} is not in the drawing", .{value}),
        1 => try e.sayf("{s} selected", .{value}),
        else => |n| try e.sayf("{s}: {d} selected", .{ value, n }),
    }
    if (keys.len > 0 and work_cmd.missing(e, .schematic) == null) {
        try work_cmd.onCanvas(e, .schematic);
        e.flags.reveal = true; // once this drawing is the scene's
    }
    try e.setSelection(keys);
}

fn readRequest(
    e: *Editor,
    comptime kind: std.meta.Tag(PaneRead),
    arg: []const u8,
) Allocator.Error!void {
    const gpa = e.gpa;
    // A newer request of the same kind drops the older one (nobody waits for it).
    for (e.out.pane_reads.items, 0..) |r, i| if (r == kind) {
        gpa.free(@field(r, @tagName(kind)));
        _ = e.out.pane_reads.orderedRemove(i);
        break;
    };
    try e.out.pane_reads.ensureUnusedCapacity(gpa, 1);
    const row = @unionInit(PaneRead, @tagName(kind), try gpa.dupe(u8, arg));
    e.out.pane_reads.appendAssumeCapacity(row);
    assert(e.out.pane_reads.items.len <= 2);
}

/// Whether `rel` stays inside the project: relative, no `..`, not empty (Rust's
/// `components()` all `Normal`: a `.` or empty component past the first is skipped).
fn inside(rel: []const u8) bool {
    assert(rel.len < 1 << 16);
    if (rel.len == 0 or rel[0] == '/') return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    var first = true;
    var normal: usize = 0;
    while (it.next()) |c| : (first = false) {
        if (std.mem.eql(u8, c, "..") or (first and std.mem.eql(u8, c, "."))) return false;
        if (c.len > 0 and !std.mem.eql(u8, c, ".")) normal += 1;
    }
    return normal > 0;
}

pub fn wants(q: Query, field: []const u8) bool {
    return std.mem.eql(u8, q.field, "*") or std.mem.eql(u8, q.field, field);
}

pub fn match(q: Query, s: []const u8) bool {
    return if (q.exact) std.mem.eql(u8, s, q.value) else std.mem.indexOf(u8, s, q.value) != null;
}

fn dedup(keys: []ObjKey) []ObjKey {
    if (keys.len == 0) return keys;
    var n: usize = 1;
    for (keys[1..]) |k| {
        if (k == keys[n - 1]) continue;
        keys[n] = k;
        n += 1;
    }
    assert(n <= keys.len);
    return keys[0..n];
}

test "inside refuses what leaves the project" {
    const good = [_][]const u8{ "a", "a/b", "a//b", "a/./b", "lua/x.lua" };
    for (good) |p| try std.testing.expect(inside(p));
    const bad = [_][]const u8{ "", "/a", "../a", "a/../b", "./a", ".." };
    for (bad) |p| try std.testing.expect(!inside(p));
}

test "queries match exact or substring" {
    const q: Query = .{ .field = "net", .value = "vin", .exact = false };
    try std.testing.expect(match(q, "vin_p") and wants(q, "net") and !wants(q, "name"));
    const x: Query = .{ .field = "net", .value = "vin", .exact = true };
    try std.testing.expect(!match(x, "vin_p") and match(x, "vin"));
}
