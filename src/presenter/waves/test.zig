//! The cache key, `gallop` against a partition point, dense decimation equal to naive bucketing and
//! to the scalar kernel, the sparse path's edge neighbours, `logicRuns` against a naive per-column
//! oracle (256 cases), threshold metamorphic relations (256 cases), and busy columns and gaps.
// tidy: allow-file(allocation-in-loop) test data generation, sized per case

const std = @import("std");
const expr = @import("../../entity/expr/expr.zig");
const wave = @import("../../entity/wave/wave.zig");
const decimate = @import("decimate.zig");
const lanes = @import("lanes.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Scale = wave.Scale;
const Vertex = decimate.Vertex;
const Run = lanes.Run;

const Rng = struct {
    s: u64,
    fn next(r: *Rng) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s;
    }
    fn below(r: *Rng, n: usize) usize {
        return @intCast(r.next() % n);
    }
    fn int(r: *Rng, lo: i32, hi: i32) i32 {
        return lo + @as(i32, @intCast(r.below(@intCast(hi - lo))));
    }
    fn float(r: *Rng, lo: f64, hi: f64) f64 {
        return lo + (hi - lo) * (@as(f64, @floatFromInt(r.next() >> 11)) / 9007199254740992.0);
    }
    /// In [-1, 1).
    fn unit(r: *Rng) f64 {
        return @as(f64, @floatFromInt(r.next() >> 11)) / @as(
            f64,
            @floatFromInt(@as(u64, 1) << 52),
        ) - 1.0;
    }
};

fn direct(xs: []const f64, ys: []const f64, sx: Scale, sy: Scale) !std.ArrayList(Vertex) {
    var out: std.ArrayList(Vertex) = .empty;
    try decimate.decimate(gpa, xs, ys, .{ .x = sx, .y = sy }, &out);
    return out;
}

fn expectCache(
    c: *decimate.DecimateCache,
    epoch: u32,
    xs: []const f64,
    ys: []const f64,
    sc: decimate.Scales,
    want_ys: []const f64,
) !void {
    var want = try direct(xs, want_ys, sc.x, sc.y);
    defer want.deinit(gpa);
    try testing.expectEqualSlices(Vertex, want.items, try c.get(gpa, epoch, xs, ys, sc));
}

test "cache answers until its key moves" {
    var xs: [10_000]f64 = undefined;
    var ys: [10_000]f64 = undefined;
    for (&xs, &ys, 0..) |*x, *y, i| {
        x.* = @floatFromInt(i);
        y.* = expr.libm.sin(x.* * 0.01);
    }
    const flat: [10_000]f64 = @splat(0);
    const sx = Scale.init(0, 9999, .linear, 0, 100);
    const sy = Scale.init(-1, 1, .linear, 50, 0);
    var c: decimate.DecimateCache = .{};
    defer c.deinit(gpa);
    try expectCache(&c, 1, &xs, &ys, .{ .x = sx, .y = sy }, &ys);
    try expectCache(&c, 1, &xs, &flat, .{ .x = sx, .y = sy }, &ys); // same key: what it holds
    try expectCache(&c, 2, &xs, &flat, .{ .x = sx, .y = sy }, &flat);
    const zoomed = Scale.init(10, 20, .linear, 0, 100);
    try expectCache(&c, 2, &xs, &flat, .{ .x = zoomed, .y = sy }, &flat);
    try expectCache(&c, 2, xs[0..5], flat[0..5], .{ .x = zoomed, .y = sy }, flat[0..5]);
}

test "gallop finds the boundary" {
    var xs: [100]f64 = undefined;
    for (&xs, 0..) |*x, i| x.* = @floatFromInt(i);
    for ([_]usize{ 0, 3, 50, 99, 100 }) |from| {
        for ([_]f64{ -1, 0, 0.5, 7, 64, 99.5, 1e9 }) |e| {
            try testing.expectEqual(
                from + wave.partitionLess(xs[from..], e),
                decimate.gallop(&xs, from, 100, e),
            );
        }
    }
}

/// Naive oracle: bucket every sample by its pixel column, then min/max per bucket.
fn naiveColumns(xs: []const f64, ys: []const f64, sx: Scale, out: []expr.MinMax) void {
    @memset(out, expr.MinMax.empty);
    const lo = sx.value(sx.p0);
    const hi = sx.value(sx.p1);
    for (xs, ys) |x, y| {
        if (x < lo or x > hi) continue;
        var c: usize = 0;
        while (c + 1 < out.len and x >= sx.value(sx.p0 + @as(f32, @floatFromInt(c + 1)))) c += 1;
        out[c] = .{ .min = @min(out[c].min, y), .max = @max(out[c].max, y) };
    }
}

test "dense decimation equals naive bucketing and the scalar kernel" {
    var r: Rng = .{ .s = 7 };
    const n = 50_000;
    const xs = try gpa.alloc(f64, n);
    defer gpa.free(xs);
    const ys = try gpa.alloc(f64, n);
    defer gpa.free(ys);
    for (xs, ys, 0..) |*x, *y, i| {
        x.* = @as(f64, @floatFromInt(i)) * 1e-6;
        y.* = r.unit();
    }
    for ([_]struct { wave.AxisScale, f64 }{ .{ .linear, 0 }, .{ .log, 1e-4 } }) |c| {
        const sx = Scale.init(0.0123 + c[1], 0.0377, c[0], 10, 310);
        const sy = Scale.init(-1, 1, .linear, 200, 0);
        var pts = try direct(xs, ys, sx, sy);
        defer pts.deinit(gpa);
        var want: [300]expr.MinMax = undefined;
        naiveColumns(xs, ys, sx, &want);
        const inner = pts.items[1 .. pts.items.len - 1];
        try testing.expectEqual(@as(usize, 600), inner.len);
        for (0..300) |k| {
            const a = @min(inner[2 * k][1], inner[2 * k + 1][1]);
            const b = @max(inner[2 * k][1], inner[2 * k + 1][1]);
            try testing.expectEqual(sy.px(want[k].max), a);
            try testing.expectEqual(sy.px(want[k].min), b);
            try testing.expectEqual(10.0 + @as(f32, @floatFromInt(k)) + 0.5, inner[2 * k][0]);
        }
        var scalar: std.ArrayList(Vertex) = .empty;
        defer scalar.deinit(gpa);
        try decimate.decimateWith(expr.minmaxScalar, gpa, xs, ys, .{ .x = sx, .y = sy }, &scalar);
        try testing.expectEqualSlices(Vertex, pts.items, scalar.items);
    }
}

test "sparse view draws every sample plus edge neighbours" {
    const sx = Scale.init(1.5, 2.5, .linear, 0, 100);
    const sy = Scale.init(0, 1, .linear, 100, 0);
    var pts = try direct(&.{ 0, 1, 2, 3, 4 }, &.{ 0, 1, 0, 1, 0 }, sx, sy);
    defer pts.deinit(gpa);
    try testing.expectEqualSlices(Vertex, &.{ .{ -50, 0 }, .{ 50, 100 }, .{ 150, 0 } }, pts.items);
    pts.clearRetainingCapacity();
    try decimate.decimate(gpa, &.{}, &.{}, .{ .x = sx, .y = sy }, &pts);
    try decimate.decimate(gpa, &.{ 2, 1 }, &.{ std.math.nan(f64), 1 }, .{ .x = sx, .y = sy }, &pts);
    try testing.expectEqualSlices(Vertex, &.{.{ -50, 0 }}, pts.items);
}

// ---- logic_runs ----

/// Naive oracle of `logicRuns`: every column scans every sample.
fn naiveRuns(
    xs: []const f64,
    ys: []const f64,
    thr: ?f64,
    sx: Scale,
    out: *std.ArrayList(Run),
) !void {
    const cols = decimate.pixelColumns(sx);
    for (0..cols) |c| {
        const e0 = sx.value(sx.p0 + @as(f32, @floatFromInt(c)));
        const e1 = sx.value(sx.p0 + @as(f32, @floatFromInt(c + 1)));
        var vals: std.ArrayList(u32) = .empty;
        defer vals.deinit(gpa);
        var later = false;
        for (xs) |x| later = later or x >= e0;
        var k = xs.len;
        while (k > 0 and !(xs[k - 1] < e0)) k -= 1;
        if (k > 0 and later) try vals.append(gpa, wave.logic(ys[k - 1], thr));
        for (xs, ys) |x, y| if (x >= e0 and x < e1) try vals.append(gpa, wave.logic(y, thr));
        if (vals.items.len == 0) continue;
        const v0 = vals.items[0];
        var busy = false;
        for (vals.items) |v| busy = busy or v != v0;
        const run: Run = .{ .c0 = @intCast(c), .c1 = @intCast(
            c + 1,
        ), .value = if (busy) 0 else v0, .busy = busy };
        const last = if (out.items.len > 0) &out.items[out.items.len - 1] else null;
        if (last != null and last.?.c1 == c and last.?.sameValue(
            run,
        )) last.?.c1 = run.c1 else try out.append(
            gpa,
            run,
        );
    }
}

/// Ascending samples on a 1/64 grid (repeats allowed), values on the grid: scaling by
/// powers of two and offsets on the grid are exact; thresholds on the half grid never hit.
fn lane(r: *Rng, x: *std.ArrayList(f64), y: *std.ArrayList(f64)) !void {
    var t: f64 = 0;
    for (0..1 + r.below(299)) |_| {
        t += @as(f64, @floatFromInt(r.below(5))) / 64.0;
        try x.append(gpa, t);
        try y.append(gpa, @as(f64, @floatFromInt(r.int(-64, 64))) / 64.0);
    }
}

fn scaleOver(x: []const f64, from: f64, to: f64, px: f32) Scale {
    const lo = x[0];
    const hi = @max(x[x.len - 1], x[0] + 1.0);
    return Scale.init(lo + from * (hi - lo), lo + to * (hi - lo), .linear, 3, 3 + px);
}

test "logicRuns equal the naive oracle (256 cases)" {
    var r: Rng = .{ .s = 0x1a9e };
    for (0..256) |_| {
        var x: std.ArrayList(f64) = .empty;
        defer x.deinit(gpa);
        var y: std.ArrayList(f64) = .empty;
        defer y.deinit(gpa);
        try lane(&r, &x, &y);
        const sx = scaleOver(
            x.items,
            r.float(-0.2, 0.5),
            r.float(0.6, 1.3),
            @floatCast(r.float(1, 400)),
        );
        const bus = r.next() & 1 == 1;
        const t: ?f64 = if (bus) null else @as(
            f64,
            @floatFromInt(r.int(-64, 64)),
        ) / 64.0 + 1.0 / 128.0;
        if (bus) for (y.items) |*v| {
            v.* = @floor(@abs(v.* * 64.0));
        };
        var got: std.ArrayList(Run) = .empty;
        defer got.deinit(gpa);
        try got.append(gpa, .{ .c0 = 9, .c1 = 9, .value = 0, .busy = true }); // kept, never merged
        try lanes.logicRuns(gpa, x.items, y.items, t, sx, &got);
        var want: std.ArrayList(Run) = .empty;
        defer want.deinit(gpa);
        try naiveRuns(x.items, y.items, t, sx, &want);
        try testing.expectEqualSlices(Run, want.items, got.items[1..]);
        for (2..@max(2, got.items.len)) |k| try testing.expect(
            got.items[k - 1].c1 <= got.items[k].c0,
        );
    }
}

fn runsOf(x: []const f64, y: []const f64, t: f64, sx: Scale) !std.ArrayList(Run) {
    var out: std.ArrayList(Run) = .empty;
    try lanes.logicRuns(gpa, x, y, t, sx, &out);
    return out;
}

test "thresholding is invariant under shared scaling and offset (256 cases)" {
    var r: Rng = .{ .s = 0x7e5 };
    for (0..256) |_| {
        var x: std.ArrayList(f64) = .empty;
        defer x.deinit(gpa);
        var y: std.ArrayList(f64) = .empty;
        defer y.deinit(gpa);
        try lane(&r, &x, &y);
        const t = @as(f64, @floatFromInt(r.int(-64, 64))) / 64.0 + 1.0 / 128.0;
        const gs = [_]f64{ 0.25, 0.5, 2.0, 1024.0 };
        const g = gs[r.below(4)];
        const c = @as(f64, @floatFromInt(r.int(-64, 64))) / 64.0;
        const sx = scaleOver(x.items, 0, 1, @floatCast(r.float(1, 300)));
        var base = try runsOf(x.items, y.items, t, sx);
        defer base.deinit(gpa);
        const z = try gpa.alloc(f64, y.items.len);
        defer gpa.free(z);
        for (z, y.items) |*o, v| o.* = v * g;
        var scaled = try runsOf(x.items, z, t * g, sx);
        defer scaled.deinit(gpa);
        try testing.expectEqualSlices(Run, base.items, scaled.items);
        for (z, y.items) |*o, v| o.* = v + c;
        var shifted = try runsOf(x.items, z, t + c, sx);
        defer shifted.deinit(gpa);
        try testing.expectEqualSlices(Run, base.items, shifted.items);
        for (z, y.items) |*o, v| o.* = -v;
        var neg = try runsOf(x.items, z, -t, sx);
        defer neg.deinit(gpa);
        for (base.items) |*b| if (!b.busy) {
            b.value = 1 - b.value;
        };
        try testing.expectEqualSlices(Run, base.items, neg.items);
    }
}

test "busy columns and gaps" {
    var x: [1000]f64 = undefined;
    var y: [1000]f64 = undefined;
    for (&x, &y, 0..) |*a, *b, k| {
        a.* = @as(f64, @floatFromInt(k)) * 1e-3;
        b.* = @floatFromInt(k % 2);
    }
    const sx = Scale.init(0, 2, .linear, 0, 20);
    var runs = try runsOf(&x, &y, 0.5, sx);
    defer runs.deinit(gpa);
    try testing.expectEqualSlices(
        Run,
        &.{.{ .c0 = 0, .c1 = 10, .value = 0, .busy = true }},
        runs.items,
    );
    var level: std.ArrayList(Run) = .empty;
    defer level.deinit(gpa);
    try lanes.logicRuns(gpa, &.{ 0, 1 }, &.{ 3, 3 }, null, sx, &level);
    try testing.expectEqualSlices(
        Run,
        &.{.{ .c0 = 0, .c1 = 11, .value = 3, .busy = false }},
        level.items,
    );
    var one = try runsOf(&.{0.5}, &.{1}, 0.5, sx);
    defer one.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), one.items.len);
    try lanes.logicRuns(gpa, &.{ 1, 0.5 }, &.{ 1, 1 }, 0.5, sx, &one);
    try testing.expectEqual(@as(usize, 1), one.items.len);
}

// ---- goldens (tests/fixtures/wave/golden/decimate.txt) ----

const data = [_][]const u8{
    "dc_param.hspice.sw0",
    "dc_step.ascii.raw",
    "dc_step.bin.raw",
    "dc_step.hspice.sw0",
    "dc_step.xyce.ascii.raw",
    "dc_step.xyce.bin.raw",
    "rc_tran.ascii.raw",
    "rc_tran.bin.raw",
    "rc_tran.hspice.tr0",
    "rc_tran.xyce.ascii.raw",
    "rc_tran.xyce.bin.raw",
    "rlc_ac.ascii.raw",
    "rlc_ac.bin.raw",
    "rlc_ac.hspice.ac0",
    "rlc_ac.xyce.ascii.raw",
    "rlc_ac.xyce.bin.raw",
};

fn read(name: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/wave/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 << 20));
}

fn fnv(h0: u64, b: []const u8) u64 {
    var h = h0;
    for (b) |x| {
        h ^= x;
        h *%= 0x100000001b3;
    }
    return h;
}

fn finiteMinMax(x: []const f64) [3]f64 {
    var lo = std.math.inf(f64);
    var hi = -std.math.inf(f64);
    var pos = std.math.inf(f64);
    for (x) |v| if (std.math.isFinite(v)) {
        lo = @min(lo, v);
        hi = @max(hi, v);
        if (v > 0) pos = @min(pos, v);
    };
    return .{ lo, hi, pos };
}

fn hashVertices(v: []const Vertex) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (v) |p| for (p) |c| {
        h = fnv(h, std.mem.asBytes(&std.mem.nativeToLittle(u32, @bitCast(c))));
    };
    return h;
}

fn hashRuns(v: []const Run) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (v) |r| {
        h = fnv(h, std.mem.asBytes(&std.mem.nativeToLittle(u32, r.c0)));
        h = fnv(h, std.mem.asBytes(&std.mem.nativeToLittle(u32, r.c1)));
        h = fnv(h, &.{@intFromBool(r.busy)});
        h = fnv(h, std.mem.asBytes(&std.mem.nativeToLittle(u32, r.value)));
    }
    return h;
}

test "decimate and logicRuns over every fixture column match the golden" {
    const golden = try read("golden/decimate.txt");
    defer gpa.free(golden);
    var lines = std.mem.splitScalar(u8, golden, '\n');
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pts: std.ArrayList(Vertex) = .empty;
    defer pts.deinit(gpa);
    var runs: std.ArrayList(Run) = .empty;
    defer runs.deinit(gpa);
    var n_lines: usize = 0;
    for (data) |f| {
        const bytes = try read(f);
        defer gpa.free(bytes);
        var d: wave.Diag = .init(arena.allocator());
        var plots = try wave.parseRaw(gpa, bytes, &d);
        defer wave.freePlots(gpa, &plots);
        for (plots.items, 0..) |*p, k| {
            const sc = p.scale();
            const m = finiteMinMax(sc);
            var sxs: [3]struct { u8, f64, f64, wave.AxisScale } = undefined;
            var ns: usize = 0;
            if (m[0] < m[1]) {
                const w = m[1] - m[0];
                sxs[0] = .{ 0, m[0], m[1], .linear };
                sxs[1] = .{ 1, m[0] + 0.35 * w, m[0] + 0.65 * w, .linear };
                ns = 2;
            }
            if (m[2] < m[1]) {
                sxs[ns] = .{ 2, m[2], m[1], .log };
                ns += 1;
            }
            for (1..p.vars.len) |v| for (p.steps, 0..) |st, si| {
                const xs = sc[st.start..st.end];
                const ys = p.col(v)[st.start..st.end];
                const ym = finiteMinMax(ys);
                if (!(ym[0] < ym[1])) continue;
                const sy = Scale.init(ym[0], ym[1], .linear, 400, 0);
                for (sxs[0..ns]) |s| for ([_]f32{ 37, 300, 1000 }) |width| {
                    const sx = Scale.init(s[1], s[2], s[3], 10, 10 + width);
                    pts.clearRetainingCapacity();
                    runs.clearRetainingCapacity();
                    try decimate.decimate(gpa, xs, ys, .{ .x = sx, .y = sy }, &pts);
                    try lanes.logicRuns(gpa, xs, ys, (ym[0] + ym[1]) * 0.5, sx, &runs);
                    var b: [256]u8 = undefined;
                    const fmt = "{s} {d} {d} {d} {d} {d} {d} {x:0>16} {d} {x:0>16}";
                    const got = try std.fmt.bufPrint(&b, fmt, .{
                        f,
                        k,
                        v,
                        si,
                        s[0],
                        width,
                        pts.items.len,
                        hashVertices(pts.items),
                        runs.items.len,
                        hashRuns(runs.items),
                    });
                    const want = lines.next() orelse return error.TestUnexpectedResult;
                    if (!std.mem.eql(u8, want, got)) {
                        std.debug.print("want: {s}\ngot:  {s}\n", .{ want, got });
                        return error.TestExpectedEqual;
                    }
                    n_lines += 1;
                };
            };
        }
    }
    try testing.expectEqual(@as(usize, 990), n_lines);
}
