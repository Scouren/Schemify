//! Goldens (tests/fixtures/doc, see PROVENANCE) for behaviour no Rust test pins: op text bytes, a
//! scripted session's journal writes (placeholder base, settle, save, extend), the DocDiff rows and
//! ops of scripted OTA edits, derived tech cells, the core cells' bytes and canonical hashes, and
//! the undo depth each byte budget keeps.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;
const Project = doc.project.Project;
const Allocator = std.mem.Allocator;

fn golden(name: []const u8) ![]u8 {
    var buf: [128]u8 = undefined;
    return common.readFixture(try std.fmt.bufPrint(&buf, "doc/{s}", .{name}));
}

fn opsOf(ar: Allocator, t: []const u8, k: format.FileKind) ![]doc.Op {
    return (try doc.optext.opsFromText(ar, t, k)).ok;
}

test "op text bytes match the golden" {
    const want = try golden("ops_text.golden");
    defer gpa.free(want);
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    var out: std.ArrayList(u8) = .empty;
    try doc.optext.opsToText(a.allocator(), try doc.optext.sampleOps(a.allocator()), &out);
    try std.testing.expectEqualStrings(want, out.items);
}

fn take(p: *Project, h: doc.open.DocHandle, out: *std.ArrayList(u8), ar: Allocator) !void {
    const w = (try p.takeJournal(gpa, h)) orelse return;
    defer gpa.free(w.text);
    try out.print(ar, "== {s}\n", .{if (w.rewrite) "rewrite" else "append"});
    try out.appendSlice(ar, w.text);
}

test "a scripted session writes the recorded journal" {
    const want = try golden("journal_session.golden");
    defer gpa.free(want);
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    const ar = f.ar();
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "a", "b", "c" }) |v| {
        _ = try f.run(try common.tx(
            ar,
            try opsOf(ar, try std.fmt.allocPrint(ar, "insert var {s} 1\n", .{v}), .shcomp),
        ));
        try take(&f.p, f.h, &out, ar);
    }
    _ = try f.run(.undo);
    try take(&f.p, f.h, &out, ar);
    const bytes = (try f.p.save(gpa, f.h)).?;
    defer gpa.free(bytes);
    try f.p.saved(gpa, f.h, bytes);
    try take(&f.p, f.h, &out, ar);
    const seq = (try f.run(try common.tx(
        ar,
        try opsOf(ar, "insert var d 2\n", .shcomp),
    ))).committed;
    _ = try f.run(.{ .extend = .{
        .seq = seq,
        .ops = try opsOf(ar, "insert var e 3\n", .shcomp),
    } });
    try take(&f.p, f.h, &out, ar);
    try f.p.settleJournal(gpa, f.h);
    try take(&f.p, f.h, &out, ar);
    try std.testing.expectEqualStrings(want, out.items);
}

fn esc(ar: Allocator, s: []const u8) ![]const u8 {
    const a = try std.mem.replaceOwned(u8, ar, s, "\\", "\\\\");
    return std.mem.replaceOwned(u8, ar, a, "\n", "\\n");
}

fn title(ar: Allocator, comptime E: type, v: E) ![]const u8 {
    const n = try ar.dupe(u8, @tagName(v));
    n[0] = std.ascii.toUpper(n[0]);
    return n;
}

test "scripted OTA edits give the recorded DocDiff rows and ops" {
    const want = try golden("docdiff_ota.golden");
    defer gpa.free(want);
    const ota = try common.fixture("ota5t.shcomp");
    defer gpa.free(ota);
    var f = try common.Fixture.open(ota, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    var old = try f.d().clone(gpa, f.p.origins.take());
    defer old.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    const edits =
        \\set_field wire 0d2k1m 3 999
        \\set_attr inst 0gsrp0 at -70 -300 R0
        \\set_attr inst 4szjc8 W 8
        \\set_field label 2ma7xe 4 vfoo
        \\reorder poly 0 0
        \\
    ;
    const extra =
        \\insert prose 0p0000
        \\  | line one
        \\  | line two
        \\insert wire 5ddddd 0 0 50 0
        \\delete inst 9vdm2q
        \\
    ;
    for ([_][]const u8{ edits, extra }) |e| {
        const r = try f.run(try common.tx(ar, try opsOf(ar, e, .shcomp)));
        try out.print(ar, "# outcome Committed {{ seq: {d} }}\n", .{r.committed});
    }
    var d = try doc.docdiff.DocDiff.of(gpa, &old, f.d());
    defer d.deinit(gpa);
    for (0..d.len()) |i| {
        try out.print(ar, "{s} {s} {s} {d} {d} {d} {d} {d} {d}\n", .{
            try title(
                ar,
                doc.docdiff.ObjChange,
                d.change[i],
            ),
            try title(ar, format.RecordKind, d.kind[i]),
            d.key[i],
            d.row[i][0],
            d.row[i][1],
            d.from[i][0],
            d.from[i][1],
            d.to[i][0],
            d.to[i][1],
        });
        for (d.props(i)) |p| try out.print(
            ar,
            "  {s}|{s}|{s}\n",
            .{ try esc(ar, p.name), try esc(ar, p.old), try esc(ar, p.new) },
        );
    }
    try out.appendSlice(ar, "== ops\n");
    const pick = try ar.alloc(bool, d.len());
    @memset(pick, true);
    try doc.optext.opsToText(ar, try d.ops(ar, pick), &out);
    try std.testing.expectEqualStrings(want, out.items);
}

test "derived tech cells match the golden" {
    const want = try golden("tech_cells.golden");
    defer gpa.free(want);
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    const nfet =
        \\schemify 1 shprim
        \\  prefix X
        \\  doc nfet
        \\
        \\pin D inout 0 -40
        \\pin G in -40 0
        \\pin S inout 0 40
        \\pin B in 0 0
        \\
        \\param W 1
        \\param L 0.15
        \\param nf 1
        \\param mult 1
        \\
        \\impl spice spice
        \\  format spice "X{name} {D} {G} {S} {B} nfet L={L} W={W} nf={nf} m={mult}"
        \\
    ;
    const pfet = try std.mem.replaceOwned(u8, ar, nfet, "nfet", "pfet");
    const map =
        \\schemify 1 techmap
        \\  pdk sky130
        \\  vdd 1.8
        \\
        \\class nmos core
        \\  cell pdk:nfet
        \\  param W w/1u
        \\  param L l/1u
        \\  param mult m
        \\class pmos core
        \\  cell pdk:pfet
        \\  param W w/1u
        \\  param L l/1u
        \\
    ;
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try Project.init(
        gpa,
        "schemify 1 project\nlib pdk path pdk\nlib tech map maps/s.map\n",
        null,
        1,
        &diags,
    );
    defer p.deinit(gpa);
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(
        gpa,
        "core",
        "<builtin>",
        &.{
            .{ .path = "nmos4.shprim", .bytes = doc.core_lib.coreFile("nmos4").? },
            .{ .path = "pmos4.shprim", .bytes = doc.core_lib.coreFile("pmos4").? },
        },
        &pd,
    );
    _ = try p.indexLibrary(
        gpa,
        "pdk",
        "pdk",
        &.{ .{ .path = "nfet.shprim", .bytes = nfet }, .{ .path = "pfet.shprim", .bytes = pfet } },
        &pd,
    );
    _ = try p.indexLibrary(gpa, "tech", "maps/s.map", &.{.{ .path = "s.map", .bytes = map }}, &pd);
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "nmos", "pmos" }) |class| {
        const row = try p.resolveTech(class, "core");
        try out.print(ar, "== tech:{s} core\n", .{class});
        const c = try p.interface(row).?.canonical(gpa);
        defer gpa.free(c);
        try out.appendSlice(ar, c);
    }
    try std.testing.expectEqualStrings(want, out.items);
}

test "core cells keep their bytes and canonical form" {
    const want = try golden("core_cells.golden");
    defer gpa.free(want);
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    var out: std.ArrayList(u8) = .empty;
    var why: std.ArrayList(u8) = .empty;
    for (doc.core_lib.coreLibrary()) |f| {
        var d = try doc.Document.fromText(gpa, f.bytes, 1, &why);
        defer d.deinit(gpa);
        const c = try d.canonical(gpa);
        defer gpa.free(c);
        try out.print(
            ar,
            "{s} {s} {s}\n",
            .{
                f.name,
                &doc.index.hex(doc.index.sha256(f.bytes)),
                &doc.index.hex(doc.index.sha256(c)),
            },
        );
    }
    try std.testing.expectEqualStrings(want, out.items);
}

fn depth(scenario: []const u8, budget: usize) !usize {
    var f = try common.Fixture.open(
        "schemify 1 shbench\n  doc x\n\nwire 0d2k1m 0 0 10 0\n",
        "b.shbench",
    );
    defer f.deinit();
    try std.testing.expect(f.p.setUndoBudget(gpa, f.h, budget));
    for (0..40) |i| {
        _ = f.arena.reset(.retain_capacity);
        const ar = f.ar();
        var t: std.ArrayList(u8) = .empty;
        if (std.mem.eql(u8, scenario, "set_field")) {
            try t.print(ar, "set_field wire 0d2k1m 3 {d}\n", .{10 + (i % 2) * 10});
        } else if (std.mem.eql(u8, scenario, "insert100")) {
            for (0..100) |k| try t.print(ar, "insert var v{d}_{d} {d}\n", .{ i, k, k });
        } else try t.print(ar, "put schemify 0\n  doc \"header {d}\"\n", .{i});
        try std.testing.expect(try f.run(try common.tx(
            ar,
            try opsOf(ar, t.items, .shbench),
        )) == .committed);
    }
    return f.p.historyLen(f.h)[0];
}

test "undo byte budgets keep their depths" {
    const want = try golden("undo_depth.golden");
    defer gpa.free(want);
    var it = std.mem.tokenizeScalar(u8, want, '\n');
    while (it.next()) |line| {
        var w = std.mem.tokenizeScalar(u8, line, ' ');
        const s = w.next().?;
        const budget = try std.fmt.parseInt(usize, w.next().?, 10);
        const d = try std.fmt.parseInt(usize, w.next().?, 10);
        try std.testing.expectEqual(d, try depth(s, budget));
    }
}
