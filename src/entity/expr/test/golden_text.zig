//! text.float against Rust 1.95's formatter (golden/float.bin): `{}`, `{:e}`, `{:.Ne}` at 12
//! precisions and `{:.N}` at 8, over ~10^6 finite values, compared as FNV-1a hashes of 1000-value
//! chunks.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const text = @import("../../text/text.zig");
const inputs = @import("inputs.zig");

const float = text.float;
const exp_precisions = [_]usize{ 0, 1, 2, 3, 4, 6, 9, 12, 16, 17, 24, 40 };
const fixed_precisions = [_]usize{ 0, 1, 2, 3, 6, 10, 17, 30 };

/// The text of kind `k` for `x` (0 Display, 1 LowerExp, then the exact precisions).
fn render(buf: []u8, k: usize, x: f64) []const u8 {
    if (k == 0) return float.formatDisplay(buf[0..float.display_max], x);
    if (k == 1) return float.formatLowerExp(buf[0..float.lower_exp_max], x);
    if (k < 2 + exp_precisions.len) return float.formatExp(buf, x, exp_precisions[k - 2]);
    return float.formatFixed(buf, x, fixed_precisions[k - 2 - exp_precisions.len]);
}

/// Every chunk is compared in the release modes, one in this many in Debug.
const STRIDE = if (builtin.mode == .debug) 37 else 1;

/// Compares chunk hashes of `n` texts of one kind; `textOf(i)` renders text i.
pub fn expectChunks(r: *inputs.Reader, n: usize, ctx: anytype, kind: []const u8) !void {
    const chunks = r.u32_();
    try std.testing.expectEqual((n + 999) / 1000, chunks);
    var buf: [1024]u8 = undefined;
    for (0..chunks) |c| {
        const want = r.u64_();
        if (c % STRIDE != 0) continue;
        var h = inputs.fnv0;
        const first = c * 1000;
        const end = @min(n, first + 1000);
        for (first..end) |i| {
            h = inputs.fnv(h, ctx.text(&buf, i));
            h = inputs.fnv(h, "\n");
        }
        if (h != want) return report(ctx, kind, c, first, end);
    }
}

/// Prints one failing chunk's texts (to diff against the oracle's dump) and fails.
// tidy: allow-fn(print-in-loop) a failure report of one chunk, then the test fails
fn report(ctx: anytype, kind: []const u8, chunk: usize, first: usize, end: usize) error{
    TestExpectedEqual,
} {
    assert(first < end);
    var buf: [1024]u8 = undefined;
    for (first..end) |j| std.debug.print("{s} {d}: {s}\n", .{ kind, j, ctx.text(&buf, j) });
    std.debug.print("{s}: chunk {d} differs\n", .{ kind, chunk });
    return error.TestExpectedEqual;
}

const FloatCtx = struct {
    xs: []const f64,
    kind: usize,

    pub fn text(c: FloatCtx, buf: []u8, i: usize) []const u8 {
        return render(buf, c.kind, c.xs[i]);
    }
};

test "float text is Rust's over 10^6 values" {
    const gpa = std.testing.allocator;
    const blob = try inputs.fixture(gpa, "golden/float.bin");
    defer gpa.free(blob);
    const xs = try inputs.floatInputs(gpa);
    defer gpa.free(xs);
    var r: inputs.Reader = .{ .b = blob };
    try std.testing.expectEqual(@as(u32, @intCast(xs.len)), r.u32_());
    var h = inputs.fnv0;
    for (xs) |x| h = inputs.fnvF64(h, x);
    try std.testing.expectEqual(h, r.u64_());
    try std.testing.expectEqual(@as(u32, 1000), r.u32_());
    const kinds = r.u32_();
    try std.testing.expectEqual(2 + exp_precisions.len + fixed_precisions.len, kinds);
    for (0..kinds) |k| try expectChunks(&r, xs.len, FloatCtx{ .xs = xs, .kind = k }, "float");
    try std.testing.expectEqual(blob.len, r.at);
}
