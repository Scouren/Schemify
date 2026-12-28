//! The names nearest to one that is not there, for an error the model reads: by edit distance,
//! any case.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Names an error lists.
pub const SHOWN = 3;
/// Bytes of a name compared (the rest is ignored).
const LEN_MAX = 64;

/// The indices of the names nearest `want`, nearest first (equal distances in list order).
pub fn find(want: []const u8, names: []const []const u8, buf: *[SHOWN]usize) []const usize {
    var dist: [SHOWN]usize = undefined;
    var n: usize = 0;
    for (names, 0..) |name, i| {
        const d = distance(want, name);
        var k = n;
        while (k > 0 and dist[k - 1] > d) k -= 1;
        if (k == SHOWN) continue;
        n = @min(n + 1, SHOWN);
        var m = n - 1;
        while (m > k) : (m -= 1) {
            dist[m] = dist[m - 1];
            buf[m] = buf[m - 1];
        }
        dist[k] = d;
        buf[k] = i;
    }
    assert(n == @min(names.len, SHOWN));
    return buf[0..n];
}

/// Appends `; nearest: a, b, c` (nothing when `names` is empty).
pub fn append(
    a: Allocator,
    out: *std.ArrayList(u8),
    want: []const u8,
    names: []const []const u8,
) Allocator.Error!void {
    var buf: [SHOWN]usize = undefined;
    for (find(want, names, &buf), 0..) |k, i| {
        try out.print(a, "{s}{s}", .{ if (i == 0) "; nearest: " else ", ", names[k] });
    }
}

/// Edits from `x` to `y` (insert, delete, replace), case ignored.
pub fn distance(x: []const u8, y: []const u8) usize {
    const p = x[0..@min(x.len, LEN_MAX)];
    const q = y[0..@min(y.len, LEN_MAX)];
    var row: [LEN_MAX + 1]usize = undefined;
    for (0..q.len + 1) |j| row[j] = j;
    for (p, 0..) |c, i| {
        var diagonal = row[0];
        row[0] = i + 1;
        for (q, 0..) |e, j| {
            const same = std.ascii.toLower(c) == std.ascii.toLower(e);
            const replace = diagonal + @intFromBool(!same);
            diagonal = row[j + 1];
            row[j + 1] = @min(replace, @min(row[j], diagonal) + 1);
        }
    }
    assert(row[q.len] <= @max(p.len, q.len));
    return row[q.len];
}

test "the nearest names come nearest first" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 1), distance("cros", "cross"));
    try t.expectEqual(@as(usize, 0), distance("V(OUT)", "v(out)"));
    try t.expectEqual(@as(usize, 3), distance("", "abc"));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    try append(arena.allocator(), &out, "oot", &.{ "in", "vdd", "out", "outp", "boot" });
    try t.expectEqualStrings("; nearest: out, boot, outp", out.items);
    out.clearRetainingCapacity();
    try append(arena.allocator(), &out, "x", &.{});
    try t.expectEqualStrings("", out.items);
}
