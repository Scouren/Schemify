//! The raw reader: each header field, both encodings, and every malformed file refused by its
//! cause.
// tidy: allow-file(allocation-in-loop) test inputs built per case

const std = @import("std");
const wave = @import("../wave.zig");
const u = @import("util.zig");

const testing = std.testing;
const gpa = u.gpa;
const RawPlot = wave.RawPlot;

const ngspice_ascii =
    "Title: rc lowpass\n" ++
    "Date: today\n" ++
    "Plotname: Transient Analysis\n" ++
    "Flags: real\n" ++
    "No. Variables: 3\n" ++
    "No. Points: 4\n" ++
    "Variables:\n" ++
    "\t0\ttime\ttime\n" ++
    "\t1\tv(out)\tvoltage\n" ++
    "\t2\ti(vdd)\tcurrent\n" ++
    "Values:\n" ++
    "0\t0.0\n" ++
    "\t0.0\n" ++
    "\t1e-3\n" ++
    "1\t1e-9\n" ++
    "\t0.5\n" ++
    "\t2e-3\n" ++
    "2\t2e-9\n" ++
    "\t0.8\n" ++
    "\t3e-3\n" ++
    "3\t3e-9\n" ++
    "\t0.95\n" ++
    "\t4e-3\n";

/// The outcome of parsing `bytes`: the plots, or the error and its display text.
const Parsed = struct {
    plots: std.ArrayList(RawPlot) = .empty,
    err: ?wave.RawError = null,
    msg: []const u8 = "",
    arena: std.heap.ArenaAllocator,

    fn deinit(p: *Parsed) void {
        wave.freePlots(gpa, &p.plots);
        p.arena.deinit();
    }
};

fn parse(bytes: []const u8) !Parsed {
    var out: Parsed = .{ .arena = .init(gpa) };
    var d: wave.Diag = .init(out.arena.allocator());
    out.plots = wave.parseRaw(gpa, bytes, &d) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => |re| {
            out.err = re;
            var w: std.Io.Writer.Allocating = .init(out.arena.allocator());
            try d.write(re, &w.writer);
            out.msg = w.written();
            return out;
        },
    };
    return out;
}

fn ngspiceBinary(rows: []const [2]f64) ![]u8 {
    var f: std.ArrayList(u8) = .empty;
    const head = "Title: t\nPlotname: Transient Analysis\nFlags: real\n" ++
        "Command: version ngspice-44\nNo. Variables: 2\nNo. Points: {d}\n" ++
        "Variables:\n\t0\ttime\ttime\n\t1\tv(out)\tvoltage\nBinary:\n";
    try f.print(gpa, head, .{rows.len});
    for (rows) |r| for (r) |v| try f.appendSlice(
        gpa,
        std.mem.asBytes(&std.mem.nativeToLittle(u64, @bitCast(v))),
    );
    return f.toOwnedSlice(gpa);
}

test "ascii round trip" {
    var p = try parse(ngspice_ascii);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.plots.items.len);
    const q = &p.plots.items[0];
    try testing.expectEqual(@as(usize, 4), q.len());
    try testing.expectEqual(@as(usize, 3), q.vars.len);
    try testing.expectEqualStrings("v(out)", q.vars[1].name);
    try testing.expectEqual(wave.VarKind.voltage, q.vars[1].kind);
    try testing.expectEqualSlices(f64, &.{ 0, 1e-9, 2e-9, 3e-9 }, q.scale());
    try testing.expectEqualSlices(f64, &.{ 0, 0.5, 0.8, 0.95 }, q.col(1));
    try testing.expectEqualSlices(f64, &.{ 1e-3, 2e-3, 3e-3, 4e-3 }, q.col(2));
    try testing.expectEqualSlices(wave.Step, &.{.{ .start = 0, .end = 4 }}, q.steps);
    try testing.expectEqual(@as(?usize, 1), q.findVar("V(OUT)"));
}

test "binary Spectre nutbin is big-endian" {
    const header = "Title: // tb\nPlotname: Transient Analysis `tran1': time = (0 s -> 5 ms)\n" ++
        "Flags: real\nNo. Variables: 2\nNo. Points: 3\n" ++
        "Variables:\t0\ttime\ts\n\t\t1\tout\tV plot=0 grid=0\nBinary:\n";
    const rows = [_][2]f64{ .{ 0, 0 }, .{ 2.5e-3, 0.53 }, .{ 5e-3, 0.7802 } };
    for ([_]std.builtin.Endian{ .big, .little }) |e| {
        var f: std.ArrayList(u8) = .empty;
        defer f.deinit(gpa);
        try f.appendSlice(gpa, header);
        for (rows) |r| for (r) |v| {
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, @bitCast(v), e);
            try f.appendSlice(gpa, &b);
        };
        var p = try parse(f.items);
        defer p.deinit();
        const q = &p.plots.items[0];
        const out = q.findVar("out").?;
        try testing.expectEqualSlices(f64, &.{ 0, 2.5e-3, 5e-3 }, q.col(0));
        try testing.expectEqualSlices(f64, &.{ 0, 0.53, 0.7802 }, q.col(out));
    }
}

test "binary ngspice" {
    const bytes = try ngspiceBinary(&.{ .{ 0, 1 }, .{ 1e-9, 2 }, .{ 2e-9, 3 } });
    defer gpa.free(bytes);
    var p = try parse(bytes);
    defer p.deinit();
    try testing.expectEqualSlices(f64, &.{ 0, 1e-9, 2e-9 }, p.plots.items[0].scale());
    try testing.expectEqualSlices(f64, &.{ 1, 2, 3 }, p.plots.items[0].col(1));
}

test "binary LTspice UTF-16 f32 abs time" {
    const header = "Title: * tb\nDate: x\nPlotname: Transient Analysis\nFlags: real forward\n" ++
        "No. Variables: 2\nNo. Points: 3\nOffset: 0\nCommand: Linear Technology LTspice XVII\n" ++
        "Variables:\n\t0\ttime\ttime\n\t1\tV(out)\tvoltage\nBinary:\n";
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(gpa);
    for (header) |c| try f.appendSlice(gpa, &.{ c, 0 });
    const rows = [_]struct { f64, f32 }{ .{ 0, 0.1 }, .{ -1e-9, 0.2 }, .{ 2e-9, 0.3 } };
    for (rows) |r| {
        try f.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u64, @bitCast(r[0]))));
        try f.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, @bitCast(r[1]))));
    }
    var p = try parse(f.items);
    defer p.deinit();
    const q = &p.plots.items[0];
    try testing.expectEqualSlices(f64, &.{ 0, 1e-9, 2e-9 }, q.scale());
    try testing.expect(@abs(q.col(1)[0] - 0.1) < 1e-6 and @abs(q.col(1)[2] - 0.3) < 1e-6);
}

test "complex ascii, both comma styles" {
    for ([_][]const u8{ ",", ", " }) |sep| {
        const fmt = "Title: ac\nPlotname: AC Analysis\nFlags: complex\n" ++
            "No. Variables: 2\nNo. Points: 2\nVariables:\n" ++
            "\t0\tfrequency\tfrequency\n\t1\tv(out)\tvoltage\n" ++
            "Values:\n0\t1.0{s}0.0\n\t0.5{s}-0.5\n1\t10.0{s}0.0\n\t0.1{s}-0.2\n";
        const f = try std.fmt.allocPrint(gpa, fmt, .{ sep, sep, sep, sep });
        defer gpa.free(f);
        var p = try parse(f);
        defer p.deinit();
        const q = &p.plots.items[0];
        try testing.expect(q.complex);
        try testing.expectEqualSlices(f64, &.{ 1, 10 }, q.scale());
        try testing.expectEqualSlices(f64, &.{ 0.5, 0.1 }, q.col(1));
        try testing.expectEqualSlices(f64, &.{ -0.5, -0.2 }, q.colIm(1));
    }
}

test "sweep steps detected" {
    const bytes = try ngspiceBinary(
        &.{ .{ 0, 1 }, .{ 1e-9, 2 }, .{ 2e-9, 3 }, .{ 0, 10 }, .{ 1e-9, 20 }, .{ 2e-9, 30 } },
    );
    defer gpa.free(bytes);
    var p = try parse(bytes);
    defer p.deinit();
    try testing.expectEqualSlices(
        wave.Step,
        &.{ .{ .start = 0, .end = 3 }, .{ .start = 3, .end = 6 } },
        p.plots.items[0].steps,
    );
}

test "multiple blocks appended" {
    var p = try parse(ngspice_ascii ++ ngspice_ascii);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.plots.items.len);
    try testing.expectEqualSlices(f64, &.{ 0, 0.5, 0.8, 0.95 }, p.plots.items[1].col(1));
}

fn expectErr(bytes: []const u8, want: wave.RawError) !void {
    var p = try parse(bytes);
    defer p.deinit();
    try testing.expectEqual(@as(?wave.RawError, want), p.err);
}

test "malformed inputs fail with declared errors" {
    const f = try ngspiceBinary(&.{ .{ 0, 1 }, .{ 1e-9, 2 } });
    defer gpa.free(f);
    try expectErr(f[0 .. f.len - 4], error.Truncated);
    try expectErr("", error.Empty);
    try expectErr("\n\n  \n", error.NoPlots);
    var huge = try parse("No. Variables: 4000000\nNo. Points: 4000000000\nVariables:\n");
    defer huge.deinit();
    try testing.expect(huge.err != null);
    try expectErr(
        "No. Variables: 1\nNo. Points: 4000000000\nVariables:\n 0 t time\nBinary:\n",
        error.Truncated,
    );
    var bad = ngspice_ascii.*;
    const at = std.mem.indexOf(u8, &bad, "\n1\t").?;
    bad[at + 1] = '7';
    var p = try parse(&bad);
    defer p.deinit();
    try testing.expectEqual(@as(?wave.RawError, error.Values), p.err);
    try testing.expectEqualStrings("malformed ascii values at point 1", p.msg);
    var odd = try parse(&.{ 'T', 0, 'i' });
    defer odd.deinit();
    try testing.expect(odd.err != null);
    var multi = try parse("Plotnämé: x\nNo. ü");
    defer multi.deinit();
    try testing.expect(multi.err != null);
}

// ---- plots ----

fn plotOf(names: []const []const u8, kinds: []const wave.VarKind, re: []const f64) !RawPlot {
    return named("t", names, kinds, re);
}

fn named(
    name: []const u8,
    names: []const []const u8,
    kinds: []const wave.VarKind,
    re: []const f64,
) !RawPlot {
    var vars: [8]wave.Variable = undefined;
    for (names, kinds, 0..) |n, k, i| vars[i] = .{ .name = n, .kind = k };
    var d: wave.Diag = .init(gpa);
    return RawPlot.fromColumns(gpa, name, vars[0..names.len], try gpa.dupe(f64, re), &.{}, &d);
}

fn expectSteps(x: []const f64, want: []const [2]u32) !void {
    var p = try plotOf(&.{"t"}, &.{.time}, x);
    defer p.deinit(gpa);
    try testing.expectEqual(want.len, p.steps.len);
    for (want, p.steps) |w, s| try testing.expectEqual(w, [2]u32{ s.start, s.end });
}

test "steps split on reversal only" {
    try expectSteps(&.{ 0, 1, 2, 0, 1, 2 }, &.{ .{ 0, 3 }, .{ 3, 6 } });
    try expectSteps(&.{ 2, 1, 0 }, &.{.{ 0, 3 }});
    try expectSteps(&.{ 0, 0, 1, 1, 2 }, &.{.{ 0, 5 }});
    try expectSteps(&.{5}, &.{.{ 0, 1 }});
    try expectSteps(&.{ 2, 0, 0, 2, 0 }, &.{ .{ 0, 3 }, .{ 3, 5 } });
    try expectSteps(&.{ 0, std.math.nan(f64), 1 }, &.{.{ 0, 3 }});
}

test "type fields classify ignoring case" {
    const cases = [_]struct { []const u8, wave.VarKind }{
        .{ " TIME ", .time },            .{ "frequency", .frequency },    .{ "Voltage", .voltage },
        .{ "device_current", .current }, .{ "subckt_current", .current }, .{ "notype", .other },
        .{ "", .other },
    };
    for (cases) |c| try testing.expectEqual(c[1], wave.VarKind.fromTypeStr(c[0]));
}

test "signal lookup follows simulator naming" {
    var p = try plotOf(
        &.{ "time", "v(out)", "OUT2", "V1#branch", "i(l1)", "pow" },
        &.{ .time, .voltage, .voltage, .current, .current, .other },
        &@as([6]f64, @splat(0)),
    );
    defer p.deinit(gpa);
    try testing.expectEqual(@as(?usize, 1), p.findSignal(.v, "OUT"));
    try testing.expectEqual(@as(?usize, 2), p.findSignal(.v, "out2"));
    try testing.expectEqual(@as(?usize, 3), p.findSignal(.i, "v1"));
    try testing.expectEqual(@as(?usize, 4), p.findSignal(.i, "L1"));
    try testing.expectEqual(@as(?usize, 5), p.findSignal(.v, "pow"));
    try testing.expectEqual(@as(?usize, null), p.findSignal(.v, "l1"));
    try testing.expectEqual(@as(?usize, null), p.findSignal(.v, "v1"));
    try testing.expectEqual(@as(?usize, null), p.findSignal(.i, "out"));
    try testing.expectEqual(@as(?usize, null), p.findSignal(.op, "pow"));
}

test "fromColumns rejects ragged and empty" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: wave.Diag = .init(arena.allocator());
    const v = [_]wave.Variable{
        .{ .name = "t", .kind = .time },
        .{ .name = "a", .kind = .voltage },
    };
    try testing.expectError(
        error.Header,
        RawPlot.fromColumns(gpa, "x", &v, try gpa.dupe(f64, &.{ 0, 0, 0 }), &.{}, &d),
    );
    try testing.expectError(error.Header, RawPlot.fromColumns(gpa, "x", &v, &.{}, &.{}, &d));
    try testing.expectError(
        error.Header,
        RawPlot.fromColumns(gpa, "x", &.{}, try gpa.dupe(f64, &.{1}), &.{}, &d),
    );
    try testing.expectError(
        error.Header,
        RawPlot.fromColumns(
            gpa,
            "x",
            &v,
            try gpa.dupe(f64, &.{ 0, 0, 0, 0 }),
            try gpa.dupe(f64, &.{ 0, 0 }),
            &d,
        ),
    );
    try testing.expectEqualStrings("imaginary part has a different length", d.msg);
    var ok = try RawPlot.fromColumns(gpa, "x", &v, try gpa.dupe(f64, &.{ 0, 1, 5, 6 }), &.{}, &d);
    defer ok.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), ok.len());
    try testing.expectEqualSlices(f64, &.{ 5, 6 }, ok.col(1));
    try testing.expectEqual(@as(usize, 0), ok.colIm(1).len);
}

test "grouping merges only compatible neighbours" {
    var l: std.ArrayList(RawPlot) = .empty;
    defer wave.freePlots(gpa, &l);
    const k = [_]wave.VarKind{ .time, .voltage };
    try l.append(gpa, try named("a", &.{ "time", "x" }, &k, &.{ 0, 1, 10, 11 }));
    try l.append(gpa, try named("b", &.{ "time", "X" }, &k, &.{ 0, 1, 2, 20, 21, 22 }));
    try l.append(gpa, try named("c", &.{ "time", "y" }, &k, &.{ 0, 1, 30, 31 }));
    try wave.groupDatasets(gpa, &l);
    try testing.expectEqual(@as(usize, 2), l.items.len);
    try testing.expectEqualSlices(
        wave.Step,
        &.{ .{ .start = 0, .end = 2 }, .{ .start = 2, .end = 5 } },
        l.items[0].steps,
    );
    try testing.expectEqualSlices(f64, &.{ 10, 11, 20, 21, 22 }, l.items[0].col(1));
    try testing.expectEqualSlices(f64, &.{ 0, 1, 0, 1, 2 }, l.items[0].scale());
    try testing.expectEqualStrings("a", l.items[0].name);
    try testing.expectEqualStrings("c", l.items[1].name);
    var empty: std.ArrayList(RawPlot) = .empty;
    try wave.groupDatasets(gpa, &empty);
    try testing.expectEqual(@as(usize, 0), empty.items.len);
}
