//! Shared helpers of the wave tests: fixtures, closeness, synthetic datasets, a seeded case
//! generator standing in for proptest, and a viewer with its message arena. Test-only: reads files
//! through `std.testing.io`.
// tidy: allow-file(allocation-in-loop) test data generation, sized per case
// tidy: allow-file(missing-reserve) test data generation, sized per case

const std = @import("std");
const assert = std.debug.assert;
const wave = @import("../wave.zig");

const RawPlot = wave.RawPlot;
/// The test allocator (leak-checked).
pub const gpa = std.testing.allocator;

/// The bytes of fixture `name` (tests/fixtures/wave/), owned by the caller.
pub fn readFixture(name: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/wave/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 << 20));
}

/// Fixture `name` parsed; asserts it reads.
pub fn fixture(name: []const u8) !std.ArrayList(RawPlot) {
    const bytes = try readFixture(name);
    defer gpa.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: wave.Diag = .init(arena.allocator());
    return wave.parseRaw(gpa, bytes, &d);
}

/// Fixture `name` parsed (and grouped when `group`), as an owned slice for `Waves.init`.
pub fn datasets(name: []const u8, group: bool) ![]RawPlot {
    var l = try fixture(name);
    errdefer wave.freePlots(gpa, &l);
    if (group) try wave.groupDatasets(gpa, &l);
    return l.toOwnedSlice(gpa);
}

/// Relative closeness: `|a - b| <= rtol * max(|a|, |b|)` (exact zeros must match).
pub fn close(a: f64, b: f64, rtol: f64) bool {
    assert(rtol >= 0);
    return a == b or @abs(a - b) <= rtol * @max(@abs(a), @abs(b));
}

/// One named column of a synthetic dataset.
pub const Col = struct { []const u8, []const f64 };

/// A dataset with x = `time` and one voltage column per entry.
pub fn dataset(x: []const f64, cols: []const Col) !RawPlot {
    var vars: std.ArrayList(wave.Variable) = .empty;
    defer vars.deinit(gpa);
    try vars.append(gpa, .{ .name = "time", .kind = .time });
    const re = try gpa.alloc(f64, x.len * (cols.len + 1));
    @memcpy(re[0..x.len], x);
    for (cols, 1..) |c, k| {
        assert(c[1].len == x.len);
        try vars.append(gpa, .{ .name = c[0], .kind = .voltage });
        @memcpy(re[k * x.len ..][0..x.len], c[1]);
    }
    var d: wave.Diag = .init(gpa);
    return RawPlot.fromColumns(gpa, "synthetic", vars.items, re, &.{}, &d);
}

/// `p` as a one-element owned slice.
pub fn one(p: RawPlot) ![]RawPlot {
    const s = try gpa.alloc(RawPlot, 1);
    s[0] = p;
    return s;
}

/// xorshift64 cases.
pub const Rng = struct {
    s: u64,

    /// The next 64 bits.
    pub fn next(r: *Rng) u64 {
        assert(r.s != 0);
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s;
    }

    /// Uniform in `[0, n)`.
    pub fn below(r: *Rng, n: usize) usize {
        assert(n > 0);
        return @intCast(r.next() % n);
    }

    /// Uniform integer in `[lo, hi)`.
    pub fn int(r: *Rng, lo: i32, hi: i32) i32 {
        assert(lo < hi);
        return lo + @as(i32, @intCast(r.below(@intCast(hi - lo))));
    }

    /// Uniform in `[lo, hi)`.
    pub fn float(r: *Rng, lo: f64, hi: f64) f64 {
        assert(lo < hi);
        const u: f64 = @floatFromInt(r.next() >> 11);
        return lo + (hi - lo) * (u / 9007199254740992.0);
    }

    /// A fair coin.
    pub fn coin(r: *Rng) bool {
        return r.next() & 1 == 1;
    }
};

/// A viewer with the arena its messages live in.
pub const View = struct {
    w: wave.Waves,
    arena: std.heap.ArenaAllocator,

    /// A viewer over `ds` (taken).
    pub fn init(ds: []RawPlot) View {
        return .{ .w = .init(ds), .arena = .init(gpa) };
    }

    /// Frees everything.
    pub fn deinit(v: *View) void {
        v.w.deinit(gpa);
        v.arena.deinit();
    }

    /// `apply(r)`.
    pub fn apply(v: *View, r: wave.Request) !wave.Outcome {
        return v.w.apply(gpa, v.arena.allocator(), r);
    }

    /// `apply(r)`, asserting it is not refused.
    pub fn ok(v: *View, r: wave.Request) !wave.Applied {
        const o = try v.apply(r);
        if (o == .refused) {
            std.debug.print("refused: {f}\n", .{o.refused});
            return error.TestUnexpectedResult;
        }
        return o.applied;
    }

    /// Adds `src` over dataset 0 into pane `p`.
    pub fn add(v: *View, src: []const u8, p: u8) !wave.Outcome {
        return v.apply(.{ .add_trace = .{ .src = src, .dataset = 0, .pane = p } });
    }

    /// Sets pane `p`'s properties to `props`.
    pub fn setPane(v: *View, p: u8, props: wave.PaneProps) !wave.Outcome {
        return v.apply(.{ .set_pane = .{ .pane = p, .props = props } });
    }

    /// The display text of a refusal.
    pub fn text(v: *View, o: wave.Outcome) ![]const u8 {
        assert(o == .refused);
        return wave.refusalText(v.arena.allocator(), o.refused);
    }
};
