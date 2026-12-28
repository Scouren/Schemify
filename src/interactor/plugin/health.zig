//! Health report: faults attributed to plugins in, a bounded ring of recent faults out; and Rust's
//! `from_utf8_lossy`, which fault texts need (their `Debug` spelling is `abi.debugStrings`). The
//! ring holds at most `faults_max` faults; older ones are dropped and counted. Written only by
//! `Plugins`.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");

/// One declared error attributed to a plugin (for a failed load: the id it would have had).
pub const Fault = struct { plugin: u32, code: abi.Code, detail: []const u8 };

/// Recent faults (a ring, oldest first).
pub const Health = struct {
    ring: std.ArrayList(Fault) = .empty,
    /// Index of the oldest fault once the ring is full.
    head: usize = 0,
    dropped_count: u32 = 0,
    recorded_count: u64 = 0,

    /// Frees every fault text.
    pub fn deinit(h: *Health, gpa: Allocator) void {
        assert(h.ring.items.len <= plugin.faults_max);
        for (h.ring.items) |f| gpa.free(f.detail);
        h.ring.deinit(gpa);
        h.* = .{};
    }

    /// Number of faults kept (<= `faults_max`).
    pub fn len(h: *const Health) usize {
        assert(h.ring.items.len <= plugin.faults_max);
        return h.ring.items.len;
    }

    /// Fault `i`, oldest first.
    pub fn get(h: *const Health, i: usize) Fault {
        assert(i < h.ring.items.len);
        const at = (h.head + i) % h.ring.items.len;
        return h.ring.items[at];
    }

    /// The most recent fault.
    pub fn last(h: *const Health) ?Fault {
        assert(h.ring.items.len <= plugin.faults_max);
        if (h.ring.items.len == 0) return null;
        return h.get(h.ring.items.len - 1);
    }

    /// How many faults were dropped to keep the ring bounded (saturating).
    pub fn dropped(h: *const Health) u32 {
        assert(h.dropped_count <= h.recorded_count);
        return h.dropped_count;
    }

    /// How many faults were ever recorded: a reader that remembers it finds the faults
    /// recorded since as the last `recorded() - seen` (fewer if the ring dropped some).
    pub fn recorded(h: *const Health) u64 {
        assert(h.recorded_count >= h.ring.items.len);
        return h.recorded_count;
    }

    /// Records one fault with `detail` (taken over, allocated with `gpa`).
    pub fn faultOwned(h: *Health, gpa: Allocator, id: u32, code: abi.Code, detail: []u8) !void {
        assert(h.ring.items.len <= plugin.faults_max);
        if (h.ring.items.len < plugin.faults_max) {
            h.ring.append(gpa, .{ .plugin = id, .code = code, .detail = detail }) catch |e| {
                gpa.free(detail);
                return e;
            };
        } else {
            gpa.free(h.ring.items[h.head].detail);
            h.ring.items[h.head] = .{ .plugin = id, .code = code, .detail = detail };
            h.head = (h.head + 1) % plugin.faults_max;
            h.dropped_count +|= 1;
        }
        h.recorded_count += 1;
        assert(h.ring.items.len <= plugin.faults_max);
    }

    /// Records one fault, its detail formatted into a fresh allocation.
    pub fn fault(
        h: *Health,
        gpa: Allocator,
        id: u32,
        code: abi.Code,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const detail = try std.fmt.allocPrint(gpa, fmt, args);
        assert(detail.len > 0);
        try h.faultOwned(gpa, id, code, detail);
    }
};

const testing = std.testing;

test "the ring drops the oldest fault and counts it" {
    const gpa = testing.allocator;
    var h: Health = .{};
    defer h.deinit(gpa);
    for (0..plugin.faults_max + 3) |i| try h.fault(gpa, 1, .space, "f{d}", .{i});
    try testing.expectEqual(plugin.faults_max, h.len());
    try testing.expectEqual(@as(u32, 3), h.dropped());
    try testing.expectEqual(@as(u64, plugin.faults_max + 3), h.recorded());
    try testing.expectEqualStrings("f3", h.get(0).detail);
    try testing.expectEqualStrings("f1026", h.last().?.detail);
}

test "rust spellings of strings and lossy bytes" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try abi.debugStrings(&out, gpa, &.{ "rm", "-rf", "/", "a\"b\\\n\x01'" });
    try testing.expectEqualStrings("[\"rm\", \"-rf\", \"/\", \"a\\\"b\\\\\\n\\u{1}'\"]", out.items);
    out.clearRetainingCapacity();
    try abi.appendLossy(gpa, "a\xff\xe0\x80b\xe2\x82\xf0\x9f\x98\x80\xed\xa0\x80", &out);
    try testing.expectEqualStrings(
        "a\u{fffd}\u{fffd}\u{fffd}b\u{fffd}\u{1f600}\u{fffd}\u{fffd}\u{fffd}",
        out.items,
    );
}
