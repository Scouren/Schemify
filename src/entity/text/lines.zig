//! Rust's `str::lines`: the text split after each `\n`, each piece without its `\n` and then
//! without one `\r` before it. A final `\n` adds no empty line; a `\r` not followed by `\n`
//! stays in the line. Owns nothing; borrows the text. Cannot fail.

const std = @import("std");
const assert = std.debug.assert;

/// Iterator over the lines of a text, as Rust's `Lines`.
pub const Lines = struct {
    rest: []const u8,

    /// Returns the next line, or null after the last one.
    pub fn next(it: *Lines) ?[]const u8 {
        assert(it.rest.len < std.math.maxInt(usize));
        if (it.rest.len == 0) return null;
        const nl = std.mem.indexOfScalar(u8, it.rest, '\n');
        const piece = if (nl) |i| it.rest[0..i] else it.rest;
        it.rest = if (nl) |i| it.rest[i + 1 ..] else it.rest[it.rest.len..];
        assert(piece.len <= it.rest.ptr - piece.ptr);
        if (nl == null) return piece;
        if (piece.len > 0 and piece[piece.len - 1] == '\r') return piece[0 .. piece.len - 1];
        return piece;
    }
};

/// Returns an iterator over the lines of `text` (Rust's `text.lines()`).
pub fn lines(text: []const u8) Lines {
    assert(text.len < std.math.maxInt(usize));
    const it: Lines = .{ .rest = text };
    assert(it.rest.len == text.len);
    return it;
}

fn expectLines(text: []const u8, want: []const []const u8) !void {
    var it = lines(text);
    for (want) |w| try std.testing.expectEqualStrings(w, it.next() orelse return error.Short);
    try std.testing.expectEqual(@as(?[]const u8, null), it.next());
}

test "lines split like Rust's str::lines" {
    try expectLines("", &.{});
    try expectLines("\n", &.{""});
    try expectLines("a", &.{"a"});
    try expectLines("a\n", &.{"a"});
    try expectLines("a\r\nb", &.{ "a", "b" });
    try expectLines("a\n\nb\n", &.{ "a", "", "b" });
    try expectLines("a\r", &.{"a\r"});
    try expectLines("a\r\r\n", &.{"a\r"});
    try expectLines("\r\n\r\n", &.{ "", "" });
}
