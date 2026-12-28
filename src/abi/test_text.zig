//! Tests of `text.zig`: its proptests as seeded xorshift loops, plus the goldens in
//! `tests/fixtures/abi/` (push_value, push_verbatim, need_num).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const text = @import("text.zig");
const golden = @import("golden.zig");

fn collect(arena: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = text.values(s);
    while (try it.next(arena)) |v| try out.append(arena, v.bytes);
    return out.items;
}

fn expectValues(s: []const u8, want: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try collect(arena.allocator(), s);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

fn expectBad(s: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.Parse, collect(arena.allocator(), s));
}

test "values lex bare quoted and escapes" {
    try expectValues("a b:c  \"d e\"\t-1.5", &.{ "a", "b:c", "d e", "-1.5" });
    try expectValues("\"x\\\"y\\\\z\\n\\t\\u{41}\"", &.{"x\"y\\z\n\tA"});
    try expectValues("", &.{});
    try expectValues("   ", &.{});
    var plain = text.values("\"plain\"");
    try testing.expectEqualStrings("plain", try plain.needPlain());
    const bad = [_][]const u8{
        "\"open", "a\"b", "#x", "|x", "\"\\q\"", "\"\\u{}\"", "\"\\u{1234567}\"", "\"\\u{d800}\"",
    };
    for (bad) |s| try expectBad(s);
}

test "body lines classify" {
    try testing.expectEqualStrings("x y", (try text.bodyLine("  | x y")).verbatim);
    try testing.expectEqualStrings("", (try text.bodyLine("  |")).verbatim);
    try testing.expectError(error.Parse, text.bodyLine("  |x"));
    const attr = (try text.bodyLine("  vary a 1")).attr;
    try testing.expectEqualStrings("vary", attr.word);
    try testing.expectEqualStrings("a 1", attr.values);
    try testing.expect(try text.bodyLine("  # c") == .comment);
    try testing.expect(try text.bodyLine("   ") == .blank);
    try testing.expectError(error.Parse, text.bodyLine("top"));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try text.verbatimBody(&out, testing.allocator, "  | a\n  |\n  | b\n");
    try testing.expectEqualStrings("a\n\nb", out.items);
    out.clearRetainingCapacity();
    try testing.expectError(error.Parse, text.verbatimBody(&out, testing.allocator, "  attr 1"));
    try testing.expectEqual(0, out.items.len);
}

test "chunks split records" {
    const s = "# c\nlog info a\n\ncontribute ui\n  | node x item\n\n  | y\nrun a b c\n" ++
        "  vary v 1\n  orphan\ntimer 1 2";
    var it = text.chunks(s);
    try testing.expectEqualStrings("log info a", it.next().?);
    try testing.expectEqualStrings("contribute ui\n  | node x item\n\n  | y", it.next().?);
    try testing.expectEqualStrings("run a b c\n  vary v 1\n  orphan", it.next().?);
    try testing.expectEqualStrings("timer 1 2", it.next().?);
    try testing.expectEqual(null, it.next());
    var orphan = text.chunks("  orphan\nlog info x");
    try testing.expectEqualStrings("  orphan", orphan.next().?);
    var none = text.chunks("\n\n# only\n");
    try testing.expectEqual(null, none.next());
}

test "rust integer and float grammars" {
    try testing.expectEqual(1, text.parseRustInt(u32, "+1").?);
    try testing.expectEqual(1, text.parseRustInt(u32, "01").?);
    try testing.expectEqual(null, text.parseRustInt(u32, "-0"));
    try testing.expectEqual(0, text.parseRustInt(i32, "-0").?);
    try testing.expectEqual(null, text.parseRustInt(u32, "1_0"));
    try testing.expectEqual(null, text.parseRustInt(u32, "+"));
    try testing.expectEqual(null, text.parseRustInt(u32, "4294967296"));
    try testing.expectEqual(std.math.minInt(i32), text.parseRustInt(i32, "-2147483648").?);
    try testing.expectEqual(null, text.parseRustFloat("0x1p3"));
    try testing.expectEqual(null, text.parseRustFloat("1_0"));
    try testing.expectEqual(null, text.parseRustFloat("."));
    try testing.expectEqual(5.0, text.parseRustFloat("5.").?);
    try testing.expectEqual(0.5, text.parseRustFloat(".5").?);
    try testing.expect(std.math.isInf(text.parseRustFloat("-Infinity").?));
}

test "trim and truncate follow rust" {
    try testing.expectEqualStrings("x", text.trimRust("\u{3000} x\u{85}\n"));
    try testing.expectEqualStrings("\u{200b}", text.trimRust("\u{200b}"));
    try testing.expectEqualStrings("h", text.truncateUtf8("héllo", 2));
    try testing.expectEqualStrings("hé", text.truncateUtf8("héllo", 3));
    try testing.expectEqualStrings("ab", text.truncateUtf8("ab", 9));
}

const Rng = struct {
    s: u64,
    fn next(r: *Rng) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s;
    }
    fn below(r: *Rng, n: u64) u64 {
        return r.next() % n;
    }
};

/// A random UTF-8 string of up to 24 chars: ASCII (controls included) or a few multi-byte.
fn randomString(r: *Rng, buf: []u8) []const u8 {
    const pool = [_][]const u8{ "é", "ü", "\u{85}", "\u{3000}", "\u{1f600}", "\u{feff}" };
    var n: usize = 0;
    const chars = r.below(25);
    for (0..chars) |_| {
        if (r.below(5) == 0) {
            const p = pool[r.below(pool.len)];
            @memcpy(buf[n..][0..p.len], p);
            n += p.len;
        } else {
            buf[n] = @intCast(r.below(0x80));
            n += 1;
        }
    }
    assert(n <= buf.len);
    return buf[0..n];
}

test "push_value round trips (seeded)" {
    var r: Rng = .{ .s = 0x9e37_79b9_7f4a_7c15 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [128]u8 = undefined;
    for (0..10_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const v = randomString(&r, &buf);
        var out: std.ArrayList(u8) = .empty;
        try text.pushValue(&out, a, v);
        const got = try collect(a, out.items);
        try testing.expectEqual(1, got.len);
        try testing.expectEqualStrings(v, got[0]);
    }
}

test "verbatim round trips (seeded)" {
    var r: Rng = .{ .s = 0x2545_f491_4f6c_dd1d };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (0..10_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var body: std.ArrayList(u8) = .empty;
        for (0..1 + r.below(5)) |i| {
            if (i > 0) try body.append(a, '\n');
            for (0..r.below(17)) |_| {
                var b: u8 = @intCast(0x20 + r.below(0x5f));
                if (r.below(8) == 0) b = '\t';
                try body.append(a, b);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        try text.pushVerbatim(&out, a, body.items);
        var back: std.ArrayList(u8) = .empty;
        try text.verbatimBody(&back, a, out.items);
        const strip = if (std.mem.endsWith(u8, body.items, "\n"))
            body.items[0 .. body.items.len - 1]
        else
            body.items;
        try testing.expectEqualStrings(strip, back.items);
    }
}

test "lexers never panic (seeded)" {
    var r: Rng = .{ .s = 0xdead_beef_cafe_f00d };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    for (0..10_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const n = r.below(256);
        const alphabet = " \t\n\r\"\\#|u{}abc019:.";
        for (buf[0..n]) |*b| b.* = if (r.below(3) == 0)
            @intCast(r.below(256))
        else
            alphabet[r.below(alphabet.len)];
        var it = text.chunks(buf[0..n]);
        while (it.next()) |chunk| {
            try testing.expect(chunk.len > 0);
            if (!std.unicode.utf8ValidateSlice(chunk)) continue;
            _ = collect(a, chunk) catch {};
            var ls = text.lines(chunk);
            while (ls.next()) |line| _ = text.bodyLine(line) catch {};
            var out: std.ArrayList(u8) = .empty;
            text.verbatimBody(&out, a, chunk) catch {};
        }
    }
}

test "golden: push_value" {
    const cases = golden.load(testing.allocator, "push_value.txt") orelse return error.NoGolden;
    defer golden.free(testing.allocator, cases);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (cases.rows) |row| {
        out.clearRetainingCapacity();
        try text.pushValue(&out, testing.allocator, row.input);
        try testing.expectEqualStrings(row.output, out.items);
    }
}

test "golden: push_verbatim" {
    const cases = golden.load(testing.allocator, "push_verbatim.txt") orelse return error.NoGolden;
    defer golden.free(testing.allocator, cases);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (cases.rows) |row| {
        out.clearRetainingCapacity();
        try text.pushVerbatim(&out, testing.allocator, row.input);
        try testing.expectEqualStrings(row.output, out.items);
    }
}

fn numOk(prefix: []const u8, s: []const u8, want: []const u8) !bool {
    if (std.mem.eql(u8, prefix, "f64")) {
        const got = text.parseRustFloat(s) orelse return false;
        const w = try std.fmt.parseFloat(f64, want);
        if (std.math.isNan(w)) return std.math.isNan(got);
        try testing.expectEqual(w, got);
        return true;
    }
    inline for (.{ u8, u32, i32 }) |T| {
        if (std.mem.eql(u8, prefix, @typeName(T))) {
            const got = text.parseRustInt(T, s) orelse return false;
            try testing.expectEqual(try std.fmt.parseInt(T, want, 10), got);
            return true;
        }
    }
    return error.UnknownType;
}

test "golden: need_num" {
    const cases = golden.load(testing.allocator, "need_num.txt") orelse return error.NoGolden;
    defer golden.free(testing.allocator, cases);
    for (cases.rows) |row| {
        const want_ok = std.mem.startsWith(u8, row.output, "ok ");
        const want = if (want_ok) row.output[3..] else "";
        const ok = try numOk(row.prefix, row.input, want);
        if (ok != want_ok) std.debug.print("{s} \"{s}\"\n", .{ row.prefix, row.input });
        try testing.expectEqual(want_ok, ok);
    }
}

test "golden: fault texts quote strings as Rust Debug" {
    const abi = @import("abi.zig");
    const gpa = testing.allocator;
    const cases = golden.load(gpa, "debug_str.txt") orelse return error.NoGolden;
    defer golden.free(gpa, cases);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var items: std.ArrayList([]const u8) = .empty;
    defer items.deinit(gpa);
    var lists: usize = 0;
    for (cases.rows) |row| {
        out.clearRetainingCapacity();
        if (std.mem.eql(u8, row.prefix, "list")) {
            items.clearRetainingCapacity();
            if (row.input.len > 0) {
                var it = std.mem.splitScalar(u8, row.input, 0x1f);
                while (it.next()) |item| try items.append(gpa, item);
            }
            try abi.debugStrings(&out, gpa, items.items);
            lists += 1;
        } else {
            try testing.expectEqualStrings("str", row.prefix);
            try out.print(gpa, "{f}", .{abi.DebugStr{ .s = row.input }});
        }
        try testing.expectEqualStrings(row.output, out.items);
    }
    try testing.expectEqual(@as(usize, 3), lists);
}
