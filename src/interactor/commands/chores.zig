//! Disk and wait chores the editor asks of the app's pump: `Saves.pending` holds the requests,
//! `answer` (the pump, with `io`) does the disk work, `afterSaves` (frame step 7) finishes the
//! commands that waited for saves in flight (it runs at the start of the command stream, step 7, so
//! a landed save's frame ends before the command runs again).
//!
//! - `wait`: `close` and `quit` found a save in flight; the command is queued again once none
//!   is (a saving document is dirty until its bytes land).
//! - `switch_to`: another project's folder, or a file in one; the app replaces the project when no
//!   save is in flight and the person knows what it costs (`asks.beforeSwitch`, `replaceProject`).
//! - `import`: xschem's drawings are being read (`import_cmd.zig`); `transfer`: cells go to xschem
//!   or Virtuoso, or come from there (`transfer_cmd.zig`).
//! - `renames`: a cell file's new path (`rename.zig`), once no save is in flight.
//! - `removes`, `list_raw`/`raw`: Delete files, and the waves chooser's `*.raw` listing (the
//!   deck chooser's rule decks, from the project and the kit's `libs.tech`).
//!
//! Allocation failure is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const layout = @import("../layout/layout.zig");
const session_mod = @import("../../entity/session/session.zig");
const ed = @import("editor.zig");
const files = @import("files.zig");
const queue = @import("queue.zig");
const dialogs = @import("dialogs.zig");
const export_cmd = @import("export_cmd.zig");
const rename = @import("rename.zig");
const sim_follow = @import("sim_follow.zig");
const import_cmd = @import("import_cmd.zig");
const transfer_cmd = @import("transfer_cmd.zig");
const Editor = ed.Editor;

/// Files a chooser lists at most.
const RAW_MAX = 4096;

/// A cell file to delete, and the library row to index again afterwards.
const Remove = struct { path: []u8, lib: u8 };

/// A file a chooser lists: its path, relative to the project root when it is in it, and what is
/// said of it ("": nothing).
const Listed = struct { path: []u8, about: []u8 };

/// The project to go to: its folder or a file in one, who wants it, and what the status line says
/// once it is open ("": its name). Strings `gpa`-owned.
pub const Switch = struct {
    path: []u8,
    /// `ask`: the person picked a file, which may lie in another project; `sure`: they know that it
    /// does; `nobody`: no person asked, so none can be asked about what would be lost.
    who: enum { ask, sure, nobody },
    say: []u8 = "",
};

/// What is asked of the pump (strings `gpa`-owned).
pub const Pending = struct {
    removes: std.ArrayList(Remove) = .empty,
    renames: std.ArrayList(rename.Want) = .empty,
    /// The waves chooser wants the project's `*.raw` files listed.
    list_raw: bool = false,
    /// The last listing.
    raw: std.ArrayList(Listed) = .empty,
    /// The command (`Cmd.name()`) to run again once no save is in flight.
    wait: ?[]const u8 = null,
    switch_to: ?Switch = null,
    import: ?import_cmd.Running = null,
    transfer: ?transfer_cmd.Running = null,
    /// Image exports and the project archive (`export_cmd.zig`).
    exports: export_cmd.Queue = .{},

    /// Frees every row.
    pub fn deinit(p: *Pending, gpa: Allocator) void {
        assert(p.removes.items.len <= 1 << 16);
        for (p.removes.items) |r| gpa.free(r.path);
        for (p.renames.items) |r| r.deinit(gpa);
        p.forgetRaw(gpa);
        p.removes.deinit(gpa);
        p.renames.deinit(gpa);
        p.raw.deinit(gpa);
        p.dropSwitch(gpa);
        if (p.import) |*x| {
            x.task.deinit(); // waits for it
            gpa.free(x.out);
        }
        if (p.transfer) |*x| x.deinit(gpa);
        p.exports.deinit(gpa);
        p.* = undefined;
    }

    fn forgetRaw(p: *Pending, gpa: Allocator) void {
        for (p.raw.items) |r| {
            gpa.free(r.path);
            gpa.free(r.about);
        }
        p.raw.clearRetainingCapacity();
    }

    /// Forgets the project to go to.
    pub fn dropSwitch(p: *Pending, gpa: Allocator) void {
        const s = p.switch_to orelse return;
        gpa.free(s.path);
        gpa.free(s.say);
        p.switch_to = null;
    }

    /// Whether the pump has something to do (the window keeps polling). A project to go to waits
    /// for saves, which are busy themselves, or for the person.
    pub fn busy(p: *const Pending) bool {
        assert(p.removes.items.len <= 1 << 16);
        return p.removes.items.len > 0 or p.renames.items.len > 0 or p.list_raw or
            p.wait != null or p.import != null or p.transfer != null or p.exports.busy();
    }
};

/// Whether any document's save is queued or in flight.
pub fn saving(e: *const Editor) bool {
    assert(e.saves.jobs.items.len <= 64);
    for (e.saves.jobs.items) |j| switch (j.kind) {
        .doc, .first, .copy => return true,
        .cell, .bench => {},
    };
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

/// Asks the app for the project of `path`, a folder or a file in one, which opens once no save is
/// in flight. `sure`: the person knows that it is another project.
pub fn requestSwitch(e: *Editor, path: []const u8, sure: bool) Allocator.Error!void {
    assert(path.len > 0);
    const p = &e.saves.pending;
    const own = try e.gpa.dupe(u8, path);
    p.dropSwitch(e.gpa);
    p.switch_to = .{ .path = own, .who = if (sure) .sure else if (e.byHand()) .ask else .nobody };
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
    try import_cmd.poll(e, io);
    try transfer_cmd.poll(e, io);
    try export_cmd.answer(e, io);
}

fn removed(e: *Editor, io: std.Io, a: Allocator, r: Remove) Allocator.Error!void {
    if (try platform.fs.remove(io, a, r.path)) |msg| return e.say(msg);
    const sidecar = try files.journalPath(a, e.session.root, r.path);
    _ = try platform.fs.remove(io, a, sidecar); // a cell with no journal has none to drop
    e.session.recent.remove(e.gpa, r.path);
    assert(e.session.recent.paths.items.len <= session_mod.recent.RECENT_MAX);
    try @import("saving.zig").reindex(e, r.lib);
    try e.sayf("deleted {s}", .{files.shownPath(e, r.path)});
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
        ".py",    ".lym",   ".runset", ".rb",
    };
    for (exts) |x| if (std.ascii.endsWithIgnoreCase(path, x)) return true;
    return false;
}

fn listRaw(e: *Editor, io: std.Io) Allocator.Error!void {
    const p = &e.saves.pending;
    p.forgetRaw(e.gpa);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const deck = e.dialogs.open == .choose and e.dialogs.open.choose.purpose == .deck;
    if (!deck) try runRaws(e, io, a);
    var all: std.ArrayList([]const u8) = .empty;
    try platform.fs.listFiles(io, a, e.session.root, &.{}, &all);
    if (deck) if (try kitTech(e, a)) |dir| {
        try platform.fs.listFiles(io, a, dir, &.{}, &all);
    };
    for (all.items) |f| {
        const want = if (deck) isDeck(f) else std.mem.endsWith(u8, f, ".raw");
        if (want) try list(e, f, "");
    }
    if (e.dialogs.open == .choose) {
        const filter = try a.dupe(u8, e.dialogs.open.choose.filter);
        try dialogs.refill(e, filter); // it rebuilds the dialog's strings
    }
    assert(p.raw.items.len <= RAW_MAX);
}

fn list(e: *Editor, path: []const u8, about: []const u8) Allocator.Error!void {
    const p = &e.saves.pending;
    if (p.raw.items.len >= RAW_MAX) return;
    const shown = try e.gpa.dupe(u8, files.relToRoot(e.session.root, path));
    errdefer e.gpa.free(shown);
    const said = try e.gpa.dupe(u8, about);
    errdefer e.gpa.free(said);
    try p.raw.append(e.gpa, .{ .path = shown, .about = said });
}

/// The waveform files of the project's runs, the newest first, each with its bench, job and time:
/// they are in a hidden folder, under a name nobody knows them by.
// tidy: allow-fn(allocation-in-loop) a few paths per run, when the person opens the chooser
fn runRaws(e: *Editor, io: std.Io, a: Allocator) Allocator.Error!void {
    const Found = struct { path: []const u8, about: []const u8, time: u64 };
    var found: std.ArrayList(Found) = .empty;
    const zone: platform.local_time.Zone = if (e.sim.ctx) |c| .read(io, a, c.environ) else .{};
    const runs = try std.fs.path.join(a, &.{ e.session.root, ".schemify", "runs" });
    for (try platform.fs.children(io, a, runs)) |run| {
        const dir = try std.fs.path.join(a, &.{ runs, run });
        const side = try std.fs.path.join(a, &.{ dir, "bench" });
        const bench = switch (try platform.fs.read(io, a, side)) {
            .ok => |b| std.mem.trim(u8, b, " \t\r\n"),
            .err => continue,
        };
        for (try platform.fs.children(io, a, dir)) |job| {
            _ = std.fmt.parseInt(u32, job, 10) catch continue;
            const at = try std.fs.path.join(a, &.{ dir, job });
            for (try platform.fs.children(io, a, at)) |name| {
                if (!std.mem.endsWith(u8, name, ".raw")) continue;
                const path = try std.fs.path.join(a, &.{ at, name });
                const time = platform.fs.mtimeUnixS(io, path) orelse continue;
                const about = try std.fmt.allocPrint(a, "{s}, job {s}, {s}", .{
                    sim_follow.short(bench), job, try zone.stamp(a, time),
                });
                try found.append(a, .{ .path = path, .about = about, .time = time });
            }
        }
    }
    std.mem.sort(Found, found.items, {}, struct {
        fn newer(_: void, x: Found, y: Found) bool {
            return x.time > y.time;
        }
    }.newer);
    for (found.items) |f| try list(e, f.path, f.about);
}
