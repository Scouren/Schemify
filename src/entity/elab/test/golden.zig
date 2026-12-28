//! Goldens (tests/fixtures/elab, PROVENANCE): the elab over its fixtures (every document as top,
//! every dialect, plus its cell state), random benches (cell state), one small project per detail
//! message (elaboration and cell state), and impl_ports over the format corpus bodies. The dumps
//! here print exactly what the oracle printed (Rust `{:?}` shapes included).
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
const format = @import("../../format/format.zig");
const common = @import("common.zig");
const elab = @import("../elaborate.zig");
const tables = @import("../tables.zig");
const prepare = @import("../prepare.zig");
const state = @import("../state.zig");
const values = @import("../values.zig");
const names_mod = @import("../names.zig");
const violations = @import("../violations.zig");
const ports = @import("../ports.zig");
const gpa = common.gpa;
const Name = names_mod.Name;
const Names = names_mod.Names;

const W = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn p(w: *W, comptime f: []const u8, args: anytype) !void {
        try w.out.print(w.a, f, args);
    }
};

fn nm(n: *const Names, x: Name) []const u8 {
    return if (x == names_mod.NONE) "-" else n.get(x);
}

fn join(w: *W, n: *const Names, xs: []const Name, sep: []const u8) !void {
    for (xs, 0..) |x, k| {
        if (k > 0) try w.p("{s}", .{sep});
        try w.p("{s}", .{nm(n, x)});
    }
}

fn valText(w: *W, n: *const Names, v: values.Val) !void {
    switch (v) {
        .err => |e| return w.p("e:{s}:{s}", .{ e.code.asStr(), n.get(e.msg) }),
        .upstream => return w.p("u", .{}),
        .str => |s| return w.p("s:{s}", .{n.get(s)}),
        else => {},
    }
    const tag: []const u8 = switch (v) {
        .int => "i",
        .bool => "b",
        .num => "n",
        else => "c",
    };
    try w.p("{s}:", .{tag});
    try v.writeText(w.a, n, &w.out);
}

fn objText(w: *W, s: *const doc.Strings, id: doc.ObjId) ![]const u8 {
    if (id == .none) return "-";
    return id.dupe(w.a, s);
}

fn violLine(w: *W, n: *const Names, v: violations.Violation, s: *const doc.Strings) !void {
    try w.p(
        "viol {s} {s} {s} {s} {s} | {s}\n",
        .{
            v.code.asStr(),
            nm(n, v.cell),
            try objText(w, s, v.object),
            nm(n, v.path),
            nm(n, v.param),
            n.get(v.detail),
        },
    );
}

fn ignoreName(i: @import("../nets.zig").Ignore) []const u8 {
    return switch (i) {
        .no => "No",
        .true => "True",
        .open => "Open",
        .short => "Short",
    };
}

fn list(w: *W, xs: anytype) !void {
    try w.p("[", .{});
    for (xs, 0..) |x, k| {
        if (k > 0) try w.p(", ", .{});
        try w.p("{d}", .{x});
    }
    try w.p("]", .{});
}

fn dumpElab(w: *W, e: *const tables.Elab, top: *const doc.Document) !void {
    const n = &e.names;
    try w.p(
        "top {s}\n",
        .{if (e.top == std.math.maxInt(u32)) "-" else nm(n, e.defs.name.items[e.top])},
    );
    try w.p("globals ", .{});
    try join(w, n, e.globals.items, " ");
    try w.p("\nneeds_open {d}\n", .{e.needs_open.items.len});
    const D = &e.defs;
    for (0..D.cell.items.len) |d| {
        try w.p(
            "def {s} cell={s} used={} body=",
            .{
                nm(n, D.name.items[d]),
                nm(n, e.cells.items[D.cell.items[d]].cell),
                D.used.items[d],
            },
        );
        if (D.body.items[d] == std.math.maxInt(
            u32,
        )) try w.p("-", .{}) else try w.p("{d}", .{D.body.items[d]});
        try w.p(" params [", .{});
        for (D.param_start.items[d]..D.param_start.items[d + 1], 0..) |k, i| try w.p(
            "{s}{s}={s}",
            .{ if (i > 0) " " else "", nm(n, D.param_name.items[k]), nm(n, D.param_text.items[k]) },
        );
        try w.p("] ports [", .{});
        try join(w, n, e.ports(@intCast(d)), " ");
        try w.p("] inh [", .{});
        for (D.inh_start.items[d]..D.inh_start.items[d + 1], 0..) |k, i| try w.p(
            "{s}{s}={s}",
            .{ if (i > 0) " " else "", nm(n, D.inh_pin.items[k]), nm(n, D.inh_default.items[k]) },
        );
        try w.p("] code [", .{});
        try join(w, n, D.code.items[D.code_start.items[d]..D.code_start.items[d + 1]], "|");
        try w.p("]\n", .{});
        const r = e.instsOf(@intCast(d));
        for (r[0]..r[1]) |row| try dumpRow(w, e, row);
    }
    try dumpImpls(w, e);
    try dumpBench(w, e);
    for (e.violations.rows.items) |v| try violLine(w, n, v, &top.strings);
}

fn dumpRow(w: *W, e: *const tables.Elab, r: usize) !void {
    const n = &e.names;
    try w.p("  {s} ", .{nm(n, e.insts.name.items[r])});
    switch (e.insts.target.items[r]) {
        .def => |c| try w.p("def:{s}", .{nm(n, e.defs.name.items[c])}),
        .leaf => |l| try w.p("leaf:{d}", .{l}),
    }
    try w.p(" ignore={s} [", .{ignoreName(e.insts.ignore.items[r])});
    try join(w, n, e.conns(r), " ");
    try w.p("] {{", .{});
    const ps = e.paramsOf(r);
    for (ps[0]..ps[1], 0..) |k, i| {
        try w.p(
            "{s}{s}={s}/",
            .{
                if (i > 0) " " else "",
                nm(n, e.insts.param_name.items[k]),
                nm(n, e.insts.param_text.items[k]),
            },
        );
        try valText(w, n, e.insts.param_val.items[k]);
        try w.p("/{d}", .{e.insts.param_flags.items[k]});
    }
    try w.p("}}\n", .{});
}

fn dumpImpls(w: *W, e: *const tables.Elab) !void {
    const n = &e.names;
    const I = &e.impls;
    for (0..I.cell.items.len) |l| {
        const f = &e.cells.items[I.cell.items[l]];
        try w.p(
            "impl {d} cell={s} impl={s} template={s} body [",
            .{
                l,
                nm(n, f.cell),
                nm(n, f.impl_name.items[I.index.items[l]]),
                nm(n, I.template.items[l]),
            },
        );
        try join(w, n, I.body.items[I.body_start.items[l]..I.body_start.items[l + 1]], "|");
        try w.p("]\n", .{});
    }
}

fn dumpBench(w: *W, e: *const tables.Elab) !void {
    const n = &e.names;
    const b = &e.bench;
    try w.p("bench vars [", .{});
    for (b.var_name.items, b.var_text.items, 0..) |a, t, k| try w.p(
        "{s}{s}={s}",
        .{ if (k > 0) " " else "", nm(n, a), nm(n, t) },
    );
    try w.p("]\n", .{});
    const kinds = [_][]const u8{ "Lib", "Include", "Temp" };
    for (b.corner_kind.items, 0..) |kd, k| {
        try w.p("corner {s} [", .{kinds[@backingInt(kd)]});
        try join(
            w,
            n,
            b.corner_args.items[b.corner_start.items[k]..b.corner_start.items[k + 1]],
            " ",
        );
        try w.p("] project={}\n", .{b.corner_project.items[k]});
    }
    for (b.code_name.items, 0..) |cn, k| {
        try w.p("code {s} {s} [", .{ nm(n, cn), nm(n, b.code_lang.items[k]) });
        try join(w, n, b.code_lines.items[b.code_start.items[k]..b.code_start.items[k + 1]], "|");
        try w.p("]\n", .{});
    }
}

fn dumpState(w: *W, st: *const state.CellState, d: *const doc.Document) !void {
    const n = &st.names;
    const g = &st.graph;
    for (0..g.len()) |k| {
        try w.p("node {d} owner=", .{k});
        if (g.owner.items[k] == std.math.maxInt(
            u32,
        )) try w.p("-", .{}) else try w.p("{d}", .{g.owner.items[k]});
        try w.p(" ", .{});
        try valText(w, n, g.vals.items[k]);
        try w.p(" unv={}\n", .{g.unverified.items[k]});
    }
    const c = &st.nets;
    for (0..c.net_name.items.len) |k| {
        try w.p(
            "net {d} {s} w{d} g{d} p{d} [",
            .{
                k,
                nm(n, c.net_name.items[k]),
                c.net_width.items[k],
                c.net_global.items[k],
                c.net_pins.items[k],
            },
        );
        for (c.bitsOf(k), 0..) |b, i| try w.p("{s}{d}", .{ if (i > 0) " " else "", b });
        try w.p("]\n", .{});
    }
    for (0..c.bit_name.items.len) |b| try w.p(
        "bit {d} {s} g{d} c{d}\n",
        .{ b, nm(n, c.bit_name.items[b]), c.bit_global.items[b], c.bit_conns.items[b] },
    );
    for (c.by_name.items) |r| try w.p("by_name {s} {d}\n", .{ nm(n, r.name), r.bit });
    inline for (.{ "wire_net", "label_net", "port_net" }) |f| {
        try w.p(f ++ " ", .{});
        try list(w, @field(c, f).items);
        try w.p("\n", .{});
    }
    for (0..st.inst_iface.items.len) |i| {
        try w.p("inst {s} pins ", .{try objText(w, &d.strings, d.instances.items(.id)[i])});
        try list(w, c.pins(i));
        try w.p(" elems [", .{});
        try join(w, n, c.elems(i), " ");
        try w.p("] ignore={s}\n", .{ignoreName(c.ignore.items[i])});
    }
    try w.p("conns [", .{});
    for (c.conns.items, 0..) |b, k| {
        if (k > 0) try w.p(", ", .{});
        if (b == std.math.maxInt(u32)) try w.p("-1", .{}) else try w.p("{d}", .{b});
    }
    try w.p("]\ninh_bits ", .{});
    try list(w, c.inh_bits.items);
    try w.p("\n", .{});
    for (st.ifaces.items[0].pin_name.items, 0..) |pn, k| {
        try w.p("port {s} ", .{nm(n, pn)});
        try list(w, c.port(k));
        try w.p("\n", .{});
    }
    for (st.violations.rows.items) |v| try violLine(w, n, v, &d.strings);
}

const Reader = struct {
    text: []const u8,
    i: usize = 0,

    /// The next line starting with `@@@ `: a bare header (`len` null) or a block.
    fn next(r: *Reader) ?struct { head: []const u8, body: ?[]const u8 } {
        if (r.i >= r.text.len) return null;
        const nl = std.mem.indexOfScalarPos(u8, r.text, r.i, '\n').?;
        const line = r.text[r.i..nl];
        std.debug.assert(std.mem.startsWith(u8, line, "@@@ "));
        r.i = nl + 1;
        const sp = std.mem.lastIndexOfScalar(u8, line, ' ').?;
        const n = std.fmt.parseInt(
            usize,
            line[sp + 1 ..],
            10,
        ) catch return .{ .head = line[4..], .body = null };
        if (std.mem.startsWith(u8, line, "@@@ case ")) return .{ .head = line[4..], .body = null };
        const body = r.text[r.i..][0..n];
        r.i += n + 1;
        return .{ .head = line[4..sp], .body = body };
    }
};

fn expectSame(want: []const u8, got: []const u8, what: []const u8) !void {
    if (std.mem.eql(u8, want, got)) return;
    std.debug.print("golden mismatch: {s}\n", .{what});
    try testing.expectEqualStrings(want, got);
}

test "the recorded fixtures: every top, every dialect, and the cell state" {
    const text = try common.readFixture("elab/fixtures.golden");
    defer gpa.free(text);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{
        "buffer.shcomp", "bus_tb.shbench", "cap.shprim",       "inv.shcomp",  "inv_tb.shbench",
        "nmos.shprim",   "opamp.shcomp",   "opamp_tb.shbench", "pmos.shprim", "vsource.shprim",
    };
    var files: [names.len]common.File = undefined;
    for (names, &files) |nmf, *f| f.* = .{
        nmf,
        try common.readFixture(try std.fmt.allocPrint(a, "elab/fixtures/{s}", .{nmf})),
    };
    defer for (files) |f| gpa.free(f[1]);
    var pr = try common.Proj.init(&files);
    defer pr.deinit();
    var passes: state.Passes = .{};
    var rd: Reader = .{ .text = text };
    var blocks: usize = 0;
    while (rd.next()) |b| : (blocks += 1) {
        var it = std.mem.tokenizeScalar(u8, b.head, ' ');
        const mode = it.next().?;
        const top = it.next().?;
        const k = for (names, 0..) |x, i| {
            if (std.mem.eql(u8, x, top)) break i;
        } else unreachable;
        var w: W = .{ .a = a };
        if (std.mem.eql(u8, mode, "elab")) {
            var e = try elab.elaborate(
                gpa,
                &pr.p,
                pr.hs.items[k],
                .{ .dialect = try tables.Dialect.parse(it.next().?) },
                values.no_funcs,
            );
            defer e.deinit(gpa);
            try dumpElab(&w, &e, pr.docAt(k));
        } else {
            var st = (try state.CellState.build(
                gpa,
                .{
                    .project = &pr.p,
                    .h = pr.hs.items[k],
                    .funcs = values.no_funcs,
                    .passes = &passes,
                },
            )).?;
            defer st.deinit(gpa);
            try dumpState(&w, &st, pr.docAt(k));
        }
        try expectSame(b.body.?, w.out.items, b.head);
    }
    try testing.expectEqual(@as(usize, 90), blocks);
}

test "random benches: the cell state" {
    const text = try common.readFixture("elab/random.golden");
    defer gpa.free(text);
    var rd: Reader = .{ .text = text };
    var seeds: usize = 0;
    while (rd.next()) |b| : (seeds += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const seed = try std.fmt.parseInt(u64, b.head["seed ".len..], 10);
        var rng: common.Mix = .{ .s = seed };
        const bench = try common.randomBench(a, &rng, 80, seed * 100);
        const sep = std.mem.indexOf(u8, b.body.?, "@@@@\n").?;
        try expectSame(b.body.?[0..sep], bench, b.head);
        var pr = try common.Proj.init(
            &.{ .{ "dev.shprim", common.DEV }, .{ "tb.shbench", bench } },
        );
        defer pr.deinit();
        var passes: state.Passes = .{};
        var st = (try state.CellState.build(
            gpa,
            .{ .project = &pr.p, .h = pr.hs.items[1], .funcs = values.no_funcs, .passes = &passes },
        )).?;
        defer st.deinit(gpa);
        var w: W = .{ .a = a };
        try dumpState(&w, &st, pr.docAt(1));
        try expectSame(b.body.?[sep + 5 ..], w.out.items, b.head);
    }
    try testing.expectEqual(@as(usize, 32), seeds);
}

const Case = struct {
    head: []const u8,
    manifest: ?[]const u8 = null,
    files: std.ArrayList(common.File) = .empty,
    req: prepare.Request = .{},
    top: []const u8 = "",
};

fn parseHead(a: Allocator, head: []const u8) !Case {
    var c: Case = .{ .head = head };
    var ovr: std.ArrayList(doc.Assignment) = .empty;
    var env: std.ArrayList(doc.Assignment) = .empty;
    var it = std.mem.tokenizeScalar(u8, head, ' ');
    _ = it.next();
    _ = it.next();
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=').?;
        const k = kv[0..eq];
        const v = kv[eq + 1 ..];
        if (std.mem.eql(u8, k, "top")) c.top = v;
        if (std.mem.eql(u8, k, "dialect")) c.req.dialect = try tables.Dialect.parse(v);
        if (std.mem.eql(u8, k, "config") and !std.mem.eql(u8, v, "-")) c.req.config = v;
        if (std.mem.eql(u8, k, "corner") and !std.mem.eql(u8, v, "-")) c.req.corner = v;
        if (std.mem.eql(u8, k, "ovr") or std.mem.eql(u8, k, "env")) {
            const e2 = std.mem.indexOfScalar(u8, v, '=').?;
            const as: doc.Assignment = .{ .name = v[0..e2], .value = v[e2 + 1 ..] };
            try (if (std.mem.eql(u8, k, "ovr")) &ovr else &env).append(a, as);
        }
    }
    c.req.overrides = ovr.items;
    c.req.env = env.items;
    return c;
}

fn caseProject(c: *const Case) !doc.project.Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, c.manifest, null, 11, &diags);
    errdefer p.deinit(gpa);
    var listing: std.ArrayList(doc.index.File) = .empty;
    defer listing.deinit(gpa);
    for (c.files.items) |f| try listing.append(gpa, .{ .path = f[0], .bytes = f[1] });
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(gpa, "", "", listing.items, &pd);
    return p;
}

fn runCase(a: Allocator, c: *Case, want_elab: []const u8, want_state: []const u8) !void {
    var p = try caseProject(c);
    defer p.deinit(gpa);
    var top: doc.open.DocHandle = undefined;
    for (c.files.items) |f| {
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        const o = try p.open(gpa, "", f[0], f[1], null, &diags);
        gpa.free(o.diags);
        if (std.mem.eql(u8, f[0], c.top)) top = o.handle;
    }
    const d = p.doc(top).?;
    var w: W = .{ .a = a };
    var e = try elab.elaborate(gpa, &p, top, c.req, values.no_funcs);
    defer e.deinit(gpa);
    try dumpElab(&w, &e, d);
    try expectSame(want_elab, w.out.items, c.head);
    var passes: state.Passes = .{};
    var st = (try state.CellState.build(
        gpa,
        .{ .project = &p, .h = top, .funcs = values.no_funcs, .passes = &passes },
    )).?;
    defer st.deinit(gpa);
    var w2: W = .{ .a = a };
    try dumpState(&w2, &st, d);
    try expectSame(want_state, w2.out.items, c.head);
}

test "one project per detail message: elaboration and cell state" {
    const text = try common.readFixture("elab/cases.golden");
    defer gpa.free(text);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var rd: Reader = .{ .text = text };
    var cur: ?Case = null;
    var want_elab: []const u8 = "";
    var n: usize = 0;
    while (rd.next()) |b| {
        if (b.body == null) {
            cur = try parseHead(a, b.head);
            continue;
        }
        const c = &cur.?;
        if (std.mem.eql(
            u8,
            b.head,
            "manifest",
        )) c.manifest = b.body.? else if (std.mem.startsWith(u8, b.head, "file ")) {
            try c.files.append(a, .{ b.head["file ".len..], b.body.? });
        } else if (std.mem.eql(u8, b.head, "elab")) want_elab = b.body.? else {
            try runCase(a, c, want_elab, b.body.?);
            n += 1;
        }
    }
    try testing.expectEqual(@as(usize, 21), n);
}

test "impl ports over the format corpus bodies" {
    const text = try common.readFixture("elab/ports.golden");
    defer gpa.free(text);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var rd: Reader = .{ .text = text };
    var n: usize = 0;
    while (rd.next()) |b| : (n += 1) {
        const lang = b.head["body ".len..];
        const r = rd.next().?;
        var w: W = .{ .a = a };
        switch (try ports.implPorts(a, lang, b.body.?)) {
            .ok => |ps| for (ps, 0..) |pt, k| try w.p(
                "{s}{s}:{s}",
                .{ if (k > 0) " " else "", pt.name, pt.dir.asStr() },
            ),
            .err => |e| try w.p("error line {d}: {s}", .{ e.line, e.why }),
        }
        try expectSame(r.body.?, w.out.items, b.body.?);
    }
    try testing.expect(n > 0);
}
