//! Hierarchy elaboration: impl-selection precedence, specialization naming and its stability,
//! recursion, inherited connections, param scopes, bench lines, dialect support, cached values,
//! global labels, impl `ignore`, `${NAME}` expansion, generated names and alias pins.

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and oracles: built once
// per test, their sizes depend on the fixture

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const doc = @import("../../doc/doc.zig");
const format = @import("../../format/format.zig");
const common = @import("common.zig");
const elab = @import("../elaborate.zig");
const tables = @import("../tables.zig");
const prepare = @import("../prepare.zig");
const state = @import("../state.zig");
const values = @import("../values.zig");
const names_mod = @import("../names.zig");
const gpa = common.gpa;
const Elab = tables.Elab;

pub fn run(p: *const doc.project.Project, h: doc.open.DocHandle, req: prepare.Request) !Elab {
    return elab.elaborate(gpa, p, h, req, values.no_funcs);
}

/// A test arena plus helpers reading an `Elab` as text.
const T = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),

    fn a(t: *T) Allocator {
        return t.arena.allocator();
    }
    fn deinit(t: *T) void {
        t.arena.deinit();
    }

    fn row(_: *T, e: *const Elab, d: u32, name: []const u8) usize {
        const r = e.instsOf(d);
        for (r[0]..r[1]) |x| if (std.mem.eql(
            u8,
            e.names.get(e.insts.name.items[x]),
            name,
        )) return x;
        std.debug.panic("no {s} in def {d}", .{ name, d });
    }

    fn target(t: *T, e: *const Elab, r: usize) ![]const u8 {
        return switch (e.insts.target.items[r]) {
            .def => |d| std.fmt.allocPrint(t.a(), "def:{s}", .{e.names.get(e.defs.name.items[d])}),
            .leaf => |l| blk: {
                const f = &e.cells.items[e.impls.cell.items[l]];
                break :blk e.names.get(f.impl_name.items[e.impls.index.items[l]]);
            },
        };
    }

    fn conns(t: *T, e: *const Elab, r: usize) ![]const u8 {
        return t.join(e, e.conns(r));
    }

    fn join(t: *T, e: *const Elab, ns: []const names_mod.Name) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (ns, 0..) |n, k| {
            if (k > 0) try out.append(t.a(), ' ');
            try out.appendSlice(t.a(), if (n == names_mod.NONE) "-" else e.names.get(n));
        }
        return out.items;
    }

    fn param(_: *T, e: *const Elab, r: usize, name: []const u8) []const u8 {
        const p = e.paramsOf(r);
        for (p[0]..p[1]) |k| if (std.mem.eql(
            u8,
            e.names.get(e.insts.param_name.items[k]),
            name,
        )) return e.names.get(e.insts.param_text.items[k]);
        unreachable;
    }

    /// The codes of the violations, space-joined in table order.
    fn codes(t: *T, e: *const Elab) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (e.violations.rows.items) |v| try out.print(t.a(), "{s} ", .{v.code.asStr()});
        return out.items;
    }

    fn has(t: *T, e: *const Elab, code: []const u8) !bool {
        return std.mem.indexOf(u8, try t.codes(e), code) != null;
    }
};

pub const RES = "schemify 1 shprim\n\npin A inout 0 0\npin B inout 0 20\n\nparam R 1k\n" ++
    "  min 1\n\nimpl spice spice\n  format spice \"R{name} {A} {B} {R}\"\n";
pub const AMP = "schemify 1 shcomp\n  default sch\n\npin IN in 0 0\npin OUT out 0 20\n\n" ++
    "param r 1k\n\nimpl sch schematic\nimpl beh spice\n" ++
    "  format spice \"X{name} {pins} amp_beh\"\nimpl va veriloga\n  model ampva\n\n" ++
    "inst 0r0000 ./res\n  at 0 0 R0\n  name R1\n  R r\n\nport 0p0001 0 0 R0 IN\n" ++
    "port 0p0002 0 20 R0 OUT\n";

fn benchWith(a: Allocator, config: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        a,
        "schemify 1 shbench\n\ninst 0x0001 ./amp\n  at 0 0 R0\n  name X1\n" ++
            "inst 0x0002 ./amp\n  at 100 0 R0\n  name X2\n\nlabel 0n0001 0 0 R0 a\n" ++
            "label 0n0002 0 20 R0 b\nlabel 0n0003 100 0 R0 c\nlabel 0n0004 100 20 R0 d\n\n{s}",
        .{config},
    );
}

/// Elaborates `bench` over RES and AMP.
const Run = struct {
    pr: common.Proj,
    e: Elab,
    fn init(bench: []const u8, cfg: ?[]const u8, d: tables.Dialect) !Run {
        var pr = try common.Proj.init(
            &.{ .{ "res.shprim", RES }, .{ "amp.shcomp", AMP }, .{ "tb.shbench", bench } },
        );
        errdefer pr.deinit();
        return .{ .e = try run(&pr.p, pr.hs.items[2], .{ .config = cfg, .dialect = d }), .pr = pr };
    }
    fn deinit(r: *Run) void {
        r.e.deinit(gpa);
        r.pr.deinit();
    }
};

fn specHash(a: Allocator, text: []const u8) ![]const u8 {
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    for (text) |b| h = (h ^ b) *% 0x100_0000_01b3;
    const al = "0123456789abcdefghjkmnpqrstvwxyz";
    const out = try a.alloc(u8, 6);
    for (out, 0..) |*o, i| o.* = al[@intCast((h >> @intCast(59 - 5 * i)) & 31)];
    return out;
}

test "specialization names are stable and shared" {
    var t: T = .{};
    defer t.deinit();
    const bench = "schemify 1 shbench\n\ninst 0x0001 ./amp\n  at 0 0 R0\n  name X1\n" ++
        "inst 0x0002 ./amp\n  at 100 0 R0\n  name X2\n  r 2k\ninst 0x0003 ./amp\n" ++
        "  at 200 0 R0\n  name X3\n  r 2000\ninst 0x0004 ./amp\n  at 300 0 R0\n  name X4\n" ++
        "  r 1000\ninst 0x0005 ./amp\n  at 400 0 R0\n  name X5\n  r 3k\n";
    var r = try Run.init(bench, null, .ngspice);
    defer r.deinit();
    const e = &r.e;
    const two = try std.fmt.allocPrint(t.a(), "def:amp__{s}", .{try specHash(t.a(), "r=2000")});
    const three = try std.fmt.allocPrint(t.a(), "def:amp__{s}", .{try specHash(t.a(), "r=3000")});
    const want = [_][]const u8{ "def:amp", two, two, "def:amp", three };
    for ([_][]const u8{ "X1", "X2", "X3", "X4", "X5" }, want) |x, w| try testing.expectEqualStrings(
        w,
        try t.target(e, t.row(e, e.top, x)),
    );
    var amp_defs: usize = 0;
    for (e.defs.cell.items) |c| amp_defs += @intFromBool(
        std.mem.eql(u8, e.names.get(e.cells.items[c].stem), "amp"),
    );
    try testing.expectEqual(@as(usize, 3), amp_defs);
    const d = e.insts.target.items[t.row(e, e.top, "X2")].def;
    try testing.expectEqualStrings("2000", t.param(e, t.row(e, d, "R1"), "R"));
    const shuffled = "schemify 1 shbench\n\ninst 0x0005 ./amp\n  at 0 0 R0\n  name X5\n" ++
        "  r 3k\ninst 0x0002 ./amp\n  at 9 9 R90\n  name X2\n  r 2k\ninst 0x0009 ./res\n" ++
        "  at 500 0 R0\n  name R9\n";
    var r2 = try Run.init(shuffled, null, .ngspice);
    defer r2.deinit();
    try testing.expectEqualStrings(two, try t.target(&r2.e, t.row(&r2.e, r2.e.top, "X2")));
    try testing.expectEqualStrings(three, try t.target(&r2.e, t.row(&r2.e, r2.e.top, "X5")));
}

test "path rules split definitions with equal params" {
    var t: T = .{};
    defer t.deinit();
    const mid = "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
        "inst 0a0001 ./amp\n  at 0 0 R0\n  name A1\n\nport 0p0001 0 0 R0 P\n";
    const bench = "schemify 1 shbench\n\ninst 0x0001 ./mid\n  at 0 0 R0\n  name M1\n" ++
        "inst 0x0002 ./mid\n  at 100 0 R0\n  name M2\n\nconfig c\n  inst /M2/A1 beh\n";
    var pr = try common.Proj.init(
        &.{
            .{ "res.shprim", RES },
            .{ "amp.shcomp", AMP },
            .{ "mid.shcomp", mid },
            .{ "tb.shbench", bench },
        },
    );
    defer pr.deinit();
    var e = try run(&pr.p, pr.hs.items[3], .{ .config = "c" });
    defer e.deinit(gpa);
    const m1 = try t.target(&e, t.row(&e, e.top, "M1"));
    const m2 = try t.target(&e, t.row(&e, e.top, "M2"));
    try testing.expect(!std.mem.eql(u8, m1, m2));
    try testing.expect(std.mem.startsWith(u8, m1, "def:mid__"));
    try testing.expect(std.mem.startsWith(u8, m2, "def:mid__"));
    for (e.defs.name.items, 0..) |a, i| for (e.defs.name.items[i + 1 ..]) |b| try testing.expect(
        a != b,
    );
}

test "recursion is reported not followed" {
    var t: T = .{};
    defer t.deinit();
    const a = "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
        "inst 0a0001 ./b\n  at 0 0 R0\n  name XB\n\nport 0p0001 0 0 R0 P\n";
    const b = "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
        "inst 0b0001 ./a\n  at 0 0 R0\n  name XA\n\nport 0p0002 0 0 R0 P\n";
    const selfie = "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
        "inst 0c0001 ./selfie\n  at 0 0 R0\n  name XS\n\nport 0p0003 0 0 R0 P\n";
    const bench = "schemify 1 shbench\n\ninst 0x0001 ./a\n  at 0 0 R0\n  name X1\n" ++
        "inst 0x0002 ./selfie\n  at 100 0 R0\n  name X2\n";
    var pr = try common.Proj.init(
        &.{
            .{ "a.shcomp", a },
            .{ "b.shcomp", b },
            .{ "selfie.shcomp", selfie },
            .{ "tb.shbench", bench },
        },
    );
    defer pr.deinit();
    var e = try run(&pr.p, pr.hs.items[3], .{});
    defer e.deinit(gpa);
    var paths: std.ArrayList(u8) = .empty;
    for (e.violations.rows.items) |v| if (v.code == .E014) try paths.print(
        t.a(),
        "{s} ",
        .{e.names.get(v.path)},
    );
    try testing.expectEqualStrings("/X1/XB/XA /X2/XS ", paths.items);
}

const INV = "schemify 1 shprim\n\npin A in 0 0\npin Y out 20 0\npin VDD inout 10 -10\n" ++
    "  inherit vdd!\npin VSS inout 10 10\n  inherit 0\n\nimpl spice spice\n";

test "inherited connections resolve up the path" {
    var t: T = .{};
    defer t.deinit();
    const buf = "schemify 1 shcomp\n\npin A in 0 0\npin Y out 100 0\n\n" ++
        "impl sch schematic\n\ninst 0j0001 ./inv\n  at 0 0 R0\n  name I1\n" ++
        "  inherit VSS gnd_local\ninst 0j0002 ./inv\n  at 20 0 R0\n  name I2\n\n" ++
        "port 0p0001 0 0 R0 A\nport 0p0002 40 0 R0 Y\n";
    const bench = "schemify 1 shbench\n\ninst 0x0001 ./buf\n  at 0 0 R0\n  name X1\n" ++
        "inst 0x0002 ./buf\n  at 200 0 R0\n  name X2\n  inherit VDD vccb\n\n" ++
        "label 0n0001 0 0 R0 in1\nlabel 0n0002 100 0 R0 out1\nlabel 0n0003 200 0 R0 in2\n" ++
        "label 0n0004 300 0 R0 out2\n";
    var pr = try common.Proj.init(
        &.{ .{ "inv.shprim", INV }, .{ "buf.shcomp", buf }, .{ "tb.shbench", bench } },
    );
    defer pr.deinit();
    var e = try run(&pr.p, pr.hs.items[2], .{});
    defer e.deinit(gpa);
    try testing.expect(!e.violations.blocking());
    const x1 = t.row(&e, e.top, "X1");
    try testing.expectEqualStrings("in1 out1 vdd! 0", try t.conns(&e, x1));
    try testing.expectEqualStrings("in2 out2 vccb 0", try t.conns(&e, t.row(&e, e.top, "X2")));
    const d = e.insts.target.items[x1].def;
    try testing.expectEqualStrings("A Y VDD VSS", try t.join(&e, e.ports(d)));
    try testing.expectEqualStrings(
        "A net_0j0001_1 VDD gnd_local",
        try t.conns(&e, t.row(&e, d, "I1")),
    );
    try testing.expectEqualStrings("net_0j0001_1 Y VDD VSS", try t.conns(&e, t.row(&e, d, "I2")));
    try testing.expectEqualStrings("0 vdd!", try t.join(&e, e.globals.items));
    var e2 = try run(&pr.p, pr.hs.items[1], .{});
    defer e2.deinit(gpa);
    const c = e2.conns(t.row(&e2, e2.top, "I2"));
    try testing.expectEqualStrings("vdd! 0", try t.join(&e2, c[2..]));
}

test "impl selection precedence" {
    var t: T = .{};
    defer t.deinit();
    const cases = [_]struct { []const u8, []const u8, []const u8, []const u8, []const u8 }{
        .{ "", "", "def:amp", "def:amp", "" },
        .{ "config c\n  order beh sch\n", "c", "beh", "beh", "" },
        .{ "config c\n  order nope va\n", "c", "va", "va", "" },
        .{ "config c\n  cell ./amp va\n  order beh\n", "c", "va", "va", "" },
        .{ "config c\n  inst /X1 beh\n  cell ./amp va\n", "c", "beh", "va", "" },
        .{ "config c\n  inst /X1 nope\n  order va\n", "c", "va", "va", "E031 " },
        .{ "config c\n  cell ./amp nope\n  order beh\n", "c", "beh", "beh", "E031 " },
        .{ "config c\n  inst /X2 sch\n  order beh\n", "c", "beh", "def:amp", "" },
    };
    for (cases) |cs| {
        var r = try Run.init(
            try benchWith(t.a(), cs[0]),
            if (cs[1].len > 0) cs[1] else null,
            .ngspice,
        );
        defer r.deinit();
        try testing.expectEqualStrings(cs[2], try t.target(&r.e, t.row(&r.e, r.e.top, "X1")));
        try testing.expectEqualStrings(cs[3], try t.target(&r.e, t.row(&r.e, r.e.top, "X2")));
        var errs: std.ArrayList(u8) = .empty;
        for (r.e.violations.rows.items) |v| if (v.code.asStr()[0] == 'E') try errs.print(
            t.a(),
            "{s} ",
            .{v.code.asStr()},
        );
        try testing.expectEqualStrings(cs[4], errs.items);
    }
    const b0 = try benchWith(t.a(), "config c\n  order beh\n");
    const b1 = try std.mem.replaceOwned(u8, t.a(), b0, "shbench\n", "shbench\n  config c\n");
    var r = try Run.init(b1, null, .ngspice);
    defer r.deinit();
    try testing.expectEqualStrings("beh", try t.target(&r.e, t.row(&r.e, r.e.top, "X1")));
    var r2 = try Run.init(try benchWith(t.a(), ""), "missing", .ngspice);
    defer r2.deinit();
    try testing.expect(try t.has(&r2.e, "E035"));
}

test "inst rules naming no instance are W037" {
    var t: T = .{};
    defer t.deinit();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "config c\n  inst /X1 beh\n", "" },
        .{ "config c\n  inst /X1/R1 spice\n", "" },
        .{ "config c\n  inst /X9 beh\n", "/X9 " },
        .{ "config c\n  inst X1 beh\n", "X1 " },
        .{ "config c\n  inst /X1 beh\n  inst /X1/R1 spice\n", "/X1/R1 " },
        .{ "config c\n  inst /X2 beh\n  inst /x2 va\n  inst /X3 va\n", "/X3 /x2 " },
    };
    for (cases) |cs| {
        var r = try Run.init(try benchWith(t.a(), cs[0]), "c", .ngspice);
        defer r.deinit();
        var got: std.ArrayList(u8) = .empty;
        for (r.e.violations.rows.items) |v| {
            if (v.code != .W037) continue;
            try testing.expectEqualStrings("tb", r.e.names.get(v.cell));
            try testing.expect(
                std.mem.indexOf(u8, r.e.names.get(v.detail), "names no instance") != null,
            );
            try got.print(t.a(), "{s} ", .{r.e.names.get(v.path)});
        }
        try testing.expectEqualStrings(cs[1], got.items);
        try testing.expect(!r.e.violations.blocking());
    }
}

test "dialect support and templates" {
    var t: T = .{};
    defer t.deinit();
    const cfg = try benchWith(t.a(), "config c\n  order va\n");
    {
        var r = try Run.init(cfg, "c", .xyce);
        defer r.deinit();
        try testing.expect(try t.has(&r.e, "E013"));
    }
    {
        var r = try Run.init(cfg, "c", .ngspice);
        defer r.deinit();
        try testing.expect(!try t.has(&r.e, "E013"));
        const l = r.e.insts.target.items[t.row(&r.e, r.e.top, "X1")].leaf;
        try testing.expectEqual(names_mod.NONE, r.e.impls.template.items[l]);
    }
    {
        var r = try Run.init(try benchWith(t.a(), ""), null, .spectre);
        defer r.deinit();
        try testing.expect(try t.has(&r.e, "E013"));
    }
    var r = try Run.init(try benchWith(t.a(), ""), null, .cdl);
    defer r.deinit();
    const amp = r.e.insts.target.items[t.row(&r.e, r.e.top, "X1")].def;
    const l = r.e.insts.target.items[t.row(&r.e, amp, "R1")].leaf;
    try testing.expectEqualStrings(
        "R{name} {A} {B} {R}",
        r.e.names.get(r.e.impls.template.items[l]),
    );
}

fn indexOnly(files: []const common.File, manifest: ?[]const u8) !doc.project.Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, manifest, null, 3, &diags);
    errdefer p.deinit(gpa);
    var listing: std.ArrayList(doc.index.File) = .empty;
    defer listing.deinit(gpa);
    for (files) |f| try listing.append(gpa, .{ .path = f[0], .bytes = f[1] });
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(gpa, "", "", listing.items, &pd);
    return p;
}

fn openIn(p: *doc.project.Project, path: []const u8, text: []const u8) !doc.open.DocHandle {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const o = try p.open(gpa, "", path, text, null, &diags);
    gpa.free(o.diags);
    return o.handle;
}

test "unresolved cells and unopened bodies" {
    var t: T = .{};
    defer t.deinit();
    const bench = "schemify 1 shbench\n\ninst 0x0001 ./ghost\n  at 0 0 R0\n  name X1\n" ++
        "inst 0x0002 nolib:res\n  at 0 0 R0\n  name X2\ninst 0x0003 ./amp\n  at 0 0 R0\n" ++
        "  name X3\n";
    var p = try indexOnly(
        &.{ .{ "res.shprim", RES }, .{ "amp.shcomp", AMP }, .{ "tb.shbench", bench } },
        null,
    );
    defer p.deinit(gpa);
    const top = try openIn(&p, "tb.shbench", bench);
    {
        var e = try run(&p, top, .{});
        defer e.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), e.violations.count(.E001));
        try testing.expectEqual(@as(usize, 1), e.needs_open.items.len);
        const r = e.instsOf(e.top);
        try testing.expectEqual(r[0], r[1]);
    }
    _ = try openIn(&p, "amp.shcomp", AMP);
    var e = try run(&p, top, .{});
    defer e.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), e.needs_open.items.len);
    try testing.expectEqualStrings("def:amp", try t.target(&e, t.row(&e, e.top, "X3")));
}

fn e001Details(
    t: *T,
    names: *const names_mod.Names,
    rows: []const @import("../violations.zig").Violation,
) ![]const u8 {
    var ds: std.ArrayList([]const u8) = .empty;
    for (rows) |v| if (v.code == .E001) try ds.append(t.a(), names.get(v.detail));
    std.mem.sort([]const u8, ds.items, {}, common.lessStr);
    var out: std.ArrayList(u8) = .empty;
    for (ds.items) |d| try out.print(t.a(), "{s}|", .{d});
    return out.items;
}

test "an unreadable or missing cell is E001" {
    var t: T = .{};
    defer t.deinit();
    const bad = "schemify 1 shprim\n\npin A sideways 0 0\n";
    const mid = "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
        "inst 0m0001 ./bad\n  at 0 0 R0\n  name X1\ninst 0m0002 ./nope\n  at 0 40 R0\n" ++
        "  name X2\n\nport 0p0001 0 0 R0 P\n";
    const top = "schemify 1 shbench\n\ninst 0t0001 ./mid\n  at 0 0 R0\n  name X1\n" ++
        "inst 0t0002 ./bad\n  at 100 0 R0\n  name X2\n";
    var p = try indexOnly(
        &.{ .{ "bad.shprim", bad }, .{ "mid.shcomp", mid }, .{ "tb.shbench", top } },
        null,
    );
    defer p.deinit(gpa);
    _ = try openIn(&p, "mid.shcomp", mid);
    const h = try openIn(&p, "tb.shbench", top);
    var passes: state.Passes = .{};
    var st = (try state.CellState.build(
        gpa,
        .{ .project = &p, .h = h, .funcs = values.no_funcs, .passes = &passes },
    )).?;
    defer st.deinit(gpa);
    const unreadable = "`./bad` has no readable interface";
    try testing.expectEqualStrings(
        unreadable ++ "|",
        try e001Details(&t, &st.names, st.violations.rows.items),
    );
    var e = try run(&p, h, .{});
    defer e.deinit(gpa);
    try testing.expectEqualStrings(
        unreadable ++ "|" ++ unreadable ++ "|cannot resolve `./nope`|",
        try e001Details(&t, &e.names, e.violations.rows.items),
    );
}
