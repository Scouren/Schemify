//! The Explorer and Search panes as ui records. The Explorer is sections under a collapsible
//! heading, a line between them: PROJECT (its cells, benches, libraries in its folder, other
//! folders and files), PDK (kit libraries, the technology map, kit folders inside the project),
//! LIBRARIES (the rest), then the active cell's OUTLINE and NETS. Search: the query and hits.
//!
//! A cell row `explorer.row.<r>` runs `file.open` (the active document's row checked; at its edge
//! what the agent changes of it, else `●` for another's staged edit, and a plugin's mark); a file
//! row `explorer.file.<k>` runs `explorer.file`; outline, net and hit rows run `explorer.pick`.
//! Pure: tables in, records out; `scratch` (the frame's arena) holds the row order and the labels.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const doc = @import("../../entity/doc/doc.zig");
const panes = @import("../../entity/panes/panes.zig");
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const marks = @import("explorer_marks.zig");
const fmt = rec.fmt;
const Editor = editor.Editor;
const shell = editor.shell;
const X = panes.explorer;
/// A presenter's error: the writer's or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;

/// The space before a leaf row's label, lining it up with its group's name (the row itself
/// spans the pane, so its highlight does): `PADS[depth]`.
const PADS = [_][]const u8{ "     ", "         ", "             " };
/// The tree's expanded and collapsed chevrons, as icons.
const OPEN = "M5 6.5 L8 9.5 L11 6.5";
const CLOSED = "M6.5 5 L9.5 8 L6.5 11";

/// A row's `input`: its right click (`parity.rowMenu`).
pub const MENU = "explorer.menu";

/// One index row and its group.
const Row = struct { g: u16, r: u32 };

/// Appends `explorer.pane`: the project, the kit, the other libraries, then the outline and
/// nets of the active cell. A section with nothing in it is not listed.
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const p = &e.project;
    const start = w.end;
    try rec.panel(w, "explorer.pane", "dock.left", "dock-pane");
    // The tree over the outline, a divider to drag between them; a plain column while there is
    // nothing under it to size.
    const split = cellOpen(e);
    try rec.node(w, "explorer.split", if (split) "split" else "panel", "explorer.pane");
    try rec.attr(w, "style", if (split) "dock-vsplit" else "tree-scroll");
    try rec.node(w, "explorer.list", "scroll", "explorer.split");
    try rec.attr(w, "style", "dock-pane"); // its own background: the split's is the divider's
    const rows = try grouped(a, e);
    const active_row = activeRow(e);
    const ctx: Ctx = .{ .w = w, .a = a, .e = e, .active = active_row };
    const name = std.fs.path.basename(e.session.root);
    if (try section(w, a, e, .project, name)) {
        const named = [_][]const u8{ "Cells", "Benches" };
        var own = false; // a design in library folders of its own has no cells beside them
        for (1..p.libs.rows.len) |l| if (ownLib(e, @intCast(l))) {
            own = own or span(rows, @intCast(1 + l)).len > 0;
        };
        for (named, 0..) |of, g| {
            const in = span(rows, @intCast(g));
            if (in.len > 0 or !own) try ctx.group(@intCast(g), of, in);
        }
        for (p.libs.rows.items(.name)[1..], 1..) |lib, l| {
            const in = span(rows, @intCast(1 + l));
            if (in.len > 0 and ownLib(e, @intCast(l))) try ctx.group(@intCast(1 + l), lib, in);
        }
        try folders(w, a, e);
    }
    for ([_]X.Section{ .pdk, .libraries }) |sec| {
        const pdk = sec == .pdk;
        var some = pdk and e.explorer.kits.items.len > 0;
        for (1..p.libs.rows.len) |l| {
            if (shows(e, rows, @intCast(l)) and kitLib(e, @intCast(l)) == pdk) some = true;
        }
        if (!some or !try section(w, a, e, sec, "")) continue;
        for (p.libs.rows.items(.name)[1..], 1..) |lib, l| {
            const g: u16 = @intCast(1 + l);
            const row: u8 = @intCast(l);
            if (!shows(e, rows, row) or kitLib(e, row) != pdk) continue;
            try ctx.group(g, lib, span(rows, g));
            if (e.session.problem(row, "")) |why| try bad(w, a, g, lib, why);
        }
        if (pdk) for (e.explorer.kits.items, 0..) |dir, i| {
            const g = X.KIT0 + @as(u16, @intCast(i));
            try ctx.group(g, dir, span(rows, g));
        };
    }
    if (active_row) |r| try outline(w, a, e, p.strings.get(p.cells.rows.items(.stem)[r])) else {
        try outline(w, a, e, "");
    }
    assert(w.end > start); // the pane writes its nodes
}

/// Whether library row `l` is listed: it has cells, and is no folder of the project's own,
/// or something is wrong with it.
fn shows(e: *const Editor, rows: []const Row, l: u8) bool {
    if (e.session.problem(l, "") != null) return true;
    return span(rows, 1 + @as(u16, l)).len > 0 and !ownLib(e, l);
}

/// Marks the header of group `g`, library `lib`, which cannot be used for `why`.
fn bad(w: *Writer, a: Allocator, g: u16, lib: []const u8, why: []const u8) Error!void {
    const id = try fmt(a, "explorer.group.{d}", .{g});
    try w.print("set {s}.mark label missing\nset {s}.mark style tree-bad\nset {s} tooltip ", .{
        id, id, id,
    });
    try rec.quote(w, try fmt(a, "{s}: {s}", .{ lib, why }));
    try w.writeByte('\n');
}

/// The index rows by group: a project cell in a kit folder goes to the folder's group, and a
/// library that is the project's own directory (`lib cells path .`) lists nothing again.
fn grouped(a: Allocator, e: *const Editor) Allocator.Error![]const Row {
    const cells = e.project.cells.rows.slice();
    var rows: std.ArrayList(Row) = try .initCapacity(a, cells.len);
    for (cells.items(.lib), cells.items(.kind), cells.items(.dir), 0..) |lib, kind, dir, r| {
        if (lib > 0 and alias(e, lib)) continue;
        const kit = if (lib == 0) e.explorer.kitOf(e.project.strings.get(dir)) else null;
        const g = if (kit) |k| X.KIT0 + k else X.group(lib, kind);
        rows.appendAssumeCapacity(.{ .g = g, .r = @intCast(r) });
    }
    std.mem.sort(Row, rows.items, {}, groupLess); // stable: index order inside a group
    assert(rows.items.len <= cells.len);
    return rows.items;
}

/// The index row shown as active: the active document's, or the project's row of the same
/// file when it was opened through a library that is the project's own directory.
fn activeRow(e: *const Editor) ?u32 {
    const p = &e.project;
    const act = e.active() orelse return null;
    const c = p.cells.rows.slice();
    const at = for (0..c.len) |r| {
        const h = p.openHandle(@intCast(r)) orelse continue;
        if (h.eql(act[0])) break r;
    } else return null;
    if (!alias(e, c.items(.lib)[at])) return @intCast(at);
    for (0..c.len) |r| {
        if (c.items(.lib)[r] == 0 and c.items(.dir)[r] == c.items(.dir)[at] and
            c.items(.stem)[r] == c.items(.stem)[at] and c.items(.kind)[r] == c.items(.kind)[at])
            return @intCast(r);
    }
    return @intCast(at);
}

/// Whether library row `lib` is the project's own cell directory under another name.
fn alias(e: *const Editor, lib: u8) bool {
    if (lib == 0) return false;
    const own = e.session.libDir(0) orelse return false;
    const dir = e.session.libDir(lib) orelse return false;
    const bare = std.mem.trimEnd(u8, dir, "/.");
    return std.mem.eql(u8, bare, std.mem.trimEnd(u8, own, "/."));
}

/// Whether library row `lib` is a folder of the project's own, and no kit.
fn ownLib(e: *const Editor, lib: u8) bool {
    const dir = e.session.libDir(lib) orelse return false;
    if (std.mem.eql(u8, dir, e.session.root)) return false;
    return X.under(dir, e.session.root) and !alias(e, lib) and !kitLib(e, lib);
}

/// Whether library row `lib` is kit material: the technology map, or a directory of the PDK
/// store, beside the technology map, in `PDK_ROOT`, or in a kit folder of the project.
fn kitLib(e: *const Editor, lib: u8) bool {
    const p = &e.project;
    assert(lib < p.libs.rows.len);
    const source = p.libs.rows.items(.source);
    const path = switch (source[lib]) {
        .map => return true,
        .path => |x| x,
        else => return false,
    };
    if (X.under(path, ".schemify/pdks") or X.under(path, ".schemify/pdk-manager")) return true;
    if (e.explorer.kitOf(path) != null) return true;
    for (p.manifest.sets) |set| {
        const root = std.mem.trimEnd(u8, set.value, "/");
        if (std.mem.eql(u8, set.name, "PDK_ROOT") and root.len > 0 and X.under(path, root))
            return true;
    }
    for (source) |s| if (s == .map) {
        const dir = std.fs.path.dirname(s.map) orelse continue;
        if (X.under(path, dir)) return true;
    };
    return false;
}

/// The heading of section `s`, with `of` (what it is about) dim on its right, and a line
/// above all but the first; whether the section is expanded.
fn section(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    s: X.Section,
    of: []const u8,
) Error!bool {
    const g = s.group();
    assert(g >= X.SECTION0);
    assert(g < X.KIT0);
    const open = e.explorer.isOpen(g);
    const id = try fmt(a, "explorer.section.{s}", .{@tagName(s)});
    const in_cell = s == .outline or s == .nets;
    // The line above the outline stays between the two scroll panes.
    if (s != .project and s != .outline) {
        const parent = if (in_cell) "explorer.cell" else "explorer.list";
        try rec.node(w, try fmt(a, "{s}.rule", .{id}), "separator", parent);
        try rec.attr(w, "style", "tree-rule");
    }
    try chevronRow(w, a, .{
        .id = id,
        .parent = if (in_cell) "explorer.cell" else "explorer.list",
        .open = open,
        .name = try std.ascii.allocUpperString(a, if (s == .pdk) "pdk" else @tagName(s)),
        .cmd = try fmt(a, "explorer.toggle.{d}", .{g}),
        .style = "tree-head",
        .mark = of,
    });
    if (s == .project) try rec.attr(w, "input", MENU);
    return open;
}

/// The project's other folders, then its other files.
fn folders(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const tree = &e.explorer.tree;
    assert(tree.dirs.len <= X.FOLDERS_MAX);
    var k: usize = 0; // the file's place in `Tree.file` order
    for (tree.dirs, 0..) |dir, i| {
        const g: u16 = @intCast(X.FOLDER0 + i);
        try header(w, a, e, g, dir.name, dir.files.len);
        for (dir.files) |f| {
            if (e.explorer.isOpen(g)) {
                const rel = try fmt(a, "{s}/{s}", .{ dir.name, f });
                try fileRow(w, a, e, .{ .k = k, .rel = rel, .name = f, .depth = 2 });
            }
            k += 1;
        }
    }
    for (tree.files) |f| {
        try fileRow(w, a, e, .{ .k = k, .rel = f, .name = f, .depth = 1 });
        k += 1;
    }
}

/// Appends `search.pane`: the query field, a summary, and the hits under their cells, each with
/// what it is on the right.
pub fn search(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const f = &e.find;
    const start = w.end;
    const hits = f.hits.items;
    try rec.panel(w, "search.pane", "dock.left", "dock-pane");
    try rec.panel(w, "search.top", "search.pane", "search-top");
    try rec.node(w, editor.panes_cmd.SEARCH, "text_input", "search.top");
    try rec.attr(w, "label", "Cells, parts, nets, values, text");
    try rec.attr(w, "value", f.query);
    try rec.attr(w, "command", "search.query");
    try rec.attr(w, "input", "search.query"); // the hits follow the typing
    try rec.attr(w, "style", "search-input");
    if (f.query.len > 0) {
        const summary = if (hits.len == 0)
            "No results"
        else if (f.more)
            try fmt(a, "The first {d} results", .{hits.len})
        else
            try fmt(a, "{d} result{s}", .{ hits.len, if (hits.len == 1) "" else "s" });
        try rec.label(w, "search.summary", "search.top", summary, "search-summary");
    }
    try rec.node(w, "search.list", "scroll", "search.pane");
    try rec.attr(w, "style", "dialog-list-scroll");
    for (hits, 0..) |h, k| {
        const shut = std.mem.indexOfScalar(u32, f.shut.items, h.row) != null;
        if (k == 0 or hits[k - 1].row != h.row) {
            const inside = h.kind != .cell or (k + 1 < hits.len and hits[k + 1].row == h.row);
            try chevronRow(w, a, .{
                .id = try fmt(a, "search.cell.{d}", .{h.row}),
                .parent = "search.list",
                .open = !shut,
                .bare = !inside,
                .name = try cellRel(a, &e.project, h.row),
                .cmd = "explorer.pick",
            });
            try rec.attr(w, "input", MENU);
        }
        if (h.kind == .cell or shut) continue;
        const gap = if (h.detail.len == 0) "" else if (h.kind == .param) "=" else "  ";
        try markedRow(w, a, .{
            .parent = "search.list",
            .id = try fmt(a, "search.hit.{d}", .{k}),
            .depth = 1,
            .name = try fmt(a, "{s}{s}{s}", .{ h.name, gap, h.detail }),
            .cmd = "explorer.pick",
            .mark = switch (h.kind) {
                .cell => unreachable,
                .part => "part",
                .value => "value",
                .param => "parameter",
                .net => "net",
                .text => "text",
            },
        });
    }
    assert(w.end > start); // the pane writes its nodes
}

/// One chevron row: its node id, parent, indent depth (≤ 2), whether expanded, its name,
/// and the command both buttons run (none if empty).
const Chevron = struct {
    id: []const u8,
    parent: []const u8,
    depth: u2 = 0,
    open: bool = true,
    /// Nothing is under it: no chevron, just its place.
    bare: bool = false,
    name: []const u8,
    cmd: []const u8 = "",
    style: []const u8 = "tree-fill",
    /// Dim text at the row's right edge (none if empty).
    mark: []const u8 = "",
};

/// A tree row with a chevron: `<id>.line` holding the indent for `depth`, the chevron
/// `<id>.arrow` and the name button `id`, both running `cmd` (none if empty). The name
/// button is written last, so a caller's attribute lines land on it.
fn chevronRow(w: *Writer, a: Allocator, c: Chevron) Error!void {
    const id = c.id;
    assert(id.len > 0);
    assert(c.depth <= 2);
    const line = try fmt(a, "{s}.line", .{id});
    try rec.panel(w, line, c.parent, "tree-line");
    for (0..c.depth) |d| {
        try rec.panel(w, try fmt(a, "{s}.indent.{d}", .{ id, d }), line, "tree-indent");
    }
    if (c.mark.len > 0) try marks.label(w, a, id, line, c.mark);
    const arrow = try fmt(a, "{s}.arrow", .{id});
    if (c.bare) try rec.panel(w, arrow, line, "tree-arrow") else {
        try rec.node(w, arrow, "button", line);
        try rec.attr(w, "label", if (c.open) "Collapse" else "Expand");
        try rec.attr(w, "icon", if (c.open) OPEN else CLOSED);
        if (c.cmd.len > 0) try rec.attr(w, "command", c.cmd);
        try rec.attr(w, "style", "tree-arrow");
    }
    try rec.node(w, id, "button", line);
    try rec.attr(w, "label", c.name);
    if (c.cmd.len > 0) try rec.attr(w, "command", c.cmd);
    try rec.attr(w, "style", c.style);
}

/// What the cell rows of one group need besides the rows.
const Ctx = struct {
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    active: ?u32,

    /// Group `g`'s header and, when expanded, its cell rows (≤ `ROWS_MAX`).
    fn group(c: Ctx, g: u16, name: []const u8, rows: []const Row) Error!void {
        const w = c.w;
        const a = c.a;
        const p = &c.e.project;
        const x = &c.e.explorer;
        assert(g < X.GROUPS_MAX);
        assert(rows.len <= p.cells.rows.len);
        try header(w, a, c.e, g, name, rows.len);
        const lib = g > 1 and g < X.FOLDER0 and ownLib(c.e, @intCast(g - 1));
        if (g < 2 or lib) try rec.attr(w, "input", MENU);
        if (!x.isOpen(g)) return;
        const dirs = p.cells.rows.items(.dir);
        const mixed = for (rows) |r| { // a kit's cells mostly lie in one folder
            if (dirs[r.r] != dirs[rows[0].r]) break true;
        } else false;
        for (rows[0..@min(rows.len, X.ROWS_MAX)]) |row| {
            const rel = try cellRel(a, p, row.r);
            const at = try fmt(a, "{s}{s}", .{ x.tree.cells_in, rel });
            const mine = p.cells.rows.items(.lib)[row.r] == 0;
            const agent = if (mine) x.agent.mark(at) else null;
            // Staged edits that are not the agent's: a dot, before a badge.
            const staged = agent == null and
                if (p.openHandle(row.r)) |h| p.stages(h).len > 0 else false;
            // The row is the cell's bare name: its group says the kind, and a folder that tells
            // two cells apart goes dim on the right (into the tooltip where a mark has its place).
            const dir = p.strings.get(dirs[row.r]);
            const badge = if (mine) x.badges.mark(at) else null;
            const folder: ?[]const u8 = if ((g < 2 or mixed) and dir.len > 0) dir else null;
            const wrong = c.e.session.problem(p.cells.rows.items(.lib)[row.r], rel);
            const mark: ?[]const u8 = if (staged)
                X.STAGED_MARK
            else if (wrong) |why|
                if (std.mem.startsWith(u8, why, "it cannot be read")) "unreadable" else "damaged"
            else
                badge orelse folder;
            const id = try fmt(a, "{s}{d}", .{ X.ROW, row.r });
            const stem = p.strings.get(p.cells.rows.items(.stem)[row.r]);
            try markedRow(w, a, .{
                .id = id,
                .depth = 2,
                .name = stem,
                .cmd = "file.open",
                .mark = mark,
                .agent = agent,
                .on = c.active == row.r,
            });
            try rec.attr(w, "input", MENU);
            const own = g < 2 or g >= X.KIT0;
            const file = if (own) rel else try fmt(a, "{s}:{s}", .{ name, rel });
            const tip = if (wrong) |why|
                try fmt(a, "{s}: {s}", .{ file, why })
            else if (agent) |n|
                try fmt(a, "{s}\nThe agent's changes wait for you: {s}", .{ file, n })
            else
                file;
            try rec.attr(w, "tooltip", tip);
            if (c.active == row.r) try rec.attr(w, "checked", "1");
            if (wrong != null and !staged) try w.print("set {s}.mark style tree-bad\n", .{id});
        }
        if (rows.len > X.ROWS_MAX) {
            try rec.node(w, try fmt(a, "explorer.more.{d}", .{g}), "label", "explorer.list");
            const more = try fmt(a, "{s}{d} more: File > Open filters them", .{
                PADS[2], rows.len - X.ROWS_MAX,
            });
            try rec.attr(w, "label", more);
            try rec.attr(w, "style", "dock-note");
        }
    }
};

/// Group `g`'s header row at depth 1.
fn header(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    g: u16,
    name: []const u8,
    n: usize,
) Error!void {
    assert(g < X.GROUPS_MAX);
    const id = try fmt(a, "explorer.group.{d}", .{g});
    const cmd = try fmt(a, "explorer.toggle.{d}", .{g});
    try chevronRow(w, a, .{
        .id = id,
        .parent = "explorer.list",
        .depth = 1,
        .open = e.explorer.isOpen(g),
        .name = name,
        .cmd = cmd,
        .mark = try fmt(a, "{d}", .{n}),
    });
}

/// A clickable leaf row of `parent`, `name` at `depth`, with dim text `mark` on its right.
const Leaf = struct {
    parent: []const u8 = "explorer.list",
    id: []const u8,
    depth: u2,
    name: []const u8,
    cmd: []const u8,
    mark: ?[]const u8 = null,
    /// How much the agent changes of it.
    agent: ?[]const u8 = null,
    /// The one on the canvas.
    on: bool = false,
};

/// Writes leaf row `l`. The button is written last, so a caller's attribute lines land on it.
fn markedRow(w: *Writer, a: Allocator, l: Leaf) Error!void {
    assert(l.id.len > 0);
    assert(l.cmd.len > 0);
    var parent = l.parent;
    const marked = l.mark != null or l.agent != null;
    if (marked) {
        parent = try fmt(a, "{s}.line", .{l.id});
        try rec.panel(w, parent, l.parent, if (l.on) "tree-line-on" else "tree-line");
        if (l.agent) |x| try marks.agent(w, a, l.id, parent, x);
        if (l.mark) |m| try marks.label(w, a, l.id, parent, m);
    }
    try rec.node(w, l.id, "button", parent);
    try rec.attr(w, "label", try fmt(a, "{s}{s}", .{ PADS[l.depth], l.name }));
    try rec.attr(w, "command", l.cmd);
    try rec.attr(w, "style", if (marked) "tree-fill" else "tree-row");
}

/// Project file `k` (`Tree.file`), not a cell, at `depth`: `rel` from the root, shown as
/// `name`.
const File = struct { k: usize, rel: []const u8, name: []const u8, depth: u2 };

fn fileRow(w: *Writer, a: Allocator, e: *const Editor, f: File) Error!void {
    assert(f.depth == 1 or f.depth == 2);
    assert(f.rel.len >= f.name.len);
    try markedRow(w, a, .{
        .id = try fmt(a, "explorer.file.{d}", .{f.k}),
        .depth = f.depth,
        .name = f.name,
        .cmd = "explorer.file",
        .mark = e.explorer.badges.mark(f.rel),
        .agent = e.explorer.agent.mark(f.rel),
    });
}

/// Whether a cell is shown and its outline or nets are expanded: rows to give room to.
fn cellOpen(e: *const Editor) bool {
    const act = e.active() orelse return false;
    if (e.project.doc(act[0]) == null) return false;
    const x = &e.explorer;
    return x.isOpen(X.Section.outline.group()) or x.isOpen(X.Section.nets.group());
}

/// The OUTLINE (instances: name, and its cell dim on the right) and NETS of the active
/// cell, named `stem`; nothing when no cell is shown.
fn outline(w: *Writer, a: Allocator, e: *const Editor, stem: []const u8) Error!void {
    const act = e.active() orelse return;
    const d = e.project.doc(act[0]) orelse return;
    assert(d.instances.len < 1 << 22);
    const of = stem[0 .. std.mem.indexOfScalar(u8, stem, '.') orelse stem.len];
    const inst = d.instances.slice();
    const open = cellOpen(e);
    if (!open) {
        try rec.node(w, "explorer.cell.rule", "separator", "explorer.split");
        try rec.attr(w, "style", "tree-rule");
    }
    // Its own scroll pane under the tree, however long that is; just its headings when both
    // are collapsed. The box is the split's pane with a height of its own, the one it keeps.
    const style = if (open) "tree-cell" else "tree-cell-shut";
    try rec.panel(w, "explorer.cell.box", "explorer.split", style);
    try rec.node(w, "explorer.cell", if (open) "scroll" else "panel", "explorer.cell.box");
    try rec.attr(w, "style", if (open) "dock-pane" else "tree-cell-shut");
    if (try section(w, a, e, .outline, of)) {
        for (0..@min(inst.len, X.OUTLINE_MAX)) |i| {
            const name = d.strings.get(inst.items(.name)[i]);
            const cell = panes.find.cellName(d.strings.get(inst.items(.cell)[i]));
            try markedRow(w, a, .{
                .parent = "explorer.cell",
                .id = try fmt(a, "explorer.inst.{d}", .{i}),
                .depth = 1,
                .name = name,
                .cmd = "explorer.pick",
                .mark = if (cell.len > 0) cell else null,
            });
            try rec.attr(w, "input", MENU);
        }
    }
    if (!try section(w, a, e, .nets, "")) return;
    var buf: [shell.OUTLINE_MAX][]const u8 = undefined;
    for (shell.nets(d, &buf), 0..) |n, i| {
        try markedRow(w, a, .{
            .parent = "explorer.cell",
            .id = try fmt(a, "explorer.net.{d}", .{i}),
            .depth = 1,
            .name = n,
            .cmd = "explorer.pick",
        });
        try rec.attr(w, "input", MENU);
    }
}

/// Index row `r`'s path in its library, in `a`.
fn cellRel(a: Allocator, p: *const doc.project.Project, r: u32) Error![]const u8 {
    var out: Writer.Allocating = .init(a);
    try shell.cellRel(&out.writer, p, r);
    assert(out.written().len > 0);
    return out.written();
}

fn span(rows: []const Row, g: u16) []const Row {
    const lo = std.sort.partitionPoint(Row, rows, g, below);
    const hi = std.sort.partitionPoint(Row, rows, g + 1, below);
    assert(lo <= hi);
    return rows[lo..hi];
}

fn below(g: u16, r: Row) bool {
    return r.g < g;
}

fn groupLess(_: void, a: Row, b: Row) bool {
    return a.g < b.g;
}
