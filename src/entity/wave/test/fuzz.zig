//! Random bytes, mutated real files and random headers give plots satisfying the column store
//! invariants or a declared `RawError`, never a panic or a hang; 512 cases each. Plus the saved
//! proptest regression (seed 9 = dc_step.hspice.sw0) replayed, the property tests of the
//! histogram bins, and the unit tests of the traces.
// tidy: allow-file(allocation-in-loop) test data generation, sized per case

const std = @import("std");
const wave = @import("../wave.zig");
const trace = @import("../trace.zig");
const u = @import("util.zig");

const testing = std.testing;
const gpa = u.gpa;

/// The fixtures the fuzz mutates.
pub const seeds = [_][]const u8{
    "rc_tran.bin.raw",   "rc_tran.ascii.raw",    "rlc_ac.bin.raw",        "rlc_ac.ascii.raw",
    "dc_step.ascii.raw", "rc_tran.xyce.bin.raw", "rlc_ac.xyce.ascii.raw", "dc_step.xyce.bin.raw",
    "rlc_ac.hspice.ac0", "dc_step.hspice.sw0",
};

/// Parses `bytes`; on success asserts every plot's invariants.
pub fn check(bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: wave.Diag = .init(arena.allocator());
    var plots = wave.parseRaw(gpa, bytes, &d) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.Empty, error.Header, error.Truncated, error.Values, error.NoPlots => return,
    };
    defer wave.freePlots(gpa, &plots);
    try testing.expect(plots.items.len > 0);
    for (plots.items) |*p| {
        const n = p.len();
        try testing.expect(n > 0 and p.vars.len > 0);
        for (0..p.vars.len) |v| {
            try testing.expectEqual(n, p.col(v).len);
            try testing.expect((p.colIm(v).len == 0) != p.complex);
        }
        var at: u32 = 0;
        for (p.steps) |s| {
            try testing.expectEqual(at, s.start);
            try testing.expect(s.end > s.start);
            at = s.end;
        }
        try testing.expectEqual(n, at);
    }
}

/// One mutation of the four kinds.
pub const Mutation = union(enum) {
    flip: struct { at: usize, byte: u8 },
    truncate: usize,
    insert: struct { at: usize, bytes: []const u8 },
    remove: struct { at: usize, len: usize },
};

/// `b` with `muts` applied in order (positions modulo the length).
pub fn mutate(b: *std.ArrayList(u8), muts: []const Mutation) !void {
    for (muts) |m| {
        if (b.items.len == 0) break;
        const len = b.items.len;
        switch (m) {
            .flip => |f| b.items[f.at % len] = f.byte,
            .truncate => |at| b.shrinkRetainingCapacity(at % len),
            .insert => |ins| try b.insertSlice(gpa, ins.at % len, ins.bytes),
            .remove => |r| {
                const i = r.at % len;
                const j = @min(i + r.len, len);
                b.replaceRangeAssumeCapacity(i, j - i, &.{});
            },
        }
    }
}

test "random bytes never panic (512 cases)" {
    var r: u.Rng = .{ .s = 0xf022_0001 };
    var buf: [2048]u8 = undefined;
    for (0..512) |_| {
        const n = r.below(2048);
        for (buf[0..n]) |*b| b.* = @truncate(r.next());
        try check(buf[0..n]);
    }
}

test "mutated real files never panic (512 cases)" {
    var r: u.Rng = .{ .s = 0xf022_0002 };
    var files: [seeds.len][]u8 = undefined;
    for (&files, seeds) |*f, s| f.* = try u.readFixture(s);
    defer for (files) |f| gpa.free(f);
    const special = [_]u8{ '\n', ',', '9', '-', 'e' };
    for (0..512) |_| {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(gpa);
        try b.appendSlice(gpa, files[r.below(seeds.len)]);
        var muts: [5]Mutation = undefined;
        var ins: [5][12]u8 = undefined;
        const nm = 1 + r.below(5);
        for (muts[0..nm], 0..) |*m, k| {
            const at: usize = @truncate(r.next());
            m.* = switch (r.below(4)) {
                0 => .{ .flip = .{ .at = at, .byte = @truncate(r.next()) } },
                1 => .{ .truncate = at },
                2 => blk: {
                    const n = 1 + r.below(11);
                    for (ins[k][0..n]) |*c| c.* = if (r.coin()) special[
                        r.below(
                            special.len,
                        )
                    ] else @truncate(r.next());
                    break :blk .{ .insert = .{ .at = at, .bytes = ins[k][0..n] } };
                },
                else => .{ .remove = .{ .at = at, .len = 1 + r.below(63) } },
            };
        }
        try mutate(&b, muts[0..nm]);
        try check(b.items);
    }
}

test "the saved fuzz regression replays" {
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    const f = try u.readFixture(seeds[9]);
    defer gpa.free(f);
    try b.appendSlice(gpa, f);
    try mutate(&b, &.{
        .{ .remove = .{ .at = 12361, .len = 17 } },
        .{ .remove = .{ .at = 457, .len = 34 } },
        .{ .truncate = 13096289040793703038 },
        .{ .truncate = 7726047101422061725 },
        .{ .remove = .{ .at = 6152013841329979201, .len = 60 } },
    });
    try check(b.items);
}

test "random headers never panic (512 cases)" {
    var r: u.Rng = .{ .s = 0xf022_0003 };
    for (0..512) |_| {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(gpa);
        const nv: u32 = @truncate(r.next());
        const np: u32 = @truncate(r.next());
        const head = "Title: x\nPlotname: p\nFlags: {s}\n" ++
            "No. Variables: {d}\nNo. Points: {d}\nVariables:\n";
        try b.print(gpa, head, .{
            if (r.coin()) "complex" else "real", nv, np,
        });
        for (0..@min(nv, 4)) |k| try b.print(gpa, "\t{d}\tv{d}\tvoltage\n", .{ k, k });
        try b.appendSlice(gpa, if (r.coin()) "Binary:\n" else "Values:\n");
        for (0..r.below(256)) |_| try b.append(gpa, @truncate(r.next()));
        try check(b.items);
    }
}

/// Bins by skipping every sample outside `[t0, t1]` (or NaN after the transform).
fn naiveBins(y: []const f64, t0: f64, t1: f64, log: bool, out: []u32) void {
    @memset(out, 0);
    const n: f64 = @floatFromInt(out.len);
    for (y) |v| {
        const t = if (log) @import("../../expr/expr.zig").libm.log10(v) else v;
        if (t >= t0 and t <= t1) out[
            @min(
                @as(usize, @intFromFloat((t - t0) * n / (t1 - t0))),
                out.len - 1,
            )
        ] += 1;
    }
}

test "bins conserve and add up (256 cases)" {
    var r: u.Rng = .{ .s = 0xb145 };
    for (0..256) |_| {
        var a: [207]f64 = undefined;
        var b: [200]f64 = undefined;
        const na = r.below(200);
        const nb = r.below(200);
        for (a[0..na]) |*v| v.* = r.float(-100, 100);
        for (b[0..nb]) |*v| v.* = r.float(-100, 100);
        const lo = r.float(-80, 0);
        const hi = r.float(1, 80);
        const n = 1 + r.below(49);
        const log = r.coin();
        const libm = @import("../../expr/expr.zig").libm;
        const t0: f64 = if (log) -1 else lo;
        const t1: f64 = if (log) @max(libm.log10(hi), 0.5) else hi;
        const scale: wave.AxisScale = if (log) .log else .linear;
        var ca: [50]u32 = @splat(0);
        var cb: [50]u32 = @splat(0);
        wave.binCounts(a[0..na], t0, t1, scale, ca[0..n]);
        wave.binCounts(b[0..nb], t0, t1, scale, cb[0..n]);
        var inside: u32 = 0;
        for (a[0..na]) |v| {
            const t = if (log) libm.log10(v) else v;
            inside += @intFromBool(t >= t0 and t <= t1);
        }
        var sum: u32 = 0;
        for (ca[0..n]) |c| sum += c;
        try testing.expectEqual(inside, sum);
        a[na..][0..7].* = .{ std.math.nan(
            f64,
        ), std.math.inf(f64), -std.math.inf(f64), 0, -0.0, t0, t1 };
        var cs: [50]u32 = @splat(0);
        var want: [50]u32 = undefined;
        wave.binCounts(a[0 .. na + 7], t0, t1, scale, cs[0..n]);
        naiveBins(a[0 .. na + 7], t0, t1, log, want[0..n]);
        try testing.expectEqualSlices(u32, want[0..n], cs[0..n]);
        var cab = ca;
        wave.binCounts(b[0..nb], t0, t1, scale, cab[0..n]);
        for (cab[0..n], ca[0..n], cb[0..n]) |x, p, q| try testing.expectEqual(p + q, x);
        std.mem.reverse(f64, a[0..na]);
        var rev: [50]u32 = @splat(0);
        wave.binCounts(a[0..na], t0, t1, scale, rev[0..n]);
        try testing.expectEqualSlices(u32, ca[0..n], rev[0..n]);
    }
}

// ---- traces ----

fn expectParts(s: []const u8, want: []const []const u8) !void {
    var it: trace.SplitTop = .{ .s = s };
    for (want) |w| try testing.expectEqualStrings(w, it.next().?);
    try testing.expect(it.next() == null);
}

test "splitTop respects nesting and quotes" {
    try expectParts("v(a), v(b)", &.{ "v(a)", " v(b)" });
    try expectParts(
        "max(v(a), 1), i(\"x,y\"), v(z[1,2])",
        &.{ "max(v(a), 1)", " i(\"x,y\")", " v(z[1,2])" },
    );
    try expectParts("", &.{""});
    try expectParts("\"a\\\",b\"", &.{"\"a\\\",b\""});
}

test "bus sources are braced" {
    try testing.expectEqualStrings("v(a), v(b)", trace.busBody(" {v(a), v(b)} ").?);
    try testing.expect(trace.busBody("v(a)") == null);
    try testing.expect(trace.busBody("{v(a)") == null);
}

test "only a lone signal call is bare" {
    const cases = [_]struct { []const u8, bool }{
        .{ "v(out)", true },      .{ " I (v1) ", true },    .{ "v(\"x1.a\")", true },
        .{ "v(out) * 2", false }, .{ "db(v(out))", false }, .{ "vout", false },
        .{ "x(out)", false },     .{ "v()", true },
    };
    for (cases) |c| try testing.expectEqual(c[1], trace.bareSignal(c[0]));
}

fn fuzzRaw(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1 << 16]u8 = undefined;
    try check(buf[0..smith.slice(&buf)]);
}

test "fuzz: the raw, tr0 and sw0/ac0 readers are total and keep the column invariants" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var corpus: [seeds.len][]const u8 = undefined;
    if (@import("builtin").fuzz) for (&corpus, seeds) |*c, s| {
        const data = try u.readFixture(s);
        defer gpa.free(data);
        // A Smith input: u32 little-endian length, then the bytes.
        const in = try arena.allocator().alloc(u8, 4 + data.len);
        std.mem.writeInt(u32, in[0..4], @intCast(data.len), .little);
        @memcpy(in[4..], data);
        c.* = in;
    };
    const n: usize = if (@import("builtin").fuzz) seeds.len else 0;
    try testing.fuzz({}, fuzzRaw, .{ .corpus = corpus[0..n] });
}

fn fuzzSi(_: void, smith: *testing.Smith) anyerror!void {
    const value: f64 = @bitCast(smith.value(u64));
    const digits = smith.index(20);
    var b: [wave.si_max]u8 = undefined;
    const s = wave.formatSi(&b, value, digits);
    try testing.expect(s.len > 0);
}

test "fuzz: SI labels format every f64" {
    try testing.fuzz({}, fuzzSi, .{});
}
