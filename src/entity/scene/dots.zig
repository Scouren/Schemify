//! Junction dots: wire ends and runs, kept up to date per changed wire. Runs on one line (a row, a
//! column, or one diagonal line `dx·y − dy·x = c` per reduced direction) are sorted by their low
//! end with a prefix maximum of their high ends, so "is `p` strictly inside a wire" is a binary
//! search per line through `p`. Maps are only looked up, never iterated for output (the scene's row
//! order never depends on them).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const geometry = @import("geometry.zig");
const lessPt = geometry.lessPt;
const ptLess = geometry.ptLess;

const Pt = [2]i32;
const Run = [2]i32;

/// The runs on one line, sorted, with `reach[k]` the largest high end of `runs[0..k+1]`.
const Runs = struct {
    runs: std.ArrayList(Run) = .empty,
    reach: std.ArrayList(i32) = .empty,

    fn deinit(r: *Runs, gpa: Allocator) void {
        r.runs.deinit(gpa);
        r.reach.deinit(gpa);
    }

    fn insert(r: *Runs, gpa: Allocator, run: Run) !void {
        assert(run[0] <= run[1]);
        const i = std.sort.lowerBound(Run, r.runs.items, run, orderRun);
        assert(i <= r.runs.items.len);
        try r.runs.insert(gpa, i, run);
        r.reach.shrinkRetainingCapacity(i);
        try r.refresh(gpa, i);
    }

    fn remove(r: *Runs, gpa: Allocator, run: Run) !void {
        const i = std.sort.lowerBound(Run, r.runs.items, run, orderRun);
        assert(i < r.runs.items.len); // a drawn run
        assert(std.meta.eql(r.runs.items[i], run));
        _ = r.runs.orderedRemove(i);
        r.reach.shrinkRetainingCapacity(i);
        try r.refresh(gpa, i);
    }

    /// Recomputes `reach[from..]`.
    fn refresh(r: *Runs, gpa: Allocator, from: usize) !void {
        assert(r.reach.items.len == from);
        try r.reach.ensureTotalCapacity(gpa, r.runs.items.len);
        var m: i32 = if (from == 0) std.math.minInt(i32) else r.reach.items[from - 1];
        for (r.runs.items[from..]) |run| {
            m = @max(m, run[1]);
            r.reach.appendAssumeCapacity(m);
        }
        assert(r.reach.items.len == r.runs.items.len);
    }

    /// Whether `x` is strictly inside some run.
    fn covers(r: *const Runs, x: i32) bool {
        const k = std.sort.partitionPoint(Run, r.runs.items, x, lowBelow);
        return k > 0 and r.reach.items[k - 1] > x;
    }
};

fn lowBelow(x: i32, run: Run) bool {
    return run[0] < x;
}

fn orderRun(a: Run, b: Run) std.math.Order {
    if (a[0] != b[0]) return std.math.order(b[0], a[0]).invert();
    return std.math.order(b[1], a[1]).invert();
}

/// A diagonal line: reduced direction `(dx > 0, dy != 0)` and constant `dx·y − dy·x`.
const Diag = struct { dx: i64, dy: i64, c: i128 };

/// Wire ends and runs: where junction dots go.
pub const Wiring = struct {
    /// Wire ends sorted by (x, y), one entry per end.
    xy: std.ArrayList(Pt) = .empty,
    /// The same ends as (y, x), sorted.
    yx: std.ArrayList(Pt) = .empty,
    horiz: std.AutoHashMapUnmanaged(i32, Runs) = .empty,
    vert: std.AutoHashMapUnmanaged(i32, Runs) = .empty,
    diag: std.AutoHashMapUnmanaged(Diag, Runs) = .empty,
    /// Reduced diagonal directions seen.
    dirs: std.ArrayList([2]i64) = .empty,
    /// Centre of each dot drawn → its arc row.
    dots: std.AutoHashMapUnmanaged(Pt, u32) = .empty,

    /// Frees the ends, runs and dots.
    pub fn deinit(w: *Wiring, gpa: Allocator) void {
        assert(w.xy.items.len == w.yx.items.len);
        assert(w.dirs.items.len <= w.diag.count());
        w.dropRuns(gpa);
        w.horiz.deinit(gpa);
        w.vert.deinit(gpa);
        w.diag.deinit(gpa);
        w.xy.deinit(gpa);
        w.yx.deinit(gpa);
        w.dirs.deinit(gpa);
        w.dots.deinit(gpa);
        w.* = undefined;
    }

    /// Empties the wiring, keeping the map and end allocations (the runs are freed).
    pub fn clear(w: *Wiring, gpa: Allocator) void {
        w.dropRuns(gpa);
        w.horiz.clearRetainingCapacity();
        w.vert.clearRetainingCapacity();
        w.diag.clearRetainingCapacity();
        w.dirs.clearRetainingCapacity();
        w.xy.clearRetainingCapacity();
        w.yx.clearRetainingCapacity();
        w.dots.clearRetainingCapacity();
        assert(w.horiz.count() == 0);
        assert(w.xy.items.len == 0);
    }

    /// The wiring of every row of wire table `t` (one sort, not an insert per end).
    pub fn of(w: *Wiring, gpa: Allocator, t: doc.schematic.Wires.Slice) !void {
        w.clear(gpa);
        try w.xy.ensureTotalCapacity(gpa, 2 * t.len);
        for (0..t.len) |i| {
            const p = [4]i32{ t.items(.x1)[i], t.items(.y1)[i], t.items(.x2)[i], t.items(.y2)[i] };
            assert(!lessPt(.{ p[2], p[3] }, .{ p[0], p[1] })); // doc normalizes wire ends
            w.xy.appendSliceAssumeCapacity(&.{ .{ p[0], p[1] }, .{ p[2], p[3] } });
            const line = try w.lineOf(gpa, p);
            try line.runs.runs.append(gpa, line.run);
        }
        inline for (.{ "horiz", "vert", "diag" }) |f| {
            var it = @field(w, f).valueIterator();
            while (it.next()) |r| {
                std.mem.sort(Run, r.runs.items, {}, ptLess);
                r.reach.clearRetainingCapacity();
                try r.refresh(gpa, 0);
            }
        }
        std.mem.sort(Pt, w.xy.items, {}, ptLess);
        try w.yx.resize(gpa, w.xy.items.len);
        for (w.yx.items, w.xy.items) |*o, p| o.* = .{ p[1], p[0] };
        std.mem.sort(Pt, w.yx.items, {}, ptLess);
        assert(w.xy.items.len == 2 * t.len);
    }

    /// Adds wire `p`'s ends and run.
    pub fn add(w: *Wiring, gpa: Allocator, p: [4]i32) !void {
        const before = w.xy.items.len;
        for ([2]Pt{ .{ p[0], p[1] }, .{ p[2], p[3] } }) |q| {
            try insertSorted(gpa, &w.xy, q);
            try insertSorted(gpa, &w.yx, .{ q[1], q[0] });
        }
        const line = try w.lineOf(gpa, p);
        try line.runs.insert(gpa, line.run);
        assert(w.xy.items.len == before + 2);
        assert(w.yx.items.len == w.xy.items.len);
    }

    /// Removes wire `p`'s ends and run.
    pub fn remove(w: *Wiring, gpa: Allocator, p: [4]i32) !void {
        assert(w.xy.items.len >= 2);
        const before = w.xy.items.len;
        for ([2]Pt{ .{ p[0], p[1] }, .{ p[2], p[3] } }) |q| {
            removeSorted(&w.xy, q);
            removeSorted(&w.yx, .{ q[1], q[0] });
        }
        const line = try w.lineOf(gpa, p);
        try line.runs.remove(gpa, line.run);
        assert(w.xy.items.len + 2 == before);
    }

    /// xschem's rule: a dot at a wire end where three or more ends meet, or one touches
    /// another wire's interior.
    pub fn dotAt(w: *const Wiring, p: Pt) bool {
        const n = w.endsAt(p);
        return n >= 3 or (n >= 1 and w.interior(p));
    }

    /// Wire ends strictly inside wire `p`, plus `p`'s own ends: every point whose dot `p`
    /// can change.
    pub fn touched(w: *const Wiring, gpa: Allocator, p: [4]i32, out: *std.ArrayList(Pt)) !void {
        assert(!lessPt(.{ p[2], p[3] }, .{ p[0], p[1] })); // doc normalizes wire ends
        const before = out.items.len;
        defer assert(out.items.len >= before + 2);
        try out.appendSlice(gpa, &.{ .{ p[0], p[1] }, .{ p[2], p[3] } });
        if (p[1] == p[3]) {
            const a = @min(p[0], p[2]);
            const c = @max(p[0], p[2]);
            const i = std.sort.partitionPoint(Pt, w.yx.items, Pt{ p[1], a }, notAbove);
            for (w.yx.items[i..]) |q| {
                if (!lessPt(q, .{ p[1], c })) break;
                try out.append(gpa, .{ q[1], q[0] });
            }
        } else if (p[0] == p[2]) {
            const a = @min(p[1], p[3]);
            const c = @max(p[1], p[3]);
            const i = std.sort.partitionPoint(Pt, w.xy.items, Pt{ p[0], a }, notAbove);
            for (w.xy.items[i..]) |q| {
                if (!lessPt(q, .{ p[0], c })) break;
                try out.append(gpa, q);
            }
        } else {
            const lo = @min(p[0], p[2]);
            const hi = @max(p[0], p[2]);
            const a = std.sort.partitionPoint(Pt, w.xy.items, lo, xBelow);
            const line = diagonalLine(p);
            for (w.xy.items[a..]) |q| {
                if (q[0] > hi) break;
                const on = @as(i128, line.dx) * q[1] - @as(i128, line.dy) * q[0] == line.c;
                if (on and lo < q[0] and q[0] < hi) try out.append(gpa, q);
            }
        }
    }

    fn endsAt(w: *const Wiring, p: Pt) usize {
        const i = std.sort.partitionPoint(Pt, w.xy.items, p, below);
        assert(i <= w.xy.items.len);
        var n: usize = 0;
        for (w.xy.items[i..]) |q| {
            if (!std.meta.eql(q, p)) break;
            n += 1;
        }
        assert(i + n <= w.xy.items.len);
        return n;
    }

    fn interior(w: *const Wiring, p: Pt) bool {
        assert(w.dirs.items.len <= w.diag.count());
        if (w.horiz.getPtr(p[1])) |r| if (r.covers(p[0])) return true;
        if (w.vert.getPtr(p[0])) |r| if (r.covers(p[1])) return true;
        for (w.dirs.items) |d| {
            const c = @as(i128, d[0]) * p[1] - @as(i128, d[1]) * p[0];
            const line: Diag = .{ .dx = d[0], .dy = d[1], .c = c };
            if (w.diag.getPtr(line)) |r| if (r.covers(p[0])) return true;
        }
        return false;
    }

    /// The runs of the line wire `p` lies on (created empty) and `p`'s run on it.
    fn lineOf(w: *Wiring, gpa: Allocator, p: [4]i32) !struct { runs: *Runs, run: Run } {
        const xs = Run{ @min(p[0], p[2]), @max(p[0], p[2]) };
        assert(xs[0] <= xs[1]);
        if (p[1] == p[3]) {
            const g = try w.horiz.getOrPut(gpa, p[1]);
            if (!g.found_existing) g.value_ptr.* = .{};
            return .{ .runs = g.value_ptr, .run = xs };
        }
        if (p[0] == p[2]) {
            const g = try w.vert.getOrPut(gpa, p[0]);
            if (!g.found_existing) g.value_ptr.* = .{};
            return .{ .runs = g.value_ptr, .run = .{ @min(p[1], p[3]), @max(p[1], p[3]) } };
        }
        const line = diagonalLine(p);
        assert(line.dx > 0);
        const g = try w.diag.getOrPut(gpa, line);
        if (!g.found_existing) {
            g.value_ptr.* = .{};
            const dir = [2]i64{ line.dx, line.dy };
            for (w.dirs.items) |d| {
                if (std.meta.eql(d, dir)) break;
            } else try w.dirs.append(gpa, dir);
        }
        return .{ .runs = g.value_ptr, .run = xs };
    }

    fn dropRuns(w: *Wiring, gpa: Allocator) void {
        inline for (.{ "horiz", "vert", "diag" }) |f| {
            var it = @field(w, f).valueIterator();
            while (it.next()) |r| {
                assert(r.reach.items.len == r.runs.items.len);
                r.deinit(gpa);
            }
        }
        assert(w.xy.items.len == w.yx.items.len or w.yx.items.len == 0);
    }
};

/// The reduced direction (`dx > 0`) and line constant of diagonal wire `p`.
fn diagonalLine(p: [4]i32) Diag {
    var dx = @as(i64, p[2]) - p[0];
    var dy = @as(i64, p[3]) - p[1];
    assert(dx != 0);
    assert(dy != 0);
    const g: i64 = @intCast(std.math.gcd(@abs(dx), @abs(dy)));
    dx = @divExact(dx, g);
    dy = @divExact(dy, g);
    if (dx < 0) {
        dx = -dx;
        dy = -dy;
    }
    return .{ .dx = dx, .dy = dy, .c = @as(i128, dx) * p[1] - @as(i128, dy) * p[0] };
}

fn insertSorted(gpa: Allocator, v: *std.ArrayList(Pt), k: Pt) !void {
    const i = std.sort.partitionPoint(Pt, v.items, k, below);
    try v.insert(gpa, i, k);
}

fn removeSorted(v: *std.ArrayList(Pt), k: Pt) void {
    const i = std.sort.partitionPoint(Pt, v.items, k, below);
    assert(i < v.items.len); // a drawn wire end
    assert(std.meta.eql(v.items[i], k));
    _ = v.orderedRemove(i);
}

fn below(k: Pt, q: Pt) bool {
    return lessPt(q, k);
}

fn notAbove(k: Pt, q: Pt) bool {
    return !lessPt(k, q);
}

fn xBelow(x: i32, q: Pt) bool {
    return q[0] < x;
}
