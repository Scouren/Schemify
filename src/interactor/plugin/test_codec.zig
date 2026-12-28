//! Differential tests of `abi.text` against `entity/format`, the reader every Schemify file goes
//! through. The abi keeps its own copy of the codec so it stays a leaf; these keep the copy equal
//! to the original: the same word rule, and every value `pushValue` writes reads back through the
//! format reader as the value written. The proptests run as seeded xorshift loops. Lives in the
//! plugin unit because it is the one that imports both `abi` and `format`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const abi = @import("../../abi/abi.zig");
const format = @import("../../entity/format/format.zig");

/// Header of a forward-compatible lockfile (contributions.zig `lex_header`).
const lex_header = "schemify 65535 lock\n";

/// The pieces of the `text_strategy`: words, specials, controls and non-ASCII.
const atoms = blk: {
    var a: []const []const u8 = &.{ "é", "ß", "\u{1F600}" };
    for ("aZ09_.:- \t\"\\#|{}\x7f") |c| a = a ++ [_][]const u8{&[_]u8{c}};
    for (0..0x20) |c| a = a ++ [_][]const u8{&[_]u8{c}};
    break :blk a;
};

const Rng = struct {
    s: u64,

    fn next(r: *Rng) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        assert(r.s != 0);
        return r.s;
    }
};

/// A string of 0..12 atoms (`[...]{0,12}`).
fn sample(r: *Rng, buf: *[12 * 4]u8) []const u8 {
    const n: usize = @intCast(r.next() % 13);
    var len: usize = 0;
    for (0..n) |_| {
        const atom = atoms[@intCast(r.next() % atoms.len)];
        @memcpy(buf[len..][0..atom.len], atom);
        len += atom.len;
    }
    assert(len <= buf.len);
    return buf[0..len];
}

const cases = 10_000;

test "is_word agrees with format" {
    var r: Rng = .{ .s = 0x2545_f491_4f6c_dd1d };
    var buf: [12 * 4]u8 = undefined;
    for (0..cases) |_| {
        const s = sample(&r, &buf);
        try testing.expectEqual(format.isWord(s), abi.text.isWord(s));
    }
}

test "push_value reads back through format" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var r: Rng = .{ .s = 0x9e37_79b9_7f4a_7c15 };
    var buf: [12 * 4]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    var bare: usize = 0;
    for (0..cases) |_| {
        _ = arena.reset(.retain_capacity);
        const value = sample(&r, &buf);
        line.clearRetainingCapacity();
        try line.appendSlice(gpa, lex_header ++ "argv ");
        try abi.text.pushValue(&line, gpa, value);
        try line.append(gpa, '\n');
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        const doc = try format.parse(arena.allocator(), line.items, &diags);
        try testing.expectEqual(@as(u32, 2), doc.recordCount());
        try testing.expectEqualStrings(value, doc.field(1, 0).?);
        try testing.expectEqual(@as(?[]const u8, null), doc.field(1, 1));
        const written = line.items[lex_header.len + "argv ".len .. line.items.len - 1];
        const is_bare = std.mem.eql(u8, written, value);
        try testing.expectEqual(abi.text.isBare(value), is_bare);
        bare += @intFromBool(is_bare);
    }
    try testing.expect(bare > 0 and bare < cases); // both branches exercised
}
