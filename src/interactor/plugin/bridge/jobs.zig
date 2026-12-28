//! A long tool of a process plugin asked for by what it provides, not by who provides it, and
//! waited for on the calling thread (the PDK store's worker: `pdk.fetch` is the first). `name` is
//! a capability of the core (`provides <name>` in a package row: the one provider is asked) or
//! a package tool's own name; the plugin that declares it in its `tools.records` has its `progress`
//! lines reach `Sink` while it runs. Thread-safe against the frame: the host's lock covers
//! every call here (`process.Host.lock`).
//!
//! Failure: no plugin declares the tool, the plugin is not running, or it answered `err`:
//! `Res.err` with a text; only `error.OutOfMemory` is a Zig error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const process = @import("../process/process.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");

/// Where a job's progress lines go (the worker's mailbox); both null: nowhere.
pub const Sink = struct {
    ctx: ?*anyopaque = null,
    call: ?*const fn (?*anyopaque, []const u8) void = null,

    fn tell(s: Sink, line: []const u8) void {
        if (s.call) |f| f(s.ctx, line);
    }
};

/// Pause between looks at the child.
const POLL_MS = 50;
/// A job is given up after this many looks (2 hours): a plugin that never answers ends.
const POLLS_MAX = 2 * 60 * 60 * 1000 / POLL_MS;
const LINE_MAX = 240;

/// The row `name` asks for: the provider of capability `name` (one of the core's
/// `row.CAPABILITIES`), else the package tool of that name.
fn rowOf(dyn: *const toolcenter.Dynamic, name: []const u8) ?toolcenter.Tool {
    assert(name.len > 0);
    return if (toolcenter.row.isCapability(name)) dyn.provider(name) else dyn.find(name);
}

/// The plugin of `dyn` that provides `name`: its package id (the host's index).
pub fn providerOf(dyn: *const toolcenter.Dynamic, name: []const u8) ?u32 {
    const t = rowOf(dyn, name) orelse return null;
    return switch (t.source) {
        .package => |id| id,
        else => null,
    };
}

/// Runs tool `name` with the JSON `args` on the plugin that provides it and waits for the
/// answer (the result JSON text, or the failure), telling `sink` each new progress line.
pub fn run(
    host: *process.Host,
    dyn: *const toolcenter.Dynamic,
    a: Allocator,
    name: []const u8,
    args: []const u8,
    sink: Sink,
) Allocator.Error!platform.Res([]const u8) {
    const id = providerOf(dyn, name) orelse return .{
        .err = try std.fmt.allocPrint(a, "no plugin provides `{s}`", .{name}),
    };
    const tool = rowOf(dyn, name).?.name; // the provider's own name for it
    const ticket = switch (try host.startToolFor(id, tool, args, POLLS_MAX * POLL_MS)) {
        .ok => |t| t,
        .err => |why| return .{ .err = why },
    };
    var shown: [LINE_MAX]u8 = undefined;
    var shown_len: usize = 0;
    var look: u32 = 0;
    while (look < POLLS_MAX) : (look += 1) {
        var buf: [LINE_MAX]u8 = undefined;
        const line = host.progressOf(id, ticket, &buf);
        if (line.len > 0 and !std.mem.eql(u8, line, shown[0..shown_len])) {
            @memcpy(shown[0..line.len], line);
            shown_len = line.len;
            sink.tell(line);
        }
        if (try host.pollTool(a, id, ticket)) |done| return done;
        // tidy: allow(swallowed-error) a cancelled sleep only shortens the pause
        host.io.sleep(.fromMilliseconds(POLL_MS), .awake) catch {};
    }
    return .{ .err = "no answer in 2 hours" };
}
