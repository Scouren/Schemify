//! The drawing plugin for the harness tests: the built-in `builtin/cktimg-plugin` started by the
//! process-plugin host, its tool rows in a `Dynamic`, and the `Ports.plugin` door over the host
//! (what the app's plugin bridge gives the agent's harness). Needs the Python bundle
//! (`SCHEMIFY_SPRACK`, `zig build python`).
// tidy: allow-file(missing-assertion) tests: the callers' expect* calls are the checks

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const process = @import("../../plugin/process/process.zig");
const ports = @import("ports.zig");

const PACKAGE = "builtin/cktimg-plugin";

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
        const file = PACKAGE ++ "/tools.records";
        const tools = try std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 16));
        var d: Draw = .{ .host = try process.Host.create(gpa, io, root, env), .gpa = gpa };
        errdefer d.deinit();
        const why = try d.host.add(.{
            .name = "cktimg",
            .prefix = "cktimg",
            .argv = &.{ "python3", "plugin.py" },
            .dir = PACKAGE,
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

    /// Starts SPRack's built-in plugin beside it (package id 1: `netlist.read` and the rest).
    pub fn startSprack(d: *Draw, a: Allocator, io: std.Io, env: *const std.process.Environ.Map) !void {
        const py = env.get("SCHEMIFY_SPRACK") orelse return error.NoBundle;
        const dir = "builtin/sprack-plugin";
        const tools = try std.Io.Dir.cwd().readFileAlloc(io, dir ++ "/tools.records", a, .limited(1 << 16));
        const why = try d.host.add(.{
            .name = "sprack",
            .prefix = "sprack",
            .argv = &.{ "python3", "plugin.py" },
            .dir = dir,
            .pydir = py,
            .tools = tools,
            .consented = true,
            .grants = &.{ "read_project", "write_project" }, // its sandbox
        });
        if (why) |text| {
            std.debug.print("sprack plugin: {s}\n", .{text});
            return error.PluginNotStarted;
        }
        const added = try d.dyn.add(d.gpa, 1, tools, .read);
        if (added == .rejected) {
            std.debug.print("sprack plugin rows: {s}\n", .{added.rejected.why});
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
