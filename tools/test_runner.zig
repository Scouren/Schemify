//! The test binary's runner: every test of `src/` is in one binary, picked at run time.
//!
//!   test [--shard=<i>/<n>] [--list] [<text>...]
//!
//! Runs the tests whose full name (`entity.doc.open.test.opens a cell`) holds one of the texts,
//! all of them without one. Shard `i` of `n` takes every n-th of those: `zig build test` starts
//! one process per shard, since a test owns `std.testing`'s allocator while it runs. A shard that
//! passes prints nothing; a failure prints the test, its error and trace, and the exit code is 1.
//! Fuzz tests run their corpus here; `zig build fuzz --fuzz` searches with std's own runner.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };
pub const panic = std.debug.FullPanic(onPanic);

/// Tests slower than this are named at the end of a shard, so a slow one is seen.
const SLOW_NS = 5 * std.time.ns_per_s;

var errors_logged: usize = 0;
/// The running test's name, for the panic handler.
var current: []const u8 = "(none)";

pub fn main(init: std.process.Init.Minimal) u8 {
    var buf: [64 << 10]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const args = init.args.toSlice(fba.allocator()) catch @panic("too many arguments");
    var shard: usize = 0;
    var shards: usize = 1;
    var list = false;
    var texts: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |arg| {
        if (std.mem.cutPrefix(u8, arg, "--shard=")) |s| {
            const i, const n = std.mem.cutScalar(u8, s, '/') orelse @panic("--shard=<i>/<n>");
            shard = std.fmt.parseInt(usize, i, 10) catch @panic("--shard=<i>/<n>");
            shards = std.fmt.parseInt(usize, n, 10) catch @panic("--shard=<i>/<n>");
        } else if (std.mem.eql(u8, arg, "--list")) {
            list = true;
        } else texts.append(fba.allocator(), arg) catch @panic("too many arguments");
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    var seen: usize = 0;
    var failed: usize = 0;
    for (builtin.test_functions) |t| {
        if (!wanted(t.name, texts.items)) continue;
        seen += 1;
        if ((seen - 1) % shards != shard) continue;
        if (list) {
            std.debug.print("{s}\n", .{t.name});
            continue;
        }
        const start = std.Io.Clock.awake.now(io);
        if (!passes(t, init)) failed += 1;
        const ns = start.untilNow(io, .awake).nanoseconds;
        if (ns > SLOW_NS) std.debug.print("slow: {d} s {s}\n", .{ @divTrunc(ns, std.time.ns_per_s), t.name });
    }
    if (seen == 0) {
        std.debug.print("no test's name holds any of the texts given\n", .{});
        return 1;
    }
    return @intFromBool(failed != 0);
}

fn wanted(name: []const u8, texts: []const []const u8) bool {
    for (texts) |x| if (std.mem.find(u8, name, x) != null) return true;
    return texts.len == 0;
}

/// Runs `t` with fresh std.testing state; prints why when it fails, leaks or logs an error.
fn passes(t: std.builtin.TestFn, init: std.process.Init.Minimal) bool {
    testing.allocator_instance = .init(std.heap.page_allocator, .{
        .canary = 0xc3a701ba,
        .check_write_after_free = true,
    });
    testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
    testing.log_level = .warn;
    testing.environ = init.environ;
    errors_logged = 0;
    current = t.name;
    var ok = true;
    t.func() catch |e| if (e != error.SkipZigTest) {
        ok = false;
        std.debug.print("FAIL {s}: {t}\n", .{ t.name, e });
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
    };
    testing.io_instance.deinit();
    if (testing.allocator_instance.deinit() != 0) {
        ok = false;
        std.debug.print("FAIL {s}: leaked memory\n", .{t.name});
    }
    if (errors_logged != 0) {
        ok = false;
        std.debug.print("FAIL {s}: logged {d} errors\n", .{ t.name, errors_logged });
    }
    return ok;
}

fn onPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    std.debug.print("PANIC in {s}\n", .{current});
    std.debug.defaultPanic(msg, first_trace_addr);
}

fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (level == .err) errors_logged += 1;
    if (@backingInt(level) > @backingInt(testing.log_level)) return;
    std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
}

/// `std.testing.fuzz` calls the root's: one run per corpus entry, and one on no input.
pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }
    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}
