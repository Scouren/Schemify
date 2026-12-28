//! Ask-tell Nelder-Mead simplex over bounded params: one score in per `tell`, the next candidate
//! out. A state machine because evaluations arrive one at a time; every candidate is clamped into
//! `[lo, hi]`, so the simplex only holds feasible points. All buffers are sized by `init` (n
//! params: (n+1)·n simplex), so `tell` never allocates.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Score of a not-yet-evaluated vertex and of a failed evaluation (sorts worst).
pub const UNEVALUATED: f64 = std.math.floatMax(f64);

const ALPHA: f64 = 1.0; // reflection
const GAMMA: f64 = 2.0; // expansion
const RHO: f64 = 0.5; // contraction
const SIGMA: f64 = 0.5; // shrink

/// Where the machine waits for its next evaluation. `scoring`: rows `next..=n` one tell at
/// a time (the initial simplex from 0, a shrunk one from 1).
const Phase = union(enum) {
    scoring: u32,
    reflecting,
    expanding,
    contracting: bool, // outside
};

/// Rust's `f64::total_cmp` as an integer key (scores are never NaN).
pub fn totalKey(x: f64) i64 {
    const k: i64 = @bitCast(x);
    const flip: i64 = @bitCast(@as(u64, @bitCast(k >> 63)) >> 1);
    return k ^ flip;
}

/// The simplex, its scores and the pending candidate.
pub const NelderMead = struct {
    lo: []f64,
    hi: []f64,
    /// (n+1)·n row-major; rows sorted by score between iterations.
    simplex: []f64,
    scores: []f64,
    phase: Phase = .{ .scoring = 0 },
    /// The point the next `tell` scores.
    candidate: []f64,
    /// The reflected point kept across reflecting → expanding/contracting.
    reflected: []f64,
    reflected_score: f64 = UNEVALUATED,
    /// Scratch: the centroid and the sort's row copy.
    centroid: []f64,
    tmp: []f64,

    /// The initial simplex: the clamped init point plus one vertex per param moved the part
    /// `step` of its range (down when up is clamped, a 1e-9 nudge when the range is degenerate).
    pub fn init(
        gpa: Allocator,
        lo: []const f64,
        hi: []const f64,
        start: []const f64,
        step: f64,
    ) !NelderMead {
        const n = lo.len;
        assert(step > 0);
        assert(step < 1);
        assert(n >= 1);
        assert(hi.len == n);
        assert(start.len == n);
        const buf = try gpa.alloc(f64, bufLen(n));
        var at: usize = 0;
        const take = struct {
            fn f(b: []f64, i: *usize, len: usize) []f64 {
                defer i.* += len;
                return b[i.*..][0..len];
            }
        }.f;
        var nm: NelderMead = .{
            .lo = take(buf, &at, n),
            .hi = take(buf, &at, n),
            .simplex = take(buf, &at, (n + 1) * n),
            .scores = take(buf, &at, n + 1),
            .candidate = take(buf, &at, n),
            .reflected = take(buf, &at, n),
            .centroid = take(buf, &at, n),
            .tmp = take(buf, &at, (n + 1) * n + n + 1),
        };
        assert(at == buf.len);
        @memcpy(nm.lo, lo);
        @memcpy(nm.hi, hi);
        for (nm.candidate, start, lo, hi) |*c, s, l, h| c.* = std.math.clamp(s, l, h);
        for (0..n + 1) |r| @memcpy(nm.simplex[r * n ..][0..n], nm.candidate);
        for (0..n) |i| nm.simplex[(i + 1) * n + i] =
            firstStep(nm.candidate[i], lo[i], hi[i], step);
        @memset(nm.scores, UNEVALUATED);
        return nm;
    }

    /// Frees the buffers.
    pub fn deinit(nm: *NelderMead, gpa: Allocator) void {
        assert(nm.lo.len >= 1);
        const n = nm.lo.len;
        gpa.free(nm.lo.ptr[0..bufLen(n)]);
        nm.* = undefined;
    }

    /// Records the score of the current candidate and computes the next one.
    pub fn tell(nm: *NelderMead, score: f64) void {
        assert(!std.math.isNan(score));
        const n = nm.lo.len;
        switch (nm.phase) {
            .scoring => |next_in| {
                nm.scores[next_in] = score;
                const next = next_in + 1;
                if (next <= n) {
                    @memcpy(nm.candidate, nm.row(next));
                    nm.phase = .{ .scoring = next };
                } else {
                    nm.sort();
                    nm.beginIteration();
                }
            },
            .reflecting => nm.afterReflect(score),
            .expanding => if (score < nm.reflected_score) {
                nm.replaceWorst(nm.candidate, score);
            } else {
                nm.replaceWorst(nm.reflected, nm.reflected_score);
            },
            .contracting => |outside| {
                const accept = if (outside)
                    score <= nm.reflected_score
                else
                    score < nm.scores[n];
                if (accept) return nm.replaceWorst(nm.candidate, score);
                // Shrink toward the best row, then re-score rows 1..=n.
                for (1..n + 1) |i| {
                    for (nm.simplex[i * n ..][0..n], nm.simplex[0..n]) |*x, b|
                        x.* = b + SIGMA * (x.* - b);
                    nm.scores[i] = UNEVALUATED;
                }
                @memcpy(nm.candidate, nm.row(1));
                nm.phase = .{ .scoring = 1 };
            },
        }
        assert(nm.candidate.len == n);
    }

    fn afterReflect(nm: *NelderMead, score: f64) void {
        const n = nm.lo.len;
        assert(nm.phase == .reflecting);
        if (score < nm.scores[0]) {
            @memcpy(nm.reflected, nm.candidate);
            nm.reflected_score = score;
            nm.alongCentroid(nm.reflected, GAMMA);
            nm.phase = .expanding;
        } else if (score < nm.scores[n - 1]) {
            nm.replaceWorst(nm.candidate, score);
        } else {
            @memcpy(nm.reflected, nm.candidate);
            nm.reflected_score = score;
            const outside = score < nm.scores[n];
            nm.alongCentroid(if (outside) nm.reflected else nm.row(n), RHO);
            nm.phase = .{ .contracting = outside };
        }
        assert(nm.phase != .reflecting or nm.scores[0] <= nm.scores[n]);
    }

    fn row(nm: *const NelderMead, i: usize) []f64 {
        const n = nm.lo.len;
        assert(i <= n);
        return nm.simplex[i * n ..][0..n];
    }

    /// candidate = c + k·(t − c) clamped, c the centroid of the best n rows.
    fn alongCentroid(nm: *NelderMead, t: []const f64, k: f64) void {
        const n = nm.lo.len;
        assert(t.len == n);
        @memset(nm.centroid, 0);
        for (0..n) |i| for (nm.centroid, nm.row(i)) |*c, x| {
            c.* += x;
        };
        for (nm.centroid) |*c| c.* /= @floatFromInt(n);
        for (nm.candidate, nm.centroid, t, nm.lo, nm.hi) |*x, c, ti, l, h|
            x.* = std.math.clamp(c + k * (ti - c), l, h);
        assert(nm.candidate[0] >= nm.lo[0]);
        assert(nm.candidate[0] <= nm.hi[0]);
    }

    /// Stable sort of the rows by score, best first.
    fn sort(nm: *NelderMead) void {
        const n = nm.lo.len;
        const rows = (n + 1) * n;
        assert(nm.tmp.len == rows + n + 1);
        var order_buf: [ROWS_MAX]u32 = undefined;
        assert(n + 1 <= order_buf.len);
        const order = order_buf[0 .. n + 1];
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.sort.insertion(u32, order, nm.scores, struct {
            fn lt(s: []f64, a: u32, b: u32) bool {
                return totalKey(s[a]) < totalKey(s[b]);
            }
        }.lt);
        const old_rows = nm.tmp[0..rows];
        const old_scores = nm.tmp[rows..][0 .. n + 1];
        @memcpy(old_rows, nm.simplex);
        @memcpy(old_scores, nm.scores);
        for (order, 0..) |src, dst| {
            @memcpy(nm.simplex[dst * n ..][0..n], old_rows[src * n ..][0..n]);
            nm.scores[dst] = old_scores[src];
        }
        for (1..n + 1) |i| assert(totalKey(nm.scores[i - 1]) <= totalKey(nm.scores[i]));
    }

    fn replaceWorst(nm: *NelderMead, point: []const f64, score: f64) void {
        const n = nm.lo.len;
        assert(point.len == n);
        assert(!std.math.isNan(score));
        @memcpy(nm.row(n), point);
        nm.scores[n] = score;
        nm.sort();
        nm.beginIteration();
    }

    /// Reflects the worst row through the centroid of the rest.
    fn beginIteration(nm: *NelderMead) void {
        const n = nm.lo.len;
        assert(totalKey(nm.scores[0]) <= totalKey(nm.scores[n]));
        nm.alongCentroid(nm.row(n), -ALPHA);
        nm.phase = .reflecting;
        assert(nm.candidate.len == n);
    }
};

/// The first step of a search that starts from a point somebody chose.
pub const FINE: f64 = 0.05;
/// The first step of one over decades, from a first guess.
pub const COARSE: f64 = 0.3;

/// Rows the sort orders at most (params ≤ `TABLE_MAX` vars, plus one).
const ROWS_MAX = 4096 + 1;

/// f64s `init` allocates for n params: bounds, simplex, scores, three points, scratch.
fn bufLen(n: usize) usize {
    assert(n >= 1);
    assert(n < ROWS_MAX);
    return 5 * n + 2 * (n + 1) * n + 2 * (n + 1);
}

/// Vertex `i`'s coordinate `i`: `v` moved the part `part` of its range up, clamped, else down,
/// else a nudge.
fn firstStep(v: f64, lo: f64, hi: f64, part: f64) f64 {
    assert(lo <= hi);
    assert(v >= lo);
    assert(v <= hi);
    const step = part * (hi - lo);
    const up = std.math.clamp(v + step, lo, hi);
    // Clamped to less than half of a step, the wider side tells more.
    if (up != v and (up - v >= step / 2 or part <= FINE)) return up;
    const down = std.math.clamp(v - step, lo, hi);
    if (down != v) return down;
    return v + 1e-9 * (1.0 + @abs(v));
}
