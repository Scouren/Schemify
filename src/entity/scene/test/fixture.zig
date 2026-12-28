//! The scene fixture projects (tests/fixtures/scene, PROVENANCE): loaded as the oracle loads them
//! (core, the project library, `dev`), opened in the same order, symbols refreshed as the editor
//! does; and the text dump the goldens are compared in.
// tidy: allow-file(missing-assertion) test fixture loading and dumps: the goldens are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) built once per test
// tidy: allow-file(print-in-loop) a failing golden prints its first difference once

const std = @import("std");
const doc = @import("../../doc/doc.zig");
const format = @import("../../format/format.zig");
const scene = @import("../scene.zig");

const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Allocator = std.mem.Allocator;

/// One fixture: its directory, its project and dev files, and the scenes the oracle drew
/// (library, path, symbol view?) in order.
pub const Fixture = struct {
    name: []const u8,
    top: []const []const u8,
    dev: []const []const u8 = &.{},
    scenes: []const struct { []const u8, []const u8, bool },
};

const INV_DEV = [_][]const u8{ "nmos.shprim", "pmos.shprim" };
const OTA_TOP = [_][]const u8{
    "ac.shbench", "inv.shcomp", "mc.shbench", "ota.shcomp", "top.shcomp", "tran.shbench",
};
const OTA_DEV = [_][]const u8{
    "nfet_01v8.shprim", "nmos.shprim", "pfet_01v8.shprim", "pmos.shprim",
};

pub const FIXTURES = [_]Fixture{
    .{ .name = "inv", .top = &.{ "inv.shcomp", "top.shcomp" }, .dev = &INV_DEV, .scenes = &.{
        .{ "", "top.shcomp", false }, .{ "", "inv.shcomp", false },
        .{ "", "inv.shcomp", true },  .{ "dev", "pmos.shprim", true },
    } },
    .{ .name = "ota5t", .top = &OTA_TOP, .dev = &OTA_DEV, .scenes = &.{
        .{ "", "top.shcomp", false }, .{ "", "ota.shcomp", false },
        .{ "", "inv.shcomp", false }, .{ "", "ac.shbench", false },
        .{ "", "mc.shbench", false }, .{ "", "tran.shbench", false },
        .{ "", "ota.shcomp", true },  .{ "dev", "nfet_01v8.shprim", true },
    } },
    .{ .name = "rc", .top = &.{ "cap.shprim", "res.shprim", "tb.shbench" }, .scenes = &.{
        .{ "", "tb.shbench", false }, .{ "", "res.shprim", true }, .{ "", "cap.shprim", true },
    } },
    .{ .name = "symbols", .top = &.{"sheet.shcomp"}, .scenes = &.{.{ "", "sheet.shcomp", false }} },
    .{ .name = "mix", .top = &.{ "res.shprim", "top.shcomp" }, .scenes = &.{
        .{ "", "top.shcomp", false }, .{ "", "res.shprim", true },
    } },
};

const ROOT = "tests/fixtures/scene/";

/// A loaded fixture project and the bytes it read.
pub const Loaded = struct {
    p: Project,
    arena: std.heap.ArenaAllocator,
    opened: std.ArrayList(struct { []const u8, []const u8, DocHandle }) = .empty,

    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        l.p.deinit(gpa);
        l.opened.deinit(gpa);
        l.arena.deinit();
    }

    /// Opens `lib:path` once (later calls return the same handle).
    pub fn open(
        l: *Loaded,
        gpa: Allocator,
        fx: *const Fixture,
        lib: []const u8,
        path: []const u8,
    ) !DocHandle {
        for (l.opened.items) |o| {
            if (std.mem.eql(u8, o[0], lib) and std.mem.eql(u8, o[1], path)) return o[2];
        }
        const a = l.arena.allocator();
        const full = if (lib.len == 0)
            try std.fmt.allocPrint(a, ROOT ++ "{s}/{s}", .{ fx.name, path })
        else
            try std.fmt.allocPrint(a, ROOT ++ "{s}/{s}/{s}", .{ fx.name, lib, path });
        const bytes = try read(a, full);
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        const o = try l.p.open(gpa, lib, path, bytes, null, &diags);
        gpa.free(o.diags);
        try l.opened.append(gpa, .{ lib, path, o.handle });
        return o.handle;
    }
};

/// Loads fixture `fx`: core, the project library, `dev`.
pub fn load(gpa: Allocator, fx: *const Fixture) !Loaded {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, ROOT ++ "{s}/schemify.project", .{fx.name});
    const manifest = try read(a, path);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try Project.init(gpa, manifest, null, 1, &diags);
    errdefer p.deinit(gpa);
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    var core: std.ArrayList(doc.index.File) = .empty;
    for (doc.core_lib.coreLibrary()) |f| try core.append(a, .{ .path = f.name, .bytes = f.bytes });
    _ = try p.indexLibrary(gpa, "core", "builtin:core", core.items, &pd);
    try index(gpa, a, &p, fx, "", &pd);
    if (fx.dev.len > 0) try index(gpa, a, &p, fx, "dev", &pd);
    if (pd.items.len != 0) return error.IndexDiags;
    return .{ .p = p, .arena = arena };
}

fn index(
    gpa: Allocator,
    a: Allocator,
    p: *Project,
    fx: *const Fixture,
    lib: []const u8,
    pd: *std.ArrayList(doc.index.PathDiag),
) !void {
    const names = if (lib.len == 0) fx.top else fx.dev;
    var files: std.ArrayList(doc.index.File) = .empty;
    for (names) |n| {
        const full = if (lib.len == 0)
            try std.fmt.allocPrint(a, ROOT ++ "{s}/{s}", .{ fx.name, n })
        else
            try std.fmt.allocPrint(a, ROOT ++ "{s}/{s}/{s}", .{ fx.name, lib, n });
        try files.append(a, .{ .path = n, .bytes = try read(a, full) });
    }
    _ = try p.indexLibrary(gpa, lib, lib, files.items, pd);
}

/// Refreshes `syms` for every cell document `h` instantiates, as the editor does (epoch 0).
pub fn refreshSymbols(gpa: Allocator, p: *const Project, h: DocHandle, syms: *scene.Symbols) !void {
    const d = p.doc(h).?;
    var cells: std.ArrayList(doc.Sym) = .empty;
    defer cells.deinit(gpa);
    try cells.appendSlice(gpa, d.instances.items(.cell));
    std.mem.sort(doc.Sym, cells.items, {}, symLess);
    for (cells.items, 0..) |c, i| {
        if (i > 0 and cells.items[i - 1] == c) continue;
        const row = p.resolve(h, d.strings.get(c)) catch continue;
        const iface = p.interface(row) orelse continue;
        try syms.refresh(gpa, row, p.openHandle(row), 0, iface);
    }
}

fn symLess(_: void, a: doc.Sym, b: doc.Sym) bool {
    return @backingInt(a) < @backingInt(b);
}

pub fn read(a: Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(64 << 20));
}

/// The oracle's text dump of `sc` (scene-oracle `dump`).
pub fn dump(sc: *const scene.Scene, w: *std.Io.Writer) !void {
    const p = &sc.prims;
    const e = sc.extent;
    try w.print("extent {d} {d} {d} {d}\n", .{ e[0], e[1], e[2], e[3] });
    inline for (.{ "lines", "rects" }, .{ "line", "rect" }, 0..) |f, name, k| {
        const t = @field(p, f).slice();
        for (0..t.len) |i| {
            try w.print(name ++ " {d} {d} {d} {d}", .{
                t.items(.x0)[i], t.items(.y0)[i], t.items(.x1)[i], t.items(.y1)[i],
            });
            const st = @backingInt(t.items(.style)[i]);
            try w.print(" {d} {d} {d}\n", .{ t.items(.layer)[i], st, owner(sc.owner[k].items[i]) });
        }
    }
    const a = p.arcs.slice();
    for (0..a.len) |i| {
        try w.print("arc {d} {d} {d} {d} {d}", .{
            a.items(.cx)[i],    a.items(.cy)[i],    a.items(.r)[i],
            a.items(.start)[i], a.items(.sweep)[i],
        });
        const st = @backingInt(a.items(.style)[i]);
        try w.print(" {d} {d} {d}\n", .{ a.items(.layer)[i], st, owner(sc.owner[2].items[i]) });
    }
    inline for (.{ "polylines", "polygons" }, .{ "polyline", "polygon" }, .{ 3, 4 }) |f, name, k| {
        const t = &@field(p, f);
        const ch = t.chains.slice();
        for (0..ch.len) |i| {
            const c = @import("../../canvas/canvas.zig").chain(ch.items(.end), i);
            try w.print(name ++ " {d} {d} {d} {d}", .{
                ch.items(.layer)[i],
                @backingInt(ch.items(.style)[i]),
                owner(sc.owner[k].items[i]),
                c.end - c.start,
            });
            for (c.start..c.end) |j| try w.print(" {d} {d}", .{
                t.points.items(.x)[j],
                t.points.items(.y)[j],
            });
            try w.writeByte('\n');
        }
    }
    try dumpTail(sc, w);
    try w.writeAll("end\n");
}

fn dumpTail(sc: *const scene.Scene, w: *std.Io.Writer) !void {
    const p = &sc.prims;
    const tx = p.texts.labels.slice();
    for (0..tx.len) |i| {
        const c = @import("../../canvas/canvas.zig").chain(tx.items(.end), i);
        const s = p.texts.text.items[c.start..c.end];
        try w.print("text {d} {d} {d} {d} {d} {d} {d} {s}\n", .{
            tx.items(.x)[i],
            tx.items(.y)[i],
            tx.items(.size)[i],
            tx.items(.layer)[i],
            tx.items(.rot)[i],
            owner(sc.owner[5].items[i]),
            s.len,
            s,
        });
    }
    const o = sc.objs.rows.slice();
    for (0..o.len) |i| {
        const k = o.items(.key)[i];
        const g = o.items(.geom)[i];
        try w.print("obj {s} {d} {d} {d} {d} {d} {d}\n", .{
            tableName(k.table()),
            k.key(),
            g[0],
            g[1],
            g[2],
            g[3],
            @intFromBool(o.items(.seg)[i]),
        });
    }
    const cn = sc.conn.slice();
    for (0..cn.len) |i| try w.print("conn {d} {d} {d}\n", .{
        cn.items(.p)[i][0],
        cn.items(.p)[i][1],
        owner(cn.items(.owner)[i]),
    });
}

fn owner(o: u32) i64 {
    return o;
}

/// Rust's `{:?}` of a `TableId`: the variant name in UpperCamelCase.
fn tableName(t: doc.TableId) []const u8 {
    return switch (t) {
        .pins => "Pins",
        .graphics => "Graphics",
        .instances => "Instances",
        .wires => "Wires",
        .labels => "Labels",
        .ports => "Ports",
        .noconns => "Noconns",
        .texts => "Texts",
        .shapes => "Shapes",
        else => "Other",
    };
}
