//! `schemify site <project-dir> -o <dir>`: the project as a web page. Each schematic is drawn to
//! `<lib>/<cell>.svg`, where an instance names itself and links to its own schematic; `index.html`
//! (`site.html`) lists the cells and shows them. The files are static: any web server serves them.
//!
//! Texts live in the command's arena, drawings in `ctx.gpa` until written. Exit codes: 2 for a
//! project that does not load or a file that cannot be written, 1 when a cell does not open (the
//! others are still drawn) or none has a schematic.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const canvas = @import("../../entity/canvas/canvas.zig");
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const exports = @import("../../entity/exports/exports.zig");
const platform = @import("../../interactor/platform/platform.zig");
const scene = @import("../../entity/scene/scene.zig");
const spines = @import("../../interactor/spines/spines.zig");
const cli = @import("cli.zig");

const Cli = cli.Cli;
const Project = doc.project.Project;

/// The page, and where its title, its list of cells and the link of the first one shown go.
const PAGE = @embedFile("site.html");
const TITLE = "{{title}}";
const CELLS = "{{cells}}";
const FIRST = "{{first}}";
/// Margin around a drawing.
const PAD = 20 * scene.UNIT;
/// What a drawing ends in: the links go before it.
const END = "</svg>\n";
/// The drawing has Schemify's dark colours: turned over where the reader's are light, on the page
/// and in a README alike.
const STYLE = "<style>@media (prefers-color-scheme: light)" ++
    "{svg{filter:invert(1) hue-rotate(180deg)}}</style>\n";

/// Draws every schematic of the project in `words[0]`.
pub fn site(c: *const Cli, words: []const []const u8) !u8 {
    const dir, const out = parse(words) orelse return c.usageError();
    const root = try platform.paths.absolute(c.a, c.cwd, dir);
    if (!platform.fs.isDir(c.ctx.io, root)) return fail(c, "{s}: not a folder", .{dir});
    const ctx: spines.Ctx = .{ .io = c.ctx.io, .gpa = c.ctx.gpa, .a = c.a };
    const l = switch (try spines.load.load(ctx, root, 0, null)) {
        .ok => |l| l,
        .err => |e| return fail(c, "{s}", .{e}),
    };
    for (l.notes) |n| try c.err.print("{s}\n", .{n});
    var o: spines.Opened = .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .a = ctx.a,
        .project = l.project,
        .lib_dir = l.lib_dir,
        .notes = l.notes,
        .top = undefined, // no cell is the top: `openRow` does not read it
    };
    defer o.deinit();
    const to = try platform.paths.absolute(c.a, c.cwd, out);
    return pages(c, &o, std.fs.path.basename(root), to);
}

/// `<project-dir> -o <dir>`, in either order.
fn parse(words: []const []const u8) ?[2][]const u8 {
    if (words.len != 3) return null;
    const at: usize = if (std.mem.eql(u8, words[0], "-o")) 0 else 1;
    if (!std.mem.eql(u8, words[at], "-o")) return null;
    return .{ words[if (at == 0) 2 else 0], words[at + 1] };
}

fn fail(c: *const Cli, comptime f: []const u8, args: anytype) !u8 {
    try c.err.print("schemify: " ++ f ++ "\n", args);
    return cli.USAGE_ERROR;
}

/// Writes the drawings and the page that lists them into `to`.
fn pages(c: *const Cli, o: *spines.Opened, title: []const u8, to: []const u8) !u8 {
    const ids = try cellIds(c.a, &o.project);
    var syms: scene.Symbols = .{};
    defer syms.deinit(o.gpa);
    var list: Writer.Allocating = .init(c.a);
    var code = cli.OK;
    var drawn: usize = 0;
    // Shown first: the cell with the most in it.
    var first: struct { id: []const u8 = "", instances: usize = 0 } = .{};
    for (ids, 0..) |id_, row| {
        const id = id_ orelse continue;
        const file = try std.fmt.allocPrint(c.a, "{s}/{s}.svg", .{ to, id });
        if (try platform.paths.relPath(c.a, to, try platform.paths.normal(c.a, file)) == null) {
            return fail(c, "{s}: outside the site", .{id});
        }
        if (try o.openRow(@intCast(row))) |why| {
            _ = try fail(c, "{s}", .{why});
            code = cli.DESIGN_ERROR;
            continue;
        }
        const h = o.project.openHandle(@intCast(row)).?;
        // tidy: allow(swallowed-error) the handle was just opened
        defer _ = o.project.close(o.gpa, h) catch unreachable;
        const bytes = try draw(c, &o.project, &syms, h, ids);
        if (try platform.fs.writeAtomic(o.io, c.a, file, bytes)) |e| return fail(c, "{s}", .{e});
        try list.writer.print("<a href=\"#{f}\">", .{Href{ .id = id }});
        try exports.escape(&list.writer, id);
        try list.writer.writeAll("</a>\n");
        const n = o.project.doc(h).?.instances.len;
        if (drawn == 0 or n > first.instances) first = .{ .id = id, .instances = n };
        drawn += 1;
    }
    if (drawn == 0) {
        _ = try fail(c, "no schematic to draw", .{});
        return cli.DESIGN_ERROR;
    }
    const index = try page(c.a, title, list.written(), .{ .id = first.id });
    const file = try std.fmt.allocPrint(c.a, "{s}/index.html", .{to});
    if (try platform.fs.writeAtomic(o.io, c.a, file, index)) |e| return fail(c, "{s}", .{e});
    try c.out.print("{d} schematics in {s}\n", .{ drawn, to });
    return code;
}

/// Each cell row's page, `<lib>/<dir>/<cell>`; null for a cell with no schematic to show (a symbol
/// alone, a built-in device).
fn cellIds(a: std.mem.Allocator, p: *const Project) ![]const ?[]const u8 {
    const ids = try a.alloc(?[]const u8, p.cells.rows.len);
    const libs = p.libs.rows.slice();
    for (ids, p.cells.rows.items(.kind), p.cells.rows.items(.lib), 0..) |*id, kind, lib, row| {
        id.* = null;
        if (kind == .shprim or libs.items(.source)[lib] == .builtin) continue;
        const rel = try spines.load.cellRelpath(a, p, @intCast(row));
        const stem = rel[0 .. rel.len - @tagName(kind).len - 1];
        const name = libs.items(.name)[lib];
        id.* = if (name.len == 0) stem else try std.fmt.allocPrint(a, "{s}/{s}", .{ name, stem });
    }
    return ids;
}

/// The schematic `h` as SVG, a transparent box over each instance.
fn draw(
    c: *const Cli,
    p: *const Project,
    syms: *scene.Symbols,
    h: doc.open.DocHandle,
    ids: []const ?[]const u8,
) ![]const u8 {
    const gpa = c.ctx.gpa;
    try syms.refreshAll(gpa, c.a, p, h);
    // The values the symbols' texts show, as in the editor.
    var passes: elab.Passes = .{};
    var values = (try elab.CellState.build(gpa, .{
        .project = p,
        .h = h,
        .funcs = elab.no_funcs,
        .passes = &passes,
    })).?; // null: a stale handle
    defer values.deinit(gpa);
    var sc: scene.Scene = .{};
    defer sc.deinit(gpa);
    const src: scene.Src = .{ .project = p, .h = h, .syms = syms, .values = &values };
    try scene.build(&sc, gpa, src, .schematic);
    const box = exports.padded(exports.bounds(&sc.prims) orelse @splat(0), PAD);
    const svg = try exports.svg(gpa, &sc.prims, box, .{
        .palette = .xschemDark(),
        .transparent = true,
    });
    defer gpa.free(svg);
    assert(std.mem.endsWith(u8, svg, END));
    var out: Writer.Allocating = .init(c.a);
    const head = std.mem.indexOfScalar(u8, svg, '\n').? + 1; // the svg tag
    try out.writer.writeAll(svg[0..head]);
    try out.writer.writeAll(STYLE);
    try out.writer.writeAll(svg[head .. svg.len - END.len]);
    const d = p.doc(h).?;
    for (d.instances.items(.cell), d.instances.items(.name), 0..) |cell_, name, i| {
        const cell = d.strings.get(cell_);
        const row = p.resolve(h, cell) catch null;
        const id = if (row) |r| ids[r] else null;
        if (id) |x| try out.writer.print("<a href=\"#{f}\">", .{Href{ .id = x }});
        const g = sc.objs.geoms()[i]; // a build draws the instances first, in table order
        try out.writer.print("<rect class=\"i\" x=\"{d}\" y=\"{d}\" width=\"{d}\" height=\"{d}\"" ++
            " fill-opacity=\"0\"><title>", .{
            units(@min(g[0], g[2])),             units(@min(g[1], g[3])),
            units(@intCast(@abs(g[2] -| g[0]))), units(@intCast(@abs(g[3] -| g[1]))),
        });
        try exports.escape(&out.writer, d.strings.get(name));
        try out.writer.writeAll(": ");
        try exports.escape(&out.writer, cell);
        try out.writer.writeAll("</title></rect>");
        if (id != null) try out.writer.writeAll("</a>");
        try out.writer.writeByte('\n');
    }
    try out.writer.writeAll(END);
    return out.written();
}

fn units(m: i32) f64 {
    return @as(f64, @floatFromInt(m)) / scene.UNIT;
}

/// A page's name in a link: what is not a plain path character is percent-encoded, which also
/// leaves nothing HTML reads as markup.
const Href = struct {
    id: []const u8,

    /// Prints it (`{f}`).
    pub fn format(h: Href, w: *Writer) Writer.Error!void {
        try std.Uri.Component.percentEncode(w, h.id, struct {
            fn plain(ch: u8) bool {
                return switch (ch) {
                    'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~', '/' => true,
                    else => false,
                };
            }
        }.plain);
    }
};

/// `site.html` with its title, its list of cells and the first one shown.
fn page(a: std.mem.Allocator, title: []const u8, cells: []const u8, first: Href) ![]const u8 {
    var name: Writer.Allocating = .init(a);
    try exports.escape(&name.writer, title);
    const link = try std.fmt.allocPrint(a, "#{f}", .{first});
    // The project's own texts last: nothing in them is replaced.
    const linked = try std.mem.replaceOwned(u8, a, PAGE, FIRST, link);
    const listed = try std.mem.replaceOwned(u8, a, linked, CELLS, cells);
    return std.mem.replaceOwned(u8, a, listed, TITLE, name.written());
}

test "arguments in either order, and nothing else" {
    const t = std.testing;
    const want = [2][]const u8{ "p", "out" };
    try t.expectEqualDeep(want, parse(&.{ "p", "-o", "out" }).?);
    try t.expectEqualDeep(want, parse(&.{ "-o", "out", "p" }).?);
    for ([_][]const []const u8{ &.{}, &.{"p"}, &.{ "p", "q", "-o" }, &.{ "a", "b", "c" } }) |bad| {
        try t.expectEqual(null, parse(bad));
    }
}

test "a cell's name cannot leave the link it is in" {
    var buf: [64]u8 = undefined;
    const got = try std.fmt.bufPrint(&buf, "{f}", .{Href{ .id = "l/a\"><b[1]" }});
    try std.testing.expectEqualStrings("l/a%22%3E%3Cb%5B1%5D", got);
}
