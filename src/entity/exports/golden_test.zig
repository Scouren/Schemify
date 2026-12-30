//! Goldens (tests/fixtures/export/PROVENANCE): every `prims/*.prims` drawing through the SVG, EPS
//! and PDF writers against the bytes. A golden over 64 KiB (the embedded faces) is a
//! `<len> <sha256>` line instead of the file. `SCHEMIFY_BLESS=1` writes them again (a new face);
//! then open what `.zig-cache/export-mismatch/` keeps of them.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const testing = std.testing;
const canvas = @import("../canvas/canvas.zig");
const ex = @import("exports.zig");

const gpa = testing.allocator;
const DIR = "tests/fixtures/export";
const NAMES = [_][]const u8{ "a4", "a3", "a5", "letter", "legal", "tabloid" };
const CASES = [_][]const u8{
    "arcs", "ascii", "basic", "big", "mono", "multi", "styled", "texts",
};

const Tokens = std.mem.TokenIterator(u8, .scalar);

const Script = struct {
    pages: std.ArrayList(canvas.CanvasPrims) = .empty,
    bounds: std.ArrayList(?[4]i32) = .empty,
    look: ex.Look = .{ .palette = canvas.Palette.xschemDark() },
    page: ex.Page = .{},

    fn deinit(s: *Script) void {
        for (s.pages.items) |*p| p.deinit(gpa);
        s.pages.deinit(gpa);
        s.bounds.deinit(gpa);
    }

    fn newPage(s: *Script) !void {
        try s.pages.append(gpa, .{});
        try s.bounds.append(gpa, null);
    }
};

fn nums(comptime n: usize, it: *Tokens) ![n]i32 {
    var out: [n]i32 = undefined;
    for (&out) |*o| o.* = try std.fmt.parseInt(i32, it.next().?, 10);
    return out;
}

fn styleOf(it: *Tokens) !canvas.LineStyle {
    const wt = if (it.next()) |t| try std.fmt.parseInt(u8, t, 10) else 1;
    const d = if (it.next()) |t| try std.fmt.parseInt(u8, t, 10) else 0;
    const st = canvas.LineStyle.new(wt, d);
    return if (it.next()) |t| if (std.mem.eql(u8, t, "fill")) st.filled() else st else st;
}

fn parseScript(src: []const u8) !Script {
    var s: Script = .{};
    errdefer s.deinit();
    try s.newPage();
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (l.len == 0 or l[0] == '#') continue;
        if (std.mem.eql(u8, l, "---")) {
            try s.newPage();
            continue;
        }
        const sp = std.mem.indexOfScalar(u8, l, ' ') orelse l.len;
        const kw = l[0..sp];
        const rest = if (sp < l.len) l[sp + 1 ..] else "";
        var it = std.mem.tokenizeScalar(u8, rest, ' ');
        const p = &s.pages.items[s.pages.items.len - 1];
        try record(&s, p, kw, rest, &it);
    }
    return s;
}

fn poly(p: *canvas.CanvasPrims, closed: bool, it: *Tokens) !void {
    const h = try nums(3, it);
    var st = canvas.LineStyle.new(@intCast(h[1]), @intCast(h[2]));
    var pts: std.ArrayList([2]i32) = .empty;
    defer pts.deinit(gpa);
    var first = true;
    while (it.next()) |t| {
        if (first and std.mem.eql(u8, t, "fill")) {
            st = st.filled();
            first = false;
            continue;
        }
        first = false;
        const y = it.next().?;
        const xy = [2]i32{ try std.fmt.parseInt(i32, t, 10), try std.fmt.parseInt(i32, y, 10) };
        try pts.append(gpa, xy);
    }
    try p.poly(gpa, pts.items, closed, @intCast(h[0]), st);
}

fn record(s: *Script, p: *canvas.CanvasPrims, kw: []const u8, rest: []const u8, it: *Tokens) !void {
    const eq = std.mem.eql;
    if (eq(u8, kw, "color")) {
        s.look.color = eq(u8, rest, "on");
    } else if (eq(u8, kw, "transparent")) {
        s.look.transparent = eq(u8, rest, "on");
    } else if (eq(u8, kw, "page")) {
        var w = std.mem.tokenizeScalar(u8, rest, ' ');
        const name = w.next().?;
        s.page.paper = for (NAMES, 0..) |n, i| {
            if (std.ascii.eqlIgnoreCase(n, name)) break @intCast(i);
        } else unreachable;
        s.page.portrait = if (w.next()) |o| eq(u8, o, "portrait") else false;
    } else if (eq(u8, kw, "bounds")) {
        s.bounds.items[s.bounds.items.len - 1] = try nums(4, it);
    } else if (eq(u8, kw, "hide")) {
        const l = try nums(1, it);
        s.look.palette.color[@intCast(l[0])] &= ~@as(u32, 0xff);
    } else if (eq(u8, kw, "line") or eq(u8, kw, "rect")) {
        const v = try nums(5, it);
        const row: canvas.Line = .{
            .x0 = v[0],
            .y0 = v[1],
            .x1 = v[2],
            .y1 = v[3],
            .layer = @intCast(v[4]),
            .style = try styleOf(it),
        };
        if (eq(u8, kw, "line")) try p.line(gpa, row) else try p.rect(gpa, row);
    } else if (eq(u8, kw, "arc")) {
        const v = try nums(6, it);
        try p.arc(gpa, .{
            .cx = v[0],
            .cy = v[1],
            .r = v[2],
            .start = v[3],
            .sweep = v[4],
            .layer = @intCast(v[5]),
            .style = try styleOf(it),
        });
    } else if (eq(u8, kw, "polyline") or eq(u8, kw, "polygon")) {
        try poly(p, eq(u8, kw, "polygon"), it);
    } else if (eq(u8, kw, "text")) {
        const v = try nums(5, it);
        var skip: usize = 0; // the text is the rest of the line after five fields
        var f: usize = 0;
        while (f < 5) : (f += 1) skip = std.mem.indexOfScalarPos(u8, rest, skip, ' ').? + 1;
        const at: canvas.Text = .{
            .x = v[0],
            .y = v[1],
            .size = v[2],
            .layer = @intCast(v[3]),
            .rot = @intCast(v[4]),
        };
        try p.text(gpa, at, rest[skip..]);
    } else unreachable;
}

fn read(name: []const u8, ext: []const u8) ![]u8 {
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}{s}", .{ DIR, name, ext });
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1 << 20));
}

/// Keeps a mismatching output under `.zig-cache/export-mismatch/` to diff with the oracle's.
fn dump(name: []const u8, ext: []const u8, got: []const u8) void {
    var buf: [128]u8 = undefined;
    const dir = ".zig-cache/export-mismatch";
    const path = std.fmt.bufPrint(&buf, dir ++ "/{s}.{s}", .{ name, ext }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(testing.io, dir) catch return;
    cwd.writeFile(testing.io, .{ .sub_path = path, .data = got }) catch return;
}

fn write(name: []const u8, bytes: []const u8) !void {
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ DIR, name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes });
}

/// `got` against `<name>.<ext>`'s golden: the bytes, or its `.sum` line.
fn check(name: []const u8, ext: []const u8, got: []const u8) !void {
    var buf: [64]u8 = undefined;
    const file = try std.fmt.bufPrint(&buf, "golden/{s}.{s}", .{ name, ext });
    const bless = testing.environ.containsUnemptyConstant("SCHEMIFY_BLESS");
    if (read(file, "")) |want| {
        defer gpa.free(want);
        if (bless) return write(file, got);
        return testing.expectEqualStrings(want, got);
    } else |_| {}
    const sum = try std.fmt.bufPrint(&buf, "golden/{s}.{s}.sum", .{ name, ext });
    const line = try read(sum, "");
    defer gpa.free(line);
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(got, &h, .{});
    var mine: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&mine, "{d} {x}\n", .{ got.len, &h });
    if (!std.mem.eql(u8, line, text)) dump(name, ext, got);
    if (bless) return write(sum, text);
    try testing.expectEqualStrings(line, text);
}

test "every drawing's SVG, EPS and PDF are the golden bytes" {
    for (CASES) |name| {
        var buf: [64]u8 = undefined;
        const src = try read(try std.fmt.bufPrint(&buf, "prims/{s}.prims", .{name}), "");
        defer gpa.free(src);
        var s = try parseScript(src);
        defer s.deinit();
        var drawings: std.ArrayList(ex.Drawing) = .empty;
        defer drawings.deinit(gpa);
        for (s.pages.items, s.bounds.items) |*p, b| {
            const box = b orelse ex.padded(ex.bounds(p).?, 10_000);
            try drawings.append(gpa, .{ .prims = p, .bounds = box });
        }
        const first = drawings.items[0];
        const svg = try ex.svg(gpa, first.prims, first.bounds, s.look);
        defer gpa.free(svg);
        try check(name, "svg", svg);
        const eps = try ex.eps(gpa, first.prims, first.bounds, s.look, s.page);
        defer gpa.free(eps);
        try check(name, "eps", eps);
        const pdf = try ex.pdf(gpa, drawings.items, s.look, s.page);
        defer gpa.free(pdf);
        try check(name, "pdf", pdf);
    }
}
