//! Live connectivity's spatial index: nodes ordered by `(x, y)` and `(y, x)`, axis-aligned wires by
//! row and column, diagonal wires in a list, and the point and segment queries the patch's flood
//! runs over them (`connect`'s rules).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const ordset = @import("ordset.zig");
const live = @import("live.zig");
const connect = @import("connect.zig");
const Live = live.Live;
const NO_NAME = names_mod.NONE;
const MIN = std.math.minInt(i32);
const MAX = std.math.maxInt(i32);
const UMAX = std.math.maxInt(u32);

/// The wire whose ends are nodes `first`, `first + 1`: `x1 y1 x2 y2`.
pub fn ends(lv: *const Live, first: u32) [4]i32 {
    assert(lv.kind.items[first] == .wire);
    assert(lv.sub.items[first] == 0);
    const x = lv.x.items;
    const y = lv.y.items;
    return .{ x[first], y[first], x[first + 1], y[first + 1] };
}

/// The ordered set of the axis-aligned wire whose first node is `first` and its key there
/// (a zero-length wire is vertical); null for a diagonal wire.
fn axisSlot(lv: *Live, first: u32) ?struct { set: *ordset.OrdSet, key: u128 } {
    const e = ends(lv, first);
    if (e[0] == e[2]) {
        const key = ordset.pack4(e[0], @min(e[1], e[3]), @max(e[1], e[3]), first);
        return .{ .set = &lv.vw, .key = key };
    }
    if (e[1] == e[3]) {
        const key = ordset.pack4(e[1], @min(e[0], e[2]), @max(e[0], e[2]), first);
        return .{ .set = &lv.hw, .key = key };
    }
    return null;
}

/// Indexes the wire whose first node is `first` (a zero-length wire is vertical).
pub fn indexWire(lv: *Live, gpa: Allocator, first: u32) Allocator.Error!void {
    if (axisSlot(lv, first)) |s| {
        const fresh = try s.set.insert(gpa, s.key);
        assert(fresh);
    } else {
        assert(std.mem.indexOfScalar(u32, lv.dw.items, first) == null);
        try lv.dw.append(gpa, first);
    }
}

/// Takes the wire whose first node is `first` out of the index.
pub fn unindexWire(lv: *Live, gpa: Allocator, first: u32) void {
    if (axisSlot(lv, first)) |s| {
        const held = s.set.remove(gpa, s.key);
        assert(held);
    } else {
        const at = std.mem.indexOfScalar(u32, lv.dw.items, first).?;
        _ = lv.dw.swapRemove(at);
    }
}

/// Indexes node `v` at its point.
pub fn index(lv: *Live, gpa: Allocator, v: u32) Allocator.Error!void {
    const x = lv.x.items[v];
    const y = lv.y.items[v];
    const fresh_x = try lv.by_x.insert(gpa, ordset.pack3(x, y, v));
    const fresh_y = try lv.by_y.insert(gpa, ordset.pack3(y, x, v));
    assert(fresh_x);
    assert(fresh_y);
}

/// Takes node `v` out of the index.
pub fn unindex(lv: *Live, gpa: Allocator, v: u32) void {
    const x = lv.x.items[v];
    const y = lv.y.items[v];
    const held_x = lv.by_x.remove(gpa, ordset.pack3(x, y, v));
    const held_y = lv.by_y.remove(gpa, ordset.pack3(y, x, v));
    assert(held_x);
    assert(held_y);
}

/// Appends every node joined to `v` by one rule of `connect`: the same point, the nodes on the wire
/// `v` ends, alias pins, and the ends of the wires through `v`.
// tidy: allow-fn(allocation-in-loop) query results: their count is known only by walking the
// ordered sets
pub fn neighbors(
    lv: *const Live,
    gpa: Allocator,
    cx: connect.Cx,
    v: u32,
    out: *std.ArrayList(u32),
) Allocator.Error!void {
    assert(v < lv.x.items.len);
    const before = out.items.len;
    const x = lv.x.items[v];
    const y = lv.y.items[v];
    var same = lv.by_x.range(ordset.pack3(x, y, 0), ordset.pack3(x, y, UMAX));
    while (same.next()) |k| {
        const m = ordset.unpack3(k)[2];
        if (m != v) try out.append(gpa, m);
    }
    switch (lv.kind.items[v]) {
        .wire => try onWire(lv, gpa, v - lv.sub.items[v], out),
        .pin => try aliases(lv, gpa, cx, v, out),
        .label, .port, .noconn => {},
    }
    // ponytail: the wires through a point scan their row (column) up to the point; an
    // interval tree if long runs of collinear wires show up in profiles.
    var row = lv.hw.range(ordset.pack4(y, MIN, MIN, 0), ordset.pack4(y, x, MAX, UMAX));
    while (row.next()) |k| {
        const e = ordset.unpack4(k);
        if (e[2] >= x) try out.appendSlice(gpa, &.{ e[3], e[3] + 1 });
    }
    var col = lv.vw.range(ordset.pack4(x, MIN, MIN, 0), ordset.pack4(x, y, MAX, UMAX));
    while (col.next()) |k| {
        const e = ordset.unpack4(k);
        if (e[2] >= y) try out.appendSlice(gpa, &.{ e[3], e[3] + 1 });
    }
    for (lv.dw.items) |w| {
        const e = ends(lv, w);
        if (nets.onSegment(x, y, e[0], e[1], e[2], e[3])) try out.appendSlice(gpa, &.{ w, w + 1 });
    }
    for (out.items[before..]) |m| assert(m < lv.x.items.len);
}

fn aliases(
    lv: *const Live,
    gpa: Allocator,
    cx: connect.Cx,
    v: u32,
    out: *std.ArrayList(u32),
) Allocator.Error!void {
    assert(lv.kind.items[v] == .pin);
    const i = lv.row.items[v];
    const f = cx.iface(i);
    const p = lv.sub.items[v];
    assert(p < f.pin_name.items.len);
    const first = lv.first[live.INSTS].items[i];
    assert(first != live.NONE);
    try out.ensureUnusedCapacity(gpa, f.pin_name.items.len); // at most one per pin
    var k: u32 = 0;
    for (0..f.pin_name.items.len) |q| {
        if (f.pin_inherit.items[q] != NO_NAME) continue;
        defer k += 1;
        if (q == p) continue;
        const joined = f.pin_alias.items[p] == q or f.pin_alias.items[q] == p;
        if (joined) out.appendAssumeCapacity(first + k);
    }
}

/// Appends the nodes lying on the wire whose first node is `first`, its ends included.
// tidy: allow-fn(allocation-in-loop) query results: their count is known only by walking the
// ordered set
fn onWire(
    lv: *const Live,
    gpa: Allocator,
    first: u32,
    out: *std.ArrayList(u32),
) Allocator.Error!void {
    const e = ends(lv, first);
    const before = out.items.len;
    if (e[0] == e[2]) {
        var it = lv.by_x.range(
            ordset.pack3(e[0], @min(e[1], e[3]), 0),
            ordset.pack3(e[0], @max(e[1], e[3]), UMAX),
        );
        while (it.next()) |k| try out.append(gpa, ordset.unpack3(k)[2]);
    } else if (e[1] == e[3]) {
        var it = lv.by_y.range(
            ordset.pack3(e[1], @min(e[0], e[2]), 0),
            ordset.pack3(e[1], @max(e[0], e[2]), UMAX),
        );
        while (it.next()) |k| try out.append(gpa, ordset.unpack3(k)[2]);
    } else {
        // ponytail: as in `connect`, a diagonal wire scans every node in its x-range.
        var it = lv.by_x.range(
            ordset.pack3(@min(e[0], e[2]), MIN, 0),
            ordset.pack3(@max(e[0], e[2]), MAX, UMAX),
        );
        while (it.next()) |k| {
            const p = ordset.unpack3(k);
            if (nets.onSegment(p[0], p[1], e[0], e[1], e[2], e[3])) try out.append(gpa, p[2]);
        }
    }
    assert(std.mem.indexOfScalar(u32, out.items[before..], first) != null);
    assert(std.mem.indexOfScalar(u32, out.items[before..], first + 1) != null);
}
