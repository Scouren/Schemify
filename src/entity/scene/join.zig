//! Join and trim: collinear overlapping wires with the same attributes merge into one, and wires
//! are cut where a connection point lies on them (interval cover per line). Ops live in the
//! caller's arena `a`. Allocation failure is the only error.

// tidy: allow-file(allocation-in-loop, missing-reserve) cold edit gestures: op, key and point
// lists grow in the caller's arena by what the selection holds
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const edit = @import("edit.zig");
const wiring = @import("wiring.zig");

const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Op = doc.Op;
const Attr = doc.record.Attr;
const Pt = [2]i32;

/// A wire's line: its reduced direction `(dx, dy)` (coprime, `dx > 0`, or `dx == 0` and
/// `dy > 0`) and the offset `dx·y − dy·x`, equal for every point of the line.
pub const Line = [3]i64;
/// A closed interval of positions along a line.
pub const Span = [2]i64;

/// The greatest common divisor of `|x|` and `|y|`.
pub fn gcd(x: i64, y: i64) i64 {
    var p: i64 = @intCast(@abs(x));
    var q: i64 = @intCast(@abs(y));
    while (q != 0) { // bounded: Euclid takes O(log min) steps
        const t = @rem(p, q);
        p = q;
        q = t;
    }
    assert(p >= 0);
    assert(p == 0 or (@rem(x, p) == 0 and @rem(y, p) == 0));
    return p;
}

/// The line through `p` and `q`. Asserts they differ.
pub fn lineOf(p: Pt, q: Pt) Line {
    const dx0 = @as(i64, q[0]) - p[0];
    const dy0 = @as(i64, q[1]) - p[1];
    const g = gcd(dx0, dy0);
    assert(g > 0);
    var d: [2]i64 = .{ @divExact(dx0, g), @divExact(dy0, g) };
    if (d[0] < 0 or (d[0] == 0 and d[1] < 0)) d = .{ -d[0], -d[1] };
    assert(d[0] > 0 or (d[0] == 0 and d[1] > 0));
    return .{ d[0], d[1], offset(d, p) };
}

/// `dx·y − dy·x`: equal for all points of one line of direction `d`.
pub fn offset(d: [2]i64, p: Pt) i64 {
    return d[0] * p[1] - d[1] * p[0];
}

/// Position of `p` along direction `d`.
pub fn along(d: [2]i64, p: Pt) i64 {
    return d[0] * p[0] + d[1] * p[1];
}

/// Whether `t` lies in one of the sorted, disjoint closed intervals `iv`.
pub fn covered(iv: []const Span, t: i64) bool {
    var i: usize = 0;
    while (i < iv.len and iv[i][0] <= t) i += 1;
    return i > 0 and iv[i - 1][1] >= t;
}

const Group = struct { line: Line, attrs: []const Attr, rows: []u32, merged: []Span };
const Member = struct { line: Line, attrs: []const Attr, row: u32 };

/// Joins and trims wires (xschem "Join/Trim wires"); idempotent, connectivity unchanged.
/// A merged wire carries the attributes of its group's first wire (by row).
pub fn joinTrim(a: Allocator, p: *const Project, h: DocHandle, ids: *edit.Ids) ![]Op {
    const d = p.doc(h) orelse return &.{};
    const anchors = try anchorPoints(a, p, h);
    const groups = try groupsOf(a, d);
    var cuts_on: std.AutoHashMapUnmanaged(Line, std.ArrayList(i64)) = .empty;
    try junctions(a, d, groups, &cuts_on);
    const w = d.wires.slice();
    var ops: std.ArrayList(Op) = .empty;
    for (groups) |g| {
        const dir: [2]i64 = .{ g.line[0], g.line[1] };
        var cuts: std.ArrayList(i64) = .empty;
        if (cuts_on.get(g.line)) |c| try cuts.appendSlice(a, c.items);
        for (g.rows) |r| for (0..2) |k| {
            const e = wiring.end(w, r, @intCast(k));
            if (wiring.contains(anchors, e)) try cuts.append(a, along(dir, e));
        };
        std.mem.sort(i64, cuts.items, {}, std.sort.asc(i64));
        var want: std.ArrayList(Span) = .empty;
        for (g.merged) |iv| {
            var start = iv[0];
            var last: ?i64 = null;
            for (cuts.items) |c| {
                if (c <= iv[0] or c >= iv[1] or last == c) continue;
                last = c;
                try want.append(a, .{ start, c });
                start = c;
            }
            try want.append(a, .{ start, iv[1] });
        }
        assert(want.items.len >= g.merged.len);
        try regroup(a, d, g, want.items, ids, &ops);
    }
    return ops.items;
}

/// Pins, ports and noconns (labels never cut); sorted.
fn anchorPoints(a: Allocator, p: *const Project, h: DocHandle) ![]Pt {
    const d = p.doc(h).?;
    const all = try wiring.fixedPoints(a, p, h, d, &.{});
    const labels = try a.alloc(Pt, d.labels.len);
    for (labels, d.labels.items(.x), d.labels.items(.y)) |*o, x, y| o.* = .{ x, y };
    std.mem.sort(Pt, labels, {}, wiring.ptLess);
    var k: usize = 0;
    for (all) |q| {
        if (wiring.contains(labels, q)) continue;
        all[k] = q;
        k += 1;
    }
    return all[0..k];
}

/// A point so far out that the lattice arithmetic (products of two coordinates) would not fit
/// an i64: its wire is left as it is.
fn far(p: Pt) bool {
    return @max(@abs(p[0]), @abs(p[1])) > 1 << 29;
}

/// Wires grouped by (line, attributes) in key order, with each group's merged intervals.
fn groupsOf(a: Allocator, d: *const doc.Document) ![]Group {
    const w = d.wires.slice();
    var members: std.ArrayList(Member) = try .initCapacity(a, w.len);
    assert(members.capacity >= w.len);
    for (0..w.len) |r| {
        const e0 = wiring.end(w, r, 0);
        const e1 = wiring.end(w, r, 1);
        if (wiring.eql(e0, e1) or far(e0) or far(e1)) continue;
        const rec = try d.record(a, .{ .table = .wires, .row = @intCast(r) });
        var key: std.ArrayList(Attr) = .empty;
        for (rec.attrs) |at| {
            const bus_default = std.mem.eql(u8, at.key, "bus") and
                !(at.values.len > 0 and std.mem.eql(u8, at.values[0], "true"));
            if (!bus_default) try key.append(a, at);
        }
        std.mem.sort(Attr, key.items, {}, attrLess);
        members.appendAssumeCapacity(.{
            .line = lineOf(e0, e1),
            .attrs = key.items,
            .row = @intCast(r),
        });
    }
    std.mem.sort(Member, members.items, {}, memberLess);
    var groups: std.ArrayList(Group) = .empty;
    var i: usize = 0;
    while (i < members.items.len) {
        var j = i + 1;
        while (j < members.items.len and sameGroup(members.items[i], members.items[j])) j += 1;
        const rows = try a.alloc(u32, j - i);
        for (rows, members.items[i..j]) |*r, m| r.* = m.row;
        const g0 = members.items[i];
        try groups.append(
            a,
            .{
                .line = g0.line,
                .attrs = g0.attrs,
                .rows = rows,
                .merged = try merge(a, w, g0.line, rows),
            },
        );
        i = j;
    }
    assert(groups.items.len <= members.items.len);
    return groups.items;
}

/// The sorted, disjoint union of a group's spans.
fn merge(a: Allocator, w: anytype, line: Line, rows: []const u32) ![]Span {
    const iv = try a.alloc(Span, rows.len);
    for (iv, rows) |*s, r| s.* = span(w, line, r);
    std.mem.sort(Span, iv, {}, spanLess);
    var m: std.ArrayList(Span) = try .initCapacity(a, iv.len);
    for (iv) |s| {
        if (m.items.len > 0 and s[0] <= m.items[m.items.len - 1][1]) {
            const last = &m.items[m.items.len - 1];
            last[1] = @max(last[1], s[1]);
        } else m.appendAssumeCapacity(s);
    }
    assert(m.items.len > 0);
    assert(m.items.len <= rows.len);
    return m.items;
}

/// Junctions: wire ends on wires of two or more groups; each line gets their positions.
fn junctions(
    a: Allocator,
    d: *const doc.Document,
    groups: []const Group,
    cuts_on: *std.AutoHashMapUnmanaged(Line, std.ArrayList(i64)),
) !void {
    assert(groups.len == 0 or d.wires.len > 0);
    const w = d.wires.slice();
    var dirs: std.ArrayList([2]i64) = .empty;
    for (groups) |g| try dirs.append(a, .{ g.line[0], g.line[1] });
    std.mem.sort([2]i64, dirs.items, {}, spanLess);
    const pts = try a.alloc(Pt, 2 * w.len);
    for (0..w.len) |r| pts[2 * r ..][0..2].* = .{ wiring.end(w, r, 0), wiring.end(w, r, 1) };
    assert(pts.len == 2 * w.len);
    std.mem.sort(Pt, pts, {}, wiring.ptLess);
    var last_dir: ?[2]i64 = null;
    var lines: std.ArrayList(Line) = .empty;
    for (wiring.dedup(pts)) |q| {
        lines.clearRetainingCapacity();
        var count: usize = 0;
        last_dir = null;
        for (dirs.items) |dir| {
            if (last_dir != null and std.mem.eql(i64, &last_dir.?, &dir)) continue;
            last_dir = dir;
            const l: Line = .{ dir[0], dir[1], offset(dir, q) };
            var on = false;
            for (groups) |g| if (std.mem.eql(i64, &g.line, &l)) {
                on = true;
                count += @intFromBool(covered(g.merged, along(dir, q)));
            };
            if (on) try lines.append(a, l);
        }
        if (count < 2) continue;
        for (lines.items) |l| {
            const gop = try cuts_on.getOrPut(a, l);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, along(.{ l[0], l[1] }, q));
        }
    }
}

/// Deletes the group's wires whose span is not wanted (or repeats one) and inserts the
/// wanted spans no wire has; nothing when the group is already trimmed.
fn regroup(
    a: Allocator,
    d: *const doc.Document,
    g: Group,
    want: []const Span,
    ids: *edit.Ids,
    ops: *std.ArrayList(Op),
) !void {
    assert(g.rows.len > 0);
    assert(want.len >= g.merged.len);
    const w = d.wires.slice();
    const Have = struct { s: Span, row: u32 };
    const have = try a.alloc(Have, g.rows.len);
    for (have, g.rows) |*x, r| x.* = .{ .s = span(w, g.line, r), .row = r };
    std.mem.sort(Have, have, {}, struct {
        fn f(_: void, x: Have, y: Have) bool {
            if (!std.mem.eql(i64, &x.s, &y.s)) return spanLess({}, x.s, y.s);
            return x.row < y.row;
        }
    }.f);
    const same = have.len == want.len and for (have, want) |x, y| {
        if (!std.mem.eql(i64, &x.s, &y)) break false;
    } else true;
    if (same) return;
    const dir: [2]i64 = .{ g.line[0], g.line[1] };
    const p0 = wiring.end(w, g.rows[0], 0);
    const t0 = along(dir, p0);
    const n2 = dir[0] * dir[0] + dir[1] * dir[1];
    const attrs = (try d.record(a, .{ .table = .wires, .row = g.rows[0] })).attrs;
    var kept: std.AutoHashMapUnmanaged(Span, void) = .empty;
    for (have) |x| {
        const wanted = for (want) |y| {
            if (std.mem.eql(i64, &x.s, &y)) break true;
        } else false;
        if (wanted and !kept.contains(x.s)) {
            try kept.put(a, x.s, {});
            continue;
        }
        const id = try w.items(.id)[x.row].dupe(a, &d.strings);
        try ops.append(a, .{ .delete = .{ .kind = .wire, .key = id } });
    }
    for (want) |s| {
        if (kept.contains(s)) continue;
        const id = try ids.draw(d);
        const rec = try edit.wireRec(
            a,
            id.text,
            latticePt(p0, dir, t0, n2, s[0]),
            latticePt(p0, dir, t0, n2, s[1]),
            attrs,
        );
        try ops.append(a, .{ .insert = .{ .rec = rec } });
    }
}

/// Position `t` back to a point: every lattice point of the line is `p0 + k·d`.
fn latticePt(p0: Pt, dir: [2]i64, t0: i64, n2: i64, t: i64) Pt {
    assert(@rem(t - t0, n2) == 0);
    const k = @divExact(t - t0, n2);
    const x = @as(i64, p0[0]) + k * dir[0];
    const y = @as(i64, p0[1]) + k * dir[1];
    return .{ @intCast(x), @intCast(y) }; // on the line between wire ends: fits
}

fn span(w: anytype, line: Line, r: usize) Span {
    const dir: [2]i64 = .{ line[0], line[1] };
    const ta = along(dir, wiring.end(w, r, 0));
    const tb = along(dir, wiring.end(w, r, 1));
    return .{ @min(ta, tb), @max(ta, tb) };
}

fn spanLess(_: void, x: Span, y: Span) bool {
    return x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
}

fn lineOrder(x: Line, y: Line) std.math.Order {
    for (x, y) |p, q| if (p != q) return std.math.order(p, q);
    return .eq;
}

/// The `Vec<(String, Vec<String>)>` order.
fn attrOrder(x: Attr, y: Attr) std.math.Order {
    const k = std.mem.order(u8, x.key, y.key);
    if (k != .eq) return k;
    for (0..@min(x.values.len, y.values.len)) |i| {
        const o = std.mem.order(u8, x.values[i], y.values[i]);
        if (o != .eq) return o;
    }
    return std.math.order(x.values.len, y.values.len);
}

fn attrLess(_: void, x: Attr, y: Attr) bool {
    return attrOrder(x, y) == .lt;
}

fn attrsOrder(x: []const Attr, y: []const Attr) std.math.Order {
    for (0..@min(x.len, y.len)) |i| {
        const o = attrOrder(x[i], y[i]);
        if (o != .eq) return o;
    }
    return std.math.order(x.len, y.len);
}

fn sameGroup(x: Member, y: Member) bool {
    return lineOrder(x.line, y.line) == .eq and attrsOrder(x.attrs, y.attrs) == .eq;
}

fn memberLess(_: void, x: Member, y: Member) bool {
    const l = lineOrder(x.line, y.line);
    if (l != .eq) return l == .lt;
    const o = attrsOrder(x.attrs, y.attrs);
    if (o != .eq) return o == .lt;
    return x.row < y.row;
}

test "lines are canonical both ways and on diagonals; intervals cover" {
    try std.testing.expectEqual(Line{ 1, 0, 0 }, lineOf(.{ 0, 0 }, .{ 10, 0 }));
    try std.testing.expectEqual(Line{ 1, 0, 5 }, lineOf(.{ 10, 5 }, .{ 0, 5 }));
    try std.testing.expectEqual(Line{ 0, 1, 0 }, lineOf(.{ 0, 0 }, .{ 0, -7 }));
    try std.testing.expectEqual(Line{ 0, 1, -3 }, lineOf(.{ 3, 0 }, .{ 3, 9 }));
    try std.testing.expectEqual(Line{ 1, 1, 0 }, lineOf(.{ 0, 0 }, .{ 4, 4 }));
    try std.testing.expectEqual(lineOf(.{ 0, 0 }, .{ 4, 4 }), lineOf(.{ 6, 6 }, .{ 2, 2 }));
    try std.testing.expectEqual(Line{ 3, -2, 0 }, lineOf(.{ 0, 0 }, .{ 6, -4 }));
    try std.testing.expectEqual(@as(i64, 6), gcd(-12, 18));
    const iv = [_]Span{ .{ 0, 10 }, .{ 20, 30 } };
    try std.testing.expect(covered(&iv, 10) and covered(&iv, 20));
    try std.testing.expect(!covered(&iv, 15) and !covered(iv[0..1], -1) and !covered(&.{}, 0));
}
