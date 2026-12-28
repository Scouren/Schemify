//! Integrator amendments: `global true` labels are global through the whole hierarchy, impls carry
//! `ignore`, `${NAME}` expands in code, body and corner paths with `E034`, generated names never
//! merge two components, and alias pins are one port at two positions.

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and oracles: built once
// per test, their sizes depend on the fixture

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const doc = @import("../../doc/doc.zig");
const format = @import("../../format/format.zig");
const common = @import("common.zig");
const el = @import("elaborate.zig");
const tables = @import("../tables.zig");
const state = @import("../state.zig");
const values = @import("../values.zig");
const names_mod = @import("../names.zig");
const gpa = common.gpa;

const RES = "schemify 1 shprim\n\npin A inout 0 0\npin B inout 0 20\n\nparam R 1k\n\n" ++
    "impl spice spice\n  format spice \"R{name} {A} {B} {R}\"\n";

fn row(e: *const tables.Elab, d: u32, name: []const u8) usize {
    const r = e.instsOf(d);
    for (r[0]..r[1]) |x| if (std.mem.eql(u8, e.names.get(e.insts.name.items[x]), name)) return x;
    unreachable;
}

fn conns(a: Allocator, e: *const tables.Elab, r: usize) ![]const u8 {
    return names(a, e, e.conns(r));
}

fn names(a: Allocator, e: *const tables.Elab, ns: []const names_mod.Name) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ns, 0..) |n, k| {
        if (k > 0) try out.append(a, ' ');
        try out.appendSlice(a, if (n == names_mod.NONE) "-" else e.names.get(n));
    }
    return out.items;
}

test "global labels are global through the whole hierarchy" {
    const sub = "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
        "inst 0r0001 ./res\n  at 0 0 R0\n  name R1\n\nport 0p0001 0 0 R0 P\n" ++
        "label 0n0001 0 20 R0 VDDA\n  global true\n";
    const bench = "schemify 1 shbench\n\ninst 0x0001 ./sub\n  at 0 0 R0\n  name X1\n" ++
        "inst 0x0002 ./res\n  at 100 0 R0\n  name R2\n\nlabel 0n0001 100 0 R0 VDDA\n" ++
        "label 0n0002 0 0 R0 a\nlabel 0n0003 100 20 R0 a\n";
    var pr = try common.Proj.init(
        &.{ .{ "res.shprim", RES }, .{ "sub.shcomp", sub }, .{ "tb.shbench", bench } },
    );
    defer pr.deinit();
    var e = try el.run(&pr.p, pr.hs.items[2], .{});
    defer e.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), e.globals.items.len);
    try testing.expectEqualStrings("VDDA", e.names.get(e.globals.items[0]));
    for (e.violations.rows.items) |v| try testing.expect(
        !(v.code == .W016 and std.mem.eql(u8, e.names.get(v.param), "VDDA")),
    );
    var passes: state.Passes = .{};
    var st = (try state.CellState.build(
        gpa,
        .{ .project = &pr.p, .h = pr.hs.items[1], .funcs = values.no_funcs, .passes = &passes },
    )).?;
    defer st.deinit(gpa);
    const b = st.nets.bit(st.names.find("VDDA").?).?;
    try testing.expectEqual(@as(u8, 1), st.nets.bit_global.items[b]);
}

test "impl ignore short and open" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const jumper = "schemify 1 shprim\n\npin A inout 0 0\npin B inout 0 20\n\n" ++
        "impl short spice\n  ignore short\n";
    const probe = "schemify 1 shprim\n\npin A inout 0 0\npin B inout 0 20\n\n" ++
        "impl open spice\n  ignore open\n";
    const bench = "schemify 1 shbench\n\ninst 0j0001 ./jumper\n  at 0 0 R0\n  name J1\n" ++
        "inst 0j0002 ./probe\n  at 200 0 R0\n  name P1\ninst 0r0001 ./res\n  at 0 0 R0\n" ++
        "  name R1\ninst 0r0002 ./res\n  at 0 20 R0\n  name R2\n\n" ++
        "label 0n0001 0 0 R0 zed\nlabel 0n0002 0 20 R0 abc\nlabel 0n0003 200 0 R0 p\n" ++
        "label 0n0004 200 20 R0 q\n";
    var pr = try common.Proj.init(
        &.{
            .{ "res.shprim", RES },
            .{ "jumper.shprim", jumper },
            .{ "probe.shprim", probe },
            .{ "tb.shbench", bench },
        },
    );
    defer pr.deinit();
    var e = try el.run(&pr.p, pr.hs.items[3], .{});
    defer e.deinit(gpa);
    try testing.expectEqualStrings("abc abc", try conns(a, &e, row(&e, e.top, "R1")));
    try testing.expect(std.mem.startsWith(u8, try conns(a, &e, row(&e, e.top, "R2")), "abc "));
    try testing.expectEqual(
        @import("../nets.zig").Ignore.short,
        e.insts.ignore.items[row(&e, e.top, "J1")],
    );
    const p1 = row(&e, e.top, "P1");
    try testing.expectEqual(@import("../nets.zig").Ignore.open, e.insts.ignore.items[p1]);
    for (e.conns(p1)) |n| try testing.expectEqual(names_mod.NONE, n);
}

fn manifestProject(manifest: []const u8, files: []const common.File) !doc.project.Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, manifest, null, 1, &diags);
    errdefer p.deinit(gpa);
    var listing: std.ArrayList(doc.index.File) = .empty;
    defer listing.deinit(gpa);
    for (files) |f| try listing.append(gpa, .{ .path = f[0], .bytes = f[1] });
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(gpa, "", "", listing.items, &pd);
    return p;
}

fn openOne(p: *doc.project.Project, path: []const u8, text: []const u8) !doc.open.DocHandle {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const o = try p.open(gpa, "", path, text, null, &diags);
    gpa.free(o.diags);
    return o.handle;
}

test "dollar names expand from project sets then env" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest = "schemify 1 project\n\nset PDK /opt/pdk\n";
    const bench = "schemify 1 shbench\n  corner tt\n\ncorner tt\n" ++
        "  lib ${PDK}/models.lib ${PDK}\n  include ${HOME}/extra.sp\n\ncode a spice\n" ++
        "  | .include ${PDK}/cells.sp\n  | * costs $$5 and $x\ncode b spice\n  | .lib ${NOPE}\n";
    var p = try manifestProject(manifest, &.{.{ "tb.shbench", bench }});
    defer p.deinit(gpa);
    const h = try openOne(&p, "tb.shbench", bench);
    const env = [_]doc.Assignment{ .{
        .name = "HOME",
        .value = "/home/u",
    }, .{ .name = "PDK", .value = "/env/loses" } };
    var e = try el.run(&p, h, .{ .env = &env });
    defer e.deinit(gpa);
    try testing.expectEqualStrings(
        "/opt/pdk/models.lib ${PDK} /home/u/extra.sp",
        try names(a, &e, e.bench.corner_args.items),
    );
    try testing.expectEqualStrings(
        ".include /opt/pdk/cells.sp * costs $5 and $x .lib ${NOPE}",
        try names(a, &e, e.bench.code_lines.items),
    );
    var e034: std.ArrayList(u8) = .empty;
    for (e.violations.rows.items) |v| if (v.code == .E034) try e034.appendSlice(
        a,
        e.names.get(v.param),
    );
    try testing.expectEqualStrings("NOPE", e034.items);
}

test "dollar values expand recursively and cycles are E034" {
    const manifest = "schemify 1 project\n\nset PDK_ROOT /pdk\nset PDK sky130A\n" ++
        "set MODELS ${PDK_ROOT}/${PDK}/libs.tech\nset LOOP_A ${LOOP_B}\nset LOOP_B ${LOOP_A}\n";
    const bench = "schemify 1 shbench\n\ncode a spice\n" ++
        "  | .lib ${MODELS}/combined.lib tt\n  | .include ${LOOP_A}\n";
    var p = try manifestProject(manifest, &.{.{ "tb.shbench", bench }});
    defer p.deinit(gpa);
    const h = try openOne(&p, "tb.shbench", bench);
    var e = try el.run(&p, h, .{});
    defer e.deinit(gpa);
    try testing.expectEqualStrings(
        ".lib /pdk/sky130A/libs.tech/combined.lib tt",
        e.names.get(e.bench.code_lines.items[0]),
    );
    try testing.expectEqual(@as(usize, 1), e.violations.count(.E034));
}

test "generated net names never merge two components" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bench = "schemify 1 shbench\n\ninst 0aaaaa ./res\n  at 0 0 R0\n  name R1\n" ++
        "inst 0aaaab ./res\n  at 200 0 R0\n  name R2\n\nwire zzzzz1 -40 0 0 0\n" ++
        "wire zzzzz2 -40 20 0 20\n";
    var pr = try common.Proj.init(&.{ .{ "res.shprim", RES }, .{ "tb.shbench", bench } });
    defer pr.deinit();
    var e = try el.run(&pr.p, pr.hs.items[1], .{});
    defer e.deinit(gpa);
    try testing.expectEqualStrings("net_zzzzz1 net_zzzzz2", try conns(a, &e, row(&e, e.top, "R1")));
    try testing.expectEqualStrings(
        "net_0aaaab_0 net_0aaaab_1",
        try conns(a, &e, row(&e, e.top, "R2")),
    );
}

test "alias pins are one port at two positions" {
    const cross = "schemify 1 shcomp\n\npin A inout 0 0\npin A_2 inout 100 0\n  alias A\n" ++
        "pin B inout 50 50\n\nimpl sch schematic\n\ninst 0r0001 ./res\n  at 0 0 R0\n" ++
        "  name R9\n\nport 0p0001 0 0 R0 A\nport 0p0002 0 20 R0 B\n";
    const bench = "schemify 1 shbench\n\ninst 0c0001 ./cross\n  at 0 0 R0\n  name X1\n" ++
        "inst 0r0001 ./res\n  at 0 0 R0\n  name R1\ninst 0r0002 ./res\n  at 100 0 R0\n" ++
        "  name R2\n\nlabel 0n0001 0 20 R0 n1\nlabel 0n0002 100 20 R0 n2\n" ++
        "label 0n0003 50 50 R0 b\n";
    var pr = try common.Proj.init(
        &.{ .{ "res.shprim", RES }, .{ "cross.shcomp", cross }, .{ "tb.shbench", bench } },
    );
    defer pr.deinit();
    var e = try el.run(&pr.p, pr.hs.items[2], .{});
    defer e.deinit(gpa);
    const r1 = e.conns(row(&e, e.top, "R1"));
    const r2 = e.conns(row(&e, e.top, "R2"));
    try testing.expectEqual(r1[0], r2[0]);
    try testing.expect(r1[1] != r2[1]);
    const x1 = row(&e, e.top, "X1");
    try testing.expectEqual(@as(usize, 2), e.conns(x1).len);
    try testing.expectEqual(r1[0], e.conns(x1)[0]);
    try testing.expectEqualStrings("b", e.names.get(e.conns(x1)[1]));
    const d = e.insts.target.items[x1].def;
    try testing.expectEqual(@as(usize, 2), e.ports(d).len);
    try testing.expectEqual(@as(usize, 0), e.violations.count(.E012));
}
