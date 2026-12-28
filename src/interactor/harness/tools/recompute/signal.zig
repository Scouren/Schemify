//! The recomputes over signals in raw files (G1, G5, G6): SNDR from a fixed FFT of the chip's own
//! output path, and electromigration from simulated currents.
//!
//! - SNDR: the output is the bits `d0`, `d1`, … weighted `2^k` (nominal binary), else `dout`,
//!   else `out`. It is resampled uniformly over the run, its last `N` points taken (`N` the
//!   largest power of two up to `FFT_MAX`), Hann-windowed, and `SNDR = P_signal / P_rest`
//!   with the signal the peak bin ± `LOBE` and DC bins `0..=LOBE` dropped. A bench whose
//!   `sndr` output reads more than `SNDR_TOL_DB` above that fails.
//! - EM (G6): per current vector (`i(x)`, `x#branch`) its mean, RMS and peak over every job
//!   of the newest run, written into the GPurify intent beside `base.json`, and each net's
//!   peak against its `em_limit_ua` with a 10 % margin.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../../entity/json/json.zig");
const expr = @import("../../../../entity/expr/expr.zig");
const wave = @import("../../../../entity/wave/wave.zig");
const platform = @import("../../../platform/platform.zig");
const reads = @import("../reads.zig");
const recompute = @import("recompute.zig");
const runs = @import("runs.zig");
const reply = @import("../reply.zig");
const Rc = recompute.Rc;
const Why = recompute.Why;
const Obj = reply.Obj;
const Arr = reply.Arr;
const Outcome = recompute.Outcome;
const Cnum = expr.Cnum;
const LIST_MAX = reply.LIST_MAX;

/// The longest record the SNDR transform takes.
const FFT_MAX: usize = 1 << 16;
/// The shortest.
const FFT_MIN: usize = 64;
/// Bins each side of the peak counted as the signal.
const LOBE: usize = 3;
/// How far a bench's `sndr` output may read above the chip's output path.
const SNDR_TOL_DB: f64 = 0.5;
/// The EM margin: the peak current at most 90 % of its limit.
const EM_MARGIN: f64 = 0.9;
/// Bits `d0..` the output path reads.
const BITS_MAX: usize = 32;

/// `recompute.sndr`: per job of each bench with an `sndr…` output, the SNDR of the chip's
/// output path from the raw file against the bench's own value. A pass that says so when no
/// bench of the block has one.
pub fn sndr(rc: *const Rc) !Outcome {
    assert(rc.name.len > 0);
    assert(rc.benches.len <= 1 << 16);
    const a = rc.a;
    var why: Why = .{};
    var rows: Arr = .{ .a = a };
    var applies = false;
    for (rc.benches) |b| {
        const run = try runs.runOrWhy(rc, b, &why) orelse continue;
        const o = for (run.plan.outputs, 0..) |out, i| {
            if (std.ascii.startsWithIgnoreCase(out.name, "sndr")) break i;
        } else continue;
        applies = true;
        for (0..run.jobs.len()) |k| {
            const j: u32 = @intCast(k);
            if (!run.ok(j)) continue;
            const plots = try runs.rawOf(rc, run.dir, j) orelse continue;
            const path = try outputPath(a, plots) orelse {
                try why.fail(
                    a,
                    "{s}: job {d}: no chip output in the raw file (bits d0.., dout or out)",
                    .{ b, j },
                );
                continue;
            };
            if (!path.finite) {
                try why.open(a, "{s}: job {d}: the chip's output path ({s}) has samples that " ++
                    "are no number: fix the run and run it again", .{ b, j, path.name });
                continue;
            }
            const raw = try sndrDb(a, path.y);
            const bench_db = run.now.valueOf(j, @intCast(o));
            if (bench_db == null) try why.open(a, "{s}: job {d}: the bench's {s} gives no value", .{
                b, j, run.plan.outputs[o].name,
            });
            if (bench_db) |db| if (db > raw + SNDR_TOL_DB) try why.fail(
                a,
                "{s}: job {d}: the " ++
                    "bench's {s} reads {d:.2} dB, the chip's output path ({s}) gives {d:.2} dB: " ++
                    "post-processing the chip does not have",
                .{ b, j, run.plan.outputs[o].name, db, path.name, raw },
            );
            var ob = try Obj.begin(a);
            try ob.str("bench", b);
            try ob.num("job", @floatFromInt(j));
            try ob.str("path", path.name);
            try ob.num("sndr_db", raw);
            try ob.num("bench_db", bench_db);
            try rows.push(try ob.end());
        }
    }
    if (applies and rows.n == 0 and why.lines.items.len == 0)
        try why.open(a, "an sndr spec, but no finished job with a raw file", .{});
    var o = try Obj.begin(a);
    try o.boolean("applies", applies);
    try o.raw("jobs", try rows.end());
    return rc.outcome("recompute.sndr", &why, try o.end());
}

const Net = struct { name: []const u8, w: [3]f64 };

/// `recompute.em`: currents from the newest run's raw files, the intent written to
/// `.schemify/tools/pex/<block>/reports/intent.json`, and every `em_limit_ua` of `base.json`
/// checked with its margin. A bench with no run, or a current with a sample that is no number,
/// is open.
pub fn em(rc: *const Rc) !Outcome {
    assert(rc.name.len > 0);
    assert(rc.benches.len <= 1 << 16);
    const a = rc.a;
    var why: Why = .{};
    // Per net (lowercase): (mean, rms, peak) in µA, the worst over every job.
    var nets: std.ArrayList(Net) = .empty;
    for (rc.benches) |b| {
        const run = try runs.runOrWhy(rc, b, &why) orelse continue;
        try run.audit(rc, b, &why);
        for (0..run.jobs.len()) |k| {
            const j: u32 = @intCast(k);
            if (!run.ok(j)) continue;
            for (try runs.rawOf(rc, run.dir, j) orelse &.{}) |*p| {
                const bad = "{s}: job {d}: the current of {s} has samples that are no number: " ++
                    "fix the run and run it again";
                if (try currents(a, p, &nets)) |net| try why.open(a, bad, .{ b, j, net });
            }
        }
    }
    const dir = try std.fmt.allocPrint(a, ".schemify/tools/pex/{s}/reports", .{rc.name});
    var tree: json.Tree = .empty;
    const base_path = try std.fmt.allocPrint(a, "{s}/base.json", .{dir});
    const base: ?json.Node = switch (try rc.read(base_path)) {
        .ok => |bytes| switch (try json.parse(&tree, a, bytes)) {
            .ok => |n| if (tree.tagOf(n) == .obj) n else null,
            .err => null,
        },
        .err => null,
    };
    if (nets.items.len == 0) try why.open(
        a,
        "no current vector (i(x) or x#branch) in any saved run of the block",
        .{},
    );
    const limits = try limitsOf(a, &tree, base);
    if (limits.len == 0)
        try why.open(
            a,
            "{s}/base.json is no object with em_limit_ua limits: the check tool's limits decide EM",
            .{dir},
        );
    for (limits) |l| {
        const got = for (nets.items) |n| {
            if (std.mem.eql(u8, n.name, l.net)) break n;
        } else {
            try why.fail(a, "{s}: a limit but no simulated current", .{l.net});
            continue;
        };
        if (!(got.w[2] <= EM_MARGIN * l.ua))
            try why.fail(
                a,
                "{s}: peak {d:.3} µA over 90 % of its {d} µA limit",
                .{ l.net, got.w[2], l.ua },
            );
    }
    if (base) |n| if (nets.items.len > 0) {
        const doc = try intent(a, &tree, n, nets.items);
        if (try writeIntent(rc, &tree, doc, dir)) |_|
            try why.open(a, "{s}/intent.json: not written", .{dir});
    };
    var rows: Arr = .{ .a = a };
    for (nets.items) |n| {
        var ob = try Obj.begin(a);
        try ob.str("net", n.name);
        try ob.num("mean_ua", n.w[0]);
        try ob.num("rms_ua", n.w[1]);
        try ob.num("peak_ua", n.w[2]);
        try rows.push(try ob.end());
    }
    var o = try Obj.begin(a);
    try o.raw("nets", try rows.end());
    return rc.outcome("recompute.em", &why, try o.end());
}

/// Writes `doc` as `<dir>/intent.json`; null, or why not.
fn writeIntent(rc: *const Rc, t: *const json.Tree, n: json.Node, dir: []const u8) !?[]const u8 {
    assert(dir.len > 0);
    assert(t.tagOf(n) == .obj);
    var text: std.ArrayList(u8) = .empty;
    try json.write(t, n, rc.a, &text);
    const abs = switch (try reads.resolve(rc.h, rc.a, dir)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    const path = try std.fs.path.join(rc.a, &.{ abs, "intent.json" });
    return platform.fs.writeAtomic(rc.io, rc.a, path, text.items);
}

const Limit = struct { net: []const u8, ua: f64 };

/// `base.json`'s `limits[].em_limit_ua` per lowercase net.
fn limitsOf(a: Allocator, tree: *const json.Tree, base: ?json.Node) ![]const Limit {
    var out: std.ArrayList(Limit) = .empty;
    const n = base orelse return out.items;
    const l = tree.get(n, "limits") orelse return out.items;
    if (tree.tagOf(l) != .arr) return out.items;
    for (tree.items(l)) |r| {
        const net = tree.asStr(tree.get(r, "net") orelse continue) orelse continue;
        const ua = tree.asNum(tree.get(r, "em_limit_ua") orelse continue) orelse continue;
        try out.append(a, .{ .net = try std.ascii.allocLowerString(a, net), .ua = ua });
    }
    assert(out.items.len <= tree.items(l).len);
    return out.items;
}

/// The SNDR in dB of record `x` (module header: last 2^k points, Hann, peak ± `LOBE`).
/// `a` holds the spectrum.
fn sndrDb(a: Allocator, x_all: []const f64) !f64 {
    assert(x_all.len >= FFT_MIN);
    // The last N points: the largest power of two the record holds, past any start-up.
    const n = @as(usize, 1) << std.math.log2_int(usize, @min(x_all.len, FFT_MAX));
    assert(std.math.isPowerOfTwo(n));
    assert(n <= x_all.len);
    const x = x_all[x_all.len - n ..];
    var mean: f64 = 0;
    for (x) |v| mean += v;
    mean /= @floatFromInt(n);
    const spectrum = try a.alloc(Cnum, n);
    for (spectrum, x, 0..) |*s, v, i| {
        const w = 0.5 - 0.5 * @cos(
            std.math.tau * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)),
        );
        s.* = .init((v - mean) * w, 0);
    }
    // The calculator's transform, O(N log N) (N a power of two here).
    try expr.fft.forward(a, spectrum);
    const power = try a.alloc(f64, n / 2);
    for (power, spectrum[0 .. n / 2]) |*p, z| p.* = z.re * z.re + z.im * z.im;
    var peak: usize = LOBE + 1;
    for (LOBE + 1..n / 2) |i| if (power[i] > power[peak]) {
        peak = i;
    };
    const lo = @max(peak -| LOBE, LOBE + 1);
    const hi = @min(peak + LOBE, n / 2 - 1);
    var signal: f64 = 0;
    for (power[lo .. hi + 1]) |p| signal += p;
    var all: f64 = 0;
    for (power[LOBE + 1 ..]) |p| all += p;
    const rest = all - signal;
    const db = 10 * std.math.log10(signal / @max(rest, std.math.floatMin(f64)));
    assert(!std.math.isNan(db));
    return db;
}

/// `finite`: every sample it was read from is a number (a bit that is NaN reads as 0).
const Path = struct { name: []const u8, y: []const f64, finite: bool };

fn allFinite(xs: []const f64) bool {
    for (xs) |x| if (!std.math.isFinite(x)) return false;
    return true;
}

/// The chip's output in the transient plot of `plots`, resampled to a uniform grid of the
/// run's point count: the bits `d0..` (nominal binary weights, each bit high above half its
/// largest value), else `dout`, else `out`; with its name.
fn outputPath(a: Allocator, plots: []const wave.RawPlot) !?Path {
    assert(plots.len > 0);
    const p = for (plots) |*p| {
        if (std.ascii.eqlIgnoreCase(p.vars[0].name, "time")) break p;
    } else return null;
    var bits: std.ArrayList(usize) = .empty;
    for (0..BITS_MAX) |k| {
        const v = try col(a, p, try std.fmt.allocPrint(a, "d{d}", .{k})) orelse break;
        try bits.append(a, v);
    }
    const n = p.len();
    var finite = allFinite(p.scale());
    var name: []const u8 = undefined;
    var y: []f64 = undefined;
    if (bits.items.len >= 2) {
        y = try a.alloc(f64, n);
        @memset(y, 0);
        for (bits.items, 0..) |v, k| {
            finite = finite and allFinite(p.col(v));
            var high: f64 = 0;
            for (p.col(v)) |x| high = @max(high, x);
            high /= 2;
            const weight: f64 = @floatFromInt(@as(u64, 1) << @intCast(k));
            for (y, p.col(v)) |*o, x| if (x > high) {
                o.* += weight;
            };
        }
        name = try std.fmt.allocPrint(a, "d0..d{d} nominal binary", .{bits.items.len - 1});
    } else {
        const v = try col(a, p, "dout") orelse try col(a, p, "out") orelse return null;
        name = p.vars[v].name;
        y = try a.dupe(f64, p.col(v));
        finite = finite and allFinite(y);
    }
    const t = p.scale();
    if (t.len < FFT_MIN or t[t.len - 1] <= t[0]) return null;
    // Uniform resampling by linear interpolation over the whole run.
    const out = try a.alloc(f64, n);
    var k: usize = 0;
    const span_all = t[n - 1] - t[0];
    for (out, 0..) |*o, i| {
        const at = t[0] + span_all * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1));
        while (k + 2 < n and t[k + 1] < at) k += 1;
        const span = @max(t[k + 1] - t[k], std.math.floatMin(f64));
        const f = std.math.clamp((at - t[k]) / span, 0, 1);
        o.* = y[k] + (y[k + 1] - y[k]) * f;
    }
    return .{ .name = name, .y = out, .finite = finite };
}

fn col(a: Allocator, p: *const wave.RawPlot, n: []const u8) !?usize {
    return p.findVar(try std.fmt.allocPrint(a, "v({s})", .{n})) orelse p.findVar(n);
}

/// Adds plot `p`'s current vectors to `nets`: per net the worst mean, RMS and peak, in µA. A
/// vector with a sample that is no number is left out; the first such net, or null.
fn currents(a: Allocator, p: *const wave.RawPlot, nets: *std.ArrayList(Net)) !?[]const u8 {
    assert(p.vars.len > 0);
    assert(nets.items.len <= 4 * LIST_MAX);
    var bad: ?[]const u8 = null;
    for (p.vars[1..], 1..) |v, vi| {
        const lower = try std.ascii.allocLowerString(a, v.name);
        const net = if (std.mem.startsWith(u8, lower, "i(") and std.mem.endsWith(u8, lower, ")"))
            lower[2 .. lower.len - 1]
        else if (std.mem.endsWith(u8, lower, "#branch"))
            lower[0 .. lower.len - 7]
        else
            continue;
        const y = p.col(vi);
        if (!allFinite(y)) {
            bad = bad orelse net;
            continue;
        }
        const n: f64 = @floatFromInt(@max(y.len, 1));
        var sum: f64 = 0;
        var sq: f64 = 0;
        var peak: f64 = 0;
        for (y) |x| {
            sum += x;
            sq += x * x;
            peak = @max(peak, @abs(x));
        }
        const w = [3]f64{ @abs(sum / n) * 1e6, @sqrt(sq / n) * 1e6, peak * 1e6 };
        const known = for (nets.items) |*e| {
            if (std.mem.eql(u8, e.name, net)) break e;
        } else null;
        if (known) |e| {
            for (&e.w, w) |*m, x| m.* = @max(m.*, x);
        } else if (nets.items.len < 4 * LIST_MAX) try nets.append(a, .{ .name = net, .w = w });
    }
    return bad;
}

/// `base` with each measured net's currents in its `limits` entry (GPurify's intent fields
/// `budget_current_ua`, `rms_current_ua`, `peak_current_ua`), a new entry per unlisted net.
fn intent(a: Allocator, t: *json.Tree, base: json.Node, nets: []const Net) !json.Node {
    assert(nets.len > 0);
    assert(t.len() > base);
    assert(t.tagOf(base) == .obj);
    var top: std.ArrayList(json.Member) = .empty;
    var limits: std.ArrayList(json.Node) = .empty;
    const pairs = t.pairs(base);
    var i: usize = 0;
    while (i < pairs.len) : (i += 2) {
        const k = t.asStr(pairs[i]).?;
        if (std.mem.eql(u8, k, "limits")) {
            if (t.tagOf(pairs[i + 1]) == .arr) try limits.appendSlice(a, t.items(pairs[i + 1]));
        } else try top.append(a, .{ .key = k, .value = pairs[i + 1] });
    }
    for (nets) |net| {
        const at = for (limits.items, 0..) |r, ri| {
            const n = t.asStr(t.get(r, "net") orelse continue) orelse continue;
            if (std.ascii.eqlIgnoreCase(n, net.name)) break ri;
        } else null;
        var row: std.ArrayList(json.Member) = .empty;
        if (at) |ri| {
            const r = limits.orderedRemove(ri);
            if (t.tagOf(r) == .obj) {
                const rp = t.pairs(r);
                var j: usize = 0;
                while (j < rp.len) : (j += 2) {
                    const k = t.asStr(rp[j]).?;
                    if (!std.mem.endsWith(u8, k, "_current_ua")) try row.append(
                        a,
                        .{ .key = k, .value = rp[j + 1] },
                    );
                }
            }
        } else try row.append(a, .{ .key = "net", .value = try t.str(a, net.name) });
        try row.append(a, .{ .key = "budget_current_ua", .value = try t.num(a, net.w[0]) });
        try row.append(a, .{ .key = "rms_current_ua", .value = try t.num(a, net.w[1]) });
        try row.append(a, .{ .key = "peak_current_ua", .value = try t.num(a, net.w[2]) });
        try limits.append(a, try t.obj(a, row.items));
    }
    try top.append(a, .{ .key = "limits", .value = try t.arr(a, limits.items) });
    return t.obj(a, top.items);
}

fn tone(a: Allocator, n: usize, bin: f64, amp: f64) ![]f64 {
    const x = try a.alloc(f64, n);
    for (x, 0..) |*v, i| v.* = amp * @sin(
        std.math.tau * bin * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)),
    );
    return x;
}

test "sndr: a tone and a spur give their amplitude ratio" {
    // Oracle: SNDR = 20·log10(A/B) for one coherent tone A and one spur B.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try tone(a, 4096, 101, 1);
    for (x, try tone(a, 4096, 517, 1e-3)) |*v, s| v.* += s + 0.25;
    const db = try sndrDb(a, x);
    try std.testing.expectApproxEqAbs(@as(f64, 60), db, 0.01);
}

test "sndr: an ideal quantizer gives 6.02 N + 1.76" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const levels: f64 = 1 << 10;
    const x = try tone(a, 16384, 1021, 1);
    for (x) |*v| v.* = @round((v.* + 1) / 2 * (levels - 1));
    try std.testing.expectApproxEqAbs(6.02 * 10 + 1.76, try sndrDb(a, x), 0.6);
}

test "sndr: the spectrum matches the DFT definition" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 64;
    var x: [n]f64 = undefined;
    for (&x, 0..) |*v, i| {
        const f: f64 = @floatFromInt(i);
        v.* = @cos(std.math.tau * 5 * f / n) + 0.1 * f;
    }
    const got = try a.alloc(Cnum, n);
    for (got, x) |*g, v| g.* = .init(v, 0);
    try expr.fft.forward(a, got);
    for (got, 0..) |g, k| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (x, 0..) |v, j| {
            const ang = -std.math.tau * @as(f64, @floatFromInt(k * j)) / n;
            re += v * @cos(ang);
            im += v * @sin(ang);
        }
        try std.testing.expectApproxEqAbs(re, g.re, 1e-9 * n);
        try std.testing.expectApproxEqAbs(im, g.im, 1e-9 * n);
    }
}
