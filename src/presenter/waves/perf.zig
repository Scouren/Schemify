//! Wave timings (nightly, not a test): the raw reader per binary flavour
//! and decimation of three 1M-point traces into a 1000-pixel pane. Prints `PERF` lines. Run in
//! ReleaseFast with the modules of presenter/waves:
//! `zig build-exe -lc -OReleaseFast --dep wave --dep expr -Mroot=src/presenter/waves/perf.zig...`.
//! With libc linked it allocates through glibc malloc as Rust does (glibc keeps freed large blocks
//! warm; the page allocator maps fresh pages every round, which costs 2-3x on the parse timings and
//! says nothing about the reader).
// tidy: allow-file(allocation-in-loop) benchmark input generation
// tidy: allow-file(print-in-loop) one line per measurement

const std = @import("std");
const assert = std.debug.assert;
const wave = @import("../../entity/wave/wave.zig");
const decimate = @import("decimate.zig");

const Allocator = std.mem.Allocator;

fn header(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    cmd: []const u8,
    flags: []const u8,
    n: usize,
    nv: usize,
) !void {
    try out.print(gpa, "Title: perf\nPlotname: Transient Analysis\nFlags: {s}\nCommand: {s}\n" ++
        "No. Variables: {d}\nNo. Points: {d}\nVariables:\n 0 time time\n", .{ flags, cmd, nv, n });
    for (1..nv) |v| try out.print(gpa, " {d} v(n{d}) voltage\n", .{ v, v });
    try out.appendSlice(gpa, "Binary:\n");
}

fn putF64(out: *std.ArrayList(u8), gpa: Allocator, x: f64) !void {
    try out.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u64, @bitCast(x))));
}

fn binary(gpa: Allocator, n: usize, nv: usize) !std.ArrayList(u8) {
    var b: std.ArrayList(u8) = .empty;
    try header(&b, gpa, "version ngspice-44", "real", n, nv);
    try b.ensureUnusedCapacity(gpa, n * nv * 8);
    for (0..n) |p| {
        try putF64(&b, gpa, @as(f64, @floatFromInt(p)) * 1e-9);
        for (1..nv) |v| try putF64(&b, gpa, @as(f64, @floatFromInt(p * nv + v)) * 1e-6);
    }
    return b;
}

fn ltspiceFast(gpa: Allocator, n: usize, nv: usize) !std.ArrayList(u8) {
    var b: std.ArrayList(u8) = .empty;
    try header(&b, gpa, "Linear Technology LTspice XVII", "real forward fastaccess", n, nv);
    for (0..n) |p| try putF64(&b, gpa, @as(f64, @floatFromInt(p)) * 1e-9);
    for (1..nv) |v| for (0..n) |p| {
        const x: f32 = @as(f32, @floatFromInt(p * nv + v)) * 1e-6;
        try b.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, @bitCast(x))));
    };
    return b;
}

fn now(io: std.Io) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake);
}

fn ms(io: std.Io, t0: std.Io.Timestamp) f64 {
    const ns: f64 = @floatFromInt(t0.durationTo(now(io)).toNanoseconds());
    assert(ns >= 0);
    return ns / 1e6;
}

pub fn main(init: std.process.Init) !void {
    // tidy: allow(global-allocator-in-library) a benchmark program: glibc malloc
    const gpa = if (@import("builtin").link_libc) std.heap.c_allocator else init.gpa;
    const io = init.io;
    var obuf: [512]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &obuf);
    const w = &stdout.interface;
    var files = [_]struct { []const u8, std.ArrayList(u8) }{
        .{ "parse_ngspice_1m", try binary(gpa, 1_000_000, 4) },
        .{ "parse_ltspice_fast_1m", try ltspiceFast(gpa, 1_000_000, 4) },
        .{ "parse_wide_40k", try binary(gpa, 40_000, 256) },
    };
    var d: wave.Diag = .init(gpa);
    for (&files) |*f| {
        defer f[1].deinit(gpa);
        var best = std.math.inf(f64);
        for (0..10) |_| {
            var bytes = f[1].items;
            std.mem.doNotOptimizeAway(&bytes);
            const t0 = now(io);
            var plots = try wave.parseRaw(gpa, bytes, &d);
            best = @min(best, ms(io, t0));
            assert(plots.items.len == 1);
            wave.freePlots(gpa, &plots);
        }
        try w.print("PERF wave.{s}_ms {d:.3}\n", .{ f[0], best });
    }
    const n = 1_000_000;
    const xs = try gpa.alloc(f64, n);
    defer gpa.free(xs);
    var ys: [3][]f64 = undefined;
    for (&ys, 0..) |*y, k| {
        y.* = try gpa.alloc(f64, n);
        for (y.*, 0..) |*v, i| v.* = @sin(
            @as(f64, @floatFromInt(i)) * 1e-4 * @as(f64, @floatFromInt(k + 1)),
        );
    }
    defer for (ys) |y| gpa.free(y);
    for (xs, 0..) |*x, i| x.* = @as(f64, @floatFromInt(i)) * 1e-9;
    const sx = wave.Scale.init(0, xs[n - 1], .linear, 0, 1000);
    const sy = wave.Scale.init(-1, 1, .linear, 400, 0);
    var out: std.ArrayList(decimate.Vertex) = .empty;
    defer out.deinit(gpa);
    var best = std.math.inf(f64);
    for (0..20) |_| {
        const t0 = now(io);
        for (ys) |y0| {
            var y = y0;
            std.mem.doNotOptimizeAway(&y);
            out.clearRetainingCapacity();
            try decimate.decimate(gpa, xs, y, .{ .x = sx, .y = sy }, &out);
            std.mem.doNotOptimizeAway(out.items.ptr);
        }
        best = @min(best, ms(io, t0));
    }
    assert(out.items.len <= 2 * 1000 + 2);
    try w.print("PERF wave.decimate_3x1m_ms {d:.3}\n", .{best});
    var caches: [3]decimate.DecimateCache = @splat(.{});
    defer for (&caches) |*c| c.deinit(gpa);
    best = std.math.inf(f64);
    for (0..20) |_| {
        const t0 = now(io);
        for (ys, &caches) |y, *c| {
            const got = try c.get(gpa, 1, xs, y, .{ .x = sx, .y = sy });
            std.mem.doNotOptimizeAway(got.ptr);
        }
        best = @min(best, ms(io, t0));
    }
    try w.print("PERF wave.decimate_cached_3x1m_ms {d:.3}\n", .{best});
    try w.flush();
}
