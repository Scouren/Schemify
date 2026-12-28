//! A project's Python script (a testbench that runs simulations of its own) that goes on without
//! the window: a keeper of its own (`keeper.zig`, the same `schemify --keep <dir>`) runs it in the
//! sandboxed netlist engine, as long as it takes. What the window and the keeper share is
//! `.schemify/scripts/<id>/`, `<id>` naming the script:
//!
//!   script.json   window   what to run; gone once a window has shown the end
//!   stop          window   asks for the end
//!   answer.json   keeper   the engine's answer: exit, last line, files written
//!   kept.lock     keeper   held while it lives
//!
//! The script's output is `<stem>.log` beside it, written as it runs.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const deck = @import("deck.zig");
const kept = @import("kept.zig");

const fs = platform.fs;
const Res = platform.Res;

const SPEC = "script.json";
const STOP = "stop";
const ANSWER = "answer.json";
const NAP_MS = 50;
/// A keeper that has not taken its lock yet is starting, not dead.
const START_S = 10;

/// What to run, and what the engine needs for it.
pub const Script = struct {
    /// The script, absolute, in the project at `root`.
    path: []const u8,
    root: []const u8,
    /// Its `SCHEMIFY_SIMULATOR`; null: none can be picked.
    simulator: ?[]const u8,
    python_path: []const []const u8,
    /// What its sandbox may read besides (grammars, the kit).
    ro: []const []const u8,
    /// Unix seconds.
    started: u64 = 0,
};

/// How a script stands.
pub const State = union(enum) {
    running,
    /// The engine's answer (`script_cmd.runDone`).
    over: []const u8,
    /// Its keeper is gone without one (the computer was restarted).
    lost,
};

fn at(a: Allocator, dir: []const u8, file: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ dir, file });
}

/// Where the scripts of the project at `root` are kept.
pub fn home(a: Allocator, root: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ root, ".schemify", "scripts" });
}

/// Starts `s` in a keeper, the program `exe`; its directory, or why not.
pub fn begin(
    ctx: *const platform.Context,
    a: Allocator,
    exe: []const u8,
    s: Script,
) Allocator.Error!Res(kept.Started) {
    assert(std.fs.path.isAbsolute(s.path));
    const io = ctx.io;
    var id: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s.path, &id, .{});
    const dir = try at(a, try home(a, s.root), std.fmt.bytesToHex(id, .lower)[0..16]);
    Io.Dir.cwd().createDirPath(io, dir) catch |e| return .{ .err = platform.osText(e) };
    if (try kept.alive(io, a, dir)) return .{ .err = "it is running already (Results has Stop)" };
    for ([_][]const u8{ ANSWER, STOP, kept.LOG }) |f| _ = try fs.remove(io, a, try at(a, dir, f));
    var spec = s;
    spec.started = now(io);
    const text = try std.json.Stringify.valueAlloc(a, spec, .{ .whitespace = .indent_1 });
    if (try fs.writeAtomic(io, a, try at(a, dir, SPEC), text)) |why| return .{ .err = why };
    return kept.launch(ctx, a, exe, dir);
}

fn now(io: Io) u64 {
    return @intCast(@max(0, Io.Timestamp.now(io, .real).toSeconds()));
}

/// The script kept in `dir`; null: none, or its end was shown.
pub fn read(io: Io, a: Allocator, dir: []const u8) Allocator.Error!?*const Script {
    const text = switch (try fs.read(io, a, try at(a, dir, SPEC))) {
        .ok => |t| t,
        .err => return null,
    };
    return std.json.parseFromSliceLeaky(*const Script, a, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// How the script `s` kept in `dir` stands.
pub fn state(io: Io, a: Allocator, dir: []const u8, s: *const Script) Allocator.Error!State {
    // The lock first: a keeper writes its answer before it goes.
    const alive = try kept.alive(io, a, dir);
    switch (try fs.read(io, a, try at(a, dir, ANSWER))) {
        .ok => |t| return .{ .over = t },
        .err => {},
    }
    return if (alive or now(io) < s.started + START_S) .running else .lost;
}

/// Its end was shown: it is no longer listed.
pub fn forget(io: Io, a: Allocator, dir: []const u8) Allocator.Error!void {
    _ = try fs.remove(io, a, try at(a, dir, SPEC));
}

/// Asks its keeper to end it; why that cannot be written, or null.
pub fn stop(io: Io, a: Allocator, dir: []const u8) Allocator.Error!?[]const u8 {
    return fs.writeAtomic(io, a, try at(a, dir, STOP), "");
}

/// The keeper of the script in `dir`, from start to end; null: `dir` keeps none.
pub fn keep(ctx: *const platform.Context, dir: []const u8) !?u8 {
    const io = ctx.io;
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try read(io, a, dir) orelse return null;
    const lock = switch (try kept.hold(io, a, dir)) {
        .ok => |f| f,
        .err => |why| {
            std.log.err("{s}: {s}", .{ dir, why });
            return 1;
        },
    };
    defer lock.close(io);
    const text = switch (try run(ctx, a, dir, s)) {
        .ok => |t| t,
        .err => |why| try std.json.Stringify.valueAlloc(a, .{ .exit = 1, .why = why }, .{}),
    };
    if (try fs.writeAtomic(io, a, try at(a, dir, ANSWER), text)) |why| {
        std.log.err("{s}: {s}", .{ ANSWER, why });
        return 1;
    }
    return 0;
}

/// Runs `s` in an engine of its own; the engine's answer.
fn run(
    ctx: *const platform.Context,
    a: Allocator,
    dir: []const u8,
    s: *const Script,
) !Res([]const u8) {
    const h = switch (try deck.Headless.start(ctx, s.root, s.python_path, s.ro)) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    defer h.deinit(); // ends what it still runs
    const args = .{ .path = s.path, .simulator = s.simulator, .timeout_s = 0 };
    const ticket = switch (try h.script(try std.json.Stringify.valueAlloc(a, args, .{}))) {
        .ok => |t| t,
        .err => |why| return .{ .err = why },
    };
    const halt = try at(a, dir, STOP);
    while (!fs.exists(ctx.io, halt)) {
        if (try h.host.pollTool(a, 0, ticket)) |answer| return answer;
        try ctx.io.sleep(.fromMilliseconds(NAP_MS), .awake);
    }
    return .{ .err = "stopped" };
}
