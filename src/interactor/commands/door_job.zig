//! The editor's one plugin job through the rig's door (`run.deck.Door`, the bridge's
//! `provider(cap)`), polled from the sim's frame step: the Netlist view's `netlist.emit` for a
//! simulator that is no core SPICE dialect (`net_cmd`), and `script.run` (`script_cmd`).
//! Also the path `script.edit` has open in the edit-file dialog.
//!
//! One job at a time: a second start is refused while one runs. The job's texts live in its
//! own arena (the platform's allocator); `step` copies them into the frame arena with the
//! answer, frees the arena and hands both to the kind's finish. Allocation failure is the
//! only error; a missing door or a refused start is a status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const ed = @import("editor.zig");
const Editor = ed.Editor;

/// What is done with a netlist once it is written: nothing more, a text tab, or the program this
/// computer opens it with.
pub const Then = enum { nothing, show, edit };

/// What the answer is for.
pub const Kind = enum { netlist, script };

/// A job in flight.
pub const Job = struct {
    kind: Kind,
    /// The capability asked (static).
    cap: []const u8,
    ticket: u32,
    /// netlist: the job directory (`deck.py`, `netlist.cir`); script: the script.
    dir: []const u8,
    /// netlist: the file the netlist is saved as; script: its log.
    out: []const u8,
    /// netlist: the simulator's name; script: the script's file name.
    what: []const u8,
    then: Then,
    arena: std.heap.ArenaAllocator.State,
};

/// What a start needs (texts are copied).
pub const Start = struct {
    kind: Kind,
    cap: []const u8,
    args: []const u8,
    dir: []const u8,
    out: []const u8,
    what: []const u8,
    then: Then = .nothing,
};

/// The owner state (`Sim.door`).
pub const State = struct {
    job: ?Job = null,
    /// The script the edit-file dialog shows (`gpa`-owned; empty: the dialog is a cell's).
    editing: []u8 = &.{},

    /// Frees the job's texts (the plugin's answer is dropped) and the edited path.
    pub fn deinit(s: *State, gpa: Allocator) void {
        if (s.job) |j| j.arena.promote(gpa).deinit();
        gpa.free(s.editing);
        s.* = .{};
    }
};

/// Starts `in` through the rig's door. Null when it runs, else the refusal shown.
pub fn start(e: *Editor, in: Start) Allocator.Error!?[]const u8 {
    assert(in.cap.len > 0);
    assert(in.what.len > 0);
    const s = &e.sim.door;
    if (s.job != null) return "a script or a netlist is running: wait for it";
    const ctx = e.sim.ctx orelse return "no platform in this session";
    const door = e.sim.rig.deck orelse
        return "the netlist engine is not running";
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const ticket = switch (try door.start(door.ctx, a, in.cap, in.args)) {
        .ok => |t| t,
        .err => |m| {
            const why = try e.frame.allocator().dupe(u8, m);
            arena.deinit();
            return why;
        },
    };
    s.job = .{
        .kind = in.kind,
        .cap = in.cap,
        .ticket = ticket,
        .dir = try a.dupe(u8, in.dir),
        .out = try a.dupe(u8, in.out),
        .what = try a.dupe(u8, in.what),
        .then = in.then,
        .arena = arena.state,
    };
    assert(s.job != null);
    return null;
}

/// A finished job: its texts (in the frame arena) and the plugin's answer or refusal.
pub const Answer = struct {
    kind: Kind,
    dir: []const u8,
    out: []const u8,
    what: []const u8,
    then: Then,
    res: platform.Res([]const u8),
};

/// Polls the job in flight; once its answer came, returns it for the command that asked
/// (`net_cmd.netlistDone` or `script_cmd.runDone`, per its kind) and ends the job.
pub fn step(e: *Editor) Allocator.Error!?Answer {
    const s = &e.sim.door;
    const j = s.job orelse return null;
    const a = e.frame.allocator();
    const door = e.sim.rig.deck.?; // the job started through it
    const res = (try door.poll(door.ctx, a, j.cap, j.ticket)) orelse return null;
    const done: Answer = .{
        .kind = j.kind,
        .dir = try a.dupe(u8, j.dir),
        .out = try a.dupe(u8, j.out),
        .what = try a.dupe(u8, j.what),
        .then = j.then,
        .res = res, // in the frame arena already
    };
    assert(done.what.len > 0);
    j.arena.promote(e.sim.ctx.?.gpa).deinit();
    s.job = null;
    return done;
}
