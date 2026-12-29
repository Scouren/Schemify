//! Disk and wait chores the editor asks of the app's pump: `Saves.pending` holds the requests,
//! `answer` (the pump, with `io`) does the disk work, `afterSaves` (frame step 7) finishes the
//! commands that waited for saves in flight (it runs at the start of the command stream, step 7, so
//! a landed save's frame ends before the command runs again).
//!
//! - `wait`: `close` and `quit` found a save in flight; the command is queued again once none
//!   is (a saving document is dirty until its bytes land).
//! - `switch_to`: a file of another project; the app replaces the project when no save is in
//!   flight and nothing would be lost (`blocks`, `replaceProject`).
//! - `renames`: a cell file's new path (`rename.zig`), once no save is in flight.
//! - `removes`, `list_raw`/`raw`: Delete files, and the waves chooser's `*.raw` listing (the
//!   deck chooser's rule decks, from the project and the kit's `libs.tech`).
//!
//! Allocation failure is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const platform = @import("../platform/platform.zig");
const layout = @import("../layout/layout.zig");
const session_mod = @import("../../entity/session/session.zig");
const ed = @import("editor.zig");
const files = @import("files.zig");
const queue = @import("queue.zig");
const dialogs = @import("dialogs.zig");
const export_cmd = @import("export_cmd.zig");
const rename = @import("rename.zig");
const Editor = ed.Editor;

/// Files a chooser lists at most.
const RAW_MAX = 4096;

const LOSES = "another project; save or undo this project's edits first";

/// A cell file to delete, and the library row to index again afterwards.
const Remove = struct { path: []u8, lib: u8 };

/// What is asked of the pump (strings `gpa`-owned).
pub const Pending = struct {
    removes: std.ArrayList(Remove) = .empty,
    renames: std.ArrayList(rename.Want) = .empty,
    /// The waves chooser wants the project's `*.raw` files listed.
    list_raw: bool = false,
    /// The last listing, relative to the project root.
    raw: std.ArrayList([]u8) = .empty,
    /// The command (`Cmd.name()`) to run again once no save is in flight.
    wait: ?[]const u8 = null,
    /// The file whose project to switch to.
    switch_to: ?[]u8 = null,
    /// Image exports and the project archive (`export_cmd.zig`).
    exports: export_cmd.Queue = .{},

    /// Frees every row.
    pub fn deinit(p: *Pending, gpa: Allocator) void {
        assert(p.removes.items.len <= 1 << 16);
        for (p.removes.items) |r| gpa.free(r.path);
        for (p.renames.items) |r| r.deinit(gpa);
        for (p.raw.items) |r| gpa.free(r);
        p.removes.deinit(gpa);
        p.renames.deinit(gpa);
        p.raw.deinit(gpa);
        if (p.switch_to) |s| gpa.free(s);
        p.exports.deinit(gpa);
        p.* = undefined;
    }

    /// Whether the pump has something to do (the window keeps polling).
    pub fn busy(p: *const Pending) bool {
        assert(p.removes.items.len <= 1 << 16);
        return p.removes.items.len > 0 or p.renames.items.len > 0 or p.list_raw or
            p.wait != null or p.switch_to != null or p.exports.busy();
    }
};

/// Whether any document's save is queued or in flight.
pub fn saving(e: *const Editor) bool {
    assert(e.saves.jobs.items.len <= 64);
    for (e.saves.jobs.items) |j| if (j.kind == .doc or j.kind == .first) return true;
    return false;
}

/// `close` and `quit`: with a save in flight, says so and returns true; `name` runs again when it
/// landed (its failure leaves the document dirty, and the command then asks as usual).
pub fn waitForSaves(e: *Editor, name: []const u8) Allocator.Error!bool {
    assert(name.len > 0);
    if (!saving(e)) return false;
    e.saves.pending.wait = name;
    try e.say("waiting for saves to land");
    return true;
}

/// Frame step 7's head: queues the waiting command once no save is in flight.
pub fn afterSaves(e: *Editor) Allocator.Error!void {
    const name = e.saves.pending.wait orelse return;
    if (saving(e)) return;
    e.saves.pending.wait = null;
    try queue.command(e, name, "");
    assert(e.saves.pending.wait == null);
}

/// Asks the app to switch to the project of `path` (said; it runs when no save is in flight).
pub fn requestSwitch(e: *Editor, path: []const u8) Allocator.Error!void {
    assert(path.len > 0);
    const p = &e.saves.pending;
    if (p.switch_to) |old| e.gpa.free(old);
    p.switch_to = try e.gpa.dupe(u8, path);
    try e.sayf("{s}: another project, switching", .{path});
}

/// Whether switching project would lose work: a document with edits (history, or a file on
/// disk) or a simulation running. Says why when it does, and the request is dropped.
pub fn blocks(e: *Editor, io: std.Io) Allocator.Error!bool {
    assert(e.saves.jobs.items.len == 0); // saves in flight land first
    const file = e.saves.pending.switch_to orelse return false;
    var handles: std.ArrayList(doc.open.DocHandle) = .empty;
    defer handles.deinit(e.gpa);
    try e.project.handles(e.gpa, &handles);
    var why: ?[]const u8 = null;
    for (handles.items) |h| {
        if (!e.project.isDirty(h)) continue;
        const hist = e.project.historyLen(h);
        const on_disk = if (e.session.docs.pathOf(h)) |p| platform.fs.exists(io, p) else false;
        if (hist[0] + hist[1] > 0 or on_disk) why = LOSES;
    }
    if (e.sim.running) why = "a simulation is running: cancel it before switching project";
    const m = why orelse return false;
    try e.sayf("{s}: {s}", .{ file, m });
    e.gpa.free(file);
    e.saves.pending.switch_to = null;
    return true;
}

/// `Editor.replaceProject`, where `app/projects.zig` calls it from.
pub const replaceProject = Editor.replaceProject;

/// The pump's part (`saving.pump`): removes the cell files Delete files confirmed and lists
/// the waves chooser's `*.raw` files.
pub fn answer(e: *Editor, io: std.Io) Allocator.Error!void {
    const p = &e.saves.pending;
    assert(p.removes.items.len <= 1 << 16);
    while (p.removes.pop()) |r| {
        defer e.gpa.free(r.path);
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        try removed(e, io, arena.allocator(), r);
    }
    while (!saving(e)) { // a save in flight would write the old file again
        const w = p.renames.pop() orelse break;
        defer w.deinit(e.gpa);
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        try rename.answer(e, io, arena.allocator(), w);
    }
    if (p.list_raw) {
        p.list_raw = false;
        try listRaw(e, io);
    }
    try export_cmd.answer(e, io);
}

fn removed(e: *Editor, io: std.Io, a: Allocator, r: Remove) Allocator.Error!void {
    if (try platform.fs.remove(io, a, r.path)) |msg| return e.say(msg);
    const sidecar = try files.journalPath(a, e.session.root, r.path);
    _ = try platform.fs.remove(io, a, sidecar); // a cell with no journal has none to drop
    e.session.recent.remove(e.gpa, r.path);
    assert(e.session.recent.paths.items.len <= session_mod.recent.RECENT_MAX);
    const known = std.mem.indexOfScalar(u8, e.saves.reindex.items, r.lib) != null;
    if (!known) try e.saves.reindex.append(e.gpa, r.lib);
    try e.sayf("deleted {s}", .{r.path});
}

/// The kit's `libs.tech` directory (its tools' decks), absolute; null without a kit.
fn kitTech(e: *const Editor, a: Allocator) Allocator.Error!?[]const u8 {
    const sets = e.project.manifest.sets;
    const k = switch (try layout.setup.kit(a, e.session.root, sets, e.sim.rig.env)) {
        .ok => |k| k,
        .err => return null,
    };
    return try std.fs.path.join(a, &.{ k.dir, "libs.tech" });
}

/// Whether `path` looks like a check's rule deck or runset (KLayout, Magic, Netgen, Calibre).
fn isDeck(path: []const u8) bool {
    const exts = [_][]const u8{
        ".lydrc", ".lylvs", ".drc",    ".lvs", ".rul", ".rules", ".svrf", ".cal", ".tcl", ".rs",
        ".py",    ".lym",   ".runset",
    };
    for (exts) |x| if (std.ascii.endsWithIgnoreCase(path, x)) return true;
    return false;
}

fn listRaw(e: *Editor, io: std.Io) Allocator.Error!void {
    const p = &e.saves.pending;
    for (p.raw.items) |r| e.gpa.free(r);
    p.raw.clearRetainingCapacity();
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    var all: std.ArrayList([]const u8) = .empty;
    try platform.fs.listFiles(io, arena.allocator(), e.session.root, &.{}, &all);
    const deck = e.dialogs.open == .choose and e.dialogs.open.choose.purpose == .deck;
    const project = all.items.len;
    if (deck) if (try kitTech(e, arena.allocator())) |dir| {
        try platform.fs.listFiles(io, arena.allocator(), dir, &.{}, &all);
    };
    for (all.items, 0..) |f, i| {
        const want = if (deck) isDeck(f) else std.mem.endsWith(u8, f, ".raw");
        if (!want or p.raw.items.len >= RAW_MAX) continue;
        const shown = if (i < project) files.relToRoot(e.session.root, f) else f;
        try p.raw.append(e.gpa, try e.gpa.dupe(u8, shown));
    }
    if (e.dialogs.open == .choose) {
        const filter = try arena.allocator().dupe(u8, e.dialogs.open.choose.filter);
        try dialogs.refill(e, filter); // it rebuilds the dialog's strings
    }
    assert(p.raw.items.len <= RAW_MAX);
}
