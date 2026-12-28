//! Param scopes, corners and overrides, plugin functions, expression errors and cycles, gating
//! waivers, valid rules and cached values.
// tidy: allow-file(missing-assertion) test generators and dumps: expect* are the checks
// tidy: allow-file(function-too-long) generators mirror the test helpers draw for draw
// tidy: allow-file(print-in-loop) a failing case prints its inputs once, then fails
// tidy: allow-file(large-generic-function) test-only helpers, one instantiation each

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and oracles: built once
// per test, their sizes depend on the fixture

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const doc = @import("../../doc/doc.zig");
const expr = @import("../../expr/expr.zig");
const common = @import("common.zig");
const el = @import("elaborate.zig");
const tables = @import("../tables.zig");
const state = @import("../state.zig");
const values = @import("../values.zig");
const names_mod = @import("../names.zig");
const gpa = common.gpa;

fn row(e: *const tables.Elab, d: u32, name: []const u8) usize {
    const r = e.instsOf(d);
    for (r[0]..r[1]) |x| if (std.mem.eql(u8, e.names.get(e.insts.name.items[x]), name)) return x;
    unreachable;
}

fn param(e: *const tables.Elab, r: usize, name: []const u8) []const u8 {
    const p = e.paramsOf(r);
    for (p[0]..p[1]) |k| if (std.mem.eql(
        u8,
        e.names.get(e.insts.param_name.items[k]),
        name,
    )) return e.names.get(e.insts.param_text.items[k]);
    unreachable;
}

fn joined(a: Allocator, e: *const tables.Elab, ns: []const names_mod.Name) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ns, 0..) |n, k| {
        if (k > 0) try out.append(a, ' ');
        try out.appendSlice(a, e.names.get(n));
    }
    return out.items;
}

fn hasCode(e: *const tables.Elab, code: []const u8) bool {
    for (e.violations.rows.items) |v| if (std.mem.eql(u8, v.code.asStr(), code)) return true;
    return false;
}

test "params evaluate in parent then child scope with corner and overrides" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = "schemify 1 shprim\n\npin D inout 0 0\n\nparam W 1\nparam L 0.25\n" ++
        "param ad 0\n  computed W*L\n\nimpl spice spice\n";
    const amp = "schemify 1 shcomp\n\npin P inout 0 0\n\nparam Wp 2\n\n" ++
        "impl sch schematic\n\ninst 0m0001 ./dev\n  at 0 0 R0\n  name M1\n  W Wp*k\n" ++
        "  ad 9\n  bogus 1\n\nport 0p0001 0 0 R0 P\n\nvar k 3\n";
    const bench = "schemify 1 shbench\n  corner tt\n\ninst 0x0001 ./amp\n  at 0 0 R0\n" ++
        "  name X1\n  Wp vdd*2\n\nvar vdd 1.8\n\ncorner ff\n  lib ${PDK}/models.lib ff\n" ++
        "  set vdd 2\n  temp -40\ncorner tt\n  include ./tt.spice\n  set vdd 1.8\n" ++
        "  temp vdd*10\n\ncode b2 ngspice\n  | .op\ncode a1 spice\n  | .control\n  | run\n" ++
        "  | .endc\ncode z9 xyce\n  | .tran 1n 1u\n";
    var pr = try common.Proj.init(
        &.{ .{ "dev.shprim", dev }, .{ "amp.shcomp", amp }, .{ "tb.shbench", bench } },
    );
    defer pr.deinit();
    const h = pr.hs.items[2];
    {
        var e = try el.run(&pr.p, h, .{ .corner = "ff" });
        defer e.deinit(gpa);
        const d = e.insts.target.items[row(&e, e.top, "X1")].def;
        const m1 = row(&e, d, "M1");
        try testing.expectEqualStrings("12", param(&e, m1, "W"));
        try testing.expectEqualStrings("3", param(&e, m1, "ad"));
        try testing.expect(hasCode(&e, "E030"));
        try testing.expect(hasCode(&e, "W007"));
        try testing.expectEqualStrings("vdd", try joined(a, &e, e.bench.var_name.items));
        try testing.expectEqualStrings("2", try joined(a, &e, e.bench.var_text.items));
        try testing.expectEqualSlices(
            tables.CornerLine,
            &.{ .lib, .temp },
            e.bench.corner_kind.items,
        );
        try testing.expectEqualStrings(
            "${PDK}/models.lib ff -40",
            try joined(a, &e, e.bench.corner_args.items),
        );
        try testing.expectEqualStrings("a1 b2", try joined(a, &e, e.bench.code_name.items));
    }
    {
        const ovr = [_]doc.Assignment{ .{
            .name = "vdd",
            .value = "2",
        }, .{ .name = "vdd", .value = "2.5" } };
        var e = try el.run(&pr.p, h, .{ .overrides = &ovr });
        defer e.deinit(gpa);
        const d = e.insts.target.items[row(&e, e.top, "X1")].def;
        try testing.expectEqualStrings("15", param(&e, row(&e, d, "M1"), "W"));
        try testing.expectEqualStrings(
            "./tt.spice 25",
            try joined(a, &e, e.bench.corner_args.items),
        );
    }
    {
        var e = try el.run(&pr.p, h, .{ .dialect = .xyce });
        defer e.deinit(gpa);
        try testing.expectEqualStrings("z9", try joined(a, &e, e.bench.code_name.items));
        try testing.expect(hasCode(&e, "E033"));
    }
    for ([_]tables.Dialect{ .hspice, .ltspice }) |dl| {
        var e = try el.run(&pr.p, h, .{ .dialect = dl });
        defer e.deinit(gpa);
        try testing.expect(hasCode(&e, "E033"));
    }
    inline for (.{ .{ "espice", "E033", false }, .{ "nope", "E035", true } }) |cs| {
        const req: @import(
            "../prepare.zig",
        ).Request = if (std.mem.eql(
            u8,
            cs[0],
            "espice",
        )) .{ .dialect = .espice } else .{ .corner = "nope" };
        var e = try el.run(&pr.p, h, req);
        defer e.deinit(gpa);
        try testing.expectEqual(cs[2], hasCode(&e, cs[1]));
    }
    var e = try el.run(&pr.p, h, .{ .dialect = .cdl });
    defer e.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), e.bench.code_name.items.len);
}

fn build(pr: *common.Proj, k: usize, funcs: values.Funcs, passes: *state.Passes) !state.CellState {
    return (try state.CellState.build(
        gpa,
        .{ .project = &pr.p, .h = pr.hs.items[k], .funcs = funcs, .passes = passes },
    )).?;
}

fn gmidWidth(ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?values.FuncResult {
    _ = ctx;
    if (!std.mem.eql(u8, name, "gmid.width")) return null;
    return .{ .value = switch (args[0]) {
        .int => |i| .{ .num = @as(f64, @floatFromInt(i)) * 4.0 },
        else => .{ .num = 0.0 },
    } };
}

test "plugin functions fall back to cached values" {
    const cell = "schemify 1 shcomp\n\npin P inout 0 0\n\nparam w 1\n\n" ++
        "impl sch schematic\n\ninst 0m0001 ./res\n  at 0 0 R0\n  name R1\n  R k*1000\n\n" ++
        "port 0p0001 0 0 R0 P\n\nvar k gmid.width(w)\n  cached 2.5 abc123\nvar j gmid.width(w)\n";
    var pr = try common.Proj.init(&.{ .{ "res.shprim", el.RES }, .{ "cell.shcomp", cell } });
    defer pr.deinit();
    var passes: state.Passes = .{};
    {
        var st = try build(&pr, 1, values.no_funcs, &passes);
        defer st.deinit(gpa);
        const g = &st.graph;
        const k = g.params;
        try testing.expect(g.vals.items[k].eql(.{ .num = 2.5 }));
        try testing.expect(g.unverified.items[k]);
        const r = g.instParam(0, 0).?;
        try testing.expect(g.vals.items[r].eql(.{ .num = 2500.0 }));
        try testing.expect(g.unverified.items[r]);
        try testing.expect(g.vals.items[k + 1].isErr());
        try testing.expectEqual(@as(usize, 1), st.violations.count(.E008));
        for (st.violations.rows.items) |v| if (v.code == .E008) try testing.expect(
            std.mem.startsWith(u8, st.names.get(v.detail), "X006"),
        );
    }
    var st = try build(&pr, 1, .{ .callFn = gmidWidth }, &passes);
    defer st.deinit(gpa);
    try testing.expect(st.graph.vals.items[st.graph.params].eql(.{ .num = 4.0 }));
    try testing.expect(!st.graph.unverified.items[st.graph.params]);
    try testing.expect(!st.violations.blocking());
}

test "expression errors and cycles are E008" {
    const cell = "schemify 1 shcomp\n\npin P inout 0 0\n\nparam a b+1\nparam b a+1\n" ++
        "param c 1/0\n\nimpl sch schematic\n\ninst 0m0001 ./res\n  at 0 0 R0\n  name R1\n" ++
        "  R nope\n\nport 0p0001 0 0 R0 P\n";
    var pr = try common.Proj.init(&.{ .{ "res.shprim", el.RES }, .{ "cell.shcomp", cell } });
    defer pr.deinit();
    var passes: state.Passes = .{};
    var st = try build(&pr, 1, values.no_funcs, &passes);
    defer st.deinit(gpa);
    var n: usize = 0;
    var x005: usize = 0;
    var x010 = false;
    var x004 = false;
    for (st.violations.rows.items) |v| {
        if (v.code != .E008) continue;
        const d = st.names.get(v.detail);
        n += 1;
        x005 += @intFromBool(std.mem.startsWith(u8, d, "X005"));
        x010 = x010 or std.mem.startsWith(u8, d, "X010");
        x004 = x004 or std.mem.startsWith(u8, d, "X004");
    }
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expectEqual(@as(usize, 2), x005);
    try testing.expect(x010);
    try testing.expect(x004);
}

test "every node of a cyclic component is X005" {
    const cell = "schemify 1 shcomp\n\npin P inout 0 0\n\nparam a b+c\nparam b a\n" ++
        "param c a+1\nparam d a*2\nparam e 3\n\nimpl sch schematic\n\nport 0p0001 0 0 R0 P\n";
    var pr = try common.Proj.init(&.{ .{ "res.shprim", el.RES }, .{ "cell.shcomp", cell } });
    defer pr.deinit();
    var passes: state.Passes = .{};
    var st = try build(&pr, 1, values.no_funcs, &passes);
    defer st.deinit(gpa);
    var got: std.ArrayList([]const u8) = .empty;
    defer got.deinit(gpa);
    for (st.violations.rows.items) |v| {
        if (v.code == .E008 and std.mem.startsWith(
            u8,
            st.names.get(v.detail),
            "X005",
        )) try got.append(gpa, st.names.get(v.param));
    }
    std.mem.sort([]const u8, got.items, {}, common.lessStr);
    try testing.expectEqual(@as(usize, 3), got.items.len);
    for ([_][]const u8{ "a", "b", "c" }, got.items) |w, g| try testing.expectEqualStrings(w, g);
    const g = &st.graph;
    for (0..3) |k| try testing.expect(g.vals.items[k].isErr());
    try testing.expect(g.vals.items[3] == .upstream);
    try testing.expect(g.vals.items[4].eql(.{ .int = 3 }));
}

/// `(code param)` lines of every non-warning row, sorted.
fn rowsText(a: Allocator, st: *const state.CellState) ![]const u8 {
    var ls: std.ArrayList([]const u8) = .empty;
    for (st.violations.rows.items) |v| {
        if (v.code.asStr()[0] == 'W') continue;
        try ls.append(
            a,
            try std.fmt.allocPrint(a, "{s} {s}", .{ v.code.asStr(), st.names.get(v.param) }),
        );
    }
    std.mem.sort([]const u8, ls.items, {}, common.lessStr);
    var k: usize = 0;
    for (ls.items) |l| {
        if (k > 0 and std.mem.eql(u8, ls.items[k - 1], l)) continue;
        ls.items[k] = l;
        k += 1;
    }
    return std.mem.join(a, ",", ls.items[0..k]);
}

fn sortedText(a: Allocator, items: []const []const u8) ![]const u8 {
    const c = try a.dupe([]const u8, items);
    std.mem.sort([]const u8, c, {}, common.lessStr);
    var k: usize = 0;
    for (c) |l| {
        if (k > 0 and std.mem.eql(u8, c[k - 1], l)) continue;
        c[k] = l;
        k += 1;
    }
    return std.mem.join(a, ",", c[0..k]);
}

test "gating waivers flip only the named param" {
    const dev = "schemify 1 shprim\n\npin D inout 0 0\n\nparam L 0.15\n  min 0.15\n" ++
        "  max 0.3\n  grid 0.05\nparam W 1\n  min 1\nparam model n\n  kind choice\n" ++
        "  choices n p\n\nimpl spice spice\n";
    for ([_][]const u8{ "0.1", "0.15", "0.175", "0.2", "0.3", "0.35", "0.325" }) |l| {
        for ([_]bool{ false, true }) |waive| for ([_][]const u8{ "n", "q" }) |model| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const w = if (waive) "\nwaive 0w0001 0m0001 L\n  reason \"char\"\n" else "";
            const bench = try std.fmt.allocPrint(
                a,
                "schemify 1 shbench\n\ninst 0m0001 ./dev\n  at 0 0 R0\n  name M1\n" ++
                    "  L {s}\n  W 0.5\n  model {s}\n{s}",
                .{ l, model, w },
            );
            var pr = try common.Proj.init(&.{ .{ "dev.shprim", dev }, .{ "tb.shbench", bench } });
            defer pr.deinit();
            var passes: state.Passes = .{};
            var st = try build(&pr, 1, values.no_funcs, &passes);
            defer st.deinit(gpa);
            const x = try std.fmt.parseFloat(f64, l);
            var want: std.ArrayList([]const u8) = .empty;
            const lc = struct {
                fn f(wv: bool, c: []const u8) []const u8 {
                    return if (wv) "I005" else c;
                }
            }.f;
            if (!(x >= 0.15 and x <= 0.3)) try want.append(
                a,
                try std.fmt.allocPrint(a, "{s} L", .{lc(waive, "E005")}),
            );
            if (@abs(
                x / 0.05 - @round(x / 0.05),
            ) > 1e-9) try want.append(a, try std.fmt.allocPrint(a, "{s} L", .{lc(waive, "E032")}));
            try want.append(a, "E005 W");
            if (std.mem.eql(u8, model, "q")) try want.append(a, "E006 model");
            try testing.expectEqualStrings(try sortedText(a, want.items), try rowsText(a, &st));
        };
    }
}

test "valid rules gate like bounds" {
    const dev = "schemify 1 shprim\n\npin D inout 0 0\n\nparam l 10n\n" ++
        "  valid \"abs(l - 10n) <= 1e-12 || abs(l - 12n) <= 1e-12 || (l >= 14n - 1e-12 && " ++
        "l <= 20n + 1e-12)\"\nparam k 1\n  valid k\nparam ext 0\n" ++
        "  computed \"steps(l, 10n, 5n, 14n, 7n, 20n)\"\n\nimpl spice spice\n";
    const cases = [_]struct { []const u8, bool }{ .{
        "10n",
        true,
    }, .{
        "11n",
        false,
    }, .{
        "12n",
        true,
    }, .{ "13n", false }, .{ "14n", true }, .{ "17n", true }, .{ "20n", true }, .{ "21n", false } };
    for (cases) |cs| for ([_]bool{ false, true }) |waive| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const w = if (waive) "\nwaive 0w0001 0m0001 l\n  reason \"deliberate\"\n" else "";
        const bench = try std.fmt.allocPrint(
            a,
            "schemify 1 shbench\n\ninst 0m0001 ./dev\n  at 0 0 R0\n  name M1\n  l {s}\n{s}",
            .{ cs[0], w },
        );
        var pr = try common.Proj.init(&.{ .{ "dev.shprim", dev }, .{ "tb.shbench", bench } });
        defer pr.deinit();
        var passes: state.Passes = .{};
        var st = try build(&pr, 1, values.no_funcs, &passes);
        defer st.deinit(gpa);
        var want: std.ArrayList([]const u8) = .empty;
        try want.append(a, "E038 k");
        if (!cs[1]) try want.append(a, if (waive) "I005 l" else "E038 l");
        if (std.mem.eql(u8, cs[0], "21n")) try want.append(a, "E008 ext");
        try testing.expectEqualStrings(try sortedText(a, want.items), try rowsText(a, &st));
    };
}

fn fnvHex(a: Allocator, text: []const u8) ![]const u8 {
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    for (text) |b| h = (h ^ b) *% 0x100_0000_01b3;
    return std.fmt.allocPrint(a, "{x:0>16}", .{h});
}

test "virtuoso-derived values are cached and go stale" {
    var arena0: std.heap.ArenaAllocator = .init(gpa);
    defer arena0.deinit();
    const a0 = arena0.allocator();
    const dev = "schemify 1 shprim\n  vinputs w nf\n\npin D inout 0 0\n\nparam w 1u\n" ++
        "param nf 1\n  kind int\nparam ad 5f\n  vderived true\nparam m 1\n\n" ++
        "impl spice spice\n  format spice \"M{name} {D} w={w} ad={ad}\"\n";
    const at = try std.fmt.allocPrint(
        a0,
        "  cached ad 7f {s}\n",
        .{try fnvHex(a0, "w=2e-6\nnf=1\n")},
    );
    const cases = [_]struct { []const u8, []const u8, ?[]const u8, ?[]const u8 }{
        .{ "  w 2u\n", at, null, "7e-15" },
        .{ "  w 3u\n", at, "E039", "7e-15" },
        .{ "  w 3u\n  nf 1\n", at, "E039", null },
        .{ "", "", null, "5e-15" },
        .{ "  w 3u\n", "", "E039", "5e-15" },
        .{ "  w 3u\n  ad 9f\n", at, null, "9e-15" },
        .{ "  w 2u\n  m 4\n", at, null, "7e-15" },
    };
    for (cases) |cs| for ([_]bool{ false, true }) |waive| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const w = if (waive) "\nwaive 0w0001 0m0001 ad\n  reason \"layout pending\"\n" else "";
        const bench = try std.fmt.allocPrint(
            a,
            "schemify 1 shbench\n\ninst 0m0001 ./dev\n  at 0 0 R0\n  name M1\n{s}{s}{s}",
            .{ cs[0], cs[1], w },
        );
        var pr = try common.Proj.init(&.{ .{ "dev.shprim", dev }, .{ "tb.shbench", bench } });
        defer pr.deinit();
        var passes: state.Passes = .{};
        var st = try build(&pr, 1, values.no_funcs, &passes);
        defer st.deinit(gpa);
        const want: []const u8 = if (cs[2]) |c| try std.fmt.allocPrint(
            a,
            "{s} ad",
            .{if (waive) "I005" else c},
        ) else "";
        try testing.expectEqualStrings(want, try rowsText(a, &st));
        try testing.expectEqual(cs[2] != null and !waive, st.violations.blocking());
        if (cs[3]) |v| {
            const ad = st.graph.instParam(0, 2).?;
            var t: std.ArrayList(u8) = .empty;
            try st.graph.vals.items[ad].writeText(a, &st.names, &t);
            try testing.expectEqualStrings(v, t.items);
        }
    };
}
