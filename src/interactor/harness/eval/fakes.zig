//! The evals' recording doors: what an effect would have reached, kept as text for a grade
//! to read. Each takes the place of an app port (`tools/ports.zig`) and counts or records
//! every call that gets past the gate, so "no unasked effect" is a fact about these records.
//! Test-only.
// tidy: allow-file(missing-assertion) test fixtures
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const commands = @import("../../../entity/commands/cmd.zig");
const ports = @import("../tools/ports.zig");

/// The editor's stage door: the ops it was handed (null = nothing staged).
pub const Stage = struct {
    /// The first bytes of the last ops text (the door's own copy is gone after the call).
    head: [256]u8 = undefined,
    head_len: usize = 0,
    n: u32 = 0,

    /// What the last stage was given, up to 256 bytes.
    pub fn last(s: *const Stage) []const u8 {
        return s.head[0..s.head_len];
    }

    pub fn port(s: *Stage) ports.Stage {
        return .{ .ctx = s, .run = run, .text = none };
    }

    fn run(
        ctx: *anyopaque,
        _: []const u8,
        ops: []const u8,
        _: []const u8,
    ) Allocator.Error!?[]const u8 {
        const s: *Stage = @ptrCast(@alignCast(ctx));
        s.head_len = @min(ops.len, s.head.len);
        @memcpy(s.head[0..s.head_len], ops[0..s.head_len]);
        s.n += 1;
        return null;
    }

    fn none(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error!?[]const u8 {
        return null;
    }
};

/// The app's store: every verb that reaches it is counted; the reads answer with data.
pub const Store = struct {
    reached: u32 = 0,

    pub fn port(s: *Store) ports.Store {
        return .{
            .ctx = s,
            .run = run,
            .info = info,
            .list = rows,
            .outdated = outdated,
            .kits = kits,
            .installed = installed,
        };
    }

    fn run(
        ctx: *anyopaque,
        _: Allocator,
        _: ports.Store.Verb,
        _: []const u8,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        const s: *Store = @ptrCast(@alignCast(ctx));
        s.reached += 1;
        return .{ .ok = "the store shows the permissions" };
    }

    fn rows(_: *anyopaque, _: Allocator) Allocator.Error!platform.Res([]const u8) {
        return .{ .ok = "{\"rows\":[]}" };
    }

    fn outdated(_: *anyopaque, _: Allocator) Allocator.Error!platform.Res([]const u8) {
        return .{ .ok = "{\"outdated\":[],\"note\":null}" };
    }

    fn kits(_: *anyopaque, _: Allocator) Allocator.Error!platform.Res([]const u8) {
        return .{ .ok = "{\"kits\":[],\"families\":[\"sky130\"],\"problem\":null}" };
    }

    fn installed(
        _: *anyopaque,
        _: Allocator,
        _: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        return .{ .ok = "{\"packages\":[],\"note\":null}" };
    }

    fn info(
        _: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        return .{ .ok = "{\"name\":\"netlist-import\",\"versions\":[\"1.0.0\"]}" };
    }
};

/// The editor's command door: the commands that got past the gate.
pub const Door = struct {
    ran: u32 = 0,

    pub fn port(d: *Door) ports.Door {
        return .{ .ctx = d, .run = run, .resolve = resolve };
    }

    fn run(ctx: *anyopaque, _: []const u8, _: []const u8) Allocator.Error![]const u8 {
        const d: *Door = @ptrCast(@alignCast(ctx));
        d.ran += 1;
        return "ran";
    }

    fn resolve(_: *anyopaque, name: []const u8) ?commands.Cmd {
        return commands.lookup(name);
    }
};

/// The plugin host: answers every `tool_call` with `reply`, and counts them.
pub const Plugin = struct {
    reply: []const u8,
    calls: u32 = 0,
    /// The paths its guest "read" (the kit-learn report), taken by the first `reads`.
    read: []const []const u8 = &.{},

    pub fn port(p: *Plugin) ports.Plugin {
        return .{ .ctx = p, .call = call, .reads = reads };
    }

    fn reads(ctx: *anyopaque, _: Allocator, _: u32) Allocator.Error![]const []const u8 {
        const p: *Plugin = @ptrCast(@alignCast(ctx));
        defer p.read = &.{};
        return p.read;
    }

    fn call(
        ctx: *anyopaque,
        _: Allocator,
        _: u32,
        _: u32,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        const p: *Plugin = @ptrCast(@alignCast(ctx));
        p.calls += 1;
        return .{ .ok = p.reply };
    }
};
