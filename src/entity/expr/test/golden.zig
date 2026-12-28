//! Goldens (tests/fixtures/expr/golden/PROVENANCE): canonical number text and `eng()` over ~10^6
//! values, FFT bits, the fuzz corpus through the compile oracle, and 8000 generated expressions
//! evaluated before. Outcomes are compared as text: values by bits, messages by length and FNV-1a.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr.zig");
const inputs = @import("inputs.zig");
const golden_text = @import("golden_text.zig");

const Value = expr.Value;
const gpa = std.testing.allocator;
const nt = expr.num_text;
const Out = std.ArrayList(u8);

const NumCtx = struct {
    xs: []const f64,
    pub fn text(c: NumCtx, buf: []u8, i: usize) []const u8 {
        return nt.formatNum(buf[0..nt.num_text_max], c.xs[i]);
    }
};

const EngCtx = struct {
    xs: []const struct { f64, u32 },
    pub fn text(c: EngCtx, buf: []u8, i: usize) []const u8 {
        return nt.formatEng(buf[0..nt.eng_text_max], c.xs[i][0], c.xs[i][1], &nt.spice_suffixes);
    }
};

test "canonical number text and eng() match the golden" {
    const blob = try inputs.fixture(gpa, "golden/num_text.bin");
    defer gpa.free(blob);
    const xs = try inputs.floatInputs(gpa);
    defer gpa.free(xs);
    const eng = try inputs.engInputs(gpa);
    defer gpa.free(eng);
    var h = inputs.fnv0;
    for (xs) |x| h = inputs.fnvF64(h, x);
    var he = inputs.fnv0;
    for (eng) |p| {
        he = inputs.fnvF64(he, p[0]);
        he = inputs.fnv(he, std.mem.asBytes(&std.mem.nativeToLittle(u32, p[1])));
    }
    var r: inputs.Reader = .{ .b = blob };
    try std.testing.expectEqual(@as(u32, @intCast(xs.len)), r.u32_());
    try std.testing.expectEqual(h ^ std.math.rotl(u64, he, 1), r.u64_());
    try std.testing.expectEqual(@as(u32, 1000), r.u32_());
    try std.testing.expectEqual(@as(u32, 2), r.u32_());
    try golden_text.expectChunks(&r, xs.len, NumCtx{ .xs = xs }, "num");
    try golden_text.expectChunks(&r, eng.len, EngCtx{ .xs = eng }, "eng");
    for (xs) |x| {
        var b: [nt.num_text_max]u8 = undefined;
        const back = nt.parseNum(nt.formatNum(&b, x)).ok;
        try std.testing.expect(back == x);
    }
}

test "fft bits match the golden" {
    const blob = try inputs.fixture(gpa, "golden/fft.bin");
    defer gpa.free(blob);
    var r: inputs.Reader = .{ .b = blob };
    for (0..97) |n| {
        const x = try expr.fft.testSignal(gpa, n, n);
        defer gpa.free(x);
        try expr.fft.forward(gpa, x);
        for (x) |z| {
            try std.testing.expectEqual(r.u64_(), @as(u64, @bitCast(z.re)));
            try std.testing.expectEqual(r.u64_(), @as(u64, @bitCast(z.im)));
        }
    }
    for ([_]usize{ 128, 1000, 1024, 4093, 4096, 6000, 65536 }) |n| {
        const x = try expr.fft.testSignal(gpa, n, 7 + n);
        defer gpa.free(x);
        try expr.fft.forward(gpa, x);
        var h = inputs.fnv0;
        for (x) |z| h = inputs.fnvF64(inputs.fnvF64(h, z.re), z.im);
        try std.testing.expectEqual(r.u64_(), h);
    }
    try std.testing.expectEqual(blob.len, r.at);
}

fn errText(o: *Out, a: std.mem.Allocator, tag: []const u8, d: *const expr.Diag) !void {
    try o.print(
        a,
        "{s} {s} {d} {d} {d} {x:0>16}",
        .{
            tag,
            d.code.asStr(),
            d.span.start,
            d.span.end,
            d.msg.len,
            inputs.fnv(inputs.fnv0, d.msg),
        },
    );
}

fn valueText(o: *Out, a: std.mem.Allocator, v: Value) !void {
    switch (v) {
        .int => |x| try o.print(a, "ok int {d}", .{x}),
        .num => |x| try o.print(a, "ok num {x:0>16}", .{@as(u64, @bitCast(x))}),
        .bool => |b| try o.print(a, "ok bool {d}", .{@intFromBool(b)}),
        .cnum => |z| try o.print(
            a,
            "ok cnum {x:0>16} {x:0>16}",
            .{ @as(u64, @bitCast(z.re)), @as(u64, @bitCast(z.im)) },
        ),
        .str => |s| try o.print(a, "ok str {d} {x:0>16}", .{ s.len, inputs.fnv(inputs.fnv0, s) }),
    }
}

fn floatsHash(h0: u64, v: []const f64) u64 {
    var h = h0;
    for (v) |x| h = inputs.fnvF64(h, x);
    return h;
}

fn calcText(
    o: *Out,
    a: std.mem.Allocator,
    r: expr.Error!expr.CalcResult,
    d: *const expr.Diag,
) !void {
    assert(o.items.len < 1 << 20);
    const v = r catch |e| {
        if (e != error.Expr) return e;
        return errText(o, a, "e", d);
    };
    switch (v) {
        .scalar => |x| return valueText(o, a, x),
        .column => |c| {
            const h = floatsHash(floatsHash(inputs.fnv0, c.re), c.im);
            try o.print(
                a,
                "ok col {s} {d} {d} {x:0>16} ",
                .{ @tagName(c.kind), c.re.len, c.im.len, h },
            );
            if (c.axis) |ax| {
                var hs = floatsHash(inputs.fnv0, ax.x);
                for (ax.steps) |st| {
                    hs = inputs.fnv(hs, std.mem.asBytes(&std.mem.nativeToLittle(u32, st.start)));
                    hs = inputs.fnv(hs, std.mem.asBytes(&std.mem.nativeToLittle(u32, st.end)));
                }
                try o.print(a, "{d} {x:0>16}", .{ ax.x.len, hs });
            } else try o.appendSlice(a, "none");
        },
    }
}

/// The three runs of the fuzz oracle on `src`, as the corpus_outcomes line.
fn corpusLine(a: std.mem.Allocator, src: []const u8, s: *expr.Scratch, o: *Out) !void {
    assert(std.unicode.utf8ValidateSlice(src));
    assert(o.items.len == 0);
    var d: expr.Diag = .init(a);
    if (expr.Program.compile(a, src, .scalar, &d)) |p| {
        const ins = try a.alloc(Value, p.identCount());
        @memset(ins, .{ .num = 1.5 });
        if (p.eval(ins, s, &d)) |v| try valueText(o, a, v) else |e| {
            if (e != error.Expr) return e;
            try errText(o, a, "e", &d);
        }
    } else |e| if (e == error.Expr) try errText(o, a, "c", &d) else return e;
    try o.append(a, '\t');
    if (expr.Program.compile(a, src, .calc, &d)) |p| {
        const ins = try a.alloc(Value, p.identCount());
        @memset(ins, .{ .int = 2 });
        const x = [_]f64{ 0, 1, 2, 3 };
        const y = [_]f64{ 1, -2, 0.5, 4 };
        const cols = try a.alloc(expr.Column, p.signalCount());
        @memset(cols, .{ .re = &y });
        const steps = [_]expr.Step{ .{ .start = 0, .end = 2 }, .{ .start = 2, .end = 4 } };
        try calcText(
            o,
            a,
            p.evalCalcPlain(ins, .{ .x = &x, .steps = &steps, .signals = cols }, s, &d),
            &d,
        );
    } else |e| if (e == error.Expr) try errText(o, a, "c", &d) else return e;
    try o.append(a, '\t');
    if (expr.Template.parse(a, src, &d)) |t| {
        const ins = try a.alloc(Value, t.program.identCount());
        @memset(ins, .{ .str = "n1" });
        var text: Out = .empty;
        if (t.render(ins, s, .{ .gpa = a, .list = &text }, &d)) {
            try o.print(
                a,
                "ok text {d} {x:0>16}",
                .{ text.items.len, inputs.fnv(inputs.fnv0, text.items) },
            );
        } else |e| if (e == error.Expr) try errText(o, a, "e", &d) else return e;
    } else |e| if (e == error.Expr) try errText(o, a, "c", &d) else return e;
}

test "fuzz corpus through the recorded compile oracle, outcome by outcome" {
    const list = try inputs.fixture(gpa, "golden/corpus_outcomes.txt");
    defer gpa.free(list);
    var s: expr.Scratch = .init(gpa);
    defer s.deinit();
    var lines = std.mem.splitScalar(u8, list, '\n');
    var files: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        var path: [128]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "corpus/compile/{s}", .{line[0..tab]});
        const data = try inputs.fixture(gpa, name);
        defer gpa.free(data);
        files += 1;
        if (!std.unicode.utf8ValidateSlice(data)) {
            try std.testing.expectEqualStrings("utf8", line[tab + 1 ..]);
            continue;
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var o: Out = .empty;
        try corpusLine(arena.allocator(), data, &s, &o);
        if (!std.mem.eql(u8, o.items, line[tab + 1 ..])) {
            std.debug.print(
                "{s}\n main {s}\n  zig {s}\n",
                .{ line[0..tab], line[tab + 1 ..], o.items },
            );
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(@as(usize, 3102), files);
}

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [1 << 12]u8 = undefined;
    const src = buf[0..smith.slice(&buf)];
    if (!std.unicode.utf8ValidateSlice(src)) return; // the API takes text
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: expr.Scratch = .init(gpa);
    defer s.deinit();
    var once: Out = .empty;
    var again: Out = .empty;
    try corpusLine(arena.allocator(), src, &s, &once);
    // The oracle runs each input three ways; a second pass must give the same outcome.
    try corpusLine(arena.allocator(), src, &s, &again);
    try std.testing.expectEqualStrings(once.items, again.items);
}

test "fuzz: compile, eval, calc and template never crash and are deterministic" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const corpus = if (@import("builtin").fuzz)
        try inputs.seeds(arena.allocator(), "tests/fixtures/expr/corpus/compile")
    else
        &.{};
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = corpus });
}

fn unhex(a: std.mem.Allocator, h: []const u8) ![]u8 {
    const out = try a.alloc(u8, h.len / 2);
    _ = try std.fmt.hexToBytes(out, h);
    return out;
}

fn hexF64(h: []const u8) !f64 {
    return @bitCast(try std.fmt.parseInt(u64, h, 16));
}

fn envValue(a: std.mem.Allocator, tok: []const u8) !Value {
    const body = tok[1..];
    return switch (tok[0]) {
        'i' => .{ .int = try std.fmt.parseInt(i64, body, 10) },
        'n' => .{ .num = try hexF64(body) },
        'b' => .{ .bool = body[0] == '1' },
        's' => .{ .str = try unhex(a, body) },
        'c' => blk: {
            const comma = std.mem.indexOfScalar(u8, body, ',').?;
            break :blk .{ .cnum = .{
                .re = try hexF64(body[0..comma]),
                .im = try hexF64(body[comma + 1 ..]),
            } };
        },
        else => error.TestUnexpectedResult,
    };
}

const Env = struct {
    vals: []const Value,
    pub fn lookup(e: Env, n: []const u8) ?Value {
        const vars = [_][]const u8{ "a", "b", "c", "d", "s", "t", "z" };
        for (vars, 0..) |v, i| if (std.mem.eql(u8, v, n)) return e.vals[i];
        return null;
    }
};

test "differential: 6000 generated expressions evaluate as recorded" {
    const list = try inputs.fixture(gpa, "golden/differential.txt");
    defer gpa.free(list);
    var s: expr.Scratch = .init(gpa);
    defer s.deinit();
    var lines = std.mem.splitScalar(u8, list, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        n += 1;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var f = std.mem.splitScalar(u8, line, '\t');
        const src = try unhex(a, f.next().?);
        var vals: std.ArrayList(Value) = .empty;
        var env = std.mem.splitScalar(u8, f.next().?, ' ');
        while (env.next()) |tok| try vals.append(a, try envValue(a, tok));
        const want = f.next().?;
        var o: Out = .empty;
        var d: expr.Diag = .init(a);
        if (expr.Program.compile(a, src, .scalar, &d)) |p| {
            const ins = try a.alloc(Value, p.identCount());
            try p.bind(ins, Env{ .vals = vals.items }, &d);
            if (p.eval(ins, &s, &d)) |v| try valueText(&o, a, v) else |e| {
                if (e != error.Expr) return e;
                try errText(&o, a, "e", &d);
            }
        } else |e| if (e == error.Expr) try errText(&o, a, "c", &d) else return e;
        if (!std.mem.eql(u8, o.items, want)) {
            std.debug.print("`{s}`\n main {s}\n  zig {s}\n", .{ src, want, o.items });
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(@as(usize, 6000), n);
}

test "differential: 2000 generated calculator expressions evaluate as recorded" {
    const list = try inputs.fixture(gpa, "golden/differential_calc.txt");
    defer gpa.free(list);
    var s: expr.Scratch = .init(gpa);
    defer s.deinit();
    var lines = std.mem.splitScalar(u8, list, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        n += 1;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var f = std.mem.splitScalar(u8, line, '\t');
        const src = try unhex(a, f.next().?);
        var xs: std.ArrayList(f64) = .empty;
        var it = std.mem.splitScalar(u8, f.next().?, ',');
        while (it.next()) |h| try xs.append(a, try hexF64(h));
        const want = f.next().?;
        var o: Out = .empty;
        var d: expr.Diag = .init(a);
        if (expr.Program.compile(a, src, .calc, &d)) |p| {
            const axis = try a.alloc(f64, xs.items.len);
            for (axis, 0..) |*v, i| v.* = @floatFromInt(i);
            const cols = [_]expr.Column{.{ .re = xs.items }};
            try calcText(
                &o,
                a,
                p.evalCalcPlain(&.{}, .{ .x = axis, .signals = cols[0..p.signalCount()] }, &s, &d),
                &d,
            );
        } else |e| if (e == error.Expr) try errText(&o, a, "c", &d) else return e;
        if (!std.mem.eql(u8, o.items, want)) {
            std.debug.print("`{s}`\n main {s}\n  zig {s}\n", .{ src, want, o.items });
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(@as(usize, 2000), n);
}
