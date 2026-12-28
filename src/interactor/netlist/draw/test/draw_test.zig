//! The draw tests over real symbols and the real engine: the core cells' symbols, one instance of
//! each placed by cktImg, every pin read back where the Schemify symbol has it and every wire end
//! on a pin, a wire or a name; a pinned redraw keeps every device; a parameter-only and a name-only
//! change give ops with no layout. The engine tests run cktImg's `place` from the Python bundle
//! `SCHEMIFY_SPRACK` names and skip without it, as the netlist oracle does. A fixture deck says
//! each device's cell in a `*@ class <dev> s_core_<cell>` line, which the test reads and strips.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per case

const std = @import("std");
const t = std.testing;
const doc = @import("../../../../entity/doc/doc.zig");
const draw = @import("../draw.zig");
const symbols = draw.symbols;
const placement = draw.placement;
const start = draw.start;
const orient = draw.orient;
const P = orient.P;
const Out = std.ArrayList(u8);

/// The core cells of `tests/fixtures/draw/core.sp`.
const cells = [_][]const u8{
    "bsource", "cap",  "cccs",    "ccvs",    "diode",     "ind",    "isource",
    "nmos4",   "npn",  "pmos4",   "pnp",     "res",       "switch", "tline",
    "vccs",    "vcvs", "vsource", "vswitch", "parax_cap",
};
const nets = [_][]const u8{
    "a",  "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "0", "vdd",
    "V1",
};

fn coreSyms(a: std.mem.Allocator) ![]symbols.Symbol {
    const out = try a.alloc(symbols.Symbol, cells.len);
    for (cells, out) |c, *s| {
        var why: Out = .empty;
        var d = try doc.Document.fromText(t.allocator, doc.core_lib.coreFile(c).?, 1, &why);
        defer d.deinit(t.allocator);
        s.* = (try symbols.fromDoc(a, &d, try std.fmt.allocPrint(a, "core:{s}", .{c}))).ok;
    }
    return out;
}

const ENGINE =
    \\import json, sys
    \\sys.path.insert(0, sys.argv[1])
    \\import cktimg
    \\p, r = cktimg.place(open("deck.sp").read(), symbols=json.load(open("symbols.json")),
    \\                    start=json.load(open("start.json")))
    \\json.dump(p, open("out.json", "w"))
    \\json.dump(r, open("r.json", "w"))
;

/// Runs cktImg's `place` on `deck` with each device of `stays` drawn with its own symbol,
/// the kept ones started where `stays` has them, and reads it back over `ns`. Refuses a
/// drawing that breaks a gate, or that moved a kept device.
fn engineDraw(
    a: std.mem.Allocator,
    root: []const u8,
    deck: []const u8,
    stays: []const start.Stay,
    ns: []const []const u8,
) !placement.Drawn {
    const by = start.shift(stays);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var syms: Out = .empty;
    try start.writeSymbols(a, stays, &syms);
    var st: Out = .empty;
    try start.writeStart(a, stays, by, &st);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "symbols.json", .data = syms.items });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "start.json", .data = st.items });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "deck.sp", .data = deck });
    const r = try std.process.run(a, t.io, .{
        .argv = &.{ "python3", "-I", "-c", ENGINE, root },
        .cwd = .{ .dir = tmp.dir },
    });
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("cktimg: {s}\n", .{r.stderr});
        return error.EngineFailed;
    }
    const report = try tmp.dir.readFileAlloc(t.io, "r.json", a, .limited(16 << 20));
    // No gate, and no kept device moved: a let-go start would move what the person placed.
    for ([_][]const u8{ "\"legal\": true", "\"moved\": []" }) |want| {
        if (std.mem.indexOf(u8, report, want) == null) {
            std.debug.print("cktimg's report: {s}\n", .{report[0..@min(report.len, 600)]});
            return error.NotHonoured;
        }
    }
    const text = try tmp.dir.readFileAlloc(t.io, "out.json", a, .limited(16 << 20));
    return switch (try placement.read(a, text, stays, by, ns, &.{})) {
        .ok => |d| d,
        .err => |e| {
            std.debug.print("{s}\n", .{e});
            return error.ReadBack;
        },
    };
}

/// The fixture `name`: its devices with their cells' symbols (its `*@ class` lines), and the
/// deck without those lines.
const Fixture = struct { deck: []const u8, stays: []start.Stay };

fn fixture(a: std.mem.Allocator, name: []const u8, syms: []const symbols.Symbol) !Fixture {
    const path = try std.fmt.allocPrint(a, "tests/fixtures/draw/{s}", .{name});
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
    var deck: Out = .empty;
    var stays: std.ArrayList(start.Stay) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "*@ class ")) {
            try deck.appendSlice(a, line);
            try deck.append(a, '\n');
            continue;
        }
        var w = std.mem.tokenizeScalar(u8, line["*@ class ".len..], ' ');
        const dev = w.next().?;
        try stays.append(a, .{ .dev = dev, .sym = cellSym(syms, w.next().?["s_core_".len..]) });
    }
    return .{ .deck = deck.items, .stays = stays.items };
}

fn cellSym(syms: []const symbols.Symbol, cell: []const u8) *const symbols.Symbol {
    for (cells, syms) |c, *s| if (std.mem.eql(u8, c, cell)) return s;
    std.debug.panic("no core cell {s}", .{cell});
}

/// The stay of the device the engine named `name`.
fn stayOf(stays: []const start.Stay, name: []const u8) *const start.Stay {
    for (stays) |*s| if (std.ascii.eqlIgnoreCase(s.dev, name)) return s;
    std.debug.panic("no device {s}", .{name});
}

fn onSegment(p: P, w: [2]P) bool {
    const x0 = @min(w[0][0], w[1][0]);
    const x1 = @max(w[0][0], w[1][0]);
    const y0 = @min(w[0][1], w[1][1]);
    const y1 = @max(w[0][1], w[1][1]);
    return p[0] >= x0 and p[0] <= x1 and p[1] >= y0 and p[1] <= y1;
}

test "round trip: cktImg places the core cells with our symbols; every wire ends on a pin" {
    const root = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const syms = try coreSyms(a);
    const f = try fixture(a, "core.sp", syms);
    const d = try engineDraw(a, root, f.deck, f.stays, &nets);
    try t.expectEqual(cells.len, d.devs.len);
    // Every pin point of every placed device, as the Schemify symbol puts it.
    var pins: std.ArrayList(P) = .empty;
    for (d.devs) |dev| for (stayOf(f.stays, dev.name).sym.pins) |p| {
        const q = orient.xform(dev.o, p.at);
        try pins.append(a, .{ dev.at[0] + q[0], dev.at[1] + q[1] });
    };
    for (d.wires, 0..) |w, i| for (w) |end| {
        var ok = false;
        for (pins.items) |p| ok = ok or std.mem.eql(i32, &p, &end);
        for (d.marks) |m| ok = ok or std.mem.eql(i32, &m.at, &end);
        for (d.wires, 0..) |o, j| ok = ok or (j != i and onSegment(end, o));
        if (!ok) std.debug.print("wire end ({d},{d}) on nothing\n", .{ end[0], end[1] });
        try t.expect(ok);
    };
}

/// `f`'s deck with `extra` cards before `end` (each with its cell), every device of `first`
/// started where `first` drew it.
fn pinned(
    a: std.mem.Allocator,
    f: Fixture,
    end: []const u8,
    extra: []const u8,
    more: []const start.Stay,
    first: *const placement.Drawn,
) !Fixture {
    var next: Out = .empty;
    const at = std.mem.indexOf(u8, f.deck, end).?;
    try next.appendSlice(a, f.deck[0..at]);
    try next.appendSlice(a, extra);
    try next.appendSlice(a, f.deck[at..]);
    const stays = try std.mem.concat(a, start.Stay, &.{ f.stays, more });
    for (first.devs) |dev| {
        for (stays) |*s| if (std.ascii.eqlIgnoreCase(s.dev, dev.name)) {
            s.at = .{ .p = dev.at, .o = dev.o };
        };
    }
    return .{ .deck = next.items, .stays = stays };
}

fn expectKept(first: *const placement.Drawn, second: *const placement.Drawn) !void {
    for (first.devs) |f| {
        const s = for (second.devs) |s| {
            if (std.mem.eql(u8, s.name, f.name)) break s;
        } else return error.Dropped;
        try t.expectEqual(f.at, s.at);
        try t.expectEqual(f.o, s.o);
    }
}

test "a pinned redraw keeps every device where it was" {
    const root = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const syms = try coreSyms(a);
    const f = try fixture(a, "ota.sp", syms);
    const ota_nets = [_][]const u8{ "inp", "inn", "out", "vdd", "vss", "vb", "n1", "tail" };
    const first = try engineDraw(a, root, f.deck, f.stays, &ota_nets);
    // The same cell plus a compensation capacitor, every first device pinned.
    const cc = [_]start.Stay{.{ .dev = "CC", .sym = cellSym(syms, "cap") }};
    const next = try pinned(a, f, ".ends", "CC out n1 0.2p\n", &cc, &first);
    const second = try engineDraw(a, root, next.deck, next.stays, &ota_nets);
    try t.expectEqual(first.devs.len + 1, second.devs.len);
    try expectKept(&first, &second);
}

test "every core cell pinned: nothing added, then one resistor added" {
    const root = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const syms = try coreSyms(a);
    const f = try fixture(a, "core.sp", syms);
    const first = try engineDraw(a, root, f.deck, f.stays, &nets);
    const r9 = [_]start.Stay{.{ .dev = "R9", .sym = cellSym(syms, "res") }};
    for ([_][]const u8{ "", "R9 a o 2k\n" }, [_][]const start.Stay{ &.{}, &r9 }) |extra, more| {
        const next = try pinned(a, f, ".end", extra, more, &first);
        const second = try engineDraw(a, root, next.deck, next.stays, &nets);
        try expectKept(&first, &second);
    }
}

const ota =
    \\schemify 1 shcomp
    \\
    \\pin IN in -40 0
    \\pin OUT out 40 0
    \\
    \\impl sch schematic
    \\
    \\inst m00001 core:nmos4
    \\  at 100 100 R0
    \\  name M1
    \\  w 1u
    \\inst r00001 core:res
    \\  at 120 0 R0
    \\  name R1
    \\  value 10k
    \\
    \\wire w00001 120 30 120 70
    \\
    \\label n00001 120 -30 R0 vdd
    \\port p00001 80 100 R0 IN
    \\port p00002 120 50 R0 OUT
    \\
;

fn cellLines(a: std.mem.Allocator) !draw.lines.Cell {
    const m1 = (try draw.lines.parse(a, "M1 core:nmos4 d=OUT g=IN s=0 b=0 / w=1u")).ok;
    const r1 = (try draw.lines.parse(a, "R1 core:res p=vdd n=OUT / value=10k")).ok;
    return .{
        .ports = &.{ .{ "IN", "in" }, .{ "OUT", "out" } },
        .lines = try a.dupe(draw.lines.Line, &.{ m1, r1 }),
    };
}

/// Applies op text to `d` (a commit), failing on any op error.
fn applyOps(a: std.mem.Allocator, d: *doc.Document, text: []const u8) !void {
    const ops = (try doc.optext.opsFromText(a, text, .shcomp)).ok;
    var rng: @import("../../../../entity/format/format.zig").IdRng = .init(7);
    const r = try doc.edit.apply(d, t.allocator, a, ops, .{}, &rng);
    if (r == .rejected) {
        for (r.rejected) |e| std.debug.print("op {d}: {s}\n", .{ e.op, @tagName(e.code) });
        return error.Rejected;
    }
}

test "parameter-only and name-only changes give ops and run no layout" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: Out = .empty;
    var d = try doc.Document.fromText(t.allocator, ota, 1, &why);
    defer d.deinit(t.allocator);
    const before = try cellLines(a);
    const sh = try draw.sheet.fromDoc(a, &d);
    const p = (try draw.lines.apply(a, &before, &.{
        .set = &.{"M1 core:nmos4 d=OUT g=IN s=0 b=0 / w=2u l=0.5u"},
        .rename = &.{ "R1=RL", "vdd=VPWR" },
    })).ok;
    const k = draw.lines.classify(&before, &p);
    try t.expect(k.eql(.initMany(&.{ .params, .names })));
    var out: Out = .empty;
    try t.expectEqual(@as(?[]const u8, null), try draw.diff.quickOps(
        a,
        &sh,
        &before,
        &p,
        &out,
        true,
    ));
    try t.expectEqualStrings(
        \\set_attr inst m00001 w 2u
        \\set_attr inst m00001 l 0.5u
        \\set_attr inst r00001 name RL
        \\set_field label n00001 4 VPWR
        \\
    , out.items);
    try applyOps(a, &d, out.items);
    const after = try draw.sheet.fromDoc(a, &d);
    try t.expectEqualStrings("RL", after.insts[1].name);
    try t.expectEqualStrings("VPWR", after.marks[0].text);
    try t.expectEqual(sh.insts[0].at, after.insts[0].at); // nothing moved
}

test "the topology diff applies: a moved, an added and a removed device" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: Out = .empty;
    var d = try doc.Document.fromText(t.allocator, ota, 1, &why);
    defer d.deinit(t.allocator);
    const sh = try draw.sheet.fromDoc(a, &d);
    const drawn: placement.Drawn = .{
        .devs = &.{
            .{ .name = "m1", .at = .{ 100, 100 }, .o = 0 },
            .{ .name = "c1", .at = .{ 200, 100 }, .o = 1 },
        },
        .wires = &.{.{ .{ 120, 30 }, .{ 120, 70 } }},
        .marks = &.{.{ .at = .{ 80, 100 }, .o = 0, .net = "IN", .port = true }},
    };
    const owners = [_]draw.diff.Owner{
        .{ .kept = 0 },
        .{ .added = .{ .cellref = "core:cap", .name = "C1", .params = &.{.{ "value", "1p" }} } },
    };
    var out: Out = .empty;
    const s = try draw.diff.ops(a, &sh, &drawn, &owners, &out);
    try t.expectEqual(draw.diff.Summary{ .added = 1, .removed = 1, .names_out = 2 }, s);
    try applyOps(a, &d, out.items);
    const after = try draw.sheet.fromDoc(a, &d);
    try t.expectEqual(@as(usize, 2), after.insts.len);
    try t.expectEqualStrings("m00001", after.insts[0].id); // kept: same id, no op
    try t.expectEqualStrings("w00001", after.wires[0].id);
}
