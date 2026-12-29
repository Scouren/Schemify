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
const chores = @import("chores.zig");
const descend_cmd = @import("descend_cmd.zig");
const export_cmd = @import("export_cmd.zig");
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
            if (!tabs.popLevel(e.gpa)) try e.say("already at the top level");
        },
        .new_schematic, .tab_new, .new_window_tab => try newCell(e, .shcomp, .schematic),
        .new_symbol => try newCell(e, .shprim, .symbol),
        .close => try close(e),
        .quit => try quit(e),
        .tab_select => if (tabOf(e, node)) |i| switchTab(e, i),
        .tab_close => if (tabOf(e, node)) |i| try closeTab(e, i),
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
            const title = if (symbol) "Save symbol as" else "Save as";
            e.openText(.{ .save_as = .{ .symbol = symbol } }, title);
            e.dialogs.open.text.typed = try e.dialogs.strings().dupe(u8, rel);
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
/// it, under the cell root; the copy must not exist.
fn saveAs(e: *Editor, h: DocHandle, arg: []const u8, symbol: bool) Allocator.Error!void {
    const d = e.project.doc(h) orelse return;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ext = @tagName(d.kind);
    var name = std.mem.trim(u8, arg, " \t\r\n");
    assert(name.len > 0);
    const have = std.fs.path.extension(name);
    if (have.len == 0) {
        name = try std.fmt.allocPrint(a, "{s}.{s}", .{ name, ext });
    } else if (!std.mem.eql(u8, have[1..], ext)) {
        return e.sayf("{s}: a {s} keeps its extension", .{ name, ext });
    }
    const rel = if (name[0] == '/') name else try e.project.place(a, name);
    const path = try std.fs.path.resolveAlloc(a, &.{ e.session.cellRoot(), rel });
    if (std.mem.eql(u8, e.session.docs.pathOf(h) orelse "", path)) {
        return e.say("same file: use Save");
    }
    if (opening.relToCells(e, path) == null) return e.sayf("{s}: outside the project", .{path});
    for (e.saves.jobs.items) |j| if (std.mem.eql(u8, j.path, path)) {
        return e.sayf("{s}: exists, choose another name", .{path});
    };
    if (e.session.docs.handleOf(&e.project, path) != null) {
        return e.sayf("{s}: open in another tab, choose another name", .{name});
    }
    try saving.copy(e, h, path, try d.canonical(e.gpa), symbol);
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

/// Activates tab `i`; the tool in progress ends.
/// The tab a node names with its last word.
fn tabOf(e: *const Editor, node: []const u8) ?usize {
    const i = std.fmt.parseInt(usize, node_id.afterLast(node, '.'), 10) catch return null;
    return if (i < e.session.tabs.tabs.items.len) i else null;
}

/// Closes tab `i` as `close` does. The tab that was open stays open, unless this one asks first:
/// then it shows what it asks about.
fn closeTab(e: *Editor, i: usize) Allocator.Error!void {
    const tabs = &e.session.tabs;
    const was = tabs.active;
    const n = tabs.tabs.items.len;
    if (i != was) {
        e.confirm = null; // the last question was about another tab
        switchTab(e, i);
    }
    try close(e);
    if (i != was and tabs.tabs.items.len < n) switchTab(e, if (i < was) was - 1 else was);
}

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

/// Closes the active tab, asking once while a document of its stack is dirty; the last
/// tab closed opens a new untitled cell.
fn close(e: *Editor) Allocator.Error!void {
    if (try chores.waitForSaves(e, Cmd.close.name())) return;
    const t = &e.session.tabs;
    const tab = t.tabs.items[t.active];
    var dirty = false;
    for (t.levelsOf(tab)) |level| dirty = dirty or e.project.isDirty(level.doc);
    if (dirty and e.confirm != .close) {
        e.confirm = .close;
        return e.say("unsaved changes: Ctrl+S to save, or close again to discard");
    }
    e.confirm = null;
    e.g.tool = .idle;
    if (e.session.tabs.closeActive(e.gpa)) try newCell(e, .shcomp, .schematic);
    e.flags.sel_moved = true;
    assert(e.session.tabs.tabs.items.len > 0);
}

/// Quits, asking once while any document is dirty or holds a staged change (which only the window
/// keeps); saves in flight land first, so a document being saved is not asked about. The journals
/// are written by the pump this frame, and the window joins the writer on exit.
fn quit(e: *Editor) Allocator.Error!void {
    if (try chores.waitForSaves(e, Cmd.quit.name())) return;
    var handles: std.ArrayList(DocHandle) = .empty;
    defer handles.deinit(e.gpa);
    try e.project.handles(e.gpa, &handles);
    var dirty = false;
    var staged = false;
    for (handles.items) |d| {
        dirty = dirty or e.project.isDirty(d);
        staged = staged or doc.requests.stages(&e.project, d).len > 0;
    }
    if ((dirty or staged) and e.confirm != .quit) {
        e.confirm = .quit;
        try e.say(if (dirty)
            "unsaved changes: quit again (Ctrl+Q) to leave without saving"
        else
            "a staged change is neither accepted nor rejected: quit again (Ctrl+Q) to leave");
    } else {
        _ = try @import("sim_keep.zig").leave(e);
        e.flags.quit = true;
    }
    assert(e.flags.quit or e.confirm == .quit);
}
