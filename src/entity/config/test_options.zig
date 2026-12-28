//! Tests of options.zig that need no Lua. The table is checked against
//! `tests/fixtures/config/options.md`, the documented one (read from the repo root, the tests'
//! working directory).

const std = @import("std");
const options = @import("options.zig");

const OPTIONS = options.OPTIONS;
const Options = options.Options;
const find = options.find;
const textOf = options.textOf;
const valueOf = options.valueOf;
const nameValue = options.nameValue;

// Rust `rows_round_trip_their_text`: every row reads back what it writes.
test "rows round trip their text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var o: Options = .{};
    o.assertInDomain();
    for (OPTIONS, 0..) |spec, row| {
        if (spec.kind == .colors) continue;
        var t: std.ArrayList(u8) = .empty;
        try textOf(arena, &t, o.get(row), spec.kind);
        const v = valueOf(t.items, spec.kind, .release) orelse return error.NoValue;
        o.set(row, v);
        try std.testing.expect(o.get(row).eql(v));
    }
    const defaults: Options = .{};
    try std.testing.expect(o.eql(&defaults));
    const snap = OPTIONS[find("snap").?];
    try std.testing.expectEqual(null, valueOf("0.0004", snap.kind, .release)); // rounds to 0
    try std.testing.expect(valueOf("5", snap.kind, .release).?.eql(.{ .int = 5000 }));
    try std.testing.expectEqual(null, nameValue("a/b"));
}

// Rust `the_spec_lists_every_option`: the spec's option table is `markdown()`.
test "the spec lists every option" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const spec = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "tests/fixtures/config/options.md",
        gpa,
        .limited(1 << 20),
    );
    defer gpa.free(spec);
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(gpa);
    try options.markdown(gpa, &t);
    try std.testing.expectEqualStrings(spec, t.items);
    for (OPTIONS) |o| {
        var needle: [80]u8 = undefined;
        const n = try std.fmt.bufPrint(&needle, "| `{s}` |", .{o.key});
        try std.testing.expect(std.mem.indexOf(u8, t.items, n) != null);
    }
}

// Rust `store_index_defaults_to_the_store_in_a_release`, for both builds.
test "store_index defaults to the store in a release" {
    try std.testing.expectEqualStrings("https://scouren.github.io/schemify-index/index", options.STORE_INDEX);
    const release: Options = .{};
    try std.testing.expectEqualStrings("https://scouren.github.io/schemify-index/index", release.store_index);
    try std.testing.expectEqualStrings("", Options.defaults(.dev).store_index);
    Options.defaults(.dev).assertInDomain();
    const gpa = std.testing.allocator;
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(gpa);
    try options.markdown(gpa, &t);
    try std.testing.expect(
        std.mem.indexOf(u8, t.items, "`\"https://scouren.github.io/schemify-index/index\"`") != null,
    );
}

test "dev builds take loopback URLs, releases do not" {
    const local = "http://127.0.0.1:8782";
    try std.testing.expectEqual(null, options.urlValue(local, .release));
    try std.testing.expect(options.urlValue(local, .dev) != null);
    try std.testing.expectEqual(null, options.urlValue("http://ai.example.org", .dev));
    try std.testing.expectEqual(null, options.urlValue("https://", .release));
    try std.testing.expectEqual(null, options.urlValue("https://a b", .release));
}
