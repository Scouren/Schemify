//! File, hierarchy and tab commands: tabs, ascend, close and quit with their confirmation, new
//! untitled cells, the Save-As prompt.
//!
//! Save, Save As, open, open recent and reload queue rows (`saving.zig`, `opening.zig`) the
//! app's pump answers (`file.open` with no argument opens the chooser, an Explorer row opens
//! its cell); insert, merge, delete and waves open their choosers (`dialogs.zig`); the
//! exports and descend into a cell on disk are the files spec's and stubbed. `close` and
//! `quit` wait for a save in flight (`chores.zig`), then ask once while a document is
//! dirty; the second asks discards. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const text = @import("../../entity/text/text.zig");
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const apply = @import("apply.zig");
const saving = @import("saving.zig");
const opening = @import("opening.zig");
const dialogs = @import("dialogs.zig");
const asks = @import("asks.zig");
const chores = @import("chores.zig");
const descend_cmd = @import("descend_cmd.zig");
const export_cmd = @import("export_cmd.zig");
const rename = @import("rename.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Reqs = apply.Reqs;
const DocHandle = doc.open.DocHandle;
const DebugStr = text.unicode.DebugStr;

/// Runs file command `cmd`. Returns whether anything visible changed.
pub fn run(
    e: *Editor,
    reqs: *Reqs,
    cmd: Cmd,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!bool {
    assert(reqs.items.len <= ed.REQUESTS_MAX);
    const h, _ = e.active().?;
    const tabs = &e.session.tabs;
    switch (cmd) {
        .ascend => {
            e.g.tool = .idle;
            if (!tabs.popLevel(e.gpa)) try e.refuse("already at the top level");
        },
        .new_schematic, .tab_new, .new_window_tab => try newCell(e, .shcomp, .schematic),
        .new_symbol => try newCell(e, .shprim, .symbol),
        .close => try close(e),
        .quit => try quit(e),
        .tab_select => if (tabOf(e, arg, node)) |i| switchTab(e, i),
        .tab_close => if (tabOf(e, arg, node)) |i| try closeTab(e, i),
        .tab_close_others => if (tabOf(e, arg, node)) |i| try closeOthers(e, i),
        .tab_copy_path => if (tabOf(e, arg, node)) |i| try copyPath(e, i),
        .tab_menu => if (tabOf(e, arg, node)) |i| {
            e.dialogs.showAt(.{ .tab_menu = @intCast(i) }, "dialog.ctx", e.window_at);
        },
        .tab_move => {
            var it = std.mem.tokenizeScalar(u8, arg, ' ');
            const from = tabOf(e, it.next() orelse "", "") orelse return true;
            const to = tabOf(e, it.next() orelse "", "") orelse return true;
            tabs.move(from, to);
        },
        .tab_next, .tab_prev => {
            const n = tabs.tabs.items.len;
            assert(n > 0);
            const next = if (cmd == .tab_next) (tabs.active + 1) % n else (tabs.active + n - 1) % n;
            switchTab(e, next);
        },
        .save => {
            const tab = tabs.tabs.items[tabs.active];
            const top = tabs.levelsOf(tab)[0].doc;
            for ([_]DocHandle{ h, top }, 0..) |d, k| {
                if (k == 1 and d.eql(h)) break;
                if (try saving.save(e, d) == .queued) {
                    try e.sayf("saving {s}", .{e.session.docs.name(d)});
                }
            }
        },
        .export_png,
        .export_png_full,
        .export_svg,
        .export_pdf,
        .export_pdf_full,
        .export_pdf_hier,
        .export_eps,
        .export_project,
        => return export_cmd.run(e, h, cmd, arg),
        .descend, .descend_symbol, .open_sub_tab, .open_symbol_tab => {
            return descend_cmd.run(e, h, cmd);
        },
        .reload => try opening.reload(e, h),
        .open => {
            const name = std.mem.trim(u8, arg, " \t\r\n");
            if (name.len > 0) {
                try opening.openNamed(e, name);
            } else if (opening.rowOf(e, node)) |row| {
                try opening.openCell(e, row, .open, null); // an Explorer row
            } else try dialogs.openChooser(e, .open);
        },
        .rename => try rename.active(e, std.mem.trim(u8, arg, " \t\r\n")),
        .open_most_recent => try opening.openRecent(e, 0),
        .component_browser, .insert_symbol => try dialogs.openChooser(e, .insert),
        .waves => try dialogs.openChooser(e, .waves),
        .merge => try dialogs.openChooser(e, .merge),
        .delete_files => try dialogs.openChooser(e, .delete),
        .save_as, .save_as_symbol => {
            if (std.mem.trim(u8, arg, " \t\r\n").len > 0) {
                try saveAs(e, h, arg, cmd == .save_as_symbol);
                return true;
            }
            const symbol = cmd == .save_as_symbol;
            const rel = relToRoot(e.session.root, e.session.docs.pathOf(h) orelse "");
            const title = if (symbol) "Save the symbol alone as" else "Save as";
            e.openText(.{ .save_as = .{ .symbol = symbol } }, title);
            const s = e.dialogs.strings();
            const stem = rel[0 .. rel.len - std.fs.path.extension(rel).len];
            e.dialogs.open.text.typed = if (symbol)
                try std.fmt.allocPrint(s, "{s}_sym", .{stem})
            else
                try s.dupe(u8, rel);
        },
        .open_recent => {
            const i = std.fmt.parseInt(usize, std.mem.trim(u8, arg, " \t\r\n"), 10) catch {
                try e.sayf("{f}: not a recent-file index", .{DebugStr{ .s = arg }});
                return true;
            };
            try opening.openRecent(e, i);
        },
        else => unreachable, // `family` routes only file commands here
    }
    assert(tabs.tabs.items.len > 0);
    e.flags.ui_stale = true;
    return true;
}

/// Save As `arg` (a project-relative or absolute path, the kind's extension added when
/// missing) for the active document, from the dialog's text.
pub fn saveAsActive(e: *Editor, arg: []const u8, symbol: bool) Allocator.Error!void {
    const h, _ = e.active() orelse return;
    try saveAs(e, h, arg, symbol);
}

/// Queues a copy of `h` as file `arg`: a bare name goes where the manifest's `place` rules route
/// it, under the cell root; the copy must not exist. `symbol`: of its symbol alone.
fn saveAs(e: *Editor, h: DocHandle, arg: []const u8, symbol: bool) Allocator.Error!void {
    const d = e.project.doc(h) orelse return;
    if (symbol and d.kind == .shbench) return e.say("Not saved: a bench has no symbol");
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const kind: format.FileKind = if (symbol) .shprim else d.kind;
    const ext = @tagName(kind);
    var name = std.mem.trim(u8, arg, " \t\r\n");
    assert(name.len > 0);
    const have = std.fs.path.extension(name);
    if (have.len == 0) {
        name = try std.fmt.allocPrint(a, "{s}.{s}", .{ name, ext });
    } else if (!std.mem.eql(u8, have[1..], ext)) {
        return e.refusef("{s}: a {s} keeps its extension", .{ name, ext });
    }
    const none = "the cell has no symbol yet: Symbol > Make the symbol from the schematic makes it";
    const lacks = if (symbol and d.pins.len == 0) none else missing(d);
    if (nameProblem(std.fs.path.stem(name)) orelse lacks) |w| return e.sayf("Not saved: {s}", .{w});
    const rel = if (name[0] == '/') name else try e.project.place(a, name);
    const path = try std.fs.path.resolveAlloc(a, &.{ e.session.cellRoot(), rel });
    if (std.mem.eql(u8, e.session.docs.pathOf(h) orelse "", path)) {
        return e.refuse("same file: use Save");
    }
    if (opening.relToCells(e, path) == null) return e.refusef("{s}: outside the project", .{path});
    for (e.saves.jobs.items) |j| if (std.mem.eql(u8, j.path, path)) {
        return e.refusef("{s}: exists, choose another name", .{name});
    };
    if (e.session.docs.handleOf(&e.project, path) != null) {
        return e.refusef("{s}: open in another tab, choose another name", .{name});
    }
    if (otherKind(e, std.fs.path.stem(name), kind)) |k| {
        return e.sayf("{s}: there is a .{t} of this name, choose another name", .{ name, k });
    }
    const alone = symbol and d.kind != .shprim;
    const bytes = if (alone) try symbolText(e, d) else try d.canonical(e.gpa);
    try saving.copy(e, h, path, bytes, symbol);
}

/// The kind of the project's own file of this `stem` that is not of `kind`: a library has a name
/// once (`E020`).
fn otherKind(e: *const Editor, stem: []const u8, kind: format.FileKind) ?format.FileKind {
    const rows = e.project.cells.rows.slice();
    for (rows.items(.lib), rows.items(.stem), rows.items(.kind)) |lib, s, k| {
        if (lib == 0 and k != kind and std.mem.eql(u8, e.project.strings.get(s), stem)) return k;
    }
    return null;
}

/// The file of `d`'s symbol alone (`gpa`-owned): its header, pins, parameters and drawing, and a
/// SPICE implementation, which calls the subcircuit of the file's name.
fn symbolText(e: *Editor, d: *const doc.Document) Allocator.Error![]u8 {
    assert(d.pins.len > 0);
    const a = e.frame.allocator();
    var ops: std.ArrayList(doc.Op) = .empty;
    for ([_][]const u8{ "doc", "prefix", "category" }) |key| {
        const v = d.headerValue(key) orelse continue;
        const values = try a.dupe([]const u8, &.{v});
        try ops.append(a, .{ .set_attr = .{ .target = .header, .key = key, .values = values } });
    }
    for ([_]doc.TableId{ .pins, .params, .graphics }) |t| for (0..d.tableLen(t)) |r| {
        const rec = try d.record(a, .at(t, @intCast(r)));
        try ops.append(a, .{ .insert = .{ .rec = rec } });
    };
    const impl = try (try doc.RecordBuf.init(.impl).field(a, "spice")).field(a, "spice");
    try ops.append(a, .{ .insert = .{ .rec = impl } });
    var out: doc.Document = .init(.shprim, e.project.origins.take());
    defer out.deinit(e.gpa);
    const done = try doc.edit.apply(&out, e.gpa, a, ops.items, .{}, &e.rng);
    assert(done == .ok); // each record is one a file of this kind holds
    return out.canonical(e.gpa);
}

/// Why `stem` cannot name a cell, null when it can: the name is a subcircuit's in every netlist,
/// where a space or a sign of the simulator's own ends it.
pub fn nameProblem(stem: []const u8) ?[]const u8 {
    if (stem.len == 0) return "a cell needs a name";
    for (stem) |c| {
        const fits = std.ascii.isAlphanumeric(c) or c >= 0x80 or c == '_' or c == '-' or
            c == '.' or c == '+';
        if (!fits) return "a cell's name is one word of letters, digits, _ - + and .";
    }
    return null;
}

/// What `d` lacks to be a file of its kind (`E025`), and where to add it; null: nothing.
pub fn missing(d: *const doc.Document) ?[]const u8 {
    if (d.kindRulesOk()) return null;
    if (d.kind == .shprim and d.pins.len == 0) {
        return "a symbol needs a pin: place one with Symbol > Symbol pin";
    }
    if (d.impls.len == 0) return "it needs an implementation: add one in its Settings view";
    if (d.impls.len > 1 and d.headerValue("default") == null) {
        return "it has several implementations: choose the default one in its Settings view";
    }
    return if (d.kind == .shprim)
        "a symbol on its own has no schematic: remove that implementation in its Settings view"
    else
        "a cell has exactly one schematic implementation: see its Settings view";
}

/// Closes document `h` everywhere: its tabs, then the document itself, discarding its
/// edits. The shown tab stays shown unless it was `h`'s.
pub fn closeDoc(e: *Editor, h: DocHandle) Allocator.Error!void {
    assert(e.project.doc(h) != null);
    const t = &e.session.tabs;
    const shown: ?DocHandle = if (t.level()) |l| l.doc else null;
    var k = t.tabs.items.len;
    while (k > 0) {
        k -= 1;
        const tab = t.tabs.items[k];
        for (t.levelsOf(tab)) |level| {
            if (!level.doc.eql(h)) continue;
            t.switchTab(k);
            if (t.closeActive(e.gpa)) try newCell(e, .shcomp, .schematic);
            break;
        }
    }
    for (t.tabs.items, 0..) |tab, i| {
        if (shown) |s| if (t.levelsOf(tab)[0].doc.eql(s)) t.switchTab(i);
    }
    dropDoc(e, h);
    e.flags.ui_stale = true;
    e.flags.sel_moved = true;
}

/// Closes the project's document `h` (its edits are discarded); a stale handle is no error.
pub fn dropDoc(e: *Editor, h: DocHandle) void {
    _ = e.session.takeOffer(h);
    // The only failure is a stale handle (E040).
    if (e.project.close(e.gpa, h)) |_| {} else |err| assert(err == error.E040);
}

/// The tab the argument names, else the node with its last word.
fn tabOf(e: *const Editor, arg: []const u8, node: []const u8) ?usize {
    const word = if (arg.len > 0) arg else node_id.afterLast(node, '.');
    const i = std.fmt.parseInt(usize, word, 10) catch return null;
    return if (i < e.session.tabs.tabs.items.len) i else null;
}

/// Closes every tab but `keep`; one whose changes that would lose stays open.
fn closeOthers(e: *Editor, keep: usize) Allocator.Error!void {
    const tabs = &e.session.tabs;
    var at = keep;
    var stay: usize = 0;
    var i = tabs.tabs.items.len;
    while (i > 0) {
        i -= 1;
        if (i == at) continue;
        switchTab(e, i);
        if (try asks.loses(e)) {
            stay += 1;
            continue;
        }
        try closeActive(e);
        if (i < at) at -= 1;
    }
    switchTab(e, at);
    assert(tabs.tabs.items.len == stay + 1);
    if (stay == 0) return;
    const f = "{d} tab{s} with unsaved changes stay{s} open";
    try e.sayf(f, .{ stay, if (stay == 1) "" else "s", if (stay == 1) "s" else "" });
}

/// Puts the path of tab `i`'s file on the clipboard.
fn copyPath(e: *Editor, i: usize) Allocator.Error!void {
    const tabs = &e.session.tabs;
    const path = if (tabs.tabs.items[i].text) |v| v.path else blk: {
        break :blk e.session.docs.pathOf(tabs.shownAt(i).doc) orelse return;
    };
    e.out.clipboard.clearRetainingCapacity();
    try e.out.clipboard.appendSlice(e.gpa, path);
    try e.sayf("copied the path of {s}", .{std.fs.path.basename(path)});
}

/// Closes tab `i` as `close` does. The tab that was open stays open, unless this one asks first:
/// then it shows what it asks about.
fn closeTab(e: *Editor, i: usize) Allocator.Error!void {
    const tabs = &e.session.tabs;
    const was = tabs.active;
    const n = tabs.tabs.items.len;
    if (i != was) switchTab(e, i);
    try close(e);
    if (i != was and tabs.tabs.items.len < n) switchTab(e, if (i < was) was - 1 else was);
}

/// Activates tab `i`; the tool in progress ends.
fn switchTab(e: *Editor, i: usize) void {
    assert(i < e.session.tabs.tabs.items.len);
    e.g.tool = .idle;
    e.session.tabs.switchTab(i);
    assert(e.session.tabs.active == i);
}

/// Creates an untitled cell of `kind` (`untitled<N>.<ext>`, placed by the manifest) and
/// opens it in a tab; the status says why `doc` refused one.
fn newCell(e: *Editor, kind: format.FileKind, view: anytype) Allocator.Error!void {
    assert(kind == .shcomp or kind == .shprim);
    var buf: [64]u8 = undefined;
    const name = while (e.session.nextUntitled(&buf, @tagName(kind))) |n| {
        if (!indexed(e, std.fs.path.stem(n))) break n;
    } else return e.say("too many new cells");
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rel = try e.project.place(a, name);
    const h = e.project.create(e.gpa, "", rel, kind) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return e.sayf("{s}: {s}", .{ rel, @errorName(err) }),
    };
    const path = try std.fs.path.join(a, &.{ e.session.cellRoot(), rel });
    const journal = try journalPath(a, e.session.root, path);
    try e.session.docs.add(e.gpa, h, path, journal);
    try e.session.tabs.openTab(e.gpa, &e.sel, h, view, false);
    assert(e.project.doc(h) != null);
}

/// Whether the project's own library has a cell file of this `stem`, of any kind.
fn indexed(e: *const Editor, stem: []const u8) bool {
    const rows = e.project.cells.rows.slice();
    for (rows.items(.lib), rows.items(.stem)) |lib, s| {
        if (lib == 0 and std.mem.eql(u8, e.project.strings.get(s), stem)) return true;
    }
    return false;
}

/// The journal of `file`: `<root>/.schemify/journal/<file relative to root>.journal`.
pub fn journalPath(a: Allocator, root: []const u8, file: []const u8) Allocator.Error![]u8 {
    const rel = relToRoot(root, file);
    const out = try std.fmt.allocPrint(a, "{s}/.schemify/journal/{s}.journal", .{ root, rel });
    assert(std.mem.startsWith(u8, out, root));
    return out;
}

/// `file` relative to `root`, or its last component when it is outside.
pub fn relToRoot(root: []const u8, file: []const u8) []const u8 {
    assert(root.len > 0);
    if (file.len > root.len and std.mem.startsWith(u8, file, root) and file[root.len] == '/') {
        return file[root.len + 1 ..];
    }
    return std.fs.path.basename(file);
}

/// Closes the active tab, asking first when that loses work (`asks.zig`).
fn close(e: *Editor) Allocator.Error!void {
    if (try chores.waitForSaves(e, Cmd.close.name())) return;
    if (!try asks.beforeClose(e)) try closeActive(e);
}

/// Closes the active tab; the last tab closed opens a new untitled cell.
pub fn closeActive(e: *Editor) Allocator.Error!void {
    e.g.tool = .idle;
    if (e.session.tabs.closeActive(e.gpa)) try newCell(e, .shcomp, .schematic);
    e.flags.sel_moved = true;
    assert(e.session.tabs.tabs.items.len > 0);
}

/// Quits, asking first when that loses work (`asks.zig`); saves in flight land first, so a
/// document being saved is not asked about. The journals are written by the pump this frame, and
/// the window joins the writer on exit.
fn quit(e: *Editor) Allocator.Error!void {
    if (try chores.waitForSaves(e, Cmd.quit.name())) return;
    if (!try asks.beforeQuit(e)) try leave(e);
}

/// The window ends with this frame.
pub fn leave(e: *Editor) Allocator.Error!void {
    _ = try @import("sim_keep.zig").leave(e);
    e.flags.quit = true;
}
