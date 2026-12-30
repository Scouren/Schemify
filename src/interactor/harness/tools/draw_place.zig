//! The drawing step of a redraw: the deck, the symbols and the start written as files in
//! `<root>/.schemify/draw/`, drawn by the plugin that provides `draw` (`callDraw`), the placement
//! read back; the drawing cache (SHA-256 of the inputs and the engine's modules,
//! `<root>/.schemify/tools/draw/<hash>.json`, 4096 entries, oldest out) answers first. `preview` is
//! the same without the cache and with the picture (`netlist.draw`).
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, one call's files

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const draw = @import("../../netlist/draw/draw.zig");
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const call_mod = @import("call.zig");
const provider = @import("provider.zig");
const away = @import("away.zig");
const Harness = call_mod.Harness;
const Out = std.ArrayList(u8);

/// Drawings the cache keeps; past it the oldest go.
pub const CACHE_MAX = 4096;

/// What one drawing gave: the placement JSON, how many pinned places the engine let go, and
/// whether the cache answered.
pub const Placed = struct { placement: []const u8, let_go: u32, cached: bool };
pub const PlaceRes = platform.Res(Placed);

/// The drawing of `stays` (every kept one pinned by `start`), or the cache's answer for the
/// same inputs.
pub fn place(
    h: *Harness,
    a: Allocator,
    script: []const u8,
    stays: []const draw.start.Stay,
    by: draw.orient.P,
) Allocator.Error!PlaceRes {
    assert(stays.len > 0);
    const io = h.ports.ctx.?.io;
    var syms: Out = .empty;
    try draw.start.writeSymbols(a, stays, &syms);
    var start: Out = .empty;
    try draw.start.writeStart(a, stays, by, &start);
    const key = keyOf(h, &.{ syms.items, start.items, script });
    const cache = try std.fs.path.join(a, &.{ h.ports.root, ".schemify", "tools", "draw" });
    if (try cached(a, io, cache, &key)) |hit| return .{ .ok = hit };
    const got = switch (try drawn(h, a, script, .{ syms.items, start.items }, false)) {
        .ok => |g| g,
        .err => |why| return .{ .err = why },
    };
    store(a, io, cache, &key, got.placement, got.report);
    return .{ .ok = .{ .placement = got.placement, .let_go = try letGo(a, got.report), .cached = false } };
}

/// A fresh drawing for a look (`netlist.draw`): no cache, no start; `inputs` are the symbol
/// set and an empty start, or null to draw the bare netlist with the engine's own symbols.
/// The picture is written beside the placement; its project-relative path is `SVG`.
pub fn preview(
    h: *Harness,
    a: Allocator,
    script: []const u8,
    inputs: ?[2][]const u8,
) Allocator.Error!platform.Res([]const u8) {
    const got = switch (try drawn(h, a, script, inputs, true)) {
        .ok => |g| g,
        .err => |why| return .{ .err = why },
    };
    return .{ .ok = got.report };
}

/// The project-relative path of a preview's picture.
pub const SVG = ".schemify/draw/drawing.svg";

const Got = struct { placement: []const u8, report: []const u8 };

/// Has the draw plugin place the deck and `inputs`, handed over in the draw directory, and gives
/// back `placement.json` and `report.json`.
fn drawn(
    h: *Harness,
    a: Allocator,
    script: []const u8,
    inputs: ?[2][]const u8,
    svg: bool,
) Allocator.Error!platform.Res(Got) {
    const io = h.ports.ctx.?.io;
    const path = try std.fs.path.join(a, &.{ h.ports.root, ".schemify", "draw" });
    var dir = openDir(io, path) catch |e| return .{ .err = try ioText(a, path, e) };
    defer dir.close(io);
    const files: away.Files = .{
        .dir = Io.Dir.cwd().realPathFileAlloc(io, path, a) catch path,
        .in = &.{
            .{ "symbols.json", if (inputs) |i| i[0] else "{}" },
            .{ "start.json", if (inputs) |i| i[1] else "{}" },
            .{ "draw.py", script },
        },
        .out = if (svg) &BACK else BACK[0..2],
    };
    const got = switch (try callDraw(h, a, files, .{ .svg = svg, .symbols = inputs != null })) {
        .ok => |x| x.files,
        .err => |why| return .{ .err = why },
    };
    if (got[0].len == 0) return .{ .err = "the drawing plugin wrote no placement.json" };
    // Another drawing may have begun since: the picture is this call's again.
    if (svg) dir.writeFile(io, .{ .sub_path = BACK[2], .data = got[2] }) catch |e|
        return .{ .err = try ioText(a, BACK[2], e) };
    return .{ .ok = .{ .placement = got[0], .report = got[1] } };
}

/// The files the plugin writes; the last is a preview's picture.
const BACK = [_][]const u8{ "placement.json", "report.json", "drawing.svg" };

/// What one request asks of the draw plugin besides the deck.
const Opts = struct {
    /// Also write `drawing.svg` (a preview).
    svg: bool,
    /// Use `symbols.json` and `start.json`; false draws the bare netlist.
    symbols: bool,
};

const NO_PROVIDER = "no plugin provides draw (the built-in drawing plugin is not running)";

/// Has the plugin that provides `draw` draw the deck of `files`. The plugin process is the warm
/// worker: it stays up between calls, and the host kills it when one call passes its deadline.
fn callDraw(h: *Harness, a: Allocator, files: away.Files, opts: Opts) Allocator.Error!away.Res {
    assert(std.fs.path.isAbsolute(files.dir));
    const door = h.ports.plugin orelse
        return .{ .err = "no plugin host is running (the drawing engine is a plugin)" };
    const found = provider.find(h, "draw") orelse return .{ .err = NO_PROVIDER };
    const program = h.ports.draw_program;
    var args: Out = .empty;
    try args.appendSlice(a, "{\"dir\":");
    try json.writeStr(files.dir, a, &args);
    try args.appendSlice(a, ",\"program\":");
    if (program.len == 0) try args.appendSlice(a, "null") else try json.writeStr(program, a, &args);
    try args.print(a, ",\"svg\":{s},\"symbols\":{s}}}", .{
        if (opts.svg) "true" else "false", if (opts.symbols) "true" else "false",
    });
    return switch (try provider.callWith(h, a, door, .{
        .package = found.package,
        .name = found.tool.name,
        .body = args.items,
        .files = files,
    })) {
        .ok => |x| .{ .ok = x },
        .err => |why| .{ .err = try std.fmt.allocPrint(a, "the draw job failed: {s}", .{why}) },
    };
}

pub fn openDir(io: Io, path: []const u8) !Io.Dir {
    try Io.Dir.cwd().createDirPath(io, path);
    return Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
}

fn ioText(a: Allocator, what: []const u8, e: anyerror) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}: {t}", .{ what, e });
}

/// The cache key: SHA-256 of the engine's inputs and the engine's identity: the drawing
/// program, if any, and every module of every package of the Python bundle (the engine and the
/// plugin that runs it) by name, size and time (a module in another order is only a miss).
fn keyOf(h: *const Harness, parts: []const []const u8) [64]u8 {
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    for (parts) |part| {
        sha.update(part);
        sha.update(&.{0});
    }
    const ctx = h.ports.ctx.?;
    sha.update(h.ports.draw_program);
    stamp(&sha, ctx.io, Io.Dir.cwd(), h.ports.draw_program);
    if (ctx.environ.get("SCHEMIFY_SPRACK")) |root| {
        sha.update(root);
        stampBundle(&sha, ctx.io, root);
    }
    var out: [64]u8 = undefined;
    // tidy: allow(swallowed-error) 32 bytes are exactly 64 hex digits
    _ = std.fmt.bufPrint(&out, "{x}", .{sha.finalResult()}) catch unreachable;
    return out;
}

/// The packages under `root` (the Python bundle), each module by name, size and time.
fn stampBundle(sha: *std.crypto.hash.sha2.Sha256, io: Io, root: []const u8) void {
    var top = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer top.close(io);
    var pkgs = top.iterate();
    while (pkgs.next(io) catch null) |p| {
        if (p.kind != .directory) continue;
        const dir = top.openDir(io, p.name, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        sha.update(p.name);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (!std.mem.endsWith(u8, e.name, ".py")) continue;
            sha.update(e.name);
            stamp(sha, io, dir, e.name);
        }
    }
}

/// Adds the size and time of `name` in `dir`, when there is one.
fn stamp(sha: *std.crypto.hash.sha2.Sha256, io: Io, dir: Io.Dir, name: []const u8) void {
    if (name.len == 0) return;
    const st = dir.statFile(io, name, .{}) catch return;
    sha.update(std.mem.asBytes(&st.size));
    sha.update(std.mem.asBytes(&st.mtime));
}

fn cached(a: Allocator, io: Io, cache: []const u8, key: *const [64]u8) Allocator.Error!?Placed {
    const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ cache, key });
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(128 << 20)) catch return null;
    const cut = std.mem.indexOf(u8, text, "\n") orelse return null;
    const report = text[cut + 1 ..];
    return .{ .placement = text[0..cut], .let_go = try letGo(a, report), .cached = true };
}

/// Stores one drawing (placement, newline, report; `json.dump` writes no newline) and drops
/// the oldest past `CACHE_MAX`. A cache that cannot be written is only slower.
fn store(
    a: Allocator,
    io: Io,
    cache: []const u8,
    key: *const [64]u8,
    placement: []const u8,
    report: []const u8,
) void {
    assert(std.mem.indexOfScalar(u8, placement, '\n') == null);
    var dir = openDir(io, cache) catch return;
    defer dir.close(io);
    const name = std.fmt.allocPrint(a, "{s}.json", .{key}) catch return;
    const text = std.mem.concat(a, u8, &.{ placement, "\n", report }) catch return;
    dir.writeFile(io, .{ .sub_path = name, .data = text }) catch return;
    var oldest: ?[]const u8 = null;
    var oldest_t: Io.Timestamp = undefined;
    var n: u32 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        n += 1;
        const st = dir.statFile(io, e.name, .{}) catch continue;
        if (oldest == null or st.mtime.nanoseconds < oldest_t.nanoseconds) {
            oldest = a.dupe(u8, e.name) catch return;
            oldest_t = st.mtime;
        }
    }
    const o = oldest orelse return;
    if (n <= CACHE_MAX) return;
    // tidy: allow(swallowed-error) a cache entry that cannot be dropped is retried next store
    dir.deleteFile(io, o) catch {};
}

/// The kept devices the engine could not leave where they stood (the report's `moved`).
fn letGo(a: Allocator, report: []const u8) Allocator.Error!u32 {
    var tree: @import("../../../entity/json/json.zig").Tree = .empty;
    const root = switch (try @import("../../../entity/json/json.zig").parse(&tree, a, report)) {
        .ok => |n| n,
        .err => return 0, // a cached drawing from before the report was kept
    };
    return @intCast(tree.items(tree.get(root, "moved") orelse return 0).len);
}
