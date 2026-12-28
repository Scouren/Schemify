//! `waves.noise` (harness plan T6): who makes the noise. The contributors of one job's noise
//! analysis, ranked, each device's flicker and thermal parts told apart, as shares of the total:
//! integrated over the band the bench asked for, or at one frequency. ngspice writes a vector per
//! source only with a point count at the end of `.noise`; a run without one is simulated again
//! with it, beside the bench (`waves_probe.zig`).
//! The parts are checked to add up to the total: a share is never given of a sum that does not.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const expr = @import("../../../entity/expr/expr.zig");
const run_mod = @import("../../run/run.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const wave = @import("../../../entity/wave/wave.zig");
const call_mod = @import("call.zig");
const recompute = @import("recompute/recompute.zig");
const reply = @import("reply.zig");
const runs = @import("recompute/runs.zig");
const spec_rows = @import("spec_rows.zig");
const waves_probe = @import("waves_probe.zig");
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);

/// Contributors a reply lists when `limit` is not given.
const ROWS = 20;
/// How far the parts may be from the total.
const SUM_RTOL = 0.02;

/// What a source's suffix says it is.
const Kind = enum { thermal, flicker, shot };

fn kindOf(suffix: []const u8) Kind {
    for ([_][]const u8{ "1overf", "flicker", "fl", "fn" }) |x| {
        if (std.mem.eql(u8, suffix, x)) return .flicker;
    }
    for ([_][]const u8{ "igs", "igd", "igb", "igcs", "igcd", "ic", "ib", "ibe", "ibc" }) |x| {
        if (std.mem.eql(u8, suffix, x)) return .shot;
    }
    return .thermal;
}

/// A vector of the noise plot: the name behind its prefix, and its power (V^2 or V^2/Hz).
const Source = struct { name: []const u8, power: f64 };

/// One device's noise power, and its parts by kind.
pub const Row = struct {
    name: []const u8,
    power: f64,
    parts: [3]f64 = @splat(0),

    fn more(_: void, x: Row, y: Row) bool {
        return x.power > y.power;
    }
};

/// What is asked: the spot noise at a frequency (null: integrated), and how many devices.
pub const Ask = struct { at: ?f64 = null, limit: usize = ROWS };

/// What an answer says of its run.
pub const Head = struct { bench: []const u8, run: []const u8, job: u32 };

/// `waves.noise` on job `j` of saved run `r`. A run without contributors is simulated with them
/// (`waves_probe.zig`): the bench is not touched.
// tidy: allow(too-many-parameters) the call's own: its harness, run, job and arguments
pub fn run(
    h: *call_mod.Harness,
    rc: *const recompute.Rc,
    a: Allocator,
    bench: []const u8,
    r: *const runs.Saved,
    j: u32,
    args: Args,
) !Reply {
    assert(j < r.jobs.len());
    const plots = try runs.rawOf(rc, r.dir, j) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "waves.noise: job {d} has no readable raw file",
        .{j},
    ) };
    const at: ?f64 = if (args.optStr("at")) |text| switch (expr.num_text.parseNum(text)) {
        .ok => |x| x,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "waves.noise `at`: {s}", .{e}) },
    } else null;
    const ask: Ask = .{ .at = at, .limit = @intCast(args.int("limit", ROWS)) };
    const devices = try runs.opDevices(rc, bench, r.dir, &r.jobs, j);
    const head: Head = .{ .bench = bench, .run = try runs.idOf(rc, r.dir), .job = j };
    const got = try answer(a, plots, if (devices) |*d| d else null, head, ask);
    return got orelse waves_probe.start(h, a, bench, r, &.{j}, .{ .what = .{ .noise = ask } });
}

/// The answer over the noise analysis in `plots`; null when it has no contributors.
pub fn answer(
    a: Allocator,
    plots: []const wave.RawPlot,
    devices: ?*const run_mod.op_save.Devices,
    of: Head,
    ask: Ask,
) !?Reply {
    assert(ask.limit > 0);
    const at = ask.at;
    const kind = if (at == null) "Integrated Noise" else "Noise Spectral Density";
    const p = for (plots) |*x| {
        if (std.ascii.startsWithIgnoreCase(x.name, kind)) break x;
    } else return .{ .err = "waves.noise: the run has no noise analysis: run a bench with a " ++
        "`.noise v(out) VIN dec 10 1 1g`" };
    const row = if (at) |f| nearest(p.scale(), f) else 0;
    var total: ?f64 = null;
    const sources = try sourcesOf(a, p, row, at == null, &total);
    const rows = try group(a, sources);
    const whole = total orelse return .{ .err = "waves.noise: the noise plot has no total" };
    if (rows.len == 0) return null;
    var sum: f64 = 0;
    for (rows) |x| sum += x.power;
    const odd = "waves.noise: the contributors add up to {d} of a total of {d}: no share is given";
    if (!(@abs(sum - whole) <= SUM_RTOL * whole)) return .{
        .err = try std.fmt.allocPrint(a, odd, .{ std.math.sqrt(sum), std.math.sqrt(whole) }),
    };
    var out: Out = .empty;
    try out.appendSlice(a, "{\"bench\":");
    try json.writeStr(of.bench, a, &out);
    try reply.field(a, &out, "run", of.run);
    try out.print(a, ",\"job\":{d}", .{of.job});
    if (at != null) try spec_rows.number(a, &out, "at_hz", p.scale()[row]);
    try reply.field(a, &out, "unit", if (at == null) "V" else "V/sqrt(Hz)");
    try spec_rows.number(a, &out, "output_total", std.math.sqrt(whole));
    var parts: [3]f64 = @splat(0);
    for (rows) |x| for (&parts, x.parts) |*q, v| {
        q.* += v;
    };
    try shares(a, &out, parts, whole);
    try out.print(a, ",\"total\":{d},\"rows\":[", .{rows.len});
    for (rows[0..@min(ask.limit, rows.len)], 0..) |x, i| {
        try out.appendSlice(a, if (i > 0) ",{\"inst\":" else "{\"inst\":");
        try json.writeStr(pathOf(devices, x.name), a, &out);
        try spec_rows.number(a, &out, "output", std.math.sqrt(x.power));
        try spec_rows.number(a, &out, "share_pct", 100 * x.power / whole);
        try shares(a, &out, x.parts, whole);
        try out.append(a, '}');
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

/// `,"thermal_pct","flicker_pct"` (and `shot_pct` when there is any) of `whole`.
fn shares(a: Allocator, out: *Out, parts: [3]f64, whole: f64) Allocator.Error!void {
    assert(whole > 0);
    inline for (.{ "thermal_pct", "flicker_pct", "shot_pct" }, parts, 0..) |key, x, k| {
        if (k < 2 or x > 0) try spec_rows.number(a, out, key, 100 * x / whole);
    }
}

/// The row of `x` nearest to `f`, by ratio.
fn nearest(x: []const f64, f: f64) usize {
    var best: usize = 0;
    for (x, 0..) |v, k| {
        const d = @abs(@log(@max(v, 1e-30) / @max(f, 1e-30)));
        if (d < @abs(@log(@max(x[best], 1e-30) / @max(f, 1e-30)))) best = k;
    }
    return best;
}

/// The output noise vectors of `p` at `row` as powers; `total` gets the whole's.
fn sourcesOf(
    a: Allocator,
    p: *const wave.RawPlot,
    row: usize,
    integrated: bool,
    total: *?f64,
) Allocator.Error![]const Source {
    assert(row < p.len());
    const head = if (integrated) "onoise_total" else "onoise_";
    const all = if (integrated) "" else "spectrum";
    var out: std.ArrayList(Source) = .empty;
    for (p.vars, 0..) |v, k| {
        var name = v.name;
        if (std.ascii.startsWithIgnoreCase(name, "v(") and name[name.len - 1] == ')') {
            name = name[2 .. name.len - 1];
        }
        if (!std.ascii.startsWithIgnoreCase(name, head)) continue;
        const x = p.col(k)[row];
        const rest = name[head.len..];
        if (std.ascii.eqlIgnoreCase(rest, all)) {
            total.* = x * x;
        } else if (!integrated or rest[0] == '_') {
            const n = if (integrated) rest[1..] else rest;
            if (n.len > 0) try out.append(a, .{ .name = n, .power = x * x });
        }
    }
    return out.items;
}

/// `sources` by device, the loudest first: `m1_id` is a part of `m1` when `m1` is there too and
/// `m1_id` has no parts of its own (a device may be called `r1_x`).
pub fn group(a: Allocator, sources: []const Source) Allocator.Error![]const Row {
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    for (sources, 0..) |s, k| try index.put(a, s.name, @intCast(k));
    const parent = try a.alloc(?u32, sources.len);
    const owns = try a.alloc(bool, sources.len);
    @memset(owns, false);
    for (sources, parent) |s, *up| {
        const cut = std.mem.lastIndexOfScalar(u8, s.name, '_');
        up.* = if (cut) |c| index.get(s.name[0..c]) else null;
        if (up.*) |u| owns[u] = true;
    }
    var rows: std.ArrayList(Row) = .empty;
    for (sources, parent, owns, 0..) |s, up, has_parts, k| {
        if (up != null and !has_parts) continue;
        var row: Row = .{ .name = s.name, .power = s.power };
        for (sources, parent, owns) |x, u, deep| {
            if (u != @as(u32, @intCast(k)) or deep) continue;
            row.parts[@backingInt(kindOf(x.name[s.name.len + 1 ..]))] += x.power;
        }
        if (!has_parts) row.parts[@backingInt(Kind.thermal)] = s.power;
        try rows.append(a, row);
    }
    std.mem.sort(Row, rows.items, {}, Row.more);
    assert(rows.items.len <= sources.len);
    return rows.items;
}

/// The schematic path of simulator device `name`, else the name.
fn pathOf(devices: ?*const run_mod.op_save.Devices, name: []const u8) []const u8 {
    const d = devices orelse return name;
    for (0..d.rows.items.len) |i| {
        const own = d.name(i);
        const n = if (own.len > 0 and own[0] == '@') own[1..] else own;
        if (std.ascii.eqlIgnoreCase(n, name)) return d.path(i);
    }
    return name;
}

test "a device's parts are told apart; a device named like a part is its own" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const rows = try group(arena.allocator(), &.{
        .{ .name = "m9_rd", .power = 0 },        .{ .name = "m9_id", .power = 2 },
        .{ .name = "m9_1overf", .power = 5 },    .{ .name = "m9", .power = 7 },
        .{ .name = "r1_thermal", .power = 1 },   .{ .name = "r1", .power = 1 },
        .{ .name = "r1_x_thermal", .power = 3 }, .{ .name = "r1_x_1overf", .power = 1 },
        .{ .name = "r1_x", .power = 4 },
    });
    try t.expectEqual(@as(usize, 3), rows.len);
    try t.expectEqualStrings("m9", rows[0].name);
    try t.expectEqualSlices(f64, &.{ 2, 5, 0 }, &rows[0].parts);
    try t.expectEqualStrings("r1_x", rows[1].name);
    try t.expectEqualSlices(f64, &.{ 3, 1, 0 }, &rows[1].parts);
    try t.expectEqualSlices(f64, &.{ 1, 0, 0 }, &rows[2].parts);
}
