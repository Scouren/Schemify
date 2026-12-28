//! The results the Rust tests do not pin (tests/fixtures/layout/PROVENANCE): `lyrdb::write`, the
//! `labels` reader over a corpus of report files with set modification times, and the text readers
//! (`mismatched`, `lvs_counts`, `net_caps_of`).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Io = std.Io;
const text = @import("../../entity/text/text.zig");
const lyrdb = @import("lyrdb.zig");
const report = @import("report.zig");
const files = @import("files.zig");
const util = @import("test_util.zig");

const io = testing.io;

fn int(comptime T: type, s: []const u8) T {
    return std.fmt.parseInt(T, s, 10) catch unreachable;
}

fn tmpRoot(a: Allocator, tmp: *const testing.TmpDir) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(io, a);
    return std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
}

fn lyrdbLine(_: void, a: Allocator, key: []const u8, out: *Writer) !void {
    var parts = std.mem.splitScalar(u8, key, '|');
    const cell = parts.next().?;
    var ms: std.ArrayList(lyrdb.Marker) = .empty;
    while (parts.next()) |p| {
        if (p.len == 0) continue;
        const colon = std.mem.lastIndexOfScalar(u8, p, ':').?;
        var v: [4]i32 = undefined;
        var it = std.mem.splitScalar(u8, p[colon + 1 ..], ',');
        for (&v) |*x| x.* = int(i32, it.next().?);
        try ms.append(a, .{ .category = p[0..colon], .area_nm = v });
    }
    var db: std.ArrayList(u8) = .empty;
    try lyrdb.write(a, cell, ms.items, &db);
    try out.writeAll(db.items);
}

test "lyrdb::write matches the golden" {
    try testing.expectEqual(4, try util.checkLines("lyrdb.txt", {}, lyrdbLine));
}

fn exp(x: f64, out: *Writer) !void {
    var buf: [text.float.lower_exp_max]u8 = undefined;
    try out.writeAll(text.float.formatLowerExp(&buf, x));
}

fn textLine(_: void, a: Allocator, key0: []const u8, out: *Writer) !void {
    const key = try std.mem.replaceOwned(u8, a, key0, "\\n", "\n");
    const sp = std.mem.indexOfScalar(u8, key, ' ').?;
    const f = key[0..sp];
    const body = key[sp + 1 ..];
    if (std.mem.eql(u8, f, "mismatched")) {
        for (try report.mismatched(a, body), 0..) |n, i| try out.print(
            "{s}{s}",
            .{ if (i > 0) "," else "", n },
        );
    } else if (std.mem.eql(u8, f, "lvs_counts")) {
        for (try report.lvsCounts(a, body), 0..) |r, i| try out.print("{s}{s}|{s}|{s}|{}", .{
            if (i > 0) ";" else "", r.item, r.schematic, r.layout, r.matches(),
        });
    } else {
        const sp2 = std.mem.indexOfScalar(u8, body, ' ').?;
        for (try report.netCapsOf(a, body[0..sp2], body[sp2 + 1 ..]), 0..) |c, i| {
            try out.print("{s}{s}:", .{ if (i > 0) ";" else "", c.net });
            try exp(c.f, out);
        }
    }
}

test "mismatched, lvs_counts and net_caps_of match the golden" {
    try testing.expectEqual(12, try util.checkLines("text.txt", {}, textLine));
}

/// Builds every `case` of corpus.txt under `base` (files with their mtimes).
fn buildCorpus(a: Allocator, base: []const u8) !void {
    const corpus = try util.fixture(a, "corpus.txt");
    var it = std.mem.splitScalar(u8, corpus, '\n');
    var case: []const u8 = "";
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "case ")) case = line[5..];
        if (!std.mem.startsWith(u8, line, "file ")) continue;
        var f = std.mem.splitScalar(u8, line[5..], ' ');
        const rel = f.next().?;
        const mt = int(i64, f.next().?);
        const body = f.rest();
        const bytes = if (std.mem.startsWith(u8, body, "@"))
            try util.fixture(a, body[1..])
        else
            try std.mem.replaceOwned(u8, a, body, "\\n", "\n");
        const p = try std.fs.path.join(a, &.{ base, case, rel });
        try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(p).?);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = bytes });
        const file = try Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(
            io,
            .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(
                i96,
                mt,
            ) * std.time.ns_per_s } } },
        );
    }
}

fn writeWhy(why: *const report.Why, out: *Writer) !void {
    try out.print("verdict:{t}", .{why.verdict()});
    for (why.lines.items) |l| try out.print("\n{s}", .{l});
    try out.writeAll("\n=> ");
}

fn reportLine(base: []const u8, a: Allocator, key: []const u8, out: *Writer) !void {
    var w = std.mem.splitScalar(u8, key, ' ');
    const case = w.next().?;
    _ = w.next(); // "call"
    _ = w.next(); // "labels"
    const block = w.next().?;
    const stem = w.next() orelse "";
    const f: files.Files = .{ .io = io, .root = try std.fs.path.join(a, &.{ base, case }) };
    var pins: std.ArrayList([]const u8) = .empty;
    var pi = std.mem.splitScalar(u8, w.next().?, ',');
    while (pi.next()) |x| try pins.append(a, x);
    const r = try report.labels(a, f, block, stem, pins.items);
    try writeWhy(&r.why, out);
    const d = r.got orelse return out.writeAll("none");
    try out.print("gds={s} labels=[", .{d.gds});
    for (d.labels, 0..) |l, i| try out.print("{s}{d}:{s}:{d}:{d}:{d}:{d}", .{
        if (i > 0) "," else "", l.cell, l.text, l.layer, l.texttype, l.x, l.y,
    });
    try out.writeAll("]");
}

test "the labels reader over the corpus matches the golden" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmpRoot(a, &tmp);
    try buildCorpus(a, base);
    try testing.expectEqual(4, try util.checkLines("reports.txt", base, reportLine));
}
