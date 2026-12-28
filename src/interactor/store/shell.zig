//! The programs an install starts (curl, tar, a build script, pip), run on the install's worker
//! with their output going to one file as they print it: the window reads its end (`output.zig`),
//! and it stays after a failure. Each runs in a process group of its own, and Cancel, the deadline
//! or too much output ends the whole group. ponytail: a child that leaves its group (`setsid`)
//! outlives Cancel; a cgroup would take it too.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const store = @import("../../entity/store/store.zig");

/// Where the programs of one install print, and what ends them.
pub const Live = struct {
    /// The output's file, absolute.
    log: []const u8,
    cancel: ?*const std.atomic.Value(bool) = null,

    /// Whether the person pressed Cancel.
    pub fn cancelled(l: Live) bool {
        return if (l.cancel) |c| c.load(.monotonic) else false;
    }
};

/// What a cancelled step answers.
pub const CANCELLED = "cancelled; nothing installed";
/// Most bytes one install may print, and the longest a step may take.
const OUTPUT_MAX = 64 << 20;
const TIMEOUT_MS = 3 * 3600 * 1000;
const LOOK_MS = 40;

/// Starts the output's file anew with the line `what`.
pub fn begin(io: std.Io, l: Live, what: []const u8) void {
    assert(std.fs.path.isAbsolute(l.log));
    // tidy: allow(swallowed-error) a file that cannot be made is said by the first step
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = l.log, .data = what }) catch {};
}

/// Runs `argv` in `cwd`: null, or its last line behind `what` (empty: alone).
pub fn run(
    ctx: *const platform.Context,
    a: Allocator,
    l: Live,
    cwd: []const u8,
    argv: []const []const u8,
    what: []const u8,
) Allocator.Error!?[]const u8 {
    assert(argv.len > 0);
    if (l.cancelled()) return CANCELLED;
    const dir = std.Io.Dir.cwd();
    const out = dir.createFile(ctx.io, l.log, .{ .truncate = false }) catch |e|
        return platform.osText(e);
    const from = linux.lseek(out.handle, 0, linux.SEEK.END); // behind what the steps before printed
    var child = platform.child.Child.start(ctx.io, .{
        .argv = argv,
        .cwd = cwd,
        .out = out,
        .timeout_ms = TIMEOUT_MS,
        .group = true,
    }) catch |e| return try std.fmt.allocPrint(a, "{s}: {s}", .{ argv[0], platform.osText(e) });
    defer child.deinit();
    // tidy: allow(unbounded-loop) it ends with the child, which has a deadline
    const status = while (true) {
        if (child.poll(ctx.io)) |o| break o;
        if (l.cancelled()) return CANCELLED;
        const size = if (dir.statFile(ctx.io, l.log, .{})) |st| st.size else |_| 0;
        if (size > OUTPUT_MAX) return "it printed more than 64 MB and was stopped";
        // tidy: allow(swallowed-error) a cancelled sleep only shortens the pause
        ctx.io.sleep(.fromMilliseconds(LOOK_MS), .awake) catch {};
    };
    const code = switch (status) {
        .status => |s| if (s.success()) return null else s,
        .timed_out => return "it took more than three hours and was stopped",
        .wait_failed => return "it could not be waited for",
    };
    const last = try lastLine(ctx.io, a, l.log, from);
    if (what.len == 0 and last.len > 0) return last;
    const who = if (what.len > 0) what else "the build";
    return switch (code) {
        .exited => |c| try std.fmt.allocPrint(a, "{s} exit {d}: {s}", .{ who, c, last }),
        .signal => try std.fmt.allocPrint(a, "{s} was stopped: {s}", .{ who, last }),
    };
}

/// The end of the file `path` as a terminal would show it, in `a`; "" none.
pub fn tail(io: std.Io, a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const buf = try a.alloc(u8, store.term.READ);
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return "";
    defer f.close(io);
    const from = (f.stat(io) catch return "").size -| buf.len;
    const n = f.readPositionalAll(io, buf, from) catch return "";
    return store.term.clean(a, store.term.last(buf[0..n], from > 0));
}

/// The last line printed to `path` past byte `from`, cleaned, at most 300 bytes.
fn lastLine(io: std.Io, a: Allocator, path: []const u8, from: u64) Allocator.Error![]const u8 {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return "";
    defer f.close(io);
    const size = (f.stat(io) catch return "").size;
    const buf = try a.alloc(u8, 4096);
    const n = f.readPositionalAll(io, buf, @max(from, size -| buf.len)) catch return "";
    const text = std.mem.trim(u8, try store.term.clean(a, buf[0..n]), "\n ");
    const at = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0;
    return store.term.cut(text[at..], 300);
}
