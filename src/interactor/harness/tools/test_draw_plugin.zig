//! The drawing plugin for the harness tests: the built-in `cktimg_plugin` started by the
//! process-plugin host, its tool rows in a `Dynamic`, and the `Ports.plugin` door over the host
//! (what the app's plugin bridge gives the agent's harness). Needs the Python bundle
//! (`SCHEMIFY_SPRACK`, `zig build python`).
// tidy: allow-file(missing-assertion) tests: the callers' expect* calls are the checks

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const shipped = @import("../../platform/shipped.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const process = @import("../../plugin/process/process.zig");
const sheets = @import("../../packages/packages.zig").sheets;
const engine = @import("../../run/engine.zig");
const ports = @import("ports.zig");

const PACKAGE = "cktimg_plugin";

/// A running draw plugin and the rows and door that reach it.
pub const Draw = struct {
    host: *process.Host,
    dyn: toolcenter.Dynamic = .empty,
    gpa: Allocator,

    /// Starts the plugin for the project at `root`; null without the Python bundle.
    pub fn start(
        gpa: Allocator,
        a: Allocator,
        io: std.Io,
        root: []const u8,
        env: *const std.process.Environ.Map,
    ) !?Draw {
        const py = env.get("SCHEMIFY_SPRACK") orelse return null;
        const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = env };
        const file = try shipped.path(a, PACKAGE ++ "/config/tools.lua");
        const tools = (try sheets.read(&ctx, a, .tools, file)).ok;
        var d: Draw = .{ .host = try process.Host.create(gpa, io, root, env), .gpa = gpa };
        errdefer d.deinit();
        const why = try d.host.add(.{
            .name = "cktimg",
            .prefix = "cktimg",
            .argv = &.{ "python3", "src/plugin.py" },
            .dir = try shipped.path(a, PACKAGE),
            .pydir = py,
            .tools = tools,
            .consented = true,
            .grants = &.{ "read_project", "write_project" }, // its sandbox
        });
        if (why) |text| {
            std.debug.print("draw plugin: {s}\n", .{text});
            return error.PluginNotStarted;
        }
        const added = try d.dyn.add(gpa, 0, tools, .read);
        if (added == .rejected) {
            std.debug.print("draw plugin rows: {s}\n", .{added.rejected.why});
            return error.ToolRowsRejected;
        }
        return d;
    }

    /// Starts the netlist engine beside it (package id 1: `netlist.read` and the rest).
    pub fn startSprack(d: *Draw, a: Allocator, io: std.Io, env: *const std.process.Environ.Map) !void {
        const py = env.get("SCHEMIFY_SPRACK") orelse return error.NoBundle;
        const ctx: platform.Context = .{ .io = io, .gpa = d.gpa, .environ = env };
        const add = try engine.child(&ctx, a, &.{py}, &.{}) orelse return error.NoEngine;
        const why = try d.host.add(add);
        if (why) |text| {
            std.debug.print("engine: {s}\n", .{text});
            return error.PluginNotStarted;
        }
        const added = try d.dyn.add(d.gpa, 1, engine.TOOLS, .read);
        if (added == .rejected) {
            std.debug.print("engine rows: {s}\n", .{added.rejected.why});
            return error.ToolRowsRejected;
        }
    }

    pub fn deinit(d: *Draw) void {
        d.host.destroy();
        d.dyn.deinit(d.gpa);
    }

    /// `Ports.plugin`: tool calls answered through the host.
    pub fn door(d: *Draw) ports.Plugin {
        return .{ .ctx = d.host, .call = call };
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
};
