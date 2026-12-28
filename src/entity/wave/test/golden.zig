//! Goldens (tests/fixtures/wave/golden/PROVENANCE): every fixture and crafted input parsed (plot
//! digests or error texts), 2000 mutated fixtures (the generator is mirrored line for line from
//! `wave-oracle`), and 16 random request sequences of 300 requests over four dataset sets (outcome
//! text and a digest of every table and readout after each request, then a reload).
// tidy: allow-file(allocation-in-loop) test-only text building
// tidy: allow-file(missing-reserve) test-only text building

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../../text/text.zig");
const wave = @import("../wave.zig");
const u = @import("util.zig");
const fuzz = @import("fuzz.zig");

const testing = std.testing;
const gpa = u.gpa;
const Out = std.Io.Writer.Allocating;
const DebugStr = text.unicode.DebugStr;

const fnv0: u64 = 0xcbf29ce484222325;

fn fnv(h0: u64, b: []const u8) u64 {
    var h = h0;
    for (b) |x| {
        h ^= x;
        h *%= 0x100000001b3;
    }
    return h;
}

fn fnvF64s(h0: u64, xs: []const f64) u64 {
    var h = h0;
    for (xs) |x| h = fnv(h, std.mem.asBytes(&std.mem.nativeToLittle(u64, @bitCast(x))));
    return h;
}

/// The oracle's `outcome`: plot digests or `err <display>`.
fn outcome(w: *std.Io.Writer, bytes: []const u8) !void {
    assert(w.buffer.len > 0 or w.end == 0);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: wave.Diag = .init(arena.allocator());
    var plots = wave.parseRaw(gpa, bytes, &d) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => |re| {
            try w.writeAll("err ");
            return d.write(re, w);
        },
    };
    defer wave.freePlots(gpa, &plots);
    try w.print("ok {d}", .{plots.items.len});
    for (plots.items) |*p| {
        try w.print(" | {f} {} {d}", .{ DebugStr{ .s = p.name }, p.complex, p.len() });
        for (p.vars) |v| try w.print(" {f}:{d}", .{ DebugStr{ .s = v.name }, @backingInt(v.kind) });
        try w.writeAll(" s");
        for (p.steps) |s| try w.print(" {d}-{d}", .{ s.start, s.end });
        var h = fnv0;
        for (0..p.vars.len) |v| h = fnvF64s(fnvF64s(h, p.col(v)), p.colIm(v));
        try w.print(" h {x:0>16}", .{h});
    }
}

fn expectLine(lines: *std.mem.SplitIterator(u8, .scalar), got: []const u8) !void {
    const want = lines.next() orelse return error.TestUnexpectedResult;
    if (!std.mem.eql(u8, want, got)) {
        std.debug.print("want: {s}\ngot:  {s}\n", .{ want, got });
        return error.TestExpectedEqual;
    }
}

test "every fixture and crafted input reads as recorded" {
    const golden = try u.readFixture("golden/raw.txt");
    defer gpa.free(golden);
    var lines = std.mem.splitScalar(u8, golden, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        const key = line[0..tab];
        var out: Out = .init(gpa);
        defer out.deinit();
        if (std.mem.endsWith(u8, key, " grouped")) {
            var l = try u.fixture(key[0 .. key.len - 8]);
            defer wave.freePlots(gpa, &l);
            try wave.groupDatasets(gpa, &l);
            try out.writer.print("{d}", .{l.items.len});
            for (l.items) |*p| try out.writer.print(" {d}:{d}", .{ p.len(), p.steps.len });
        } else {
            var nb: [128]u8 = undefined;
            const name = if (std.mem.startsWith(u8, key, "cases/")) try std.fmt.bufPrint(
                &nb,
                "golden/{s}",
                .{key},
            ) else key;
            const bytes = try u.readFixture(name);
            defer gpa.free(bytes);
            try outcome(&out.writer, bytes);
        }
        var one = std.mem.splitScalar(u8, line[tab + 1 ..], '\n');
        try expectLine(&one, out.written());
    }
}

test "2000 mutated fixtures read as recorded" {
    const golden = try u.readFixture("golden/mutations.txt");
    defer gpa.free(golden);
    var lines = std.mem.splitScalar(u8, golden, '\n');
    var files: [fuzz.seeds.len][]u8 = undefined;
    for (&files, fuzz.seeds) |*f, s| f.* = try u.readFixture(s);
    defer for (files) |f| gpa.free(f);
    const special = [_]u8{ '\n', ',', '9', '-', 'e' };
    var r: u.Rng = .{ .s = 0x0dd5_eed5 };
    for (0..2000) |_| {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(gpa);
        try b.appendSlice(gpa, files[r.below(fuzz.seeds.len)]);
        for (0..1 + r.below(5)) |_| {
            const at: usize = @truncate(r.next());
            var m: fuzz.Mutation = undefined;
            var ins: [12]u8 = undefined;
            switch (r.below(4)) {
                0 => m = .{ .flip = .{ .at = at, .byte = @truncate(r.next()) } },
                1 => m = .{ .truncate = at },
                2 => {
                    const n = 1 + r.below(11);
                    for (ins[0..n]) |*c| c.* = if (r.coin()) special[r.below(5)] else @truncate(
                        r.next(),
                    );
                    m = .{ .insert = .{ .at = at, .bytes = ins[0..n] } };
                },
                else => m = .{ .remove = .{ .at = at, .len = 1 + r.below(63) } },
            }
            try fuzz.mutate(&b, &.{m});
        }
        var out: Out = .init(gpa);
        defer out.deinit();
        try outcome(&out.writer, b.items);
        try expectLine(&lines, out.written());
    }
}

// ---- request sequences ----

const srcs = [_][]const u8{
    "v(out)",
    "v(in)",
    "i(v1)",
    "2 * v(out)",
    "fft(v(out))",
    "ymax(v(in))",
    "{v(in), v(out)}",
    "v(nope)",
    "db(v(out))",
    "v(a)",
    "v(out) > 0.5",
    "x + 1",
    "{v(in)}",
    "cplx(1, -2)",
    "-1 - v(in)",
};
const nan = std.math.nan(f64);

fn props(r: *u.Rng) wave.PaneProps {
    const modes = [_]wave.PaneMode{ .analog, .digital, .histogram };
    const mode = modes[r.below(3)];
    const threshold = if (r.below(10) == 0) nan else r.float(-1, 2);
    const radix: wave.Radix = if (r.coin()) .dec else .hex;
    const bins: u16 = @intCast(r.below(40));
    const locked = r.coin();
    const step: ?u32 = if (r.coin()) null else @intCast(r.below(5));
    return .{
        .mode = mode,
        .threshold = threshold,
        .radix = radix,
        .bins = bins,
        .locked = locked,
        .step = step,
    };
}

fn request(r: *u.Rng, nt: usize, np: usize, nd: usize) wave.Request {
    assert(nt <= wave.max_traces);
    assert(np >= 1);
    const k = r.below(26);
    const t: u8 = @intCast(r.below(nt + 1));
    const p: u8 = @intCast(r.below(np + 1));
    return switch (k) {
        0...3 => blk: {
            const src = srcs[r.below(srcs.len)];
            const ds: u8 = @intCast(r.below(nd + 1));
            break :blk .{ .add_trace = .{ .src = src, .dataset = ds, .pane = p } };
        },
        4 => .{ .remove_trace = t },
        5 => .{ .move_trace = .{ .trace = t, .pane = p } },
        6 => .{ .set_style = .{ .trace = t, .style = if (r.coin()) .bold else .thin } },
        7 => .{ .set_color = .{ .trace = t, .color = wave.palette[r.below(16)] } },
        8 => .add_pane,
        9 => .{ .remove_pane = p },
        10 => .{ .set_pane = .{ .pane = p, .props = props(r) } },
        11, 12 => blk: {
            const at = r.float(0, 1);
            const factor = r.float(0.1, 3);
            break :blk if (k == 11) .{
                .zoom_x = .{ .pane = p, .at = at, .factor = factor },
            } else .{ .zoom_y = .{ .pane = p, .at = at, .factor = factor } };
        },
        13, 14 => blk: {
            const by = r.float(-1, 1);
            break :blk if (k == 13) .{
                .pan_x = .{ .pane = p, .by = by },
            } else .{ .pan_y = .{ .pane = p, .by = by } };
        },
        15, 16 => blk: {
            const from = r.float(0, 1);
            const to = r.float(0, 1);
            break :blk if (k == 15) .{
                .box_x = .{ .pane = p, .from = from, .to = to },
            } else .{ .box_y = .{ .pane = p, .from = from, .to = to } };
        },
        17 => blk: {
            const lo = r.float(-1e-5, 2e-5);
            const hi = r.float(-1e-5, 2e-5);
            break :blk .{ .set_x = .{ .pane = p, .lo = lo, .hi = hi } };
        },
        18 => blk: {
            const lo = r.float(-2, 2);
            const hi = r.float(-2, 2);
            break :blk .{ .set_y = .{ .pane = p, .lo = lo, .hi = hi } };
        },
        19 => .autoscale,
        20 => .{ .autoscale_y = p },
        21 => .{ .log_x = .{ .pane = p, .on = r.coin() } },
        22 => .{ .log_y = .{ .pane = p, .on = r.coin() } },
        23 => blk: {
            const which: wave.Cursor = if (r.coin()) .b else .a;
            const at = if (r.below(4) == 0) nan else r.float(0, 2e-5);
            break :blk .{ .cursor = .{ .which = which, .at = at } };
        },
        24 => blk: {
            const which: wave.Cursor = if (r.coin()) .b else .a;
            const at = if (r.below(4) == 0) nan else r.float(-1, 2);
            break :blk .{ .hcursor = .{ .pane = p, .which = which, .at = at } };
        },
        else => .swap_cursors,
    };
}

const Bits = struct {
    x: f64,
    pub fn format(b: Bits, w: *std.Io.Writer) !void {
        if (std.math.isNan(b.x)) return w.writeAll("-");
        try w.print("{x}", .{@as(u64, @bitCast(b.x))});
    }
};
fn bits(x: ?f64) Bits {
    return .{ .x = x orelse nan };
}
const AxisText = struct {
    a: wave.Axis,
    pub fn format(t: AxisText, w: *std.Io.Writer) !void {
        try w.print("{f} {f} {d}", .{ bits(t.a.lo), bits(t.a.hi), @backingInt(t.a.scale) });
    }
};
fn ax(a: wave.Axis) AxisText {
    return .{ .a = a };
}
const OptInt = struct {
    v: ?u32,
    pub fn format(o: OptInt, w: *std.Io.Writer) !void {
        if (o.v) |v| try w.print("{d}", .{v}) else try w.writeAll("-");
    }
};

/// The oracle's `state`: every table and readout as text.
fn state(w: *std.Io.Writer, v: *const wave.Waves) !void {
    v.check();
    assert(v.panes.len >= 1);
    try w.print("x {f} c {f} {f}\n", .{ ax(v.x), bits(v.cursors[0]), bits(v.cursors[1]) });
    for (0..v.panes.len) |p| {
        const pr = v.panes.props[p];
        const h = v.panes.hcursors[p];
        const k = v.closestStep(@intCast(p), v.xOf(p).at(0.5), v.panes.y[p].at(0.5));
        try w.print("p {f} {f} {d} {f} {d} {d} {d} {f} h {f} {f} k {f}\n", .{
            ax(v.panes.y[p]),      ax(v.xOf(p)), @backingInt(pr.mode),    bits(pr.threshold),
            @backingInt(pr.radix), pr.bins,      @intFromBool(pr.locked), OptInt{ .v = pr.step },
            bits(h[0]),            bits(h[1]),   OptInt{ .v = k },
        });
    }
    for (0..v.traces.len) |i| {
        const c = v.xy(i);
        // As f32: the hypot/log10/powf are glibc's, the port's are libm's (ulps apart).
        var hx = fnv0;
        for ([2][]const f64{ c.x, c.y }) |col| for (col) |e| {
            const f: f32 = @floatCast(e);
            hx = fnv(hx, std.mem.asBytes(&std.mem.nativeToLittle(u32, @bitCast(f))));
        };
        var sh = fnv0;
        for (v.steps(i)) |s| {
            sh = fnv(sh, std.mem.asBytes(&std.mem.nativeToLittle(u32, s.start)));
            sh = fnv(sh, std.mem.asBytes(&std.mem.nativeToLittle(u32, s.end)));
        }
        const p = v.traces.pane[i];
        const at = v.xOf(p).at(0.37);
        var buf: [wave.max_bins]u32 = undefined;
        var hh = fnv0;
        for (v.histogram(i, &buf)) |n| hh = fnv(
            hh,
            std.mem.asBytes(&std.mem.nativeToLittle(u32, n)),
        );
        const ss = v.shownSteps(i);
        try w.print("t {f} 0 {d} {x} {d} {d} {d} {d} {d} {x:0>16} {x:0>16} " ++
            "ss {d} {d} v {f} l {f} hist {x:0>16}\n", .{
            DebugStr{ .s = v.traces.src[i] }, p,                               v.traces.color[i],
            @backingInt(v.traces.style[i]),   v.busBits(i),
            @intFromBool(
                v.traces.eval[i].complex,
            ),
            @intFromBool(v.hasOwnAxis(i)),    c.x.len,                         hx,
            sh,                               ss.start,                        ss.end,
            bits(v.valueAt(i, at)),           OptInt{ .v = v.logicAt(i, at) }, hh,
        });
    }
}

/// Ulps between two f64 bit patterns (ordered).
fn ulps(a: u64, b: u64) u64 {
    const oa: i64 = if (a >> 63 == 1) -@as(
        i64,
        @intCast(a & ~(@as(u64, 1) << 63)),
    ) else @intCast(a);
    const ob: i64 = if (b >> 63 == 1) -@as(
        i64,
        @intCast(b & ~(@as(u64, 1) << 63)),
    ) else @intCast(b);
    return @abs(oa - ob);
}

/// Most ulps an axis end or a readout may drift: the log axes go through the platform's
/// `log10`/`powf` (glibc), the port through expr's ported libm.
const ulp_max = 64;

/// Compares `got` (state text) with the next golden lines: every token exactly, except f64
/// bit patterns on axis lines (`x`, `p`) and readouts (after `v`), which may drift `ulp_max`.
fn expectState(lines: *std.mem.SplitIterator(u8, .scalar), got: []const u8, drift: *usize) !void {
    assert(got.len > 0);
    var gl = std.mem.splitScalar(u8, got, '\n');
    while (gl.next()) |g| {
        if (g.len == 0) continue;
        const want = lines.next() orelse return error.TestUnexpectedResult;
        if (std.mem.eql(u8, want, g)) continue;
        var wt = std.mem.splitScalar(u8, want, ' ');
        var gt = std.mem.splitScalar(u8, g, ' ');
        const axis_line = g[0] == 'x' or g[0] == 'p';
        var prev: []const u8 = "";
        while (gt.next()) |a| {
            const b = wt.next() orelse return mismatch(want, g);
            defer prev = a;
            if (std.mem.eql(u8, a, b)) continue;
            const floaty = (axis_line or std.mem.eql(
                u8,
                prev,
                "v",
            )) and a.len >= 12 and b.len >= 12;
            const x = std.fmt.parseInt(u64, a, 16) catch return mismatch(want, g);
            const y = std.fmt.parseInt(u64, b, 16) catch return mismatch(want, g);
            if (!floaty or ulps(x, y) > ulp_max) return mismatch(want, g);
            drift.* += 1;
        }
        if (wt.next() != null) return mismatch(want, g);
    }
}

fn mismatch(want: []const u8, got: []const u8) error{TestExpectedEqual} {
    std.debug.print("want: {s}\ngot:  {s}\n", .{ want, got });
    return error.TestExpectedEqual;
}

fn expectStateOf(
    lines: *std.mem.SplitIterator(u8, .scalar),
    v: *const wave.Waves,
    drift: *usize,
) !void {
    var out: Out = .init(gpa);
    defer out.deinit();
    try state(&out.writer, v);
    try expectState(lines, out.written(), drift);
}

fn scenario(sc: usize) ![]wave.RawPlot {
    return switch (sc) {
        0 => u.datasets("rc_tran.bin.raw", false),
        1 => u.datasets("rlc_ac.bin.raw", false),
        2 => u.datasets("dc_step.bin.raw", true),
        else => blk: {
            var a = try u.fixture("rc_tran.xyce.bin.raw");
            errdefer wave.freePlots(gpa, &a);
            var b = try u.fixture("rc_tran.hspice.tr0");
            defer b.deinit(gpa);
            try a.appendSlice(gpa, b.items);
            break :blk a.toOwnedSlice(gpa);
        },
    };
}

test "random request sequences match the golden tables after every request" {
    const golden = try u.readFixture("golden/view.txt");
    defer gpa.free(golden);
    var lines = std.mem.splitScalar(u8, golden, '\n');
    const reloads = [_][]const u8{
        "rc_tran.ascii.raw",
        "rlc_ac.ascii.raw",
        "dc_step.bin.raw",
        "rc_tran.xyce.ascii.raw",
    };
    var drift: usize = 0;
    for (0..4) |sc| for (1..3) |seed| {
        const ds = try scenario(sc);
        const nd = ds.len;
        var v: u.View = .init(ds);
        defer v.deinit();
        var r: u.Rng = .{ .s = 0x9e37_79b9 ^ (@as(u64, seed) << 32) ^ sc };
        var hb: [64]u8 = undefined;
        try expectLine(&lines, try std.fmt.bufPrint(&hb, "# scenario {d} seed {d}", .{ sc, seed }));
        for (0..200) |_| {
            const req = request(&r, v.w.traces.len, v.w.panes.len, nd);
            const o = try v.apply(req);
            var out: Out = .init(gpa);
            defer out.deinit();
            switch (o) {
                .applied => |a| switch (a) {
                    .done => try out.writer.writeAll("done"),
                    .trace => |t| try out.writer.print("trace {d}", .{t}),
                    .value => |s| try out.writer.print("value {s}", .{s}),
                },
                .refused => |rf| {
                    try out.writer.writeAll("err ");
                    try rf.format(&out.writer);
                },
            }
            try expectLine(&lines, out.written());
            try expectStateOf(&lines, &v.w, &drift);
        }
        const dropped = try v.w.reload(
            gpa,
            v.arena.allocator(),
            try u.datasets(reloads[sc], false),
        );
        for (dropped) |d| {
            var b: [256]u8 = undefined;
            try expectLine(&lines, try std.fmt.bufPrint(&b, "dropped {s}", .{d}));
        }
        try expectLine(&lines, "reload");
        try expectStateOf(&lines, &v.w, &drift);
    };
    std.debug.print("view golden: {d} f64 tokens within {d} ulps of main\n", .{ drift, ulp_max });
}
