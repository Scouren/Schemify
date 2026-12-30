//! The plugin host's doors for the app: the ports the agent and the store reach plugin tools
//! through (`Ports.plugin`, `Ports.package_dir`, `pdk.Jobs`) and the deck step's door
//! (`run.deck.Door`). Each takes the `plugin_host.Bridge` as its context pointer.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../interactor/platform/platform.zig");
const plugin_host = @import("../interactor/plugin/bridge/bridge.zig");
const run = @import("../interactor/run/run.zig");

/// `Ports.plugin`: a package tool answered at once (a short one).
pub fn pluginCall(
    ctx: *anyopaque,
    a: Allocator,
    package: u32,
    id: u32,
    name: []const u8,
    args: []const u8,
) Allocator.Error!platform.Res([]const u8) {
    assert(id < std.math.maxInt(u32));
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    return host.toolCall(a, package, name, args);
}

/// `Ports.package_dir`: the directory of package `package` (a `runs python` tool's script).
pub fn pluginPackageDir(ctx: *anyopaque, package: u32) ?[]const u8 {
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    return host.packageDir(package);
}

/// `Ports.plugin`: a long package tool started (its ticket).
pub fn pluginStart(
    ctx: *anyopaque,
    a: Allocator,
    package: u32,
    name: []const u8,
    args: []const u8,
) Allocator.Error!platform.Res(u32) {
    _ = a; // the ticket needs no text
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    return host.toolStart(package, name, args);
}

/// `Ports.plugin`: a short tool started, while the frame goes on.
pub fn pluginShort(
    ctx: *anyopaque,
    a: Allocator,
    package: u32,
    name: []const u8,
    args: []const u8,
) Allocator.Error!platform.Res(u32) {
    _ = a; // the ticket needs no text
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    const p = host.procs orelse return .{ .err = "no process plugin is running" };
    return p.startShort(package, name, args);
}

/// `Ports.plugin`: the answer of a long tool once it came.
pub fn pluginPoll(
    ctx: *anyopaque,
    a: Allocator,
    package: u32,
    ticket: u32,
) Allocator.Error!?platform.Res([]const u8) {
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    return host.toolPoll(a, package, ticket);
}

/// `Ports.plugin`: whether a call of `package` waits for nothing but its answer.
pub fn pluginReady(ctx: *anyopaque, package: u32) platform.Res(bool) {
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    return if (host.procs) |p| p.ready(package) else .{ .ok = true };
}

/// `Ports.plugin`: the calls that came while a child was starting.
pub fn pluginEarly(ctx: *anyopaque) @import("../interactor/harness/harness.zig").ports.Early {
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    const p = host.procs orelse return .{};
    return .{ .calls = p.early, .starting = p.starting() };
}

/// `Ports.plugin`: a cancelled long tool stopped.
pub fn pluginStop(ctx: *anyopaque, package: u32, ticket: u32) void {
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    host.toolStop(package, ticket);
}

/// `Ports.plugin`: the kit-learn report. A process guest reports what it read on its answers
/// (`"reads"`, docs/plugins/process-plugins.md): `package` selects its record. The files any wasm
/// guest read, which can reach a result through a design value it computed, are reported on every
/// call.
pub fn pluginReads(ctx: *anyopaque, a: Allocator, package: u32) Allocator.Error![]const []const u8 {
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    var out: std.ArrayList([]const u8) = .empty;
    for (host.plugins.ids()) |id| try out.appendSlice(a, try host.takeReads(a, id));
    if (host.procs) |p| if (package < p.count()) try out.appendSlice(a, try p.takeReads(a, package));
    return out.items;
}

/// `pdk.Jobs`: tool `name` run to its end on the plugin that declares it, on the store's worker
/// thread (the host's lock keeps it apart from the frame's calls).
/// ponytail: reads the tool rows without a lock; they change only when plugins load at start.
pub fn pdkJob(
    ctx: *anyopaque,
    a: Allocator,
    name: []const u8,
    args: []const u8,
    sink: @import("../interactor/pdk/pdk.zig").Sink,
) Allocator.Error!platform.Res([]const u8) {
    const host: *plugin_host.Bridge = @ptrCast(@alignCast(ctx));
    const procs = host.procs orelse return .{ .err = "no process plugin is running" };
    const to: plugin_host.jobs.Sink = .{ .ctx = sink.ctx, .call = sink.call };
    return plugin_host.jobs.run(procs, &host.dynamic, a, name, args, to);
}

/// The deck step's door over `host` (which outlives every run): the plugin that provides
/// `netlist.emit` is found among the package tool rows by the capability, never by name, and
/// the runner starts and polls its jobs from the frame. Without the bridge's process host the
/// runner starts a plugin host of its own (`run.deck.Headless`).
pub fn deckDoor(host: *plugin_host.Bridge) run.deck.Door {
    assert(host.procs != null);
    return .{ .ctx = host, .start = plugin_host.capStart, .poll = plugin_host.capPoll };
}
