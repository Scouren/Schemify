//! The selection of every hierarchy level. Module root of `entity/selection`.
//!
//! Table: one row per level slot (the slot is `entity/session`'s level handle), holding a
//! sorted, distinct `ObjKey` list (≤ `KEYS_MAX`) and a sorted, distinct list of partial wire
//! ends. Writes are `select`, `setEnds` and `clear`; `select` reports whether anything
//! changed so the caller sets its rebuild flags. The derived reads (`unselected`, `pivot`,
//! `bbox`) take the scene's columns as plain slices. A stale end (its point is no longer
//! an end of its wire) selects nothing; that is the scene's check. Allocation failure is
//! the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const objkey = @import("objkey.zig");

pub const ObjKey = objkey.ObjKey;
pub const End = objkey.End;
pub const Pt = objkey.Pt;
pub const TableId = objkey.TableId;
/// Clipboard fragments as line-record text.
pub const clip = @import("clip.zig");

/// Keys one level may select (architecture: 2^22 per level).
pub const KEYS_MAX = 1 << 22;

/// The selection of one level.
pub const Level = struct {
    keys: std.ArrayList(ObjKey) = .empty,
    ends: std.ArrayList(End) = .empty,
};

/// The selection table, one row per level slot.
pub const Selection = struct {
    levels: std.ArrayList(Level) = .empty,
    /// Bumped on every change.
    epoch: u32 = 0,

    /// Frees every row.
    pub fn deinit(s: *Selection, gpa: Allocator) void {
        assert(s.levels.items.len <= 1 << 16);
        for (s.levels.items) |*l| {
            l.keys.deinit(gpa);
            l.ends.deinit(gpa);
        }
        s.levels.deinit(gpa);
        s.* = undefined;
    }

    /// The selected keys of level `slot`, sorted and distinct (empty for a slot never set).
    pub fn keys(s: *const Selection, slot: u16) []const ObjKey {
        assert(s.levels.items.len <= 1 << 16);
        if (slot >= s.levels.items.len) return &.{};
        const k = s.levels.items[slot].keys.items;
        assert(k.len <= KEYS_MAX);
        return k;
    }

    /// The partial wire ends of level `slot`, sorted and distinct.
    pub fn ends(s: *const Selection, slot: u16) []const End {
        assert(s.levels.items.len <= 1 << 16);
        if (slot >= s.levels.items.len) return &.{};
        const e = s.levels.items[slot].ends.items;
        assert(e.len <= KEYS_MAX);
        return e;
    }

    /// Replaces level `slot`'s keys with `sel` sorted and deduplicated; returns whether the
    /// selection changed. Asserts at most `KEYS_MAX` keys.
    pub fn select(s: *Selection, gpa: Allocator, slot: u16, sel: []const ObjKey) !bool {
        assert(sel.len <= KEYS_MAX);
        const l = try s.row(gpa, slot);
        var next: std.ArrayList(ObjKey) = .empty;
        errdefer next.deinit(gpa);
        try next.appendSlice(gpa, sel);
        std.mem.sort(ObjKey, next.items, {}, ObjKey.lessThan);
        next.shrinkRetainingCapacity(dedup(ObjKey, next.items));
        const changed = !std.mem.eql(ObjKey, l.keys.items, next.items);
        l.keys.deinit(gpa);
        l.keys = next;
        if (changed) s.epoch +%= 1;
        assert(sorted(l.keys.items));
        return changed;
    }

    /// Replaces level `slot`'s partial ends with the wire rows of `list`, sorted and
    /// deduplicated (other tables have no partial ends).
    pub fn setEnds(s: *Selection, gpa: Allocator, slot: u16, list: []const End) !void {
        assert(list.len <= KEYS_MAX);
        const l = try s.row(gpa, slot);
        l.ends.clearRetainingCapacity();
        for (list) |e| if (e.obj.table() == .wires) try l.ends.append(gpa, e);
        std.mem.sort(End, l.ends.items, {}, End.lessThan);
        var n: usize = 0;
        for (l.ends.items) |e| {
            if (n > 0 and l.ends.items[n - 1].eql(e)) continue;
            l.ends.items[n] = e;
            n += 1;
        }
        l.ends.shrinkRetainingCapacity(n);
        s.epoch +%= 1;
        assert(l.ends.items.len <= list.len);
    }

    /// Empties level `slot` (a level reused for another document, or a `show`); returns
    /// whether a key was dropped.
    pub fn clear(s: *Selection, slot: u16) bool {
        assert(s.levels.items.len <= 1 << 16);
        if (slot >= s.levels.items.len) return false;
        const l = &s.levels.items[slot];
        const dropped = l.keys.items.len > 0;
        l.keys.clearRetainingCapacity();
        l.ends.clearRetainingCapacity();
        s.epoch +%= 1;
        assert(s.keys(slot).len == 0);
        return dropped;
    }

    fn row(s: *Selection, gpa: Allocator, slot: u16) Allocator.Error!*Level {
        assert(s.levels.items.len <= 1 << 16);
        while (s.levels.items.len <= slot) try s.levels.append(gpa, .{});
        assert(slot < s.levels.items.len);
        return &s.levels.items[slot];
    }
};

/// The scene's columns `unselected` reads: each object's key, and the scene's selected-set
/// bitset when it is current (it holds exactly the selection's drawn keys), else null.
pub const SceneView = struct {
    obj_keys: []const ObjKey,
    selected: ?[]const u64 = null,
};

/// The selection `sel` without the scene objects `hits` (an unselect box), into `out`. With
/// a current selected-set: a bitset of the hits and one pass over the objects, O(objects +
/// hits). Otherwise the hit objects' keys are sorted and each selected key is kept unless it
/// is one of them, O((sel + hits) log hits): an undrawn key always stays. `scratch` is the
/// caller's to reset. Asserts every hit is an object.
pub fn unselected(
    out: *std.ArrayList(ObjKey),
    gpa: Allocator,
    scratch: Allocator,
    sel: []const ObjKey,
    hits: []const u32,
    scene: SceneView,
) Allocator.Error!void {
    const n = scene.obj_keys.len;
    const start = out.items.len;
    if (scene.selected) |bits| {
        assert(bits.len == (n + 63) / 64);
        const hit = try scratch.alloc(u64, bits.len);
        @memset(hit, 0);
        for (hits) |o| {
            assert(o < n);
            hit[o / 64] |= @as(u64, 1) << @intCast(o % 64);
        }
        for (bits, hit, 0..) |b, h, w| {
            const keep = b & ~h;
            try out.ensureUnusedCapacity(gpa, @popCount(keep));
            for (0..64) |bit| {
                if ((keep >> @intCast(bit)) & 1 == 0) continue;
                out.appendAssumeCapacity(scene.obj_keys[w * 64 + bit]);
            }
        }
    } else {
        const gone = try scratch.alloc(ObjKey, hits.len);
        for (gone, hits) |*g, o| {
            assert(o < n);
            g.* = scene.obj_keys[o];
        }
        std.mem.sort(ObjKey, gone, {}, ObjKey.lessThan);
        for (sel) |k| {
            const at = std.sort.binarySearch(ObjKey, gone, k, orderKey);
            if (at == null) try out.append(gpa, k);
        }
    }
    assert(out.items.len - start <= sel.len);
}

/// The centroid of `anchors`, each axis snapped to `snap_step`; `fallback` (the snapped
/// pointer) when there are none. The group rotate/flip pivot and the clipboard origin.
pub fn pivot(anchors: []const Pt, snap_step: i32, fallback: Pt) Pt {
    assert(snap_step > 0);
    if (anchors.len == 0) return fallback;
    const n: f64 = @floatFromInt(anchors.len);
    var c: [2]f64 = .{ 0, 0 };
    for (anchors) |p| {
        c[0] += @as(f64, @floatFromInt(p[0])) / n;
        c[1] += @as(f64, @floatFromInt(p[1])) / n;
    }
    const out: Pt = .{ snap(c[0], snap_step), snap(c[1], snap_step) };
    assert(@rem(out[0], snap_step) == 0 or out[0] == std.math.maxInt(i32) or
        out[0] == std.math.minInt(i32));
    return out;
}

/// `v` rounded (half away from zero) to a multiple of `step`, saturated to `i32`, NaN to 0.
pub fn snap(v: f64, step: i32) i32 {
    assert(step > 0);
    const s: f64 = @floatFromInt(step);
    const r = @round(v / s) * s;
    const out = std.math.lossyCast(i32, r);
    assert(!std.math.isNan(v) or out == 0);
    return out;
}

/// The union of `boxes` (`[x0, y0, x1, y1]`, each ordered); null for none.
pub fn bbox(boxes: []const [4]i32) ?[4]i32 {
    if (boxes.len == 0) return null;
    var b = boxes[0];
    for (boxes[1..]) |o| {
        assert(o[0] <= o[2]);
        assert(o[1] <= o[3]);
        b = .{ @min(b[0], o[0]), @min(b[1], o[1]), @max(b[2], o[2]), @max(b[3], o[3]) };
    }
    assert(b[0] <= b[2]);
    assert(b[1] <= b[3]);
    return b;
}

fn orderKey(a: ObjKey, b: ObjKey) std.math.Order {
    assert(@sizeOf(ObjKey) == 8);
    return std.math.order(@backingInt(a), @backingInt(b));
}

fn sorted(k: []const ObjKey) bool {
    assert(k.len <= KEYS_MAX);
    if (k.len < 2) return true;
    for (1..k.len) |i| if (@backingInt(k[i - 1]) >= @backingInt(k[i])) return false;
    return true;
}

fn dedup(comptime T: type, items: []T) usize {
    assert(items.len <= KEYS_MAX);
    var n: usize = 0;
    for (items) |x| {
        if (n > 0 and items[n - 1] == x) continue;
        items[n] = x;
        n += 1;
    }
    assert(n <= items.len);
    return n;
}

test {
    std.testing.refAllDecls(@This());
    _ = objkey;
    _ = clip;
    _ = @import("selection_test.zig");
}
