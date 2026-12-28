//! The goldens: every case of `json.cases` decodes and re-encodes, and every f64 of `numbers.cases`
//! writes as the `{:?}`-based form.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const json = @import("json.zig");
const u = @import("test_util.zig");

const gpa = testing.allocator;

fn text(t: *const json.Tree, n: json.Node, out: *std.ArrayList(u8)) ![]const u8 {
    assert(n < t.len());
    assert(out.items.len <= out.capacity);
    out.clearRetainingCapacity();
    try json.write(t, n, gpa, out);
    return out.items;
}

/// The encoding of `src` decoded, or `err <at> <what>`.
fn decoded(src: []const u8, out: *std.ArrayList(u8)) ![]const u8 {
    assert(src.len < 1 << 26);
    assert(out.items.len <= out.capacity);
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    out.clearRetainingCapacity();
    switch (try json.parse(&t, gpa, src)) {
        .ok => |n| try json.write(&t, n, gpa, out),
        .err => |e| try out.print(gpa, "err {d} {s}", .{ e.at, e.what.text() }),
    }
    return out.items;
}

test "parse accepts RFC 8259 and refuses the rest" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const ok = [_][2][]const u8{
        .{ "  null ", "null" },
        .{ "-0.5e2", "-50" },
        .{ "\"a\\u00e9\\ud83d\\ude00\\n\"", "\"a\u{e9}\u{1f600}\\n\"" },
        .{ "{\"a\":[1,true],\"a\":{}}", "{\"a\":[1,true],\"a\":{}}" },
    };
    for (ok) |c| try testing.expectEqualStrings(c[1], try decoded(c[0], &out));
    const deep_bytes: [json.DEPTH_MAX + 1]u8 = @splat(0x5b);
    const deep: []const u8 = &deep_bytes;
    const bad = [_][]const u8{
        "",         "01",      "1.",          "-",           "1e",
        "+1",       "1e999",   "nul",         "[1,]",        "{\"a\" 1}",
        "{a:1}",    "\"\\x\"", "\"\\ud800\"", "\"\\u12g4\"", "\"\\u+123\"",
        "\"a\nb\"", "1 2",     deep,
    };
    for (bad) |b| try testing.expect(std.mem.startsWith(u8, try decoded(b, &out), "err "));
}

test "numbers write in their shortest exact form" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 0.0, "0" },
        .{ -3.0, "-3" },
        .{ 9_007_199_254_740_991.0, "9007199254740991" },
        .{ 9_007_199_254_740_992.0, "9007199254740992.0" },
        .{ 0.5, "0.5" },
        .{ std.math.nan(f64), "null" },
        .{ std.math.inf(f64), "null" },
    };
    var buf: [json.number_max]u8 = undefined;
    for (cases) |c| try testing.expectEqualStrings(c[1], json.number(&buf, c[0]));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try json.writeStr("\x01\"\t", gpa, &out);
    try testing.expectEqualStrings("\"\\u0001\\\"\\t\"", out.items);
}

test "json round trips" {
    var r: u.Rng = .{ .s = 0x5eed };
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    var back: json.Tree = .empty;
    defer back.deinit(gpa);
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    for (0..2000) |_| {
        t.reset();
        back.reset();
        const v = try u.value(&t, &r, 4);
        const s = try text(&t, v, &a);
        try testing.expect(std.mem.indexOfScalar(u8, s, '\n') == null);
        const n = (try json.parse(&back, gpa, s)).ok;
        try testing.expectEqualStrings(s, try text(&back, n, &b));
    }
}

test "deep input fails without recursion" {
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    const deep = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(deep);
    @memset(deep, '[');
    const e = (try json.parse(&t, gpa, deep)).err;
    try testing.expectEqual(json.What.too_deep, e.what);
    try testing.expectEqual(64, e.at);
}

test "golden: every case decodes and encodes as recorded" {
    const cases = try u.fixture("json.cases");
    defer gpa.free(cases);
    const want = try u.fixture("json.expected");
    defer gpa.free(want);
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var lines = std.mem.splitScalar(u8, cases, '\n');
    var wants = std.mem.splitScalar(u8, want, '\n');
    var n: u32 = 0;
    while (lines.next()) |line| {
        const w = wants.next().?;
        if (line.len == 0 and w.len == 0) break;
        try u.unesc(line, &src);
        got.clearRetainingCapacity();
        if (!std.unicode.utf8ValidateSlice(src.items)) {
            try got.appendSlice(gpa, "utf8");
            try testing.expectEqual(json.What.not_utf8, (try decodedErr(src.items)).?);
        } else {
            const d = try decoded(src.items, &out);
            if (std.mem.startsWith(u8, d, "err ")) {
                try got.appendSlice(gpa, d);
            } else {
                try got.appendSlice(gpa, "ok ");
                try u.esc(d, &got);
            }
        }
        try testing.expectEqualStrings(w, got.items);
        n += 1;
    }
    try testing.expectEqual(966, n);
}

fn decodedErr(src: []const u8) !?json.What {
    assert(src.len < 1 << 26);
    assert(!std.unicode.utf8ValidateSlice(src));
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    return switch (try json.parse(&t, gpa, src)) {
        .ok => null,
        .err => |e| e.what,
    };
}

test "golden: f64 forms equal the golden over 5000 values" {
    const cases = try u.fixture("numbers.cases");
    defer gpa.free(cases);
    const want = try u.fixture("numbers.expected");
    defer gpa.free(want);
    var lines = std.mem.tokenizeScalar(u8, cases, '\n');
    var wants = std.mem.tokenizeScalar(u8, want, '\n');
    var buf: [json.number_max]u8 = undefined;
    var n: u32 = 0;
    while (lines.next()) |line| : (n += 1) {
        const x: f64 = @bitCast(try std.fmt.parseInt(u64, line, 16));
        const w = wants.next().?;
        testing.expectEqualStrings(w, json.number(&buf, x)) catch |e| {
            std.debug.print("bits {s}\n", .{line});
            return e;
        };
        // The form round-trips: shortest digits name the same f64.
        if (std.math.isFinite(x)) try testing.expectEqual(x, try std.fmt.parseFloat(f64, w));
    }
    try testing.expectEqual(5000, n);
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1 << 14]u8 = undefined;
    const src = buf[0..smith.slice(&buf)];
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    const once = try decoded(src, &a);
    if (std.mem.startsWith(u8, once, "err ")) return;
    // Accepted input re-encodes to a fixed point.
    try testing.expectEqualStrings(once, try decoded(once, &b));
}

test "fuzz: the decoder is total and its encoding is a fixed point" {
    // Smith inputs: a u32 little-endian length, then the bytes.
    const seeds = [_][]const u8{ "\x07\x00\x00\x00[1,{}]", "\x04\x00\x00\x00\"\\u0" };
    try testing.fuzz({}, fuzzOne, .{ .corpus = &seeds });
}
