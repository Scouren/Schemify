//! Technology maps: derived `tech:` cells, why an unresolved one does not resolve, `reloadManifest`
//! keeps open documents.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;
const Project = doc.project.Project;

const NMOS4 =
    \\schemify 1 shprim
    \\  prefix M
    \\
    \\pin d inout 20 -30
    \\pin g in -20 0
    \\pin s inout 20 30
    \\pin b in 20 0
    \\
    \\param model nmos
    \\  kind string
    \\param w 1u
    \\param l 0.18u
    \\param m 1
    \\
    \\impl spice spice
    \\
    \\line -20 0 -10 0
    \\
;
const NFET =
    \\schemify 1 shprim
    \\  prefix X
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
const MAP =
    \\schemify 1 techmap
    \\  pdk fake130
    \\
    \\class nmos core
    \\  cell pdk:nfet
    \\  param W w/1u
    \\  param L l/1u
    \\  param mult m
    \\class nmos lvt
    \\  cell pdk:nfet_lvt
    \\
;
const MANIFEST = "schemify 1 project\nlib pdk path pdk\nlib tech map maps/fake.map\n";

fn idx(p: *Project, name: []const u8, path: []const u8, bytes: []const u8) !void {
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(gpa, name, name, &.{.{ .path = path, .bytes = bytes }}, &pd);
}

fn indexAll(p: *Project, map: []const u8) !void {
    try idx(p, "core", "nmos4.shprim", NMOS4);
    if (p.libs.find("pdk") != null) try idx(p, "pdk", "nfet.shprim", NFET);
    if (p.libs.find("tech") != null) try idx(p, "tech", "tech.map", map);
}

fn indexed(manifest: []const u8, map: []const u8) !Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try Project.init(gpa, manifest, null, 1, &diags);
    errdefer p.deinit(gpa);
    try indexAll(&p, map);
    return p;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "tech cells derive from the map" {
    var p = try indexed(MANIFEST, MAP);
    defer p.deinit(gpa);
    try std.testing.expectEqualStrings("maps/fake.map", p.libs.rows.items(.source)[2].map);
    const tech = p.libs.find("tech").?;
    const row = try p.resolveTech("nmos", "core");
    try std.testing.expectEqual(tech, p.cells.rows.items(.lib)[row]);
    const d = p.interface(row).?;
    for (
        [_][]const u8{ "D", "G", "S", "B" },
        d.pins.items(.name),
    ) |w, n| try std.testing.expectEqualStrings(w, d.strings.get(n));
    try std.testing.expectEqual(20_000, d.pins.items(.x)[0]);
    try std.testing.expectEqual(-30_000, d.pins.items(.y)[0]);
    try std.testing.expectEqual(-20_000, d.pins.items(.x)[1]);
    const text = try d.canonical(gpa);
    defer gpa.free(text);
    try std.testing.expect(contains(text, "param W w/1u\n  computed w/1u\n"));
    try std.testing.expect(contains(text, "param mult m\n  computed m\n"));
    try std.testing.expect(contains(text, "param nf 1\n"));
    for ([_][]const u8{
        "param w 1u",
        "param l 0.18u",
        "param m 1",
        "param flavor core",
    }) |c| try std.testing.expect(contains(text, c));
    try std.testing.expect(contains(text, "format spice \"X{name}"));
    try std.testing.expectEqual(1, d.tableLen(.graphics));
    try std.testing.expectEqual(row, try p.resolveIn(row, "tech:nmos"));
    const pdk = p.techSource(row).?;
    try std.testing.expectEqual(p.libs.find("pdk").?, p.cells.rows.items(.lib)[pdk]);
    try std.testing.expectEqualStrings("nfet", p.strings.get(p.cells.rows.items(.stem)[pdk]));
    try std.testing.expectEqual(null, p.techSource(pdk));
}

test "unresolved tech cells explain why" {
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    var none = try indexed("schemify 1 project\nlib pdk path pdk\n", MAP);
    defer none.deinit(gpa);
    try std.testing.expectError(error.E001, none.resolveTech("nmos", "core"));
    try std.testing.expect(std.mem.startsWith(
        u8,
        try none.explainTech(ar, "nmos", "core"),
        "no technology selected",
    ));
    var p = try indexed(MANIFEST, MAP);
    defer p.deinit(gpa);
    try std.testing.expectError(error.E001, p.resolveTech("nmos", "hvt"));
    try std.testing.expectEqualStrings(
        "fake130 has no hvt nmos",
        try p.explainTech(ar, "nmos", "hvt"),
    );
    try std.testing.expectError(error.E001, p.resolveTech("nmos", "lvt"));
    try std.testing.expect(contains(
        try p.explainTech(ar, "nmos", "lvt"),
        "`pdk:nfet_lvt` not found",
    ));
    try std.testing.expectError(error.E001, p.resolveTech("pmos", "core"));
    try std.testing.expectEqualStrings(
        "fake130 has no core pmos",
        try p.explainTech(ar, "pmos", "core"),
    );
    try std.testing.expect(contains(
        try p.explainTech(ar, "bjt", "core"),
        "not a technology class",
    ));
    const cases = [_][2][]const u8{
        .{ "schemify 1 techmap\nclass nmos core\n", "does not load" },
        .{
            "schemify 1 techmap\nclass nmos core\n  cell pdk:nfet\n  param nf 2*nf\n",
            "is a class param",
        },
        .{
            "schemify 1 techmap\nclass nmos core\n  cell pdk:nfet\n  param Z w\n",
            "not a param of pdk:nfet",
        },
    };
    for (cases) |c| {
        var q = try indexed(MANIFEST, c[0]);
        defer q.deinit(gpa);
        try std.testing.expect(contains(try q.explainTech(ar, "nmos", "core"), c[1]));
    }
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    for ([_][]const u8{
        "schemify 1 project\nlib tech path x\n",
        "schemify 1 project\nlib pdk map x.map\n",
    }) |bad| {
        diags.clearRetainingCapacity();
        try std.testing.expectError(error.Invalid, Project.init(gpa, bad, null, 0, &diags));
    }
}

test "reload manifest keeps open documents" {
    var p = try indexed("schemify 1 project\nlib pdk path pdk\n", MAP);
    defer p.deinit(gpa);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const o = try p.open(gpa, "pdk", "nfet.shprim", NFET, null, &diags);
    gpa.free(o.diags);
    const h = o.handle;
    try std.testing.expectError(error.E001, p.resolveTech("nmos", "core"));
    try p.reloadManifest(gpa, MANIFEST, null, &diags);
    try std.testing.expectEqual(0, p.cells.rows.len);
    try indexAll(&p, MAP);
    _ = try p.resolveTech("nmos", "core");
    try std.testing.expect(p.doc(h) != null);
    const row = try p.resolve(h, "pdk:nfet");
    try std.testing.expect(p.openHandle(row).?.eql(h));
    try std.testing.expectError(
        error.LibraryInUse,
        p.reloadManifest(gpa, "schemify 1 project\n", null, &diags),
    );
    _ = try p.resolveTech("nmos", "core");
    diags.clearRetainingCapacity();
    try std.testing.expectError(
        error.Invalid,
        p.reloadManifest(gpa, "schemify 1 lock\n", null, &diags),
    );
}

fn unindexed() !Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    return Project.init(gpa, MANIFEST, null, 1, &diags);
}

const SELF_MAP = "schemify 1 techmap\n  pdk fake130\n\nclass nmos core\n  cell core:nmos4\n";

test "a tech cell says why when its core or PDK symbol is missing or unreadable" {
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    // No core symbol indexed.
    var no_core = try unindexed();
    defer no_core.deinit(gpa);
    try idx(&no_core, "pdk", "nfet.shprim", NFET);
    try idx(&no_core, "tech", "tech.map", MAP);
    try std.testing.expectError(error.E001, no_core.resolveTech("nmos", "core"));
    try std.testing.expectEqualStrings(
        "core:nmos4 is not indexed",
        try no_core.explainTech(ar, "nmos", "core"),
    );
    // The PDK cell is indexed but its symbol does not parse: no interface.
    var broken = try unindexed();
    defer broken.deinit(gpa);
    try idx(&broken, "core", "nmos4.shprim", NMOS4);
    try idx(&broken, "pdk", "nfet.shprim", "schemify 1 shprim\n\npin D sideways 0 0\n");
    try idx(&broken, "tech", "tech.map", MAP);
    try std.testing.expectError(error.E001, broken.resolveTech("nmos", "core"));
    try std.testing.expectEqualStrings(
        "`pdk:nfet` has no readable symbol",
        try broken.explainTech(ar, "nmos", "core"),
    );
}

test "a map row whose PDK cell is the core symbol itself derives from one interface" {
    var p = try indexed(MANIFEST, SELF_MAP);
    defer p.deinit(gpa);
    const row = try p.resolveTech("nmos", "core");
    const d = p.interface(row).?;
    try std.testing.expectEqual(4, d.pins.len);
    for ([_][]const u8{ "d", "g", "s", "b" }, d.pins.items(.name)) |w, n| {
        try std.testing.expectEqualStrings(w, d.strings.get(n));
    }
    const text = try d.canonical(gpa);
    defer gpa.free(text);
    try std.testing.expect(contains(text, "param flavor core"));
    try std.testing.expect(contains(text, "param w 1u"));
}
