//! Columns stay in step through appends and kills, a copy is another table, and the delta replay
//! oracle (a consumer reading only the rows a delta names equals a full scan, over 3000 random
//! steps). Also the xorshift generator the canvas tests share.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;

const canvas = @import("canvas.zig");
const log = @import("log.zig");
const row = @import("row.zig");

const CanvasPrims = canvas.CanvasPrims;
const KINDS = log.KINDS;

/// Xorshift64: `next(m)` is the next state mod `m`.
pub const Rng = struct {
    s: u64,

    /// A generator from a non-zero seed.
    pub fn init(seed: u64) Rng {
        assert(seed != 0);
        return .{ .s = seed };
    }

    /// The next state, mod `m` (> 0).
    pub fn next(r: *Rng, m: u64) u64 {
        assert(m > 0);
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s % m;
    }

    /// `next(m)` as an `i32` (m <= 2^31).
    pub fn int(r: *Rng, m: u64) i32 {
        assert(m <= 1 << 31);
        return @intCast(r.next(m));
    }
};

test "appends and kills keep columns in step" {
    const gpa = testing.allocator;
    var t: CanvasPrims = .{};
    defer t.deinit(gpa);
    try t.line(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10, .layer = 1 });
    const s = canvas.LineStyle.new(2, 3);
    try t.rect(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 5, .y1 = 5, .layer = 4, .style = s });
    try t.arc(gpa, .{ .cx = 0, .cy = 0, .r = 7, .start = 0, .sweep = 360_000, .layer = 4 });
    const pts = [_][2]i32{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 0 } };
    try t.poly(gpa, &pts, false, 4, .plain);
    try t.poly(gpa, &pts, true, 4, .plain);
    try t.text(gpa, .{ .x = 3, .y = 4, .size = 100, .layer = 3, .rot = 5 }, "ab");
    try testing.expectEqual(6, t.len());
    try testing.expectEqualSlices(u8, &.{1}, t.texts.labels.items(.rot));
    try testing.expectEqual(3, t.polylines.chains.items(.end)[0]);
    try testing.expectEqual(2, t.texts.labels.items(.end)[0]);
    var before = try t.clone(gpa);
    defer before.deinit(gpa);
    try t.kill(gpa, .arcs, 0);
    try testing.expectEqualSlices(u8, &.{canvas.LAYER_DEAD}, t.arcs.items(.layer));
    try testing.expectEqualSlices(i32, before.arcs.items(.r), t.arcs.items(.r));
    try testing.expectEqual(6, t.len());
}

/// What a consumer keeps of a table: per kind each row's layer, and the label bytes.
const Seen = struct {
    layer: [KINDS]std.ArrayList(u8) = @splat(.empty),
    /// Per label its bytes; labels are 2 bytes in this test.
    text: std.ArrayList([2]u8) = .empty,

    fn deinit(s: *Seen, gpa: Allocator) void {
        for (&s.layer) |*l| l.deinit(gpa);
        s.text.deinit(gpa);
    }

    fn eql(a: *const Seen, b: *const Seen) bool {
        for (a.layer, b.layer) |x, y| if (!std.mem.eql(u8, x.items, y.items)) return false;
        const at = std.mem.sliceAsBytes(a.text.items);
        return std.mem.eql(u8, at, std.mem.sliceAsBytes(b.text.items));
    }
};

fn label(t: *const CanvasPrims, r: usize) [2]u8 {
    const b = canvas.chain(t.texts.labels.items(.end), r);
    assert(b.len() == 2);
    return t.texts.text.items[b.start..][0..2].*;
}

/// The oracle: the whole table read, whatever its log says.
fn scan(gpa: Allocator, t: *const CanvasPrims, out: *Seen) !void {
    for (&out.layer, 0..) |*l, k| {
        l.clearRetainingCapacity();
        try l.appendSlice(gpa, row.layers(t, @fromBackingInt(@intCast(k))));
    }
    out.text.clearRetainingCapacity();
    for (0..t.texts.labels.len) |i| try out.text.append(gpa, label(t, i));
}

/// Brings `seen` up to date from the change since `cursor`, reading only the rows the
/// delta names. Returns whether it had to rebuild.
fn follow(gpa: Allocator, seen: *Seen, cursor: *log.Cursor, t: *const CanvasPrims) !bool {
    const d = t.changesSince(cursor);
    cursor.* = t.cursor();
    if (d == .rebuild) {
        try scan(gpa, t, seen);
        return true;
    }
    for (d.rows.killed) |k| {
        const kind = @backingInt(k.kind);
        // A row appended and then killed is read with the appended ones.
        if (k.row >= seen.layer[kind].items.len) continue;
        seen.layer[kind].items[k.row] = row.layers(t, k.kind)[k.row];
        if (k.kind == .texts) seen.text.items[k.row] = label(t, k.row);
    }
    for (d.rows.appended, 0..) |a, kind| {
        try testing.expectEqual(a.start, seen.layer[kind].items.len);
        for (a.start..a.end) |r| {
            try seen.layer[kind].append(gpa, row.layers(t, @fromBackingInt(@intCast(kind)))[r]);
            if (kind == 5) try seen.text.append(gpa, label(t, r));
        }
    }
    return false;
}

fn step(gpa: Allocator, t: *CanvasPrims, rng: *Rng, epochs: *u64, built: *usize) !void {
    const n = t.len();
    const pick = rng.next(40);
    if (pick == 0) {
        // The producer rebuilds: another table, another epoch.
        t.deinit(gpa);
        t.* = .{};
        for (0..rng.next(6)) |j| {
            const i: i32 = @intCast(j);
            try t.line(gpa, .{ .x0 = i, .y0 = 0, .x1 = i, .y1 = 9, .layer = 1 });
            try t.text(gpa, .{ .x = i, .y = 0, .size = 10, .layer = 3 }, "ab");
        }
        t.stamp(epochs);
        built.* += 1;
    } else if (pick <= 9 and n > 0) {
        const kind: log.Table = @fromBackingInt(@intCast(rng.next(6)));
        const rows = row.len(t, kind);
        if (rows > 0) try t.kill(gpa, kind, @intCast(rng.next(rows)));
    } else if (pick >= 10 and pick <= 13 and t.texts.labels.len > 0) {
        const r: u32 = @intCast(rng.next(t.texts.labels.len));
        const words = [2][]const u8{ "xy", "zw" };
        try t.retext(gpa, r, words[rng.next(2)]);
    } else switch (rng.next(6)) {
        0 => try t.line(gpa, .{ .x0 = 1, .y0 = 2, .x1 = 3, .y1 = 4, .layer = 1 }),
        1 => try t.rect(gpa, .{ .x0 = 1, .y0 = 2, .x1 = 3, .y1 = 4, .layer = 4 }),
        2 => {
            const a: canvas.Arc = .{
                .cx = 1,
                .cy = 2,
                .r = 3,
                .start = 0,
                .sweep = 360_000,
                .layer = 4,
            };
            try t.arc(gpa, a);
        },
        3 => try t.poly(gpa, &.{ .{ 0, 0 }, .{ 1, 1 } }, false, 4, .plain),
        4 => try t.poly(gpa, &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 0 } }, true, 5, .plain),
        else => try t.text(gpa, .{ .x = 1, .y = 2, .size = 10, .layer = 3 }, "ab"),
    }
}

test "a delta replays to the table" {
    const gpa = testing.allocator;
    var rng: Rng = .init(0x2545_f491_4f6c_dd1d);
    var t: CanvasPrims = .{};
    defer t.deinit(gpa);
    var epochs: u64 = 0;
    var built: usize = 1;
    t.stamp(&epochs);
    const every = [3]u64{ 1, 3, 20 };
    var seen: [3]Seen = @splat(.{});
    var cursors: [3]log.Cursor = @splat(.{});
    var rebuilds: [3]usize = @splat(0);
    var want: Seen = .{};
    defer for (&seen) |*s| s.deinit(gpa);
    defer want.deinit(gpa);
    for (0..3000) |_| {
        try step(gpa, &t, &rng, &epochs, &built);
        for (&seen, &cursors, &rebuilds, every) |*s, *c, *r, e| {
            if (rng.next(e) != 0) continue;
            r.* += @intFromBool(try follow(gpa, s, c, &t));
            try scan(gpa, &t, &want);
            try testing.expect(s.eql(&want));
        }
    }
    try testing.expect(built > 20);
    try testing.expectEqual(built, rebuilds[0]);
    try testing.expect(t.changesSince(&cursors[0]).isEmpty());
}

test "a copy is another table" {
    const gpa = testing.allocator;
    var t: CanvasPrims = .{};
    defer t.deinit(gpa);
    var epochs: u64 = 0;
    try t.line(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1, .layer = 1 });
    t.stamp(&epochs);
    var copy = try t.clone(gpa);
    defer copy.deinit(gpa);
    const cursor = t.cursor();
    try testing.expect(copy.eql(&t));
    try testing.expectEqual(1, t.epoch());
    try testing.expectEqual(0, copy.epoch());
    try testing.expect(t.changesSince(&cursor).isEmpty());
    try testing.expect(copy.changesSince(&cursor) == .rebuild);
}

test "a full log keeps the table followable" {
    // The kill log is bounded (KILLS_MAX): a reader older than the dropped half rebuilds.
    const gpa = testing.allocator;
    var t: CanvasPrims = .{};
    defer t.deinit(gpa);
    var epochs: u64 = 0;
    try t.line(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1, .layer = 1 });
    t.stamp(&epochs);
    const old = t.cursor();
    for (0..canvas.KILLS_MAX + 1) |_| try t.kill(gpa, .lines, 0);
    try testing.expect(t.changesSince(&old) == .rebuild);
    try testing.expectEqual(canvas.KILLS_MAX / 2 + 1, t.log.kills.items.len);
}
