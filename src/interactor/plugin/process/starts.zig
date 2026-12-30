//! How a child of the process host starts: at its first use, with nothing waiting for it. `wake`
//! spawns it and writes the handshake; `greet`, which each poll and each `tick` calls, looks for
//! its hello and then sends what waited (`Plugin.queue`). A child that does not start, answers
//! wrong or says nothing for `HELLO_MS` is stopped: its jobs fail with the reason, which
//! `takeFault` gives once and `faultOf` until it runs. The next use tries again, `RESTARTS_MAX`
//! times in all.
//!
//! The entry points take `Host.lock`; the functions marked "lock held" run under it. Failure: a
//! refusal text; only `launch` and `helloOf` can run out of memory as an error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const proto = @import("protocol.zig");
const calls = @import("calls.zig");
const jobs = @import("jobs.zig");
const host_mod = @import("host.zig");

const Host = host_mod.Host;
const Plugin = host_mod.Plugin;

/// The hello line of plugin `i`'s child (the keep-alive `spawn` of its wasm module attaches to
/// it), copied into `a`, or why it does not run; null while it is starting.
pub fn helloOf(h: *Host, a: Allocator, i: usize) Allocator.Error!?platform.Res([]const u8) {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    greet(h, p, 0);
    if (p.starting()) return null;
    return if (p.up()) .{ .ok = try a.dupe(u8, p.hello_got) } else .{ .err = p.refusal() };
}

/// Has plugin `i`'s child run: started when it does not. Null (it runs, or is starting), or why
/// it cannot. Never waits for the handshake.
pub fn start(h: *Host, i: usize) ?[]const u8 {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    return if (wake(h, p)) null else p.refusal();
}

/// Whether a call of plugin `i` waits for nothing but its answer: its child is up. One that does
/// not run is started, and `early` counts the call; asked again after that failed, the answer is
/// why, once: the call after it tries again.
pub fn ready(h: *Host, i: usize) platform.Res(bool) {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    if (p.owed.len > 0 and !p.worker.alive()) {
        defer p.owed = "";
        return .{ .err = p.owed };
    }
    if (!wake(h, p)) {
        p.owed = "";
        return .{ .err = p.refusal() };
    }
    if (!p.starting()) return .{ .ok = true };
    h.early +%= 1;
    return .{ .ok = false };
}

/// Whether plugin `i`'s child has answered its handshake and runs.
pub fn isUp(h: *Host, i: usize) bool {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    return h.plugins.items[i].up();
}

/// An expression asked for function `name` and nobody answered: the child whose prefix it
/// carries is started when it does not run and may have it. `epoch` moves once it is up.
pub fn want(h: *Host, name: []const u8) void {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = for (h.plugins.items) |p| {
        if (!p.dead and calls.prefixed(p, name)) break p;
    } else return;
    const has = p.hello_got.len == 0 or calls.baseOf(p, name) != null;
    if (!has or p.up() or !wake(h, p)) return;
    h.early +%= 1;
}

/// Whether a child is starting: `tick` looks for its hello.
pub fn starting(h: *Host) bool {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    for (h.plugins.items) |p| if (p.starting()) return true;
    return false;
}

/// Reads the hellos of the children that are starting, without waiting.
pub fn tick(h: *Host) void {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    for (h.plugins.items) |p| greet(h, p, 0);
}

/// Why plugin `i`'s child did not start, once for each time.
pub fn takeFault(h: *Host, i: usize) ?[]const u8 {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    if (p.news.len == 0 or p.dead) return null;
    defer p.news = "";
    return p.news;
}

/// Why plugin `i`'s child does not run: it did not start last, or is gone and will not be
/// started again. "" it runs, or its next use starts it.
pub fn faultOf(h: *Host, i: usize) []const u8 {
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    const p = h.plugins.items[i];
    if (p.dead or p.worker.alive()) return "";
    if (p.why.len > 0) return p.why;
    return if (p.restarts >= host_mod.RESTARTS_MAX) "its process stopped" else "";
}

/// Starts the child and waits for its hello; why not, or null.
pub fn launch(h: *Host, p: *Plugin) Allocator.Error!?[]const u8 {
    if (try open(h, p)) |why| return why;
    return switch (try hear(h, p, host_mod.HELLO_MS)) {
        .refused => |why| why,
        .nothing => unreachable, // it was refused at `HELLO_MS`
        .hello => null,
    };
}

/// Starts the child and sends the handshake; why not, or null.
fn open(h: *Host, p: *Plugin) Allocator.Error!?[]const u8 {
    assert(p.argv.len > 0);
    assert(!p.worker.alive());
    p.greeted = false;
    p.opened = std.Io.Timestamp.now(h.io, .awake);
    // The launcher would start and then fail its `exec`: say what is missing instead.
    std.Io.Dir.cwd().access(h.io, p.program, .{}) catch |e|
        return h.refuse("cannot start `{s}`: {t}", .{ p.program, e });
    // Confined, the sandbox launcher starts it: that is python3, whatever the child is.
    std.Io.Dir.cwd().access(h.io, p.argv[0], .{}) catch |e|
        return h.refuse("cannot start `{s}`: the sandbox launcher `{s}`: {t}", .{
            p.program, p.argv[0], e,
        });
    if (try p.worker.open(h.gpa, h.io, p.argv, p.cwd, &p.env)) |e| {
        return h.refuse("cannot start `{s}`: {s}", .{ p.program, e });
    }
    if (!p.worker.send(h.io, p.hello)) return h.refuse("it exited at once", .{});
    return null;
}

const Heard = union(enum) { nothing, hello, refused: []const u8 };

/// The answer to the handshake, waited for at most `wait_ms` and `HELLO_MS` in all.
fn hear(h: *Host, p: *Plugin, wait_ms: u32) Allocator.Error!Heard {
    assert(!p.greeted);
    const gone = p.opened.durationTo(std.Io.Timestamp.now(h.io, .awake)).toMilliseconds();
    const left = host_mod.HELLO_MS - @as(u32, @intCast(std.math.clamp(gone, 0, host_mod.HELLO_MS)));
    const line = switch (p.worker.next(h.io, @min(wait_ms, left))) {
        .line => |l| l,
        .timeout => return if (wait_ms < left) .nothing else .{
            .refused = h.refuse("no handshake in 20 s", .{}),
        },
        else => return .{ .refused = h.refuse("it exited before its handshake", .{}) },
    };
    const a = p.arena.allocator();
    if (p.hello_got.len == 0) p.hello_got = try a.dupe(u8, line);
    const got = switch (try proto.parseHello(a, line)) {
        .ok => |x| x,
        .err => |e| return .{ .refused = h.refuse("{s}", .{e}) },
    };
    if (!std.mem.eql(u8, got.prefix, p.prefix)) {
        const fmt = "it declares prefix `{s}`, the manifest `{s}`";
        return .{ .refused = h.refuse(fmt, .{ got.prefix, p.prefix }) };
    }
    if (p.decls.len == 0) p.decls = got.funcs;
    p.events = got.events;
    p.greeted = true;
    return .hello;
}

/// Has the child of `p` run: started when it does not, and again a bounded number of times.
/// False when it cannot (`Plugin.refusal`). Its hello is `greet`'s to read. Lock held.
pub fn wake(h: *Host, p: *Plugin) bool {
    if (p.dead) return false;
    if (p.worker.alive()) return true;
    if (p.opened.nanoseconds != 0) {
        if (p.restarts >= host_mod.RESTARTS_MAX) return false;
        p.restarts += 1;
    }
    const why = open(h, p) catch "out of memory";
    if (why) |text| lost(h, p, text);
    return why == null;
}

/// Looks for the hello of a child that is starting, at most `wait_ms`, and sends what waited
/// for it. One that answers wrong or not in time is stopped, its jobs failed. Lock held.
pub fn greet(h: *Host, p: *Plugin, wait_ms: u32) void {
    if (!p.starting()) return;
    switch (hear(h, p, wait_ms) catch Heard{ .refused = "out of memory" }) {
        .nothing => return,
        .refused => |why| return lost(h, p, why),
        .hello => {},
    }
    p.why = "";
    p.owed = "";
    if (p.decls.len > 0) h.epoch += 1; // what an expression asked meanwhile was not loaded
    for (p.queue.items) |q| {
        if (q.kind.len == 0 or Host.wants(p, q.kind)) _ = p.worker.send(h.io, q.line);
        h.gpa.free(q.line);
    }
    p.queue.clearRetainingCapacity();
    if (!p.worker.alive()) h.orphan(p);
}

/// The child of `p` did not start, for `why`.
fn lost(h: *Host, p: *Plugin, why: []const u8) void {
    assert(why.len > 0);
    p.worker.stop(h.io);
    p.why = p.arena.allocator().dupe(u8, why) catch "it did not start";
    p.news = p.why;
    p.owed = p.why;
    jobs.fail(h, p, p.why);
    assert(p.queue.items.len == 0);
}
