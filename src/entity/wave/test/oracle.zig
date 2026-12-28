//! Oracle 1: binary and ASCII `.raw` of the same simulation agree. Backed by independent checks of
//! the decoded numbers: ngspice and Xyce agree on the same deck, the series RLC response matches
//! its closed form, HSPICE agrees with ngspice and its swept source equals the scale.

const std = @import("std");
const wave = @import("../wave.zig");
const u = @import("util.zig");

const testing = std.testing;
const gpa = u.gpa;
const RawPlot = wave.RawPlot;
const Step = wave.Step;
const libm = @import("../../expr/expr.zig").libm;

/// Fixture infix and the relative precision of that simulator's ASCII output.
const flavours = [_]struct { []const u8, f64 }{ .{ "", 1e-14 }, .{ ".xyce", 1e-8 } };
const decks = [_][]const u8{ "rc_tran", "rlc_ac", "dc_step" };

fn expectSame(bin: []const RawPlot, asc: []const RawPlot, rtol: f64, xyce: bool) !void {
    try testing.expectEqual(bin.len, asc.len);
    for (bin, asc) |*b, *a| {
        // Xyce's binary and ASCII writers word `Plotname:` differently for `.step` runs.
        if (!xyce) try testing.expectEqualStrings(b.name, a.name);
        try testing.expectEqual(b.vars.len, a.vars.len);
        for (b.vars, a.vars) |x, y| {
            try testing.expectEqualStrings(x.name, y.name);
            try testing.expectEqual(x.kind, y.kind);
        }
        try testing.expectEqual(b.complex, a.complex);
        try testing.expectEqual(b.len(), a.len());
        try testing.expectEqualSlices(Step, b.steps, a.steps);
        for (0..b.vars.len) |v| {
            for (b.col(v), a.col(v)) |x, y| try testing.expect(u.close(x, y, rtol));
            for (b.colIm(v), a.colIm(v)) |x, y| try testing.expect(u.close(x, y, rtol));
        }
    }
}

test "binary and ascii agree" {
    for (flavours) |f| for (decks) |deck| {
        var name: [64]u8 = undefined;
        var bin = try u.fixture(try std.fmt.bufPrint(&name, "{s}{s}.bin.raw", .{ deck, f[0] }));
        defer wave.freePlots(gpa, &bin);
        var asc = try u.fixture(try std.fmt.bufPrint(&name, "{s}{s}.ascii.raw", .{ deck, f[0] }));
        defer wave.freePlots(gpa, &asc);
        try expectSame(bin.items, asc.items, f[1], f[0].len > 0);
    };
}

fn steps(pairs: []const [2]u32) [8]Step {
    var s: [8]Step = undefined;
    for (pairs, 0..) |p, i| s[i] = .{ .start = p[0], .end = p[1] };
    return s;
}

test "fixtures have the expected shape" {
    var ac = try u.fixture("rlc_ac.bin.raw");
    defer wave.freePlots(gpa, &ac);
    const a = &ac.items[0];
    try testing.expect(a.complex and a.len() == 101 and a.vars[0].kind == .frequency);
    var xac = try u.fixture("rlc_ac.xyce.ascii.raw");
    defer wave.freePlots(gpa, &xac);
    try testing.expect(xac.items[0].complex);
    try testing.expectEqualStrings("OUT", xac.items[0].vars[4].name);
    var ng = try u.fixture("dc_step.ascii.raw");
    defer wave.freePlots(gpa, &ng);
    try testing.expectEqual(@as(usize, 3), ng.items.len);
    const s3 = steps(&.{ .{ 0, 41 }, .{ 41, 82 }, .{ 82, 123 } });
    try testing.expectEqualSlices(Step, s3[0..3], ng.items[0].steps);
    try wave.groupDatasets(gpa, &ng);
    try testing.expectEqual(@as(usize, 1), ng.items.len);
    try testing.expectEqual(@as(usize, 5), ng.items[0].steps.len);
    try testing.expectEqual(@as(usize, 123 + 21 + 21), ng.items[0].len());
    var xy = try u.fixture("dc_step.xyce.bin.raw");
    defer wave.freePlots(gpa, &xy);
    try wave.groupDatasets(gpa, &xy);
    const x3 = steps(&.{ .{ 0, 21 }, .{ 21, 42 }, .{ 42, 63 } });
    try testing.expectEqual(@as(usize, 1), xy.items.len);
    try testing.expectEqualSlices(Step, x3[0..3], xy.items[0].steps);
}

/// Complex `(re, im)` of the series-RLC transfer `Zc / (R + ZL + Zc)` at `f` Hz.
pub fn rlc(f: f64) [2]f64 {
    const r = 10.0;
    const l = 10e-6;
    const c = 100e-9;
    const w = 2.0 * std.math.pi * f;
    const zc_re = 0.0;
    const zc_im = -1.0 / (w * c);
    const d_re = r;
    const d_im = w * l - 1.0 / (w * c);
    const m = d_re * d_re + d_im * d_im;
    return .{ (zc_re * d_re + zc_im * d_im) / m, (zc_im * d_re - zc_re * d_im) / m };
}

test "AC matches the closed form in both simulators" {
    for ([_][2][]const u8{
        .{ "rlc_ac.bin.raw", "v(out)" },
        .{ "rlc_ac.xyce.bin.raw", "OUT" },
    }) |c| {
        var l = try u.fixture(c[0]);
        defer wave.freePlots(gpa, &l);
        const p = &l.items[0];
        const v = p.findVar(c[1]).?;
        for (0..p.len()) |k| {
            const want = rlc(p.scale()[k]);
            const s = [2]f64{ p.col(v)[k], p.colIm(v)[k] };
            try testing.expect(
                libm.hypot(s[0] - want[0], s[1] - want[1]) <= 1e-6 * libm.hypot(want[0], want[1]),
            );
        }
    }
}

/// `y(t)` of column `v` of `p`, linear between points (clamped to the ends).
fn at(p: *const RawPlot, v: usize, t: f64) f64 {
    const x = p.scale();
    const k = std.math.clamp(wave.partitionLess(x, t), 1, x.len - 1);
    const x0 = x[k - 1];
    const x1 = x[k];
    const y0 = p.col(v)[k - 1];
    const y1 = p.col(v)[k];
    return y0 + (y1 - y0) * (t - x0) / (x1 - x0);
}

const times = [_]f64{ 0.5e-6, 3e-6, 6.02e-6, 9e-6, 13e-6, 19.5e-6 };

test "ngspice and Xyce agree on the RC transient" {
    var ng = try u.fixture("rc_tran.bin.raw");
    defer wave.freePlots(gpa, &ng);
    var xy = try u.fixture("rc_tran.xyce.bin.raw");
    defer wave.freePlots(gpa, &xy);
    const vn = ng.items[0].findVar("v(out)").?;
    const vx = xy.items[0].findVar("OUT").?;
    for (times) |t| try testing.expect(
        @abs(at(&ng.items[0], vn, t) - at(&xy.items[0], vx, t)) < 2e-3,
    );
}

// ---- HSPICE ----

test "HSPICE AC matches the closed form and ngspice's frequencies" {
    var h = try u.fixture("rlc_ac.hspice.ac0");
    defer wave.freePlots(gpa, &h);
    var ng = try u.fixture("rlc_ac.bin.raw");
    defer wave.freePlots(gpa, &ng);
    const p = &h.items[0];
    try testing.expectEqualStrings("AC Analysis", p.name);
    try testing.expect(p.complex);
    try testing.expectEqual(wave.VarKind.frequency, p.vars[0].kind);
    try testing.expectEqual(ng.items[0].len(), p.len());
    const v = p.findVar("v(out)").?;
    try testing.expectEqual(wave.VarKind.voltage, p.vars[v].kind);
    try testing.expectEqual(wave.VarKind.current, p.vars[p.findVar("i(v1)").?].kind);
    for (0..p.len()) |k| {
        const f = p.scale()[k];
        try testing.expect(@abs(f - ng.items[0].scale()[k]) <= 1e-6 * f);
        const want = rlc(f);
        const d = libm.hypot(p.col(v)[k] - want[0], p.colIm(v)[k] - want[1]);
        try testing.expect(d <= 1e-5 * libm.hypot(want[0], want[1]));
    }
}

test "HSPICE transient agrees with ngspice" {
    var h = try u.fixture("rc_tran.hspice.tr0");
    defer wave.freePlots(gpa, &h);
    var ng = try u.fixture("rc_tran.bin.raw");
    defer wave.freePlots(gpa, &ng);
    const p = &h.items[0];
    try testing.expectEqualStrings("Transient Analysis", p.name);
    try testing.expect(!p.complex);
    try testing.expectEqual(wave.VarKind.time, p.vars[0].kind);
    try testing.expectEqualStrings("v(0)", p.vars[1].name);
    try testing.expect(@abs(p.scale()[p.len() - 1] - 20e-6) < 1e-12);
    const v = p.findVar("v(out)").?;
    const vn = ng.items[0].findVar("v(out)").?;
    for (times) |t| try testing.expect(@abs(at(p, v, t) - at(&ng.items[0], vn, t)) < 5e-3);
}

test "each HSPICE sweep block is a plot and they group into steps" {
    var blocks = try u.fixture("dc_step.hspice.sw0");
    defer wave.freePlots(gpa, &blocks);
    try testing.expectEqual(@as(usize, 3), blocks.items.len);
    for (blocks.items) |*b| try testing.expect(b.len() == 41 and !b.complex);
    try testing.expectEqualStrings("DC transfer characteristic", blocks.items[0].name);
    var ng = try u.fixture("dc_step.ascii.raw");
    defer wave.freePlots(gpa, &ng);
    try wave.groupDatasets(gpa, &blocks);
    try testing.expectEqual(@as(usize, 1), blocks.items.len);
    const s3 = steps(&.{ .{ 0, 41 }, .{ 41, 82 }, .{ 82, 123 } });
    try testing.expectEqualSlices(Step, s3[0..3], blocks.items[0].steps);
    const g = &blocks.items[0];
    const va = g.findVar("v(a)").?;
    const na = ng.items[0].findVar("v(a)").?;
    for (0..123) |k| try testing.expect(@abs(g.col(va)[k] - ng.items[0].col(na)[k]) < 1e-4);
    var p = try u.fixture("dc_param.hspice.sw0");
    defer wave.freePlots(gpa, &p);
    try testing.expectEqual(@as(usize, 2), p.items.len);
    for (p.items) |*b| {
        try testing.expectEqualSlices(f64, b.scale(), b.col(b.findVar("v(in)").?));
        try testing.expectEqual(@as(usize, 21), b.len());
    }
}

test "HSPICE files one after another read as one" {
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(gpa);
    for ([_][]const u8{ "rlc_ac.hspice.ac0", "dc_param.hspice.sw0", "rc_tran.hspice.tr0" }) |f| {
        const b = try u.readFixture(f);
        defer gpa.free(b);
        try all.appendSlice(gpa, b);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: wave.Diag = .init(arena.allocator());
    var plots = try wave.parseRaw(gpa, all.items, &d);
    defer wave.freePlots(gpa, &plots);
    const want = [_][]const u8{
        "AC Analysis",
        "DC transfer characteristic",
        "DC transfer characteristic",
        "Transient Analysis",
    };
    try testing.expectEqual(want.len, plots.items.len);
    for (want, plots.items) |w, *p| try testing.expectEqualStrings(w, p.name);
    const ac = try u.readFixture("rlc_ac.hspice.ac0");
    defer gpa.free(ac);
    try expectFails(ac[0 .. ac.len - 20], &d);
    try expectFails(ac[0..std.mem.indexOf(u8, ac, "$&%#").?], &d);
}

fn expectFails(bytes: []const u8, d: *wave.Diag) !void {
    var l = wave.parseRaw(gpa, bytes, d) catch |e| {
        if (e == error.OutOfMemory) return e;
        return;
    };
    wave.freePlots(gpa, &l);
    return error.TestUnexpectedResult;
}
