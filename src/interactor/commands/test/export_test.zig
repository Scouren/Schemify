//! Descend and the image exports through the editor's frame spine on a real directory
//! (`files_test.zig` has the fixture and the synchronous writer): the `descend` rules (one
//! instance, resolve errors, primitives), a child that is not open read by the pump, the
//! SVG/EPS/PDF files written to their place (`.schemify/export/<cell>.<ext>`), the
//! hierarchical PDF's page per cell, the PNG request sizes and refusals, the project archive and
//! the native refusal of Import project. The writers' bytes are `exports`' goldens.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const files_test = @import("files_test.zig");
const frame = @import("../frame.zig");
const queue = @import("../queue.zig");
const shell = @import("../shell.zig");
const dispatch = @import("../dispatch.zig");
const text_tab = @import("../text_tab.zig");
const Fix = files_test.Fix;
const SEED = files_test.SEED;
const gpa = t.allocator;

const TOP = "schemify 1 shcomp\n  doc top\n\nimpl sch schematic\n\n" ++
    "inst x00001 ./a\n  at 0 0 R0\n  name x1\n";
const KIDS = "schemify 1 shcomp\n  doc kids\n\nimpl sch schematic\n\n" ++
    "inst x00001 ./a\n  at 0 0 R0\n  name x1\n\n" ++
    "inst x00002 ./b\n  at 40 0 R0\n  name x2\n\n" ++
    "inst x00003 ./p\n  at 80 0 R0\n  name x3\n";
const PRIM = "schemify 1 shprim\n  prefix R\n\npin a inout 0 0\npin b inout 0 20\n\n" ++
    "impl spice spice\n  format spice \"R{name} {a} {b} 1k\"\n";
const BODY = "schemify 1 shcomp\n  doc b\n\nimpl sch schematic\n\nwire x00009 0 0 40 0\n";

fn index(f: *Fix, names: []const []const u8, bytes: []const []const u8) !void {
    var list: std.ArrayList(doc.index.File) = .empty;
    defer list.deinit(gpa);
    for (names, bytes) |n, b| {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = n, .data = b });
        try list.append(gpa, .{ .path = n, .bytes = b });
    }
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try f.e.project.indexLibrary(gpa, "", f.root, list.items, &pd);
    if (pd.items.len != 0) {
        const d = pd.items[0];
        std.debug.print("index {s}: {s} {s}\n", .{ d.path, d.diag.code.asStr(), d.diag.detail });
    }
    try t.expectEqual(@as(usize, 0), pd.items.len);
}

fn rowNamed(f: *const Fix, stem: []const u8) u32 {
    const p = &f.e.project;
    for (p.cells.rows.items(.stem), 0..) |s, r| {
        if (std.mem.eql(u8, p.strings.get(s), stem)) return @intCast(r);
    }
    unreachable;
}

/// A project of `a` (open), `b` (a wire), `p` (a primitive) and `top`/`kids` over them, with
/// `which` shown and its first instance selected.
fn open(f: *Fix, which: []const u8) !void {
    try f.init(null);
    const names = [_][]const u8{ "a.shcomp", "b.shcomp", "p.shprim", "top.shcomp", "kids.shcomp" };
    try index(f, &names, &.{ SEED, BODY, PRIM, TOP, KIDS });
    const node = try std.fmt.allocPrint(gpa, "explorer.row.{d}", .{rowNamed(f, which)});
    defer gpa.free(node);
    const r: dispatch.Request = .{ .command = "file.open", .node = node };
    _ = try frame.step(&f.e, .{ .routed = &.{r} }, 1);
    try f.settle();
    try t.expectEqual(@as(usize, 2), f.e.session.tabs.tabs.items.len);
}

fn select(f: *Fix, name: []const u8) !void {
    const h, _ = f.e.active().?;
    try shell.selectNamed(&f.e, h, "name", name);
    _ = try frame.step(&f.e, .{}, 3);
}

fn depth(f: *const Fix) usize {
    const tabs = &f.e.session.tabs;
    return tabs.tabs.items[tabs.active].depth;
}

test "descend pushes the child as a level and pop returns" {
    var f: Fix = undefined;
    try open(&f, "top");
    defer f.deinit();
    try select(&f, "x1");
    try f.run("edit.push_schematic", "");
    try t.expectEqual(@as(usize, 2), depth(&f));
    const h, _ = f.e.active().?;
    try t.expectEqualStrings("a.shcomp", f.e.session.docs.name(h));
    try f.run("edit.pop", "");
    try t.expectEqual(@as(usize, 1), depth(&f));
    try f.run("edit.pop", "");
    try t.expectEqualStrings("already at the top level", f.e.status());
}

test "descend reads a child that is not open and opens a sub tab on request" {
    var f: Fix = undefined;
    try open(&f, "kids");
    defer f.deinit();
    try select(&f, "x2");
    try f.run("edit.push_schematic", "");
    try t.expectEqual(@as(usize, 2), depth(&f));
    const h, _ = f.e.active().?;
    try t.expectEqualStrings("b.shcomp", f.e.session.docs.name(h));
    try t.expect(f.e.project.doc(h) != null);
    try f.run("edit.pop", "");
    try select(&f, "x2");
    try f.run("edit.open_sub_schematic_tab", "");
    try t.expectEqual(@as(usize, 3), f.e.session.tabs.tabs.items.len);
    try t.expectEqual(@as(usize, 1), depth(&f));
}

test "descend refuses with nothing selected, a primitive's schematic, and two instances" {
    var f: Fix = undefined;
    try open(&f, "kids");
    defer f.deinit();
    try f.run("edit.push_schematic", "");
    try t.expectEqualStrings("select exactly one instance", f.e.status());
    try select(&f, "x3");
    try f.run("edit.push_schematic", "");
    const why = "./p is a primitive: no schematic (use i for its symbol)";
    try t.expectEqualStrings(why, f.e.status());
    try t.expectEqual(@as(usize, 1), depth(&f));
    try f.run("edit.push_symbol", "");
    try t.expectEqual(@as(usize, 2), depth(&f));
    try f.run("edit.pop", "");
    try select(&f, "x1");
    const first = f.e.selected()[0];
    try select(&f, "x2");
    try f.e.setSelection(&.{ first, f.e.selected()[0] });
    try f.run("edit.push_schematic", "");
    try t.expectEqualStrings("select exactly one instance", f.e.status());
}

fn exported(f: *Fix, name: []const u8) ![]u8 {
    return f.tmp.dir.readFileAlloc(t.io, name, gpa, .limited(8 << 20));
}

test "svg, eps and pdf land at the argument or in .schemify/export" {
    var f: Fix = undefined;
    try open(&f, "kids");
    defer f.deinit();
    try f.run("file.image_export.svg_export", "out.svg");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "exported "));
    const svg = try exported(&f, "out.svg");
    defer gpa.free(svg);
    try t.expect(std.mem.startsWith(u8, svg, "<svg "));
    try queue.command(&f.e, "file.image_export.svg_export", ""); // a script is asked nothing
    try f.settle();
    const dflt = try exported(&f, ".schemify/export/kids.svg");
    defer gpa.free(dflt);
    try t.expectEqualStrings(svg, dflt);
    try f.run("file.image_export.eps_selection_export", "sel.eps");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "nothing is selected"));
    try select(&f, "x3");
    try f.run("file.image_export.eps_selection_export", "sel.eps");
    const eps = try exported(&f, "sel.eps");
    defer gpa.free(eps);
    const head = "%!PS-Adobe-3.0 EPSF-3.0\n%%BoundingBox: 0 0 842 595\n";
    try t.expect(std.mem.startsWith(u8, eps, head));
    try f.run("options.export_page_size", "letter portrait");
    try f.run("file.image_export.pdf_ps_export_full", "p.pdf");
    const pdf = try exported(&f, "p.pdf");
    defer gpa.free(pdf);
    try t.expect(std.mem.startsWith(u8, pdf, "%PDF-1.4\n"));
    try t.expect(std.mem.indexOf(u8, pdf, "/MediaBox [0 0 612 792]") != null);
    // Black on white: no layer colour, a white SVG background.
    try f.run("options.color_postscript_svg", "");
    try f.run("file.image_export.svg_export", "mono.svg");
    const mono = try exported(&f, "mono.svg");
    defer gpa.free(mono);
    try t.expect(std.mem.indexOf(u8, mono, "fill=\"#ffffff\"") != null);
}

test "the person is asked where an export goes, and before it replaces a file" {
    var f: Fix = undefined;
    try open(&f, "kids");
    defer f.deinit();
    const SVG = "file.image_export.svg_export";
    try f.run(SVG, "");
    try t.expectEqualStrings("export/kids.svg", f.e.dialogs.open.text.typed);
    try f.run("dialog.enter_text.ok", "pics/one");
    try t.expectEqualStrings("exported pics/one.svg", f.e.status());
    try f.run(SVG, "");
    try f.run("dialog.enter_text.ok", "pics/one.svg");
    const there = "pics/one.svg is there already. Replace it?";
    try t.expectEqualStrings(there, f.e.dialogs.open.ask.title);
    try f.run("dialog.ask.yes", ""); // Enter: another name
    try t.expectEqualStrings("pics/one.svg", f.e.dialogs.open.text.typed);
    try f.run("dialog.enter_text.ok", "pics/one.svg");
    try f.run("dialog.ask.no", "");
    try t.expectEqualStrings("exported pics/one.svg", f.e.status());
    try t.expect(f.e.dialogs.open == .none);
}

test "an empty drawing exports nothing and says so" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    _ = try frame.step(&f.e, .{}, 1);
    try f.run("file.image_export.svg_export", "none.svg");
    try t.expectEqualStrings("export: nothing to export", f.e.status());
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "none.svg", .{}));
}

test "the hierarchical pdf has a page per schematic, reading the cells below" {
    var f: Fix = undefined;
    try open(&f, "kids");
    defer f.deinit();
    try f.run("file.image_export.hierarchical_pdf_ps_export", "h.pdf");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "exported "));
    const pdf = try exported(&f, "h.pdf");
    defer gpa.free(pdf);
    // kids and b draw something; a is empty and the primitive is no schematic.
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, pdf, "/Type /Page "));
}

test "a PNG is asked for at the canvas size times the scale, or refused" {
    var f: Fix = undefined;
    try open(&f, "kids");
    defer f.deinit();
    const q = &f.e.saves.pending.exports;
    f.e.saves.pending.exports.pngs.clearRetainingCapacity();
    try f.run("file.image_export.png_export", "a.png");
    // The pump of the editor tests has no raster: the request stays queued.
    try t.expectEqual(@as(usize, 1), q.pngs.items.len);
    try t.expectEqual(@as(u32, 800), q.pngs.items[0].w);
    try t.expectEqual(@as(u32, 600), q.pngs.items[0].h);
    try f.run("options.png_export_scale", "2");
    try f.run("file.image_export.png_export", "b.png");
    try t.expectEqual(@as(u32, 1600), q.pngs.items[1].w);
    try f.run("file.image_export.png_export_full", "c.png");
    try t.expectEqual(@as(usize, 3), q.pngs.items.len);
    try t.expect(q.pngs.items[2].w >= 1 and q.pngs.items[2].w <= 16_384);
    try t.expectEqual(f.e.opts.grid, q.pngs.items[0].grid);
    try t.expectEqual(f.e.camera().scale, q.pngs.items[0].cam.scale);
    try t.expectEqual(f.e.camera().scale * 2, q.pngs.items[1].cam.scale);
    // Up to 16384 px a side; negative space: over it is refused and queues nothing.
    try f.run("options.png_export_scale", "16");
    try f.run("file.image_export.png_export", "big.png");
    try t.expectEqual(@as(usize, 4), q.pngs.items.len);
    try t.expectEqual(@as(u32, 12800), q.pngs.items[3].w);
    f.e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 1100, .y1 = 600 };
    try f.run("file.image_export.png_export", "huge.png");
    try t.expect(std.mem.indexOf(u8, f.e.status(), "lower the PNG scale") != null);
    try t.expectEqual(@as(usize, 4), q.pngs.items.len);
}

test "exports start from the theme's palette" {
    var f: Fix = undefined;
    try open(&f, "kids");
    defer f.deinit();
    f.e.canvas_palette.background = 0x102030ff;
    try f.run("file.image_export.svg_export", "themed.svg");
    const svg = try exported(&f, "themed.svg");
    defer gpa.free(svg);
    try t.expect(std.mem.indexOf(u8, svg, "fill=\"#102030\"") != null);
}

test "export project packs the project and import project says it is native" {
    var f: Fix = undefined;
    try open(&f, "kids");
    defer f.deinit();
    try f.run("file.export_project", "all.zip");
    try t.expectEqualStrings("exported all.zip", f.e.status());
    const zip = try exported(&f, "all.zip");
    defer gpa.free(zip);
    try t.expect(std.mem.startsWith(u8, zip, "PK"));
    try text_tab.show(&f.e, "t", "t", "a netlist"); // the project is no matter of the tab
    try f.run("file.export_project", "");
    try f.run("dialog.enter_text.ok", "all.zip"); // which it does not hold itself
    try f.run("dialog.ask.no", "");
    try t.expectEqualStrings("exported all.zip", f.e.status());
    const again = try exported(&f, "all.zip");
    defer gpa.free(again);
    try t.expectEqualSlices(u8, zip, again);
}
