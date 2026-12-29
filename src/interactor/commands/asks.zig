//! What the window asks before work is lost (`dialog.ask`): a tab closed or the window quit with
//! unsaved changes, a cell file deleted. Save goes on with what was asked once the saves landed;
//! Don't save takes the cells back to their files, so that nothing of it returns when they are
//! opened again. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Cmd = @import("../../entity/commands/cmd.zig").Cmd;
const doc = @import("../../entity/doc/doc.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const files = @import("files.zig");
const queue = @import("queue.zig");
const saving = @import("saving.zig");
const script_cmd = @import("script_cmd.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

fn open(e: *Editor, a: router.Ask) void {
    assert(a.title.len > 0 and a.yes.len > 0);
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
    const what = q.what;
    if (!yes and q.no.len == 0) return false;
    e.closeDialog();
    switch (what) {
        .delete => {
            const own = try e.gpa.dupe(u8, path);
            errdefer e.gpa.free(own);
            try e.saves.pending.removes.append(e.gpa, .{ .path = own, .lib = lib });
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
        .broken => try script_cmd.edit(e, e.frame.allocator(), path),
    }
    return true;
}

/// Saves `all`, and runs `then` again once they landed: one that did not is asked about again.
fn saveThen(e: *Editor, all: []const DocHandle, then: Cmd) Allocator.Error!bool {
    for (all) |h| if (try saving.save(e, h) == .refused) return true; // it said why
    if (e.saves.busy()) e.saves.pending.wait = then.name() else try queue.command(e, then.name(), "");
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
