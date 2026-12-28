//! Goldens (tests/fixtures/netlist/decks.golden, PROVENANCE): every fixture document as top in all
//! 8 dialects: the deck text, the flat deck (SPICE dialects) and name-map lookups walked from the
//! elaboration, byte for byte as the oracle printed them.
// tidy: allow-file(missing-assertion) test dumps: expect* are the checks
// tidy: allow-file(function-too-long) the dump mirrors the oracle line for line
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and dumps
// tidy: allow-file(print-in-loop) a failing block prints its head once, then fails

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const elab = @import("../../../entity/elab/elab.zig");
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const gpa = common.gpa;
const Name = elab.Name;
const NONE = netlist.dialect.NONE;
const List = std.ArrayList(u8);

const Reader = struct {
    text: []const u8,
    at: usize = 0,

    const Block = struct { head: []const u8, body: []const u8 };

    fn next(r: *Reader) ?Block {
        if (r.at >= r.text.len) return null;
        const nl = std.mem.indexOfScalarPos(u8, r.text, r.at, '\n').?;
        const line = r.text[r.at + 4 .. nl];
        const sp = std.mem.lastIndexOfScalar(u8, line, ' ').?;
        // tidy: allow(swallowed-error) the golden's own length field; a bad one is a bad file
        const n = std.fmt.parseInt(usize, line[sp + 1 ..], 10) catch unreachable;
        const body = r.text[nl + 1 .. nl + 1 + n];
        r.at = nl + 1 + n + 1;
        return .{ .head = line[0..sp], .body = body };
    }
};

const W = struct {
    out: List = .empty,
    buf: List = .empty,
    buf2: List = .empty,

    fn p(w: *W, comptime f: []const u8, args: anytype) !void {
        try w.out.print(gpa, f, args);
    }
    fn deinit(w: *W) void {
        w.out.deinit(gpa);
        w.buf.deinit(gpa);
        w.buf2.deinit(gpa);
    }
};

fn opt(ok: bool, s: []const u8) []const u8 {
    return if (ok) s else "-";
}

fn lower(s: []const u8) ![]u8 {
    const o = try gpa.dupe(u8, s);
    for (o) |*c| c.* = std.ascii.toLower(c.*);
    return o;
}

fn upper(s: []const u8) ![]u8 {
    const o = try gpa.dupe(u8, s);
    for (o) |*c| c.* = std.ascii.toUpper(c.*);
    return o;
}

fn lessName(_: void, x: Name, y: Name) bool {
    return x < y;
}

// tidy: allow-fn(recursion) depth stops at 3
/// Writes `inst` and `net` lines for definition `def` at `path`.
fn walk(
    w: *W,
    e: *const elab.Elab,
    m: *const netlist.NameMap,
    def: u32,
    path: []const u8,
    depth: u32,
) !void {
    if (depth > 3) return;
    var nets: std.ArrayList(Name) = .empty;
    defer nets.deinit(gpa);
    try nets.appendSlice(gpa, e.ports(def));
    const r = e.instsOf(def);
    for (r[0]..r[1]) |row| {
        const p = try std.fmt.allocPrint(
            gpa,
            "{s}/{s}",
            .{ path, e.names.get(e.insts.name.items[row]) },
        );
        defer gpa.free(p);
        const ign = e.insts.ignore.items[row] != .no;
        w.buf.clearRetainingCapacity();
        const has = try m.instName(gpa, p, &w.buf);
        var back: List = .empty;
        defer back.deinit(gpa);
        var low: List = .empty;
        defer low.deinit(gpa);
        var hb = false;
        var hl = false;
        if (has) {
            hb = try m.instPath(gpa, w.buf.items, &back);
            const l = try lower(w.buf.items);
            defer gpa.free(l);
            hl = try m.instPath(gpa, l, &low);
        }
        try w.p("inst {s} ign={} -> {s} back {s} lower {s}\n", .{
            p, ign, opt(has, w.buf.items), opt(hb, back.items), opt(hl, low.items),
        });
        w.buf2.clearRetainingCapacity();
        if (m.spiceDevice(gpa, p, &w.buf2)) {
            try w.p("dev {s} ok {s}\n", .{ p, w.buf2.items });
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => try w.p("dev {s} err {s}\n", .{ p, w.buf2.items }),
        }
        for (e.conns(row)) |n| if (n != NONE) try nets.append(gpa, n);
        switch (e.insts.target.items[row]) {
            .def => |child| try walk(w, e, m, child, p, depth + 1),
            .leaf => {},
        }
    }
    std.mem.sort(Name, nets.items, {}, lessName);
    var texts: std.ArrayList([]const u8) = .empty;
    defer texts.deinit(gpa);
    for (nets.items, 0..) |n, i| {
        if (i > 0 and nets.items[i - 1] == n) continue;
        try texts.append(gpa, e.names.get(n));
    }
    std.mem.sort([]const u8, texts.items, {}, netlist.dialect.lessStr);
    for (texts.items) |t| try netLine(w, m, path, t);
}

/// One `net` line of the oracle: the net `t` at `path`, its name and both reverse lookups.
fn netLine(w: *W, m: *const netlist.NameMap, path: []const u8, t: []const u8) !void {
    const p = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ path, t });
    defer gpa.free(p);
    w.buf.clearRetainingCapacity();
    const has = try m.netName(gpa, p, &w.buf);
    var back: List = .empty;
    defer back.deinit(gpa);
    var up: List = .empty;
    defer up.deinit(gpa);
    var hb = false;
    var hu = false;
    if (has) {
        hb = try m.netPath(gpa, w.buf.items, &back);
        const u = try upper(w.buf.items);
        defer gpa.free(u);
        hu = try m.netPath(gpa, u, &up);
    }
    try w.p("net {s} -> {s} back {s} upper {s}\n", .{
        p, opt(has, w.buf.items), opt(hb, back.items), opt(hu, up.items),
    });
}

fn mapDump(w: *W, e: *const elab.Elab, m: *const netlist.NameMap) !void {
    var ls: netlist.Lines = .{};
    defer {
        ls.text.deinit(gpa);
        ls.ends.deinit(gpa);
    }
    try m.leaves(gpa, std.math.maxInt(usize), &ls);
    try w.p("leaves {d}\n", .{ls.len()});
    for (0..ls.len()) |i| {
        w.buf.clearRetainingCapacity();
        const ok = try m.instPath(gpa, ls.get(i), &w.buf);
        try w.p("L {s} -> {s}\n", .{ ls.get(i), opt(ok, w.buf.items) });
    }
    var l3: netlist.Lines = .{};
    defer {
        l3.text.deinit(gpa);
        l3.ends.deinit(gpa);
    }
    try m.leaves(gpa, 3, &l3);
    try w.p("leaves3 ", .{});
    for (0..l3.len()) |i| try w.p("{s}{s}", .{ if (i > 0) " " else "", l3.get(i) });
    try w.p("\n", .{});
    for ([_][]const u8{ "", "/", "/nope", "nope", "a//b", "/X1/", "X1" }) |q| {
        var a: [4]List = .{ .empty, .empty, .empty, .empty };
        defer for (&a) |*x| x.deinit(gpa);
        const hi = try m.instName(gpa, q, &a[0]);
        const hp = try m.instPath(gpa, q, &a[1]);
        const hn = try m.netName(gpa, q, &a[2]);
        const hq = try m.netPath(gpa, q, &a[3]);
        w.buf2.clearRetainingCapacity();
        const dev: []const u8 = if (m.spiceDevice(gpa, q, &w.buf2)) "ok" else |err| switch (err) {
            error.OutOfMemory => return err,
            else => "err",
        };
        try w.p("q [{s}] inst {s} path {s} net {s} netpath {s} dev {s} {s}\n", .{
            q,                   opt(hi, a[0].items), opt(hp, a[1].items), opt(hn, a[2].items),
            opt(hq, a[3].items), dev,                 w.buf2.items,
        });
    }
    if (e.top != NONE) try walk(w, e, m, e.top, "", 0);
    for (0..e.impls.cell.items.len) |l| {
        const leaf: u32 = @intCast(l);
        const f = &e.cells.items[e.impls.cell.items[l]];
        const lang = e.names.get(f.impl_lang.items[e.impls.index.items[l]]);
        const ext = if (std.mem.eql(u8, lang, "verilog")) netlist.verilogExt(e, leaf) else "-";
        try w.p("impl {d} {s} {s} compiled={} ext={s}\n", .{
            l, e.names.get(f.stem), lang, netlist.compiledSource(e, leaf), ext,
        });
    }
}

fn expectSame(want: []const u8, got: []const u8, head: []const u8) !void {
    if (std.mem.eql(u8, want, got)) return;
    std.debug.print("golden {s} differs\n", .{head});
    try testing.expectEqualStrings(want, got);
}

test "every fixture in every dialect is the recorded text, flat deck and name map" {
    const text = try common.readFixture("decks.golden");
    defer gpa.free(text);
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var pr = try common.Proj.init(&files);
    defer pr.deinit();
    var rd: Reader = .{ .text = text };
    var blocks: usize = 0;
    var cur: ?struct { k: usize, d: netlist.Dialect, e: elab.Elab, o: common.Out } = null;
    defer if (cur) |*c| {
        c.e.deinit(gpa);
        c.o.deinit();
    };
    while (rd.next()) |b| : (blocks += 1) {
        var it = std.mem.tokenizeScalar(u8, b.head, ' ');
        const mode = it.next().?;
        const k = common.fixtureIndex(it.next().?);
        const d = try netlist.Dialect.parse(it.next().?);
        if (cur == null or cur.?.k != k or cur.?.d != d) {
            if (cur) |*c| {
                c.e.deinit(gpa);
                c.o.deinit();
            }
            var e = try common.elaborate(&pr, k, d);
            errdefer e.deinit(gpa);
            cur = .{ .k = k, .d = d, .e = e, .o = try common.emit(&e, d) };
        }
        const c = &cur.?;
        if (std.mem.eql(u8, mode, "emit")) {
            try expectSame(b.body, c.o.text.items, b.head);
        } else if (std.mem.eql(u8, mode, "flat")) {
            const f = try common.flatText(&c.e, d);
            defer gpa.free(f);
            try expectSame(b.body, f, b.head);
        } else {
            var w: W = .{};
            defer w.deinit();
            try mapDump(&w, &c.e, &c.o.map);
            try expectSame(b.body, w.out.items, b.head);
        }
    }
    try testing.expectEqual(@as(usize, 440), blocks);
}
