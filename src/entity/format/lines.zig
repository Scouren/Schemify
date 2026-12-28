//! Verbatim line merge (diff3): base, ours and theirs line blocks -> merged lines as `Pick`s of
//! (side, line index). Owns nothing; the picks go to the caller's list. A conflict (both sides
//! changed one run differently) or a block too large to align returns false and leaves `out`
//! unchanged.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const NONE = @import("document.zig").NONE;

/// Side indices into `[o, a, b]`.
pub const O = 0;
/// Ours.
pub const A = 1;
/// Theirs.
pub const B = 2;

/// One component taken from one side: an attribute or a verbatim line.
pub const Pick = struct {
    /// The attribute or verbatim line index in that side's document (or block).
    index: u32,
    /// `O`, `A` or `B`.
    side: u8,
};

/// Largest LCS table `diff3` aligns (cells = (base + 1) * (side + 1) after the common prefix
/// and suffix): 8 MiB of `u16`.
const ALIGN_CELLS_MAX = 1 << 22;

/// Line-level three-way merge of one verbatim block. Base lines both sides keep at matching
/// positions split the blocks into stable and changed runs; a changed run takes the side
/// that changed it (identically: `a`'s). Appends the merged lines to `out` and returns true,
/// or returns false on a conflict or an oversized block. Symmetric in `a` and `b`.
/// Cost: O(n) plus O(n * m) of the changed middles (bounded by `ALIGN_CELLS_MAX`).
pub fn diff3(
    gpa: Allocator,
    o: []const []const u8,
    a: []const []const u8,
    b: []const []const u8,
    out: *std.ArrayList(Pick),
) Allocator.Error!bool {
    return runs(gpa, o, a, b, out, null);
}

/// `diff3`; with `clash` a run both changed differently is `b`'s and sets it, and only an oversized
/// block is false.
// tidy: allow-fn(allocation-in-loop) appends picks to the caller's list; amortized growth
fn runs(
    gpa: Allocator,
    o: []const []const u8,
    a: []const []const u8,
    b: []const []const u8,
    out: *std.ArrayList(Pick),
    clash: ?*bool,
) Allocator.Error!bool {
    const ma = (try alignLines(gpa, o, a)) orelse return false;
    defer gpa.free(ma);
    const mb = (try alignLines(gpa, o, b)) orelse return false;
    defer gpa.free(mb);
    assert(ma.len == o.len);
    assert(mb.len == o.len);
    const before = out.items.len;
    var lo: usize = 0;
    var la: usize = 0;
    var lb: usize = 0;
    while (true) { // bound: each pass consumes a stable and a changed run, until `sync == null`
        while (lo < o.len and ma[lo] == la and mb[lo] == lb) {
            try out.append(gpa, .{ .side = O, .index = @intCast(lo) });
            lo += 1;
            la += 1;
            lb += 1;
        }
        var sync: ?usize = null;
        for (lo..o.len) |j| if (ma[j] != NONE and mb[j] != NONE) {
            sync = j;
            break;
        };
        const eo, const ea, const eb = if (sync) |j| .{ j, @as(
            usize,
            ma[j],
        ), @as(usize, mb[j]) } else .{ o.len, a.len, b.len };
        assert(eo >= lo);
        assert(ea >= la);
        assert(eb >= lb);
        const side: u8, const from: usize, const to: usize = if (linesEql(a[la..ea], o[lo..eo]))
            .{ B, lb, eb }
        else if (linesEql(b[lb..eb], o[lo..eo]) or linesEql(a[la..ea], b[lb..eb]))
            .{ A, la, ea }
        else if (clash) |c| blk: {
            c.* = true;
            break :blk .{ B, lb, eb };
        } else {
            out.shrinkRetainingCapacity(before);
            return false;
        };
        for (from..to) |i| try out.append(gpa, .{ .side = side, .index = @intCast(i) });
        lo = eo;
        la = ea;
        lb = eb;
        if (sync == null) break;
    }
    assert(lo == o.len);
    assert(la == a.len);
    assert(lb == b.len);
    return true;
}

/// A merged block, and whether both sides changed some of the same lines differently.
pub const Merged = struct { lines: [][]const u8, clash: bool };

/// The lines of `o` with the changes of both `a` and `b`, in `arena`, `b`'s where they clash; null
/// when the block is too large to align.
pub fn merge(
    arena: Allocator,
    o: []const []const u8,
    a: []const []const u8,
    b: []const []const u8,
) Allocator.Error!?Merged {
    var picks: std.ArrayList(Pick) = .empty;
    var clash = false;
    if (!try runs(arena, o, a, b, &picks, &clash)) return null;
    const sides = [_][]const []const u8{ o, a, b };
    const out = try arena.alloc([]const u8, picks.items.len);
    for (out, picks.items) |*l, p| l.* = sides[p.side][p.index];
    assert(out.len <= o.len + a.len + b.len);
    return .{ .lines = out, .clash = clash };
}

fn linesEql(x: []const []const u8, y: []const []const u8) bool {
    assert(x.len < NONE);
    assert(y.len < NONE);
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

/// Aligns `x` to `o`: for each line of `o`, the index of the line of `x` it matches in one
/// longest common subsequence, or `NONE` (caller frees). Matches strictly increase. Null when
/// the middle exceeds `ALIGN_CELLS_MAX` cells.
// ponytail: O(n*m) table over the changed middle; Myers' O(ND) if large scattered edits matter.
pub fn alignLines(
    gpa: Allocator,
    o: []const []const u8,
    x: []const []const u8,
) Allocator.Error!?[]u32 {
    var prefix: usize = 0;
    while (prefix < @min(o.len, x.len) and std.mem.eql(u8, o[prefix], x[prefix])) prefix += 1;
    const rest = @min(o.len, x.len) - prefix;
    var suffix: usize = 0;
    while (suffix < rest and std.mem.eql(
        u8,
        o[o.len - 1 - suffix],
        x[x.len - 1 - suffix],
    )) suffix += 1;
    const mo = o[prefix .. o.len - suffix];
    const mx = x[prefix .. x.len - suffix];
    const n = mo.len;
    const m = mx.len;
    assert(prefix + suffix <= @min(o.len, x.len));
    if ((n + 1) * (m + 1) > ALIGN_CELLS_MAX) return null;
    assert(@min(n, m) < 1 << 11);
    const w = m + 1;
    const lcs = try gpa.alloc(u16, (n + 1) * w);
    defer gpa.free(lcs);
    @memset(lcs, 0);
    var i = n;
    while (i > 0) {
        i -= 1;
        var j = m;
        while (j > 0) {
            j -= 1;
            lcs[i * w + j] = if (std.mem.eql(u8, mo[i], mx[j]))
                lcs[(i + 1) * w + j + 1] + 1
            else
                @max(lcs[(i + 1) * w + j], lcs[i * w + j + 1]);
        }
    }
    const out = try gpa.alloc(u32, o.len);
    @memset(out, NONE);
    for (out[0..prefix], 0..) |*slot, k| slot.* = @intCast(k);
    i = 0;
    var j: usize = 0;
    while (i < n and j < m) {
        if (std.mem.eql(u8, mo[i], mx[j])) {
            out[prefix + i] = @intCast(prefix + j);
            i += 1;
            j += 1;
        } else if (lcs[(i + 1) * w + j] >= lcs[i * w + j + 1]) {
            i += 1;
        } else {
            j += 1;
        }
    }
    for (0..suffix) |k| out[o.len - suffix + k] = @intCast(x.len - suffix + k);
    var last: ?u32 = null;
    for (out) |v| if (v != NONE) {
        if (last) |l| assert(l < v);
        last = v;
    };
    return out;
}

test "diff3 takes the changed side and conflicts on a double change" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Pick) = .empty;
    defer out.deinit(gpa);
    const o = [_][]const u8{ ".op", "* keep", ".end" };
    const a = [_][]const u8{ ".tran", "* keep", ".end" };
    const b = [_][]const u8{ ".op", "* keep", ".endc" };
    try std.testing.expect(try diff3(gpa, &o, &a, &b, &out));
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqual(Pick{ .side = A, .index = 0 }, out.items[0]);
    try std.testing.expectEqual(Pick{ .side = O, .index = 1 }, out.items[1]);
    try std.testing.expectEqual(Pick{ .side = B, .index = 2 }, out.items[2]);
    out.clearRetainingCapacity();
    const c = [_][]const u8{ ".op", "* mine", ".end" };
    const d = [_][]const u8{ ".op", "* yours", ".end" };
    try std.testing.expect(!try diff3(gpa, &o, &c, &d, &out));
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}
