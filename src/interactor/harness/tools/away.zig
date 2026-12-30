//! A plugin's short tool, run while the frame goes on. A tool call that needs one starts it and
//! ends with `WORKS`; the session holds that call, makes it again once the plugin has answered
//! (`agent/session.zig`), and then it finds the answer here. An answer is its caller's alone, and
//! for all it handed over, its files' text included (`Call.key`): a call whose design changed
//! meanwhile asks for something else, and that is run anew. A call that needs several gets one
//! more each time, and keeps them until no call waits (`Away.clear`).
//!
//! One runs at a time, since the files of the next would lie over its own. The frame does wait for
//! the answer of a caller that cannot come again (`Away.caller` 0), and of one whose design changed
//! under `LOST_MAX` answers in a row.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../../platform/platform.zig");
const call_mod = @import("call.zig");
const ports = @import("ports.zig");
const provider = @import("provider.zig");
const Harness = call_mod.Harness;

const Sha = std.crypto.hash.sha2.Sha256;
const Key = [Sha.digest_length]u8;

/// Answers a caller had no use for, after which it waits for one.
const LOST_MAX = 3;
/// How long a call that waits lets the one that runs end, ms: longer than the host does.
const WAIT_MS = 90_000;
const FILE_MAX: Io.Limit = .limited(64 << 20);

/// What a call that has to come again is told. The session holds it: an agent does not read it.
pub const WORKS = "its plugin works on it: make the call again in a moment";

/// Files a call hands over and gets back, since a line of the protocol holds 64 KiB.
pub const Files = struct {
    /// Absolute.
    dir: []const u8,
    /// Name and text, written before the call.
    in: []const [2][]const u8,
    /// Names, read once it has answered.
    out: []const []const u8,
};

/// Package `package`'s tool `name` with JSON `body`.
pub const Call = struct {
    package: u32,
    name: []const u8,
    body: []const u8,
    files: ?Files = null,

    fn key(c: *const Call) Key {
        var sha: Sha = .init(.{});
        sha.update(std.mem.asBytes(&c.package));
        part(&sha, c.name);
        part(&sha, c.body);
        if (c.files) |f| for (f.in) |x| {
            part(&sha, x[0]);
            part(&sha, x[1]);
        };
        return sha.finalResult();
    }
};

fn part(sha: *Sha, text: []const u8) void {
    sha.update(std.mem.asBytes(&@as(u64, text.len)));
    sha.update(text);
}

/// What it answered, and the text of `Files.out` in their order ("" one that is not there).
pub const Answer = struct { text: []const u8, files: []const []const u8 = &.{} };
pub const Res = platform.Res(Answer);

const Run = struct {
    caller: u64,
    key: Key,
    package: u32,
    ticket: u32,
    dir: []const u8,
    out: []const []const u8,
};

const Kept = struct { caller: u64, key: Key, got: Res, taken: bool = false };

/// The call that runs, and the answers its caller has yet to come for.
pub const Away = struct {
    /// Whose call the harness runs now; 0 one that cannot come again.
    caller: u64 = 0,
    /// Calls told to come again.
    early: u32 = 0,
    lost: u8 = 0,
    /// An answer came this frame: the calls that wait are made again though the next one runs.
    fresh: bool = false,
    run: ?Run = null,
    kept: std.ArrayList(Kept) = .empty,
    /// Holds `kept`, and the texts of it and `run`.
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) Away {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(w: *Away) void {
        w.arena.deinit();
    }

    /// The frame ends: every held call has come again. With nothing running, none of them waits for
    /// an answer.
    pub fn clear(w: *Away) void {
        w.fresh = false;
        if (w.run != null or w.kept.items.len == 0) return;
        w.kept = .empty;
        _ = w.arena.reset(.retain_capacity);
    }
};

/// Runs `c`: its answer, or `WORKS`.
pub fn call(h: *Harness, a: Allocator, door: ports.Plugin, c: Call) Allocator.Error!Res {
    assert(c.name.len > 0);
    const w = &h.away;
    if (w.caller == 0 or door.short == null or door.poll == null) return waited(h, a, door, c);
    const key = c.key();
    for (w.kept.items) |*x| {
        if (x.caller != w.caller or !std.mem.eql(u8, &x.key, &key)) continue;
        if (!x.taken) w.lost = 0;
        x.taken = true;
        return switch (x.got) {
            .ok => |got| .{ .ok = try copied(a, got) },
            .err => |why| .{ .err = try a.dupe(u8, why) },
        };
    }
    if (w.run == null) {
        for (w.kept.items) |*x| if (x.caller == w.caller and !x.taken) {
            x.taken = true;
            w.lost += 1;
        };
        if (w.lost >= LOST_MAX) {
            w.lost = 0;
            return waited(h, a, door, c);
        }
        if (try start(h, a, door, c, key)) |why| return .{ .err = why };
    }
    w.early +%= 1;
    return .{ .err = WORKS };
}

/// Starts `c`; why not, else null.
fn start(
    h: *Harness,
    a: Allocator,
    door: ports.Plugin,
    c: Call,
    key: Key,
) Allocator.Error!?[]const u8 {
    const w = &h.away;
    if (c.files) |f| if (try write(h, a, f)) |why| return why;
    const ticket = switch (try door.short.?(door.ctx, a, c.package, c.name, c.body)) {
        .ok => |x| x,
        .err => |why| return why,
    };
    var run: Run = .{
        .caller = w.caller,
        .key = key,
        .package = c.package,
        .ticket = ticket,
        .dir = "",
        .out = &.{},
    };
    if (c.files) |f| {
        const own = w.arena.allocator();
        const names = try own.alloc([]const u8, f.out.len);
        for (names, f.out) |*o, n| o.* = try own.dupe(u8, n);
        run.dir = try own.dupe(u8, f.dir);
        run.out = names;
    }
    w.run = run;
    return null;
}

/// The calls that came too early, for a plugin that was starting or for an answer, and whether one
/// is still to come. While none is, such a call is worth making again.
pub fn early(h: *const Harness) ports.Early {
    const door = h.ports.plugin orelse return .{};
    const x: ports.Early = if (door.early) |f| f(door.ctx) else .{};
    const runs = h.away.run != null and !h.away.fresh;
    return .{ .calls = x.calls +% h.away.early, .starting = x.starting or runs };
}

/// Takes in the answer of the call that runs, once it came. Never blocks.
pub fn step(h: *Harness) Allocator.Error!void {
    const w = &h.away;
    const run = w.run orelse return;
    const door = h.ports.plugin orelse {
        w.run = null;
        return;
    };
    const a = w.arena.allocator();
    const got = try door.poll.?(door.ctx, a, run.package, run.ticket) orelse return;
    w.run = null;
    try provider.learn(h, a, door, run.package);
    const res: Res = switch (got) {
        .ok => |text| .{ .ok = .{ .text = text, .files = try read(h, a, run.dir, run.out) } },
        .err => |why| .{ .err = why },
    };
    try w.kept.append(a, .{ .caller = run.caller, .key = run.key, .got = res });
    w.fresh = true;
}

/// The call, the frame waiting for its answer.
fn waited(h: *Harness, a: Allocator, door: ports.Plugin, c: Call) Allocator.Error!Res {
    if (c.files) |f| {
        const io = h.ports.ctx.?.io;
        for (0..WAIT_MS) |_| { // it still reads or writes the files there
            try step(h);
            if (h.away.run == null) break;
            io.sleep(.fromMilliseconds(1), .awake) catch break;
        } else return .{ .err = "the call before it does not end" };
        if (try write(h, a, f)) |why| return .{ .err = why };
    }
    const id = h.next_id;
    h.next_id += 1;
    const got = try door.call(door.ctx, a, c.package, id, c.name, c.body);
    try provider.learn(h, a, door, c.package);
    const text = switch (got) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    const files = if (c.files) |f| try read(h, a, f.dir, f.out) else &.{};
    return .{ .ok = .{ .text = text, .files = files } };
}

fn write(h: *const Harness, a: Allocator, f: Files) Allocator.Error!?[]const u8 {
    const io = h.ports.ctx.?.io;
    for (f.in) |x| {
        const path = try std.fs.path.join(a, &.{ f.dir, x[0] });
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = x[1] }) catch |e|
            return try std.fmt.allocPrint(a, "{s}: {t}", .{ x[0], e });
    }
    // One that is there from before is not this call's.
    for (f.out) |n| {
        const path = try std.fs.path.join(a, &.{ f.dir, n });
        // tidy: allow(swallowed-error) there was none
        Io.Dir.cwd().deleteFile(io, path) catch {};
    }
    return null;
}

fn read(
    h: *const Harness,
    a: Allocator,
    dir: []const u8,
    names: []const []const u8,
) Allocator.Error![]const []const u8 {
    if (names.len == 0) return &.{};
    const io = h.ports.ctx.?.io;
    const out = try a.alloc([]const u8, names.len);
    for (out, names) |*o, n| {
        const path = try std.fs.path.join(a, &.{ dir, n });
        o.* = Io.Dir.cwd().readFileAlloc(io, path, a, FILE_MAX) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
    }
    return out;
}

fn copied(a: Allocator, x: Answer) Allocator.Error!Answer {
    const files = try a.alloc([]const u8, x.files.len);
    for (files, x.files) |*o, f| o.* = try a.dupe(u8, f);
    return .{ .text = try a.dupe(u8, x.text), .files = files };
}
