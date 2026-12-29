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
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const apply = @import("apply.zig");
const browse = @import("browse.zig");
const saving = @import("saving.zig");
const opening = @import("opening.zig");
const dialogs = @import("dialogs.zig");
const asks = @import("asks.zig");
const chores = @import("chores.zig");
const descend_cmd = @import("descend_cmd.zig");
const export_cmd = @import("export_cmd.zig");
const platform = @import("../platform/platform.zig");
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
                if (e.byHand() and try askFirst(e, d, "")) break;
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
        => return export_cmd.run(e, cmd, arg),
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
            const as: router.SaveAs = .{ .doc = h, .symbol = cmd == .save_as_symbol };
            if (std.mem.trim(u8, arg, " \t\r\n").len > 0) {
                if (try saveAs(e, as, arg, false)) |why| try e.say(why);
                return true;
            }
            if (try askName(e, h, "")) return true;
            e.openText(.{ .save_as = as }, if (as.symbol) "Save symbol as" else "Save as");
            const rel = shownPath(e, e.session.docs.pathOf(h) orelse "");
            e.dialogs.open.text.typed = try e.dialogs.strings().dupe(u8, rel);
        },
        .open_project => {
            const path = std.mem.trim(u8, arg, " \t\r\n");
            if (path.len == 0) try browse.open(e, .project) else try browse.picked(
                e,
                .project,
                try std.fs.path.resolve(e.frame.allocator(), &.{ e.session.root, path }),
            );
        },
        .import_xschem => try browse.open(e, .import),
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

/// Asks what document `h` needs before it is saved: its name (`askName`), or whether to write over
/// its file though it is read-only. `then` runs once it is saved ("": nothing). Whether it asked.
pub fn askFirst(e: *Editor, h: DocHandle, then: []const u8) Allocator.Error!bool {
    if (try askName(e, h, then)) return true;
    const path = e.session.docs.pathOf(h) orelse return false;
    const ctx = e.sim.ctx orelse return false;
    if (!e.project.isDirty(h) or !platform.fs.readOnly(ctx.io, path)) return false;
    try asks.beforeOver(e, .{ .doc = h, .then = then }, path);
    return true;
}

/// Asks what to call document `h` when it has no name of its own: a new cell, or a part built into
/// the program, whose copy goes in the project. Whether it asked.
fn askName(e: *Editor, h: DocHandle, then: []const u8) Allocator.Error!bool {
    const name = e.session.docs.name(h);
    const path = e.session.docs.pathOf(h) orelse return false;
    const bundled = path[0] != '/';
    const unnamed = e.project.isNew(h) and std.mem.startsWith(u8, name, "untitled");
    if (!unnamed and !(bundled and e.project.isDirty(h))) return false;
    const s = e.dialogs.strings();
    e.openText(.{ .save_as = .{ .doc = h, .then = then } }, if (bundled)
        try std.fmt.allocPrint(s, "Save a copy of {s} as", .{std.fs.path.stem(name)})
    else
        "Name this cell");
    e.dialogs.open.text.note = if (bundled)
        "It is built into Schemify and stays as it is. The copy goes in the project."
    else
        "It goes in the project's folder, or in one of its folders: amps/ota";
    return true;
}

/// Saves the document of `as` as `arg` (a project-relative or absolute path, the kind's extension
/// added when missing): a bare name goes where the manifest's `place` rules route it, under the
/// cell root. A new document takes the name, another is copied. `replace`: over a file that is
/// there, which is asked about otherwise. Why not, or null.
pub fn saveAs(
    e: *Editor,
    as: router.SaveAs,
    arg: []const u8,
    replace: bool,
) Allocator.Error!?[]const u8 {
    const d = e.project.doc(as.doc) orelse return "the cell was closed";
    const a = e.frame.allocator();
    const ext = @tagName(d.kind);
    var name = std.mem.trim(u8, arg, " \t\r\n");
    if (name.len == 0 or name[name.len - 1] == '/') return "Type a name";
    const have = std.fs.path.extension(name);
    if (have.len == 0) {
        name = try std.fmt.allocPrint(a, "{s}.{s}", .{ name, ext });
    } else if (!std.mem.eql(u8, have[1..], ext)) {
        return try std.fmt.allocPrint(a, "The name must end in .{s}, or in nothing", .{ext});
    }
    const rel = if (name[0] == '/') name else try e.project.place(a, name);
    const path = try std.fs.path.resolveAlloc(a, &.{ e.session.cellRoot(), rel });
    const now = e.session.docs.pathOf(as.doc) orelse "";
    const new = e.project.isNew(as.doc);
    if (std.mem.eql(u8, now, path) and !new) return "That is its own file: Save writes it";
    const inside = opening.relToCells(e, path) orelse
        return "That is outside the project's folder";
    for (e.saves.jobs.items) |j| if (std.mem.eql(u8, j.path, path)) return "It is being saved";
    if (e.session.docs.handleOf(&e.project, path)) |other| if (!other.eql(as.doc)) {
        // One read for a netlist or a drawing is nobody's to lose.
        if (saving.shows(e, other) or e.project.isDirty(other)) return "That cell is open in a tab";
        dropDoc(e, other);
    };
    if (!replace) if (e.sim.ctx) |c| if (platform.fs.exists(c.io, path)) {
        try asks.beforeOver(e, as, path);
        return null;
    };
    if (new) {
        try e.project.rename(e.gpa, as.doc, inside);
        const journal = try journalPath(a, e.session.root, path);
        try e.session.docs.move(e.gpa, as.doc, path, journal);
        if (try saving.saveOver(e, as.doc, replace) == .refused) return e.status();
    } else try saving.copy(e, as.doc, path, try d.canonical(e.gpa), .{
        .symbol = as.symbol,
        .replace = replace,
    });
    if (as.then.len > 0) e.saves.pending.wait = as.then;
    return null;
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

/// `path` as the window names it: from the project's folder, whole when it lies elsewhere.
pub fn shownPath(e: *const Editor, path: []const u8) []const u8 {
    const root = e.session.root;
    const inside = path.len > root.len + 1 and std.mem.startsWith(u8, path, root) and
        path[root.len] == '/';
    return if (inside) path[root.len + 1 ..] else path;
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
