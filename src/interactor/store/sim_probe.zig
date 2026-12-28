//! `sim.probe`: a program run once with its version flag, here or over batch-mode ssh, on a lent
//! task so the frame never waits for it. The answer is the first non-empty line of its output and
//! the round trip (`Xyce 7.9 · 42 ms`); a program that does not start says so with the name `PATH`
//! was searched for. Nothing is saved.
//!
//! Memory: the job's arena owns every text. `done` is the release flag the frame reads.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const run = @import("../run/run.zig");

/// What a probe starts: `program` (a path or a word on `PATH`) with `flag` (empty: none),
/// on ssh destination `host` (empty: here).
pub const Args = struct { name: []const u8, program: []const u8, flag: []const u8, host: []const u8 };

/// A probe in flight. Create with `create`, free with `destroy`.
pub const Job = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    pctx: platform.Context,
    name: []const u8,
    program: []const u8,
    flag: []const u8,
    host: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    task: ?Io.Future(void) = null,
    /// The line to show once `done`.
    answer: []const u8 = "",
    failed: bool = false,

    /// Waits for the task and frees the job.
    pub fn destroy(j: *Job) void {
        if (j.task) |*t| t.await(j.pctx.io);
        const gpa = j.gpa;
        j.arena.deinit();
        gpa.destroy(j);
    }
};

/// A job for `x`, texts copied in.
pub fn create(gpa: Allocator, ctx: *const platform.Context, x: Args) Allocator.Error!*Job {
    assert(x.program.len > 0);
    const j = try gpa.create(Job);
    errdefer gpa.destroy(j);
    j.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .pctx = ctx.*,
        .name = "",
        .program = "",
        .flag = "",
        .host = "",
    };
    errdefer j.arena.deinit();
    const a = j.arena.allocator();
    j.name = try a.dupe(u8, x.name);
    j.program = try a.dupe(u8, x.program);
    j.flag = try a.dupe(u8, x.flag);
    j.host = try a.dupe(u8, x.host);
    return j;
}

/// The task: runs the program, composes the answer, raises `done`.
pub fn work(j: *Job) void {
    defer j.done.store(true, .release);
    j.answer = probe(j) catch "out of memory";
    j.failed = j.failed or std.mem.eql(u8, j.answer, "out of memory");
    assert(j.answer.len > 0);
}

fn probe(j: *Job) Allocator.Error![]const u8 {
    const a = j.arena.allocator();
    const argv = try words(a, j);
    const t0 = Io.Timestamp.now(j.pctx.io, .awake);
    // ponytail: no timeout: a program that never exits on its version flag holds this task;
    // ssh has ConnectTimeout, a local `--version` returns. Add one if a program hangs.
    var out = try platform.process.spawn(&j.pctx, ".", argv, "", &.{});
    defer out.deinit(j.gpa);
    if (out.status == -platform.E_GONE) {
        j.failed = true;
        return std.fmt.allocPrint(a, "{s}: not found on PATH (set its path in the form)", .{j.program});
    }
    const line = firstLine(out.bytes);
    if (out.status != 0 and line.len == 0) {
        j.failed = true;
        return std.fmt.allocPrint(a, "`{s}` exited with {d}", .{ j.program, out.status });
    }
    const ms = t0.durationTo(Io.Timestamp.now(j.pctx.io, .awake)).toMilliseconds();
    const shown = if (line.len == 0) "found (it prints no version)" else line;
    return std.fmt.allocPrint(a, "{s} \u{b7} {d} ms", .{ shown, ms });
}

/// The command: the program and flag, or ssh's options, `--`, the host and the one quoted
/// command word (a login shell of any kind runs it).
fn words(a: Allocator, j: *const Job) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (j.host.len == 0) {
        try out.append(a, j.program);
        if (j.flag.len > 0) try out.append(a, j.flag);
        return out.items;
    }
    try out.append(a, "ssh");
    try out.appendSlice(a, &run.remote.SSH_OPTS);
    try out.appendSlice(a, &.{ "--", j.host });
    var cmd: std.ArrayList(u8) = .empty;
    try run.remote.doubleQuoted(a, &cmd, j.program);
    if (j.flag.len > 0) {
        try cmd.append(a, ' ');
        try run.remote.doubleQuoted(a, &cmd, j.flag);
    }
    try out.append(a, try run.remote.singleQuoted(a, cmd.items));
    return out.items;
}

/// The first non-blank line of `bytes`, trimmed.
fn firstLine(bytes: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r*");
        if (t.len > 0) return t;
    }
    return "";
}

test "a probe finds the first line, a missing program and an ssh command line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("ngspice-44", firstLine("\n* ngspice-44 \nmore\n"));
    try std.testing.expectEqualStrings("", firstLine(" \n\r\n"));
    var j: Job = undefined;
    j.program = "Xyce";
    j.flag = "-v";
    j.host = "lab1";
    const w = try words(a, &j);
    try std.testing.expectEqualStrings("ssh", w[0]);
    try std.testing.expectEqualStrings("lab1", w[w.len - 2]);
    try std.testing.expectEqualStrings("'\"Xyce\" \"-v\"'", w[w.len - 1]);
    j.host = "";
    try std.testing.expectEqual(@as(usize, 2), (try words(a, &j)).len);
}
