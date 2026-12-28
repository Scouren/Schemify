//! The netlist plugin for the harness tests: the built-in `builtin/sprack-plugin` started by the
//! process-plugin host, and the `Ports.plugin` door over the host (what the app's plugin bridge
//! gives the agent's harness). The caller adds `tools` to its `Dynamic` as package 0. Needs the
//! Python bundle (`SCHEMIFY_SPRACK`, `zig build python`).
// tidy: allow-file(missing-assertion) tests: the callers' expect* calls are the checks

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const process = @import("../../plugin/process/process.zig");
const ports = @import("ports.zig");

const PACKAGE = "builtin/sprack-plugin";

/// A running netlist plugin.
pub const Sprack = struct {
    host: *process.Host,
    /// The plugin's `tools.records` text (in the caller's arena).
    tools: []const u8,

    /// Starts the plugin for the project at `root`; null without the Python bundle.
    pub fn start(
        gpa: Allocator,
        a: Allocator,
        io: std.Io,
        root: []const u8,
        env: *const std.process.Environ.Map,
    ) !?Sprack {
        const py = env.get("SCHEMIFY_SPRACK") orelse return null;
        const tools = try std.Io.Dir.cwd().readFileAlloc(io, PACKAGE ++ "/tools.records", a, .limited(1 << 16));
        const host = try process.Host.create(gpa, io, root, env);
        errdefer host.destroy();
        const why = try host.add(.{
            .name = "sprack",
            .prefix = "sprack",
            .argv = &.{ "python3", "plugin.py" },
            .dir = PACKAGE,
            .pydir = py,
            .tools = tools,
            .consented = true,
            .grants = &.{ "read_project", "write_project" }, // its sandbox
        });
        if (why) |text| {
            std.debug.print("sprack plugin: {s}\n", .{text});
            return error.PluginNotStarted;
        }
        return .{ .host = host, .tools = tools };
    }

    pub fn deinit(s: *Sprack) void {
        s.host.destroy();
    }

    /// `Ports.plugin`: tool calls and long jobs through the host.
    pub fn door(s: *Sprack) ports.Plugin {
        return .{ .ctx = s.host, .call = call, .start = begin, .poll = poll };
    }

    fn call(
        ctx: *anyopaque,
        a: Allocator,
        package: u32,
        _: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        const host: *process.Host = @ptrCast(@alignCast(ctx));
        return host.callTool(a, package, name, args);
    }

    fn begin(
        ctx: *anyopaque,
        _: Allocator,
        package: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32) {
        const host: *process.Host = @ptrCast(@alignCast(ctx));
        return host.startTool(package, name, args);
    }

    fn poll(
        ctx: *anyopaque,
        a: Allocator,
        package: u32,
        ticket: u32,
    ) Allocator.Error!?platform.Res([]const u8) {
        const host: *process.Host = @ptrCast(@alignCast(ctx));
        return host.pollTool(a, package, ticket);
    }
};
