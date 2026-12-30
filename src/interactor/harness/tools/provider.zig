//! The plugin that provides a capability, and one call of it through the plugin door
//! (`Ports.plugin`): in the harness and a capability (`toolcenter.row.CAPABILITIES`) → the package
//! row that provides it, or the answer to one call. Every call goes through here: the kit files the
//! guest read for it are learned before the answer is anyone's. Each caller keeps its own refusal
//! text for a missing provider or door.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const ports = @import("ports.zig");
const Harness = call_mod.Harness;
const Tool = toolcenter.Tool;

/// The package row that provides a capability, and the package it belongs to.
pub const Found = struct { tool: Tool, package: u32 };

/// The package row that provides `cap`; null when none does.
pub fn find(h: *const Harness, cap: []const u8) ?Found {
    const tool = (h.ports.dyn orelse return null).provider(cap) orelse return null;
    // A provider is always a package row: the core rows come from the table, not a package.
    const package = switch (tool.source) {
        .package => |p| p,
        else => return null,
    };
    return .{ .tool = tool, .package = package };
}

/// Starts the plugin row `t` needs, so that it runs by the time the person has answered.
pub fn warm(h: *const Harness, t: *const Tool) void {
    const door = h.ports.plugin orelse return;
    const ready = door.ready orelse return;
    const package = switch (t.source) {
        .package => |p| if (t.runs == .plugin) p else return,
        else => of: {
            const cap = @import("exec.zig").capabilityOf(t.name) orelse return;
            break :of (find(h, cap) orelse return).package;
        },
    };
    _ = ready(door.ctx, package);
}

/// What a call is told whose plugin is still starting. The session keeps such a call and makes it
/// again (`agent/session.zig`), so an agent rarely reads it.
const STARTS = "its plugin is starting: make the call again in a moment";

/// One call of package `package`'s tool `name` with JSON `body`, under the next call id; what it
/// read of a kit is learned. The frame waits for the answer, but not for the plugin's start.
pub fn call(
    h: *Harness,
    a: Allocator,
    door: ports.Plugin,
    package: u32,
    name: []const u8,
    body: []const u8,
) Allocator.Error!platform.Res([]const u8) {
    if (door.ready) |ready| switch (ready(door.ctx, package)) {
        .ok => |now| if (!now) return .{ .err = STARTS },
        .err => |why| return .{ .err = try a.dupe(u8, why) },
    };
    const id = h.next_id;
    h.next_id += 1;
    const got = try door.call(door.ctx, a, package, id, name, body);
    try learn(h, a, door, package);
    return got;
}

/// The kit-learn hook: the kit files package `package`'s guest read since the last time are
/// fingerprinted, so the last pass drops their text from every result.
pub fn learn(h: *Harness, a: Allocator, door: ports.Plugin, package: u32) Allocator.Error!void {
    const report = door.reads orelse return;
    const k = if (h.kits) |*k| k else return;
    const io = (h.ports.ctx orelse return).io;
    try k.learnReads(io, a, try report(door.ctx, a, package));
}
