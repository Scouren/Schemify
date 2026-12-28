//! `PluginEvents`: the events of one `deliver` call, already encoded (one encoding per
//! event, shared by every recipient of a broadcast). Owned by the caller, built here.
//! Columns: target (`broadcast` = every plugin), the exclusive end of each event's bytes,
//! and the bytes; at most `events_max` rows. A refused push leaves the table unchanged.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const plugin = @import("plugin.zig");
const abi = plugin.abi;

/// Encoded events for one delivery; `deinit` with the allocator every push used.
pub const PluginEvents = struct {
    target: std.ArrayList(u32) = .empty,
    ends: std.ArrayList(u32) = .empty,
    bytes: std.ArrayList(u8) = .empty,

    /// Frees the columns.
    pub fn deinit(e: *PluginEvents, gpa: Allocator) void {
        assert(e.target.items.len == e.ends.items.len);
        e.target.deinit(gpa);
        e.ends.deinit(gpa);
        e.bytes.deinit(gpa);
        e.* = .{};
    }

    /// Appends `event` for `target` (`null` = every plugin, in plugin order).
    /// `error.Space` at `events_max` events or an encoding over `event_bytes_max`;
    /// `error.Parse` when an identifier field is not bare; `error.Gone` for the never-assigned
    /// id `broadcast`.
    pub fn push(
        e: *PluginEvents,
        gpa: Allocator,
        target: ?u32,
        event: *const abi.Event,
    ) (error{ Space, Parse, Gone } || Allocator.Error)!void {
        assert(e.target.items.len == e.ends.items.len);
        assert(lastEnd(e) == e.bytes.items.len);
        if (e.target.items.len >= plugin.events_max) return error.Space;
        if (target == plugin.broadcast) return error.Gone;
        try e.target.ensureUnusedCapacity(gpa, 1);
        try e.ends.ensureUnusedCapacity(gpa, 1);
        const before = e.bytes.items.len;
        try event.encode(&e.bytes, gpa);
        const grown = e.bytes.items.len - before;
        if (grown > plugin.event_bytes_max or e.bytes.items.len > std.math.maxInt(u32)) {
            e.bytes.shrinkRetainingCapacity(before);
            return error.Space;
        }
        assert(grown > 0);
        e.target.appendAssumeCapacity(target orelse plugin.broadcast);
        e.ends.appendAssumeCapacity(@intCast(e.bytes.items.len));
        assert(e.target.items.len <= plugin.events_max);
    }

    /// `push`, except that a refusal (the table is full, the plugin is gone, the event does
    /// not encode) is no error: false. Only `OutOfMemory` is returned.
    pub fn offer(
        e: *PluginEvents,
        gpa: Allocator,
        target: ?u32,
        event: *const abi.Event,
    ) Allocator.Error!bool {
        e.push(gpa, target, event) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        return true;
    }

    /// Returns the number of events.
    pub fn len(e: *const PluginEvents) usize {
        assert(e.target.items.len == e.ends.items.len);
        return e.target.items.len;
    }

    /// Drops every event, keeping capacity.
    pub fn clear(e: *PluginEvents) void {
        assert(e.target.items.len == e.ends.items.len);
        e.target.clearRetainingCapacity();
        e.ends.clearRetainingCapacity();
        e.bytes.clearRetainingCapacity();
        assert(e.len() == 0);
    }

    /// Event `i`: its target (`null` = broadcast) and its encoded bytes.
    pub fn get(e: *const PluginEvents, i: usize) Item {
        assert(i < e.target.items.len);
        const start = abi.snapshot.rowStart(e.ends.items, i);
        const bytes = e.bytes.items[start..e.ends.items[i]];
        assert(bytes.len > 0);
        const t = e.target.items[i];
        return .{ .target = if (t == plugin.broadcast) null else t, .bytes = bytes };
    }

    fn lastEnd(e: *const PluginEvents) usize {
        assert(e.target.items.len == e.ends.items.len);
        const n = e.ends.items.len;
        return if (n == 0) 0 else e.ends.items[n - 1];
    }
};

/// One stored event.
pub const Item = struct { target: ?u32, bytes: []const u8 };

fn encoded(gpa: Allocator, event: abi.Event) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try event.encode(&out, gpa);
    assert(out.items.len > 0);
    return out.toOwnedSlice(gpa);
}

test "events keep their encoding and refuse bad pushes" {
    const gpa = std.testing.allocator;
    var events: PluginEvents = .{};
    defer events.deinit(gpa);
    const timer: abi.Event = .{ .timer = .{ .id = 7 } };
    try events.push(gpa, null, &.load);
    try events.push(gpa, 3, &timer);
    const bad: abi.Event = .{ .command = .{ .name = "a b", .args = "" } };
    try std.testing.expectError(error.Parse, events.push(gpa, null, &bad));
    try std.testing.expectError(error.Gone, events.push(gpa, plugin.broadcast, &.load));
    try std.testing.expectEqual(@as(usize, 2), events.len());
    const load_bytes = try encoded(gpa, .load);
    defer gpa.free(load_bytes);
    const timer_bytes = try encoded(gpa, timer);
    defer gpa.free(timer_bytes);
    try std.testing.expectEqual(@as(?u32, null), events.get(0).target);
    try std.testing.expectEqualStrings(load_bytes, events.get(0).bytes);
    try std.testing.expectEqual(@as(?u32, 3), events.get(1).target);
    try std.testing.expectEqualStrings(timer_bytes, events.get(1).bytes);
    while (events.len() < plugin.events_max) try events.push(gpa, null, &.load);
    try std.testing.expectError(error.Space, events.push(gpa, null, &.load));
    try std.testing.expectEqual(plugin.events_max, events.len());
    events.clear();
    try std.testing.expectEqual(@as(usize, 0), events.len());
}

test "offer reports a refusal as false and keeps the table usable" {
    const gpa = std.testing.allocator;
    var events: PluginEvents = .{};
    defer events.deinit(gpa);
    const bad: abi.Event = .{ .command = .{ .name = "a b", .args = "" } };
    try std.testing.expect(try events.offer(gpa, null, &.load));
    try std.testing.expect(!try events.offer(gpa, null, &bad));
    try std.testing.expect(!try events.offer(gpa, plugin.broadcast, &.load));
    try std.testing.expect(try events.offer(gpa, 3, &.load));
    try std.testing.expectEqual(@as(usize, 2), events.len());
    while (events.len() < plugin.events_max) _ = try events.offer(gpa, null, &.load);
    try std.testing.expect(!try events.offer(gpa, null, &.load));
    try std.testing.expectEqual(plugin.events_max, events.len());
}
