//! Digital lanes: one `Run` per stretch of equal pixel columns of a step, busy where a column's
//! samples disagree. Pure: slices in, runs appended to a caller list.
// tidy: hot-file

const std = @import("std");
const assert = std.debug.assert;
const wave = @import("../../entity/wave/wave.zig");
const decimate = @import("decimate.zig");

const Allocator = std.mem.Allocator;
const Scale = wave.Scale;

/// Columns `c0..c1` (counted from the x scale's `p0`) of one value; `busy` when the samples
/// in a column disagree (then `value` is 0).
pub const Run = struct {
    c0: u32,
    c1: u32,
    value: u32,
    busy: bool,

    /// Rust's `Option<u32>` equality of the value.
    pub fn sameValue(a: Run, b: Run) bool {
        assert(!b.busy or b.value == 0);
        assert(!a.busy or a.value == 0);
        return a.busy == b.busy and a.value == b.value;
    }
};

comptime {
    assert(@sizeOf(Run) == 16);
}

/// Appends the digital runs of one sweep step to `out`: per pixel column of `sx`, the value held
/// into it from the sample before plus every sample in it, busy when they disagree; equal
/// neighbours merge, columns before the first or after the last sample are left out. `threshold`
/// thresholds an analog trace; null reads a bus's values. Runs already in `out` are kept and never
/// merged with. Nothing for a non-ascending step. O(visible samples + columns · log(samples per
/// column)).
pub fn logicRuns(
    gpa: Allocator,
    xs: []const f64,
    ys: []const f64,
    threshold: ?f64,
    sx: Scale,
    out: *std.ArrayList(Run),
) !void {
    assert(xs.len == ys.len);
    const cols = decimate.pixelColumns(sx);
    const n = xs.len;
    // ponytail: a non-ascending step (an X-Y sweep) has no time order to hold values in.
    if (n == 0 or xs[0] > xs[n - 1] or !std.math.isFinite(xs[0])) return;
    try out.ensureUnusedCapacity(gpa, cols);
    const before = out.items.len;
    // `i`: the first sample at or after the current column's left edge.
    var i = wave.partitionLess(xs, edge(sx, 0));
    for (0..cols) |c| {
        const j = decimate.gallop(xs, i, n, edge(sx, c + 1));
        const col = ys[i..j];
        // The value held into the column needs a sample before it and one at or after it;
        // without one the column's first sample sets it.
        // Predictable: only the columns before the first sample take the other arms.
        const first = if (i > 0 and i < n) ys[i - 1] else if (col.len > 0) col[0] else {
            i = j;
            continue;
        };
        i = j;
        const v0 = wave.logic(first, threshold);
        // A fold with no early exit: one compare and or per sample, no branch.
        var diff: u32 = 0;
        for (col) |y| diff |= @intFromBool(wave.logic(y, threshold) != v0);
        const busy = diff != 0;
        const value = if (busy) 0 else v0; // a select: predictable
        const c32: u32 = @intCast(c);
        const run: Run = .{ .c0 = c32, .c1 = c32 + 1, .value = value, .busy = busy };
        const items = out.items;
        // Predictable: every column but the first has a run before it.
        const last = if (items.len > before) &items[items.len - 1] else null;
        // Predictable: runs merge for long stretches of equal columns.
        if (last != null and last.?.c1 == c and last.?.sameValue(run)) {
            last.?.c1 = run.c1;
        } else out.appendAssumeCapacity(run);
    }
    assert(out.items.len - before <= cols);
}

fn edge(sx: Scale, c: usize) f64 {
    assert(std.math.isFinite(sx.p0));
    assert(sx.p1 > sx.p0);
    return sx.value(sx.p0 + @as(f32, @floatFromInt(c)));
}
