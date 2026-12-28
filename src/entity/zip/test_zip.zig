//! The goldens: five archives byte-identical to the writer, and the read result for every
//! truncation and every flipped byte of a small archive and for a sweep of output caps
//! (`tests/fixtures/cli/zip/`).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const zip = @import("zip.zig");

const gpa = testing.allocator;

/// CPython's `zipfile`: `proj/a.txt` deflated, the directory `proj/sub/`, `proj/sub/b.bin` stored
/// (bytes 0..64), all stamped 2026-10-11.
const PYTHON_ZIP =
    "504b030414000000080000004b5d0088590b0b000000180000000a00000070726f6a2f612e747874cb48cdc9" ++
    "c957c84027b900504b030414000000000000004b5d0000000000000000000000000900000070726f6a2f7375" ++
    "622f504b030414000000000000004b5d8cce0e1040000000400000000e00000070726f6a2f7375622f622e62" ++
    "696e000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20212223242526272829" ++
    "2a2b2c2d2e2f303132333435363738393a3b3c3d3e3f504b0102140314000000080000004b5d0088590b0b00" ++
    "0000180000000a000000000000000000000080010000000070726f6a2f612e747874504b0102140314000000" ++
    "000000004b5d00000000000000000000000009000000000000000000000080013300000070726f6a2f737562" ++
    "2f504b0102140314000000000000004b5d8cce0e1040000000400000000e000000000000000000000080015a" ++
    "00000070726f6a2f7375622f622e62696e504b05060000000003000300ab000000c60000000000";

fn fixture(name: []const u8) ![]u8 {
    assert(name.len > 0);
    assert(name.len < 100);
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/cli/zip/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1 << 24));
}

/// `ok <n>` or `err <text>`, as the golden prints it (text escaped as the oracle does).
fn shown(archive: []const u8, max: u64, out: *std.ArrayList(u8)) ![]const u8 {
    assert(archive.len < 1 << 32);
    assert(out.items.len <= out.capacity);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var rows: std.ArrayList(zip.Entry) = .empty;
    out.clearRetainingCapacity();
    if (try zip.read(arena.allocator(), archive, max, &rows)) |e| {
        const text = try std.fmt.allocPrint(arena.allocator(), "{f}", .{e});
        try out.appendSlice(gpa, "err ");
        for (text) |c| switch (c) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x20...0x5b, 0x5d...0x7e => try out.append(gpa, c),
            else => try out.print(gpa, "\\x{x:0>2}", .{c}),
        };
    } else try out.print(gpa, "ok {d}", .{rows.items.len});
    return out.items;
}

/// `out` = the archive of `entries` (cleared first).
fn writeOnly(out: *std.ArrayList(u8), entries: []const zip.Entry) !void {
    assert(entries.len <= zip.ENTRIES_MAX);
    out.clearRetainingCapacity();
    try testing.expectEqual(null, try zip.write(gpa, entries, out));
    assert(out.items.len >= 22);
}

test "crc32 matches the standard check value" {
    try testing.expectEqual(0xcbf4_3926, zip.crc32("123456789"));
    try testing.expectEqual(0, zip.crc32(""));
}

test "reads an archive written by python" {
    var bytes: [PYTHON_ZIP.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, PYTHON_ZIP);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var rows: std.ArrayList(zip.Entry) = .empty;
    try testing.expectEqual(null, try zip.read(arena.allocator(), &bytes, 1 << 20, &rows));
    try testing.expectEqual(2, rows.items.len);
    try testing.expectEqualStrings("proj/a.txt", rows.items[0].name);
    try testing.expectEqualStrings("proj/sub/b.bin", rows.items[1].name);
    try testing.expectEqualStrings("hello hello hello hello\n", rows.items[0].bytes);
    for (rows.items[1].bytes, 0..) |b, i| try testing.expectEqual(i, b);
    try testing.expectEqual(64, rows.items[1].bytes.len);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try testing.expect(std.mem.startsWith(u8, try shown(&bytes, 80, &out), "err "));
}

const Inputs = struct {
    big: []u8,
    names: [300][]u8,
    datas: [300][]u8,
    long: []u8,

    fn init(a: std.mem.Allocator) !Inputs {
        var in: Inputs = undefined;
        in.big = try a.alloc(u8, 70_000);
        for (in.big, 0..) |*b, i| b.* = @intCast((i * 7) % 251);
        for (0..300) |i| {
            in.names[i] = try std.fmt.allocPrint(a, "d{d}/f{d}.txt", .{ i % 7, i });
            var d: std.ArrayList(u8) = .empty;
            for (0..i % 5) |_| try d.print(a, "line {d}\n", .{i});
            in.datas[i] = d.items;
        }
        in.long = try a.alloc(u8, 65535);
        @memset(in.long, 'n');
        return in;
    }
};

test "golden: the writer's bytes equal the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const in = try Inputs.init(a);
    var z3: [300]zip.Entry = undefined;
    for (&z3, 0..) |*e, i| e.* = .{ .name = in.names[i], .bytes = in.datas[i] };
    const sets = [_]struct { []const u8, []const zip.Entry }{
        .{ "z0.zip", &.{} },
        .{
            "z1.zip",
            &.{ .{ .name = "a.txt", .bytes = "abcdef" }, .{ .name = "b.txt", .bytes = "xyz" } },
        },
        .{ "z2.zip", &.{
            .{ .name = "top.shcomp", .bytes = "schemify 1 shcomp\n" },
            .{ .name = "lib/\u{e9}.shprim", .bytes = "" },
            .{ .name = "data/big.bin", .bytes = in.big },
        } },
        .{ "z3.zip", &z3 },
        .{ "z4.zip", &.{.{ .name = in.long, .bytes = "x" }} },
    };
    for (sets) |s| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try testing.expectEqual(null, try zip.write(gpa, s[1], &out));
        const want = try fixture(s[0]);
        defer gpa.free(want);
        try testing.expectEqualSlices(u8, want, out.items);
        // Round trip: the reader gives the entries back.
        var rows: std.ArrayList(zip.Entry) = .empty;
        try testing.expectEqual(null, try zip.read(a, out.items, std.math.maxInt(u64), &rows));
        try testing.expectEqual(s[1].len, rows.items.len);
        for (rows.items, s[1]) |r, e| {
            try testing.expectEqualStrings(e.name, r.name);
            try testing.expectEqualSlices(u8, e.bytes, r.bytes);
        }
    }
}

test "golden: refusals and damaged archives read as recorded" {
    const want = try fixture("read.expected");
    defer gpa.free(want);
    var lines = std.mem.splitScalar(u8, want, '\n');
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    const long = try gpa.alloc(u8, 65536);
    defer gpa.free(long);
    @memset(long, 'n');
    const r1 = (try zip.write(gpa, &.{.{ .name = long, .bytes = "" }}, &out)).?;
    try got.print(gpa, "name {f}", .{r1});
    try testing.expectEqualStrings(lines.next().?, got.items);
    const many = try gpa.alloc(zip.Entry, 65535);
    defer gpa.free(many);
    @memset(many, .{ .name = "", .bytes = "" });
    got.clearRetainingCapacity();
    try got.print(gpa, "many {f}", .{(try zip.write(gpa, many, &out)).?});
    try testing.expectEqualStrings(lines.next().?, got.items);
    try testing.expectEqual(0, out.items.len);

    try writeOnly(
        &out,
        &.{ .{ .name = "a.txt", .bytes = "abcdef" }, .{ .name = "b.txt", .bytes = "xyz" } },
    );
    const a = try gpa.dupe(u8, out.items);
    defer gpa.free(a);
    for (0..a.len) |cut| {
        got.clearRetainingCapacity();
        try got.print(
            gpa,
            "cut {d} {s}",
            .{ cut, try shown(a[0..cut], std.math.maxInt(u64), &out) },
        );
        try testing.expectEqualStrings(lines.next().?, got.items);
    }
    for (0..a.len) |i| {
        a[i] ^= 0x5a;
        defer a[i] ^= 0x5a;
        got.clearRetainingCapacity();
        try got.print(gpa, "flip {d} {s}", .{ i, try shown(a, std.math.maxInt(u64), &out) });
        try testing.expectEqualStrings(lines.next().?, got.items);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const in = try Inputs.init(arena.allocator());
    try writeOnly(&out, &.{
        .{ .name = "top.shcomp", .bytes = "schemify 1 shcomp\n" },
        .{ .name = "lib/\u{e9}.shprim", .bytes = "" },
        .{ .name = "data/big.bin", .bytes = in.big },
    });
    const a2 = try gpa.dupe(u8, out.items);
    defer gpa.free(a2);
    for ([_]u64{ 0, 17, 18, 19, 69_999, 70_018, 70_019, std.math.maxInt(u64) }) |m| {
        got.clearRetainingCapacity();
        try got.print(gpa, "max {d} {s}", .{ m, try shown(a2, m, &out) });
        try testing.expectEqualStrings(lines.next().?, got.items);
    }
    try testing.expectEqualStrings("", lines.next().?);
}

test "damaged archives fail without panicking; corruption is detected" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try writeOnly(
        &out,
        &.{ .{ .name = "a.txt", .bytes = "abcdef" }, .{ .name = "b.txt", .bytes = "xyz" } },
    );
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(gpa);
    out.items[30 + 5] ^= 1; // a byte of `a.txt`'s data
    try testing.expect(
        std.mem.indexOf(u8, try shown(out.items, std.math.maxInt(u64), &s), "CRC") != null,
    );
    try testing.expect(
        std.mem.startsWith(u8, try shown("not a zip at all, just text", 1, &s), "err "),
    );
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1 << 16]u8 = undefined;
    const archive = buf[0..smith.slice(&buf)];
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: std.ArrayList(zip.Entry) = .empty;
    const bytes_max = 1 << 20;
    if (try zip.read(arena.allocator(), archive, bytes_max, &out) != null) return;
    // What reads writes an archive that reads back to the same entries.
    var again: std.ArrayList(u8) = .empty;
    if (try zip.write(arena.allocator(), out.items, &again) != null) return;
    var back: std.ArrayList(zip.Entry) = .empty;
    try testing.expectEqual(null, try zip.read(arena.allocator(), again.items, bytes_max, &back));
    try testing.expectEqual(out.items.len, back.items.len);
    for (out.items, back.items) |x, y| {
        try testing.expectEqualStrings(x.name, y.name);
        try testing.expectEqualSlices(u8, x.bytes, y.bytes);
    }
}

test "fuzz: the reader is total and what reads re-reads after writing" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const raw = try arena.allocator().alloc(u8, PYTHON_ZIP.len / 2);
    _ = try std.fmt.hexToBytes(raw, PYTHON_ZIP);
    const seed = try arena.allocator().alloc(u8, 4 + raw.len);
    std.mem.writeInt(u32, seed[0..4], @intCast(raw.len), .little);
    @memcpy(seed[4..], raw);
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{seed} });
}

/// A raw deflate stream of `raw` as stored blocks of at most 30 000 bytes.
fn storedDeflate(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    assert(raw.len < 1 << 24);
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (true) { // bound: one block per 30 000 bytes, the last reaches `raw.len`
        const n = @min(raw.len - at, 30_000);
        const last = at + n == raw.len;
        var head: [5]u8 = undefined;
        head[0] = @intFromBool(last);
        std.mem.writeInt(u16, head[1..3], @intCast(n), .little);
        std.mem.writeInt(u16, head[3..5], ~@as(u16, @intCast(n)), .little);
        try out.appendSlice(a, &head);
        try out.appendSlice(a, raw[at..][0..n]);
        at += n;
        if (last) return out.items;
    }
}

const Deflated = struct { name: []const u8, deflate: []const u8, raw: []const u8 };

/// An archive whose every entry is method 8 over the given raw deflate stream.
fn deflatedArchive(a: std.mem.Allocator, parts: []const Deflated) ![]u8 {
    assert(parts.len < zip.ENTRIES_MAX);
    var out: std.ArrayList(u8) = .empty;
    var dir: std.ArrayList(u8) = .empty;
    for (parts) |p| {
        var head: [zip.LOCAL_LEN]u8 = @splat(0);
        std.mem.writeInt(u32, head[0..4], zip.LOCAL, .little);
        std.mem.writeInt(u16, head[26..28], @intCast(p.name.len), .little);
        var cen: [zip.CENTRAL_LEN]u8 = @splat(0);
        std.mem.writeInt(u32, cen[0..4], zip.CENTRAL, .little);
        std.mem.writeInt(u16, cen[10..12], 8, .little);
        std.mem.writeInt(u32, cen[16..20], zip.crc32(p.raw), .little);
        std.mem.writeInt(u32, cen[20..24], @intCast(p.deflate.len), .little);
        std.mem.writeInt(u32, cen[24..28], @intCast(p.raw.len), .little);
        std.mem.writeInt(u16, cen[28..30], @intCast(p.name.len), .little);
        std.mem.writeInt(u32, cen[42..46], @intCast(out.items.len), .little);
        try out.appendSlice(a, &head);
        try out.appendSlice(a, p.name);
        try out.appendSlice(a, p.deflate);
        try dir.appendSlice(a, &cen);
        try dir.appendSlice(a, p.name);
    }
    var end: [zip.END_LEN]u8 = @splat(0);
    std.mem.writeInt(u32, end[0..4], zip.END, .little);
    std.mem.writeInt(u16, end[10..12], @intCast(parts.len), .little);
    std.mem.writeInt(u32, end[12..16], @intCast(dir.items.len), .little);
    std.mem.writeInt(u32, end[16..20], @intCast(out.items.len), .little);
    try out.appendSlice(a, dir.items);
    try out.appendSlice(a, &end);
    return out.items;
}

test "several deflated entries read back whole through one shared inflate window" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const hello_raw = "hello hello hello hello\n";
    // CPython's deflate of `hello_raw` (PYTHON_ZIP's `proj/a.txt`): it holds back references.
    // Catches output that aliases the shared window, or decoder state kept between entries
    // (stale window bytes themselves are unreachable: a match before the start is an error).
    var hello: [11]u8 = undefined;
    _ = try std.fmt.hexToBytes(&hello, "cb48cdc9c957c84027b900");
    const big = try a.alloc(u8, 70_000); // more than one window's worth, several blocks
    for (big, 0..) |*b, i| b.* = @intCast((i * 7) % 251);
    const parts = [_]Deflated{
        .{ .name = "a", .deflate = &hello, .raw = hello_raw },
        .{ .name = "big", .deflate = try storedDeflate(a, big), .raw = big },
        .{ .name = "xyz", .deflate = try storedDeflate(a, "xyz"), .raw = "xyz" },
        .{ .name = "again", .deflate = &hello, .raw = hello_raw },
        .{ .name = "empty", .deflate = try storedDeflate(a, ""), .raw = "" },
    };
    const archive = try deflatedArchive(a, &parts);
    var rows: std.ArrayList(zip.Entry) = .empty;
    try testing.expectEqual(null, try zip.read(a, archive, 1 << 20, &rows));
    try testing.expectEqual(parts.len, rows.items.len);
    for (parts, rows.items) |p, got| {
        try testing.expectEqualStrings(p.name, got.name);
        try testing.expectEqualSlices(u8, p.raw, got.bytes);
    }
}
