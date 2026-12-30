//! What the window asks before work is lost (`dialog.ask`): a tab closed or the window quit with
//! unsaved changes, a cell file or a chat deleted, a drawn symbol replaced. Save goes on with what
//! was asked once the saves landed; Don't save takes the cells back to their files, so that nothing
//! of it returns when they are opened again. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Cmd = @import("../../entity/commands/cmd.zig").Cmd;
const doc = @import("../../entity/doc/doc.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const chores = @import("chores.zig");
const export_cmd = @import("export_cmd.zig");
const files = @import("files.zig");
const queue = @import("queue.zig");
const saving = @import("saving.zig");
const symbol_cmd = @import("symbol_cmd.zig");
const script_cmd = @import("script_cmd.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

const OVER = " is there already. Replace it?";
const HOLDS = " holds files already.";
const LOST = "What it holds now is lost.";

fn open(e: *Editor, a: router.Ask) void {
    assert(a.title.len > 0);
    assert(a.yes.len > 0);
    e.showDialog(.{ .ask = a }, "dialog.ask");
}

/// The dirty documents closing the active tab would lose: those no other tab holds. In the frame
/// arena.
fn lostWithTab(e: *Editor) Allocator.Error![]const DocHandle {
    const t = &e.session.tabs;
    var out: std.ArrayList(DocHandle) = .empty;
    const tab = t.tabs.items[t.active];
    if (tab.text != null) return &.{}; // it only shows a text over the level it was opened on
    for (t.levelsOf(tab)) |level| {
        if (!e.project.isDirty(level.doc)) continue;
        const kept = for (t.tabs.items, 0..) |other, i| {
            if (i == t.active or other.text != null) continue;
            const has = for (t.levelsOf(other)) |l| {
                if (l.doc.eql(level.doc)) break true;
            } else false;
            if (has) break true;
        } else false;
        if (!kept) try out.append(e.frame.allocator(), level.doc);
    }
    return out.items;
}

/// Whether closing the active tab loses work.
pub fn loses(e: *Editor) Allocator.Error!bool {
    return (try lostWithTab(e)).len > 0;
}

/// Asks about the active tab when closing it loses work. Whether it asked.
pub fn beforeClose(e: *Editor) Allocator.Error!bool {
    const lost = try lostWithTab(e);
    if (lost.len == 0) return false;
    const s = e.dialogs.strings();
    open(e, .{
        .what = .close,
        .title = try std.fmt.allocPrint(s, "Save {s} before closing it?", .{try names(e, lost)}),
        .why = "What you changed since the last save is lost otherwise.",
        .yes = "Save",
        .no = "Don't save",
    });
    return true;
}

/// Asks when quitting loses work: unsaved changes, or a staged change, which only the window
/// keeps. Whether it asked.
pub fn beforeQuit(e: *Editor) Allocator.Error!bool {
    var all: std.ArrayList(DocHandle) = .empty;
    try e.project.handles(e.frame.allocator(), &all);
    var staged: usize = 0;
    for (all.items) |h| staged += doc.requests.stages(&e.project, h).len;
    const lost = try unsaved(e);
    const s = e.dialogs.strings();
    if (lost.len > 0) {
        const title = "Save {s} before quitting?";
        open(e, .{
            .what = .quit,
            .title = try std.fmt.allocPrint(s, title, .{try names(e, lost)}),
            .why = "What you changed since the last save is lost otherwise.",
            .yes = if (lost.len == 1) "Save" else "Save all",
            .no = "Don't save",
        });
    } else if (staged > 0) {
        open(e, .{
            .what = .quit,
            .title = "Quit with a change that waits for you?",
            .why = "The agent staged it: you neither accepted nor rejected it, and it is not kept.",
            .yes = "Quit",
        });
    } else return false;
    return true;
}

/// Whether the window may go to the project at `home` now (`Pending.switch_to`). Else the person is
/// asked, and the request waits in the question, or it said why not, and the request is gone.
pub fn beforeSwitch(e: *Editor, home: []const u8) Allocator.Error!bool {
    const p = &e.saves.pending;
    const to = p.switch_to.?;
    const name = std.fs.path.basename(home);
    const lost = try unsaved(e);
    if (to.who == .sure and lost.len == 0 and !e.sim.running) return true;
    if (e.sim.running or (to.who == .nobody and lost.len > 0)) {
        try e.sayf("{s} is another project: {s}", .{ name, if (e.sim.running)
            "stop the simulation first"
        else
            "save or undo what you changed here first" });
        p.dropSwitch(e.gpa);
        return false;
    }
    if (to.who == .nobody) return true;
    const s = e.dialogs.strings();
    const title = "Save {s} before opening {s}?";
    const back = "The cells of {s} close. They come back when you open it again.";
    const here = std.fs.path.basename(e.session.root);
    open(e, .{
        .what = .leave,
        .title = if (lost.len > 0)
            try std.fmt.allocPrint(s, title, .{ try names(e, lost), name })
        else
            try std.fmt.allocPrint(s, "Open the project {s}?", .{name}),
        .why = if (lost.len > 0)
            "What you changed since the last save is lost otherwise."
        else
            try std.fmt.allocPrint(s, back, .{here}),
        .yes = if (lost.len == 0) "Open" else if (lost.len == 1) "Save" else "Save all",
        .no = if (lost.len == 0) "" else "Don't save",
        .path = try s.dupe(u8, to.path),
    });
    p.dropSwitch(e.gpa);
    return false;
}

/// Asks about the cell file at `path` of library row `lib`; `users`: the cells that place it.
pub fn beforeDelete(e: *Editor, path: []const u8, lib: u8, users: usize) Allocator.Error!void {
    const s = e.dialogs.strings();
    const name = std.fs.path.basename(path);
    const why = "It is gone for good. {d} open cell(s) use it and lose the part.";
    open(e, .{
        .what = .delete,
        .title = try std.fmt.allocPrint(s, "Delete {s}?", .{name}),
        .why = if (users == 0) "It is gone for good." else try std.fmt.allocPrint(s, why, .{users}),
        .yes = "Delete",
        .path = try s.dupe(u8, path),
        .lib = lib,
    });
}

/// Asks about the symbol of `h`, which one made from the schematic would replace.
pub fn beforeSymbol(e: *Editor, h: DocHandle) Allocator.Error!void {
    const s = e.dialogs.strings();
    const name = std.fs.path.stem(e.session.docs.name(h));
    open(e, .{
        .what = .symbol,
        .title = try std.fmt.allocPrint(s, "Replace the symbol of {s}?", .{name}),
        .why = "It is drawn anew from the schematic's ports. Undo brings the old one back.",
        .yes = "Replace",
    });
}

/// Asks about the agent's chat `title`, kept as `ms`.
pub fn beforeChat(e: *Editor, title: []const u8, ms: u64) Allocator.Error!void {
    const s = e.dialogs.strings();
    const name = try s.dupe(u8, title); // the list may be read again under the dialog
    open(e, .{
        .what = .chat,
        .title = try std.fmt.allocPrint(s, "Delete the chat \"{s}\"?", .{name}),
        .why = "What was said in it is gone for good. The design stays as it is.",
        .yes = "Delete",
        .path = try std.fmt.allocPrint(s, "{d}", .{ms}),
    });
}

/// Asks before the save `as` writes over the file at `path`: its own, which is read-only, or
/// another that is there.
pub fn beforeOver(e: *Editor, as: router.SaveAs, path: []const u8) Allocator.Error!void {
    const s = e.dialogs.strings();
    const name = files.shownPath(e, path);
    const own = std.mem.eql(u8, path, e.session.docs.pathOf(as.doc) orelse "");
    const title = if (own) " is read-only. Save it anyway?" else OVER;
    open(e, .{
        .what = if (own) .read_only else .replace,
        .title = try std.mem.concat(s, u8, &.{ name, title }),
        .why = if (own) "Somebody guards it against changes. It stays read-only." else LOST,
        .yes = if (own) "Save as…" else "Another name",
        .no = if (own) "Save anyway" else "Replace",
        .path = try s.dupe(u8, path),
        .save = as,
    });
}

/// The answer to `beforeOver`: another name (what Enter gives), or `path` is written over.
fn letGo(e: *Editor, q: router.Ask, path: []const u8, rename: bool) Allocator.Error!void {
    const as = q.save.?;
    if (e.project.doc(as.doc) == null) return; // closed meanwhile
    if (rename) {
        e.openText(.{ .save_as = as }, if (as.symbol) "Save symbol as" else "Save as");
        e.dialogs.open.text.typed = try e.dialogs.strings().dupe(u8, files.shownPath(e, path));
    } else if (q.what == .read_only) {
        _ = try saving.saveOver(e, as.doc, true);
        if (as.then.len > 0) e.saves.pending.wait = as.then;
    } else if (try files.saveAs(e, as, path, true)) |why| try e.say(why);
}

/// Asks before export `cmd` writes over the file at `path`.
pub fn exportOver(e: *Editor, cmd: Cmd, path: []const u8) Allocator.Error!void {
    const s = e.dialogs.strings();
    const folder = cmd == .export_xschem;
    const shown = files.shownPath(e, path);
    open(e, .{
        .what = .export_over,
        .title = try std.mem.concat(s, u8, &.{ shown, if (folder) HOLDS else OVER }),
        .why = if (folder) "Those of the names it exports are written over." else LOST,
        .yes = "Another name",
        .no = if (folder) "Export there" else "Replace",
        .path = try s.dupe(u8, path),
        .cmd = cmd,
    });
}

/// Says that the project file does not read, for `why` (it names the file and the line), and offers
/// to mend it.
pub fn brokenProject(e: *Editor, why: []const u8) Allocator.Error!void {
    const s = e.dialogs.strings();
    const name = std.mem.sliceTo(why, ':');
    const rest = std.mem.trimStart(u8, why[name.len..], ": ");
    const line = "Line {s}. The project is open without its libraries until this is right.";
    open(e, .{
        .what = .broken,
        .title = try std.fmt.allocPrint(s, "{s} has a mistake", .{name}),
        .why = try std.fmt.allocPrint(s, line, .{rest}),
        .yes = "Edit the file",
        .path = try std.fs.path.join(s, &.{ e.session.root, name }),
    });
}

fn unsaved(e: *Editor) Allocator.Error![]const DocHandle {
    var all: std.ArrayList(DocHandle) = .empty;
    try e.project.handles(e.frame.allocator(), &all);
    var n: usize = 0;
    for (all.items) |h| if (e.project.isDirty(h)) {
        all.items[n] = h;
        n += 1;
    };
    return all.items[0..n];
}

/// `a.shcomp`, `a.shcomp and b.shcomp`, or `3 cells`. In the frame arena.
fn names(e: *Editor, of: []const DocHandle) Allocator.Error![]const u8 {
    const a = e.frame.allocator();
    const docs = &e.session.docs;
    return switch (of.len) {
        0 => unreachable,
        1 => docs.name(of[0]),
        2 => std.fmt.allocPrint(a, "{s} and {s}", .{ docs.name(of[0]), docs.name(of[1]) }),
        else => std.fmt.allocPrint(a, "{d} cells", .{of.len}),
    };
}

/// The person's answer: `yes` the first button, else the second.
pub fn answer(e: *Editor, yes: bool) Allocator.Error!bool {
    const q = switch (e.dialogs.open) {
        .ask => |q| q,
        else => return false,
    };
    const path = try e.frame.allocator().dupe(u8, q.path); // the dialog's strings go with it
    const lib = q.lib;
    if (!yes and q.no.len == 0) return false;
    e.closeDialog();
    switch (q.what) {
        .symbol => try queue.command(e, Cmd.make_symbol.name(), symbol_cmd.REPLACE),
        .replace, .read_only => try letGo(e, q, path, yes),
        .export_over => if (yes) {
            try export_cmd.ask(e, q.cmd.?, files.shownPath(e, path));
        } else try export_cmd.start(e, q.cmd.?, path),
        .delete => {
            const own = try e.gpa.dupe(u8, path);
            errdefer e.gpa.free(own);
            try e.saves.pending.removes.append(e.gpa, .{ .path = own, .lib = lib });
        },
        .chat => {
            const arg = try std.mem.concat(e.frame.allocator(), u8, &.{ "gone", path });
            _ = try e.chat.pushClick(e.gpa, .agent_history, arg);
        },
        .close => {
            const lost = try lostWithTab(e);
            if (yes) return saveThen(e, lost, .close);
            try files.closeActive(e);
            for (lost) |h| try discard(e, h);
        },
        .quit => {
            const lost = try unsaved(e);
            if (yes and lost.len > 0) return saveThen(e, lost, .quit);
            for (lost) |h| try discard(e, h);
            try files.leave(e);
        },
        .leave => {
            const lost = try unsaved(e);
            try chores.requestSwitch(e, path, true);
            if (yes) return saveThen(e, lost, null);
            for (lost) |h| try discard(e, h);
        },
        .broken => try script_cmd.edit(e, e.frame.allocator(), path),
    }
    return true;
}

/// Saves `all`, and runs `then` (if any) again once they landed: one that did not is asked about
/// again. What one of them needs to know first (`files.askFirst`) comes before any.
fn saveThen(e: *Editor, all: []const DocHandle, then: ?Cmd) Allocator.Error!bool {
    const next = if (then) |c| c.name() else "";
    for (all) |h| if (try files.askFirst(e, h, next)) {
        const tabs = &e.session.tabs;
        for (tabs.tabs.items, 0..) |tab, i| for (tabs.levelsOf(tab)) |level| {
            if (level.doc.eql(h)) tabs.switchTab(i); // what is asked about is in sight
        };
        return true;
    };
    for (all) |h| if (try saving.save(e, h) == .refused) return true; // it said why
    if (next.len == 0) return true; // a project waits, which the pump looks at
    if (e.saves.busy()) e.saves.pending.wait = next else try queue.command(e, next, "");
    return true;
}

/// Takes `h` back to its file, and its journal with it; one that never had a file goes.
fn discard(e: *Editor, h: DocHandle) Allocator.Error!void {
    const reverted = e.project.revert(e.gpa, h) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // closed meanwhile
    };
    if (!reverted) return files.dropDoc(e, h);
    _ = e.session.takeOffer(h);
    e.changed(h);
    try saving.flushJournal(e, h);
}
