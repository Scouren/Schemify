//! The zip reader: every file entry in central-directory order, directory entries skipped, stored
//! and deflated only, each CRC checked, total output capped by the caller. Field reads happen in
//! this order, so a damaged archive names the same first fault with the same text (golden
//! `tests/fixtures/cli/zip/read.expected`). Cost: one pass over the central directory; output
//! bounded by `bytes_max`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const zip = @import("zip.zig");
const Entry = zip.Entry;

/// Why an archive did not read; `format` gives the text (a deflate fault names Zig's error instead
/// of miniz_oxide's).
pub const ReadError = union(enum) {
    no_end,
    zip64_archive,
    cd_outside,
    bad_central: u64,
    encrypted: []const u8,
    zip64_entry: []const u8,
    too_much: u64,
    bad_local: []const u8,
    stored_sizes: []const u8,
    deflate: struct { name: []const u8, why: []const u8 },
    method: struct { name: []const u8, m: u16 },
    size: struct { name: []const u8, got: u64, want: u64 },
    crc: []const u8,
    truncated: struct { len: u64, at: u64 },

    // tidy: allow-fn(missing-assertion) a text table over a tagged union: nothing to check
    pub fn format(e: ReadError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(@typeInfo(ReadError).@"union".field_names.len == 14);
        assert(w.buffer.len > 0 or w.end == 0);
        switch (e) {
            .no_end => try w.writeAll("not a zip archive (no end record)"),
            .zip64_archive => try w.writeAll("zip64 archives are not supported"),
            .cd_outside => try w.writeAll("central directory outside the archive"),
            .bad_central => |at| try w.print("bad central header at {d}", .{at}),
            .encrypted => |n| try w.print("{s}: encrypted entries are not supported", .{n}),
            .zip64_entry => |n| try w.print("{s}: zip64 entries are not supported", .{n}),
            .too_much => |m| try w.print("more than {d} bytes uncompressed", .{m}),
            .bad_local => |n| try w.print("{s}: bad local header", .{n}),
            .stored_sizes => |n| try w.print("{s}: stored sizes differ", .{n}),
            .deflate => |d| try w.print("{s}: deflate: {s}", .{ d.name, d.why }),
            .method => |d| try w.print(
                "{s}: compression method {d} is not supported",
                .{ d.name, d.m },
            ),
            .size => |d| try w.print("{s}: {d} bytes, header says {d}", .{ d.name, d.got, d.want }),
            .crc => |n| try w.print("{s}: CRC mismatch", .{n}),
            .truncated => |d| try w.print(
                "truncated archive (need {d} bytes at {d})",
                .{ d.len, d.at },
            ),
        }
    }
};

const Fail = error{Bad};

const Cursor = struct {
    a: []const u8,
    why: ReadError = .no_end,

    fn fail(c: *Cursor, e: ReadError) Fail {
        assert(c.why == .no_end);
        c.why = e;
        return error.Bad;
    }

    fn slice(c: *Cursor, at: u64, len: u64) Fail![]const u8 {
        assert(len <= std.math.maxInt(u32));
        if (at > c.a.len or len > c.a.len - at) return c.fail(
            .{ .truncated = .{ .len = len, .at = at } },
        );
        assert(at + len <= c.a.len);
        return c.a[@intCast(at)..][0..@intCast(len)];
    }

    fn int(c: *Cursor, comptime T: type, at: u64) Fail!T {
        comptime assert(@sizeOf(T) <= 4);
        const s = try c.slice(at, @sizeOf(T));
        assert(s.len == @sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }
};

/// Appends every file entry of `archive` to `out`. Stored data borrows `archive`; inflated
/// data and names that are not UTF-8 (repaired with U+FFFD) live in `arena`. Returns null on
/// success, else the first fault (`out` keeps the entries before it).
pub fn read(
    arena: Allocator,
    archive: []const u8,
    bytes_max: u64,
    out: *std.ArrayList(Entry),
) Allocator.Error!?ReadError {
    assert(out.items.len < std.math.maxInt(u32));
    assert(out.items.len <= out.capacity);
    var c: Cursor = .{ .a = archive };
    entries(arena, &c, bytes_max, out) catch |e| switch (e) {
        error.Bad => return c.why,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return null;
}

fn entries(arena: Allocator, c: *Cursor, bytes_max: u64, out: *std.ArrayList(Entry)) !void {
    const end = findEnd(c.a) orelse return c.fail(.no_end);
    const count = try c.int(u16, end + 10);
    const cd_len = try c.int(u32, end + 12);
    const cd_offset = try c.int(u32, end + 16);
    if (count > zip.ENTRIES_MAX or cd_offset == std.math.maxInt(u32)) return c.fail(.zip64_archive);
    if (@as(u64, cd_offset) + cd_len > end) return c.fail(.cd_outside);
    try out.ensureUnusedCapacity(arena, count);
    const first = out.items.len;
    var total: u64 = 0;
    var window: ?[]u8 = null; // one inflate window for every deflated entry
    var at: u64 = cd_offset;
    for (0..count) |_| {
        if (try c.int(u32, at) != zip.CENTRAL) return c.fail(.{ .bad_central = at });
        const flags = try c.int(u16, at + 8);
        const method = try c.int(u16, at + 10);
        const crc = try c.int(u32, at + 16);
        const packed_len = try c.int(u32, at + 20);
        const size = try c.int(u32, at + 24);
        const name_len = try c.int(u16, at + 28);
        const skip = @as(u64, try c.int(u16, at + 30)) + try c.int(u16, at + 32);
        const local = try c.int(u32, at + 42);
        const raw = try c.slice(at + zip.CENTRAL_LEN, name_len);
        const name = if (std.unicode.utf8ValidateSlice(raw))
            raw
        else
            try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(raw)});
        at += zip.CENTRAL_LEN + @as(u64, name_len) + skip;
        if (std.mem.endsWith(u8, name, "/")) continue; // a directory
        if (flags & 1 != 0) return c.fail(.{ .encrypted = name });
        const max32 = std.math.maxInt(u32);
        if (packed_len == max32 or size == max32) return c.fail(.{ .zip64_entry = name });
        total +|= size;
        if (total > bytes_max) return c.fail(.{ .too_much = bytes_max });
        if (try c.int(u32, local) != zip.LOCAL) return c.fail(.{ .bad_local = name });
        const data_at = @as(u64, local) + zip.LOCAL_LEN + try c.int(u16, local + 26) +
            try c.int(u16, local + 28);
        const data = try c.slice(data_at, packed_len);
        const bytes: []const u8 = switch (method) {
            0 => if (packed_len == size) data else return c.fail(.{ .stored_sizes = name }),
            8 => try inflate(arena, c, &window, name, data, size),
            else => return c.fail(.{ .method = .{ .name = name, .m = method } }),
        };
        if (bytes.len != size) {
            return c.fail(.{ .size = .{ .name = name, .got = bytes.len, .want = size } });
        }
        if (zip.crc32(bytes) != crc) return c.fail(.{ .crc = name });
        out.appendAssumeCapacity(.{ .name = name, .bytes = bytes });
    }
    assert(out.items.len - first <= count);
    assert(total <= bytes_max);
}

/// Raw deflate of `data`, at most `size` bytes out. `window` is the decoder's history buffer,
/// allocated in `arena` on the first call and reused.
fn inflate(
    arena: Allocator,
    c: *Cursor,
    window: *?[]u8,
    name: []const u8,
    data: []const u8,
    size: u32,
) ![]u8 {
    assert(data.len <= std.math.maxInt(u32));
    const flate = std.compress.flate;
    if (window.* == null) window.* = try arena.alloc(u8, flate.max_window_len);
    var in: std.Io.Reader = .fixed(data);
    var d: flate.Decompress = .init(&in, .raw, window.*.?);
    const buf = try arena.alloc(u8, @as(usize, size) + 1);
    const n = d.reader.readSliceShort(buf) catch {
        const why = if (d.err) |e| @errorName(e) else "ReadFailed";
        return c.fail(.{ .deflate = .{ .name = name, .why = why } });
    };
    if (n > size) return c.fail(.{ .deflate = .{ .name = name, .why = "HasMoreOutput" } });
    assert(n <= size);
    return buf[0..n];
}

/// Offset of the end record: the last signature whose comment length reaches exactly the end.
fn findEnd(a: []const u8) ?u64 {
    assert(zip.END_LEN == 22);
    if (a.len < zip.END_LEN) return null;
    const last = a.len - zip.END_LEN;
    const first = last -| std.math.maxInt(u16);
    var i = last + 1;
    // Bounded: at most 65 536 candidates.
    while (i > first) {
        i -= 1;
        if (std.mem.readInt(u32, a[i..][0..4], .little) != zip.END) continue;
        const comment = std.mem.readInt(u16, a[i + 20 ..][0..2], .little);
        if (i + zip.END_LEN + comment == a.len) {
            assert(i + zip.END_LEN <= a.len);
            return i;
        }
    }
    return null;
}
