//! `doc.image`, `waves.image` and `ui.screenshot`: a PNG of a cell, of a plot of a saved run's
//! vectors, or of the person's window. The pixels are `raster`'s (the canvas the GUI draws,
//! offscreen, by LCGF's software renderer). The PNG is a file under `<root>/.schemify/images/` and
//! the reply names it with its size. A picture over `IMAGE_MAX` is refused with the fix: ask for
//! fewer pixels.
//!
//! The agent's program also gets the picture beside the call's result
//! (`interactor/agent/ session.zig`): a plot and a layout always, a cell only with `look`, a window
//! never. What is sent is what was drawn (kept in the door, not read back from the file), at most
//! `SHOWN_SIDE` px a side and `SHOWN_MAX` bytes, and only from a project known to be open.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../../entity/json/json.zig");
const raster = @import("../../../presenter/raster/raster.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const wave = @import("../../../entity/wave/wave.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const design = @import("design.zig");
const reads = @import("reads.zig");
const reads_ui = @import("reads_ui.zig");
const recompute = @import("recompute/recompute.zig");
const runs = @import("recompute/runs.zig");
const waves = @import("waves.zig");
const layout = @import("../../layout/layout.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;

/// Bytes of one image a model is sent.
pub const IMAGE_MAX: usize = 3 << 20;
/// Where the pictures are saved, below the project root.
pub const DIR = ".schemify/images";

/// Bytes of a picture a model is sent beside the result, and its longest side in px.
pub const SHOWN_MAX: usize = 1 << 20;
const SHOWN_SIDE: u32 = 1024;
/// Pictures one call may send.
const KEPT = 4;

/// A picture a call of this step drew, as the model may be shown it; both owned by the door.
pub const Picture = struct { path: []u8, png: []u8 };

/// Forgets the pictures of door `h`.
pub fn drop(h: *Harness) void {
    for (h.pictures.items) |p| {
        h.gpa.free(p.path);
        h.gpa.free(p.png);
    }
    h.pictures.clearRetainingCapacity();
}

/// The size a `w` x `h` picture is shown to the model at.
fn shownSize(w: u32, h: u32) [2]u32 {
    const long = @max(w, h);
    if (long <= SHOWN_SIDE) return .{ w, h };
    return .{ @max(w * SHOWN_SIDE / long, 64), @max(h * SHOWN_SIDE / long, 64) };
}

/// Keeps `png`, of the picture saved as `name`, for the answer: the newest of a name, at most
/// `KEPT` in all.
fn show(h: *Harness, name: []const u8, png: []const u8) Allocator.Error!void {
    if (png.len > SHOWN_MAX) return;
    const path = try std.fmt.allocPrint(h.gpa, DIR ++ "/{s}", .{name});
    errdefer h.gpa.free(path);
    const own = try h.gpa.dupe(u8, png);
    errdefer h.gpa.free(own);
    const full = h.pictures.items.len == KEPT;
    const old: ?usize = for (h.pictures.items, 0..) |p, i| {
        if (std.mem.eql(u8, p.path, path)) break i;
    } else if (full) 0 else null;
    if (old) |i| {
        const gone = h.pictures.orderedRemove(i);
        h.gpa.free(gone.path);
        h.gpa.free(gone.png);
    }
    try h.pictures.append(h.gpa, .{ .path = path, .png = own });
    assert(h.pictures.items.len <= KEPT);
}

/// `doc.image`: project-relative `cell` drawn as its `view`, as the editor draws it.
pub fn docImage(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(args.str("cell").len > 0);
    const rel = args.str("cell");
    var o = switch (try design.open(h, a, "doc.image", rel)) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    };
    defer o.deinit();
    const symbol = std.mem.eql(u8, args.optStr("view") orelse "schematic", "symbol");
    const w: u32 = @intCast(args.int("width", 1024));
    const ht: u32 = @intCast(args.int("height", 768));
    const view: raster.View = if (symbol) .symbol else .schematic;
    const png = raster.cellImage(h.gpa, &o.project, o.top, view, w, ht) catch |e|
        return failed(a, "doc.image", e);
    defer h.gpa.free(png);
    const name = try fileName(a, "doc", rel, @tagName(view));
    // Schematics stay the person's to judge: shown only when they asked the model to look (O4).
    if (args.optStr("look") != null) {
        const s = shownSize(w, ht);
        const p = &o.project;
        const drawn = raster.cellImage(h.gpa, p, o.top, view, s[0], s[1]) catch |e|
            return failed(a, "doc.image", e);
        defer h.gpa.free(drawn);
        try show(h, name, drawn);
    }
    return saved(h, a, "doc.image", name, png, .{ w, ht });
}

/// The most vectors one plot shows.
const VECTORS_MAX = raster.SERIES_MAX;

/// `waves.image`: the named vectors of the bench's newest saved run, job `job`, plotted.
pub fn wavesImage(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(args.str("bench").len > 0);
    if (h.ports.ctx == null) return reply.notYet(a, "waves.image");
    const rel = args.str("bench");
    const items = args.list("vectors");
    if (items.len == 0 or items.len > VECTORS_MAX) return .{ .err = try std.fmt.allocPrint(
        a,
        "waves.image: name 1 to {d} vectors (waves.list lists them)",
        .{VECTORS_MAX},
    ) };
    const rc = recompute.ofBench(h, a, rel);
    const dir = switch (try runs.pick(&rc, rel, args.optStr("run"))) {
        .dir => |d| d,
        .none => return .{ .err = try runs.noSavedRun(a, rel) },
        .err => |e| return .{ .err = e },
    };
    const job: u32 = @intCast(args.int("job", 0));
    const plots = try runs.rawOf(&rc, dir, job) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: job {d} has no readable raw file",
        .{ rel, job },
    ) };
    const series = try a.alloc(raster.Series, items.len);
    for (series, items) |*s, node| {
        s.* = try seriesOf(a, plots, args.tree.asStr(node) orelse "") orelse return .{
            .err = try std.fmt.allocPrint(a, "waves.image: no vector `{s}` (waves.list lists " ++
                "them)", .{args.tree.asStr(node) orelse ""}),
        };
    }
    const w: u32 = @intCast(args.int("width", 800));
    const ht: u32 = @intCast(args.int("height", 480));
    const png = raster.plotImage(h.gpa, series, w, ht) catch |e|
        return failed(a, "waves.image", e);
    defer h.gpa.free(png);
    const base = std.fs.path.basename(rel);
    const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
    const run_job = try std.fmt.allocPrint(a, "{s}-{d}", .{ stem, job });
    // Another plot of the job is another file: one step may ask for several.
    var of: std.hash.Fnv1a_32 = .init();
    for (series) |s| of.update(s.name);
    of.update(dir);
    const what = try std.fmt.allocPrint(a, "plot-{x:0>8}", .{of.final()});
    const name = try fileName(a, "waves", run_job, what);
    const s = shownSize(w, ht);
    const same = s[0] == w and s[1] == ht;
    const small = if (same) png else raster.plotImage(h.gpa, series, s[0], s[1]) catch |e|
        return failed(a, "waves.image", e);
    defer if (!same) h.gpa.free(small);
    try show(h, name, small);
    return saved(h, a, "waves.image", name, png, .{ w, ht });
}

/// Vector `name` of the plot waves.read takes it from, as the plot's scale against its values (the
/// magnitude of a complex one); null when none has it.
fn seriesOf(
    a: Allocator,
    plots: []const wave.RawPlot,
    name: []const u8,
) Allocator.Error!?raster.Series {
    if (name.len == 0) return null;
    const p, const v = waves.plotOf(plots, name, null) orelse return null;
    const re = p.col(v);
    const im = p.colIm(v);
    var ys = re;
    if (im.len == re.len) {
        const mag = try a.alloc(f64, re.len);
        for (mag, re, im) |*m, x, y| m.* = std.math.hypot(x, y);
        ys = mag;
    }
    return .{ .name = p.vars[v].name, .xs = p.scale(), .ys = ys };
}

/// The palette layer a layout role is drawn in.
fn layerOf(role: layout.shapes.Role) u8 {
    return switch (role) {
        .well => 2,
        .diff => 4,
        .poly => 5,
        .cut => 3,
        .local => 10,
        .metal1 => 1,
        .metal2 => 8,
        .other => 12,
    };
}

/// `layout.image`: the block's GDS as outlines, what is inside the kit's own cells left out; a
/// kit that does not say which cells are its own is not drawn at all (kit layouts are never shown).
pub fn layoutImage(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(args.str("block").len > 0);
    const tool = "layout.image";
    if (h.ports.ctx == null) return reply.notYet(a, tool);
    const b = switch (try recompute.load(h, a, args.str("block"), "G4")) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const rel = try layout.runs.gdsRel(a, b.name, b.stem);
    const bytes = switch (try b.read(rel)) {
        .ok => |x| x,
        .err => return reply.fail(a, "no layout of {s} yet: draw its GDS first", .{b.name}),
    };
    var flat: layout.shapes.Flat = .{};
    if (try @import("layout_check.zig").ownShapes(h, a, bytes, &flat)) |why| {
        return reply.fail(a, tool ++ ": {s}: {s}", .{ rel, why });
    }
    const none = tool ++ ": {s} has no shape of its own";
    if (flat.shapes.items.len == 0) return reply.fail(a, none, .{rel});
    const outlines = try a.alloc(raster.Outline, flat.shapes.items.len);
    for (outlines, flat.shapes.items) |*o, s| {
        o.* = .{ .points = flat.pts(s), .layer = layerOf(s.role) };
    }
    const w: u32 = @intCast(args.int("width", 800));
    const ht: u32 = @intCast(args.int("height", 800));
    const png = raster.outlinesImage(h.gpa, outlines, w, ht) catch |e| return failed(a, tool, e);
    defer h.gpa.free(png);
    const name = try fileName(a, "layout", b.name, "gds");
    const s = shownSize(w, ht);
    const same = s[0] == w and s[1] == ht;
    const small = if (same) png else raster.outlinesImage(h.gpa, outlines, s[0], s[1]) catch |e|
        return failed(a, tool, e);
    defer if (!same) h.gpa.free(small);
    try show(h, name, small);
    return saved(h, a, tool, name, png, .{ w, ht });
}

/// `ui.screenshot`: the window as the person sees it, saved as `screenshot.png`. Refused
/// while a kit document is on screen (kits are never shown to the model).
pub fn screenshot(h: *Harness, a: Allocator) Allocator.Error!Reply {
    const u = h.ports.ui orelse return reads_ui.unwired(a, "ui.screenshot");
    const grab = u.screenshot orelse return reads_ui.unwired(a, "ui.screenshot");
    const shot = switch (try grab(u.ctx, a)) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    if (shot.shown.len > 0 and (try reads.resolve(h, a, shot.shown)) == .err) {
        return .{ .err = try std.fmt.allocPrint(a, "ui.screenshot: refused: a kit document is " ++
            "on screen ({s}); close it or switch tab", .{shot.shown}) };
    }
    const png = raster.framePng(h.gpa, shot.pixels) catch |e|
        return failed(a, "ui.screenshot", e);
    defer h.gpa.free(png);
    const size = .{ shot.pixels.width, shot.pixels.height };
    return saved(h, a, "ui.screenshot", "screenshot.png", png, size);
}

/// A refusal for a raster failure; allocation failure stays an error.
fn failed(a: Allocator, tool: []const u8, e: anyerror) Allocator.Error!Reply {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    const why = @errorName(e);
    return .{ .err = try std.fmt.allocPrint(a, "{s}: could not draw: {s}", .{ tool, why }) };
}

/// `<kind>-<path with / and . as _>-<what>.png`.
fn fileName(
    a: Allocator,
    kind: []const u8,
    path: []const u8,
    what: []const u8,
) Allocator.Error![]const u8 {
    const flat = try a.dupe(u8, path);
    for (flat) |*c| if (c.* == '/' or c.* == '.' or c.* == ' ') {
        c.* = '_';
    };
    return std.fmt.allocPrint(a, "{s}-{s}-{s}.png", .{ kind, flat, what });
}

/// Writes `png` to `<root>/.schemify/images/<name>` and answers with the file and its size.
fn saved(
    h: *Harness,
    a: Allocator,
    tool: []const u8,
    name: []const u8,
    png: []const u8,
    size: [2]u32,
) Allocator.Error!Reply {
    assert(name.len > 0);
    if (png.len > IMAGE_MAX) return .{ .err = try std.fmt.allocPrint(a, "{s}: the image is " ++
        "{d} bytes, over the {d} a model takes: ask for a smaller width and height", .{
        tool, png.len, IMAGE_MAX,
    }) };
    const io = h.ports.ctx.?.io;
    const rel = try std.fmt.allocPrint(a, DIR ++ "/{s}", .{name});
    const abs = try std.fs.path.join(a, &.{ h.ports.root, rel });
    if (std.fs.path.dirname(abs)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch |e|
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}: {t}", .{ tool, dir, e }) };
    Io.Dir.cwd().writeFile(io, .{ .sub_path = abs, .data = png }) catch |e|
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}: {t}", .{ tool, rel, e }) };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"path\":");
    try json.writeStr(rel, a, &out);
    const tail = ",\"media_type\":\"image/png\",\"width\":{d},\"height\":{d},\"bytes\":{d}}}";
    try out.print(a, tail, .{ size[0], size[1], png.len });
    return .{ .done = out.items };
}
