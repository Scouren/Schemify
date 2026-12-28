//! `zip`: project archives in and out. The writer stores entries uncompressed with the fixed DOS
//! stamp 1980-01-01, so the same entries give the same bytes on every target. The reader takes
//! stored and deflated entries and checks every CRC; every malformed archive is a `ReadError` row,
//! never a crash.
//!
//! Data: in, `Entry` rows (name with `/` separators, bytes); out, one archive. At most
//! `ENTRIES_MAX` entries, 4 GiB per archive, 65 535-byte names (no zip64). Read entries borrow
//! the archive's bytes when stored; inflated data and repaired names go in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Entries per archive: below the 16-bit count's zip64 marker.
pub const ENTRIES_MAX: usize = 0xfffe;

/// Local file header signature.
pub const LOCAL: u32 = 0x0403_4b50;
/// Central directory header signature.
pub const CENTRAL: u32 = 0x0201_4b50;
/// End-of-central-directory signature.
pub const END: u32 = 0x0605_4b50;
/// Version 2.0, also the "made by" version.
const VERSION: u16 = 20;
/// General-purpose flag bit 11: names are UTF-8.
const UTF8: u16 = 1 << 11;
/// 1980-01-01, the DOS epoch.
const DOS_DATE: u16 = (1 << 5) | 1;
/// Fixed-size part of a local file header.
pub const LOCAL_LEN = 30;
/// Fixed-size part of a central directory header.
pub const CENTRAL_LEN = 46;
/// Fixed-size part of the end-of-central-directory record.
pub const END_LEN = 22;
const COMMON_LEN = 26;

comptime {
    assert(ENTRIES_MAX < std.math.maxInt(u16));
    assert(LOCAL_LEN == 4 + COMMON_LEN);
    assert(CENTRAL_LEN == 4 + 2 + COMMON_LEN + 3 * 2 + 4 + 4);
}

/// One file of an archive.
pub const Entry = struct { name: []const u8, bytes: []const u8 };

/// Why `write` refused; `format` gives the text.
const WriteError = union(enum) {
    too_many,
    too_big,
    /// The path whose name is past 65 535 bytes.
    name_too_long: []const u8,

    pub fn format(e: WriteError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(ENTRIES_MAX < std.math.maxInt(u16));
        if (e == .name_too_long) assert(e.name_too_long.len > std.math.maxInt(u16));
        switch (e) {
            .too_many => try w.print("more than {d} files", .{ENTRIES_MAX}),
            .too_big => try w.writeAll("archive past 4 GiB"),
            .name_too_long => |p| try w.print("{s}: name too long", .{p}),
        }
    }
};

/// The archive's exact length for `entries`, or the refusal.
fn plan(entries: []const Entry) union(enum) { ok: usize, err: WriteError } {
    assert(@sizeOf(usize) >= 4);
    if (entries.len > ENTRIES_MAX) return .{ .err = .too_many };
    var size: u64 = END_LEN;
    for (entries) |e| size += LOCAL_LEN + CENTRAL_LEN + 2 * @as(u64, e.name.len) + e.bytes.len;
    if (size > std.math.maxInt(u32)) return .{ .err = .too_big };
    for (entries) |e| {
        if (e.name.len > std.math.maxInt(u16)) return .{ .err = .{ .name_too_long = e.name } };
    }
    assert(size >= END_LEN);
    return .{ .ok = @intCast(size) };
}

/// Appends `entries` as a stored archive, in the order given, to `out`; null on success.
/// Refusals (too many entries, a name past 65 535 bytes, past 4 GiB) leave `out` unchanged.
pub fn write(gpa: Allocator, entries: []const Entry, out: *std.ArrayList(u8)) !?WriteError {
    assert(out.items.len <= out.capacity);
    const size = switch (plan(entries)) {
        .ok => |s| s,
        .err => |e| return e,
    };
    try out.ensureUnusedCapacity(gpa, size);
    const base = out.items.len;
    var central: std.ArrayList(u8) = .empty;
    defer central.deinit(gpa);
    var names: usize = 0;
    for (entries) |e| names += e.name.len;
    try central.ensureTotalCapacity(gpa, entries.len * CENTRAL_LEN + names);
    for (entries) |e| {
        const len: u32 = @intCast(e.bytes.len);
        const common = commonFields(crc32(e.bytes), len, @intCast(e.name.len));
        const offset: u32 = @intCast(out.items.len - base);
        le(out, u32, LOCAL);
        out.appendSliceAssumeCapacity(&common);
        out.appendSliceAssumeCapacity(e.name);
        out.appendSliceAssumeCapacity(e.bytes);
        le(&central, u32, CENTRAL);
        le(&central, u16, VERSION); // made by
        central.appendSliceAssumeCapacity(&common);
        for (0..3) |_| le(&central, u16, 0); // comment, disk, internal attributes
        le(&central, u32, 0); // external attributes
        le(&central, u32, offset);
        central.appendSliceAssumeCapacity(e.name);
    }
    const count: u16 = @intCast(entries.len);
    const cd_offset: u32 = @intCast(out.items.len - base);
    out.appendSliceAssumeCapacity(central.items);
    le(out, u32, END);
    for ([_]u16{ 0, 0, count, count }) |v| le(out, u16, v);
    le(out, u32, @intCast(central.items.len));
    le(out, u32, cd_offset);
    le(out, u16, 0); // comment length
    assert(out.items.len - base == size);
    return null;
}

/// The 26 bytes a local and a central header share, from "version needed" on.
fn commonFields(crc: u32, len: u32, name_len: u16) [COMMON_LEN]u8 {
    var c: [COMMON_LEN]u8 = undefined;
    const halves = [_]u16{ VERSION, UTF8, 0, 0, DOS_DATE };
    for (halves, 0..) |v, i| std.mem.writeInt(u16, c[2 * i ..][0..2], v, .little);
    for ([_]u32{ crc, len, len }, 0..) |v, i| std.mem.writeInt(
        u32,
        c[10 + 4 * i ..][0..4],
        v,
        .little,
    );
    std.mem.writeInt(u16, c[22..24], name_len, .little);
    std.mem.writeInt(u16, c[24..26], 0, .little); // extra field length
    assert(std.mem.readInt(u16, c[0..2], .little) == VERSION);
    assert(std.mem.readInt(u32, c[10..14], .little) == crc);
    return c;
}

fn le(list: *std.ArrayList(u8), comptime T: type, v: T) void {
    comptime assert(@sizeOf(T) <= 4);
    assert(list.unusedCapacitySlice().len >= @sizeOf(T));
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    list.appendSliceAssumeCapacity(&b);
}

/// The CRC-32 (IEEE 802.3, reflected) zip uses.
pub fn crc32(bytes: []const u8) u32 {
    assert(bytes.len <= std.math.maxInt(u32));
    const c = std.hash.Crc32.hash(bytes);
    assert(bytes.len > 0 or c == 0);
    return c;
}

comptime {
    @setEvalBranchQuota(10_000);
    assert(std.hash.Crc32.hash("123456789") == 0xcbf4_3926);
    assert(std.hash.Crc32.hash("") == 0);
}

pub const read = @import("read.zig").read;
pub const ReadError = @import("read.zig").ReadError;
