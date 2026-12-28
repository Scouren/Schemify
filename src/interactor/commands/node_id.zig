//! Ids of the nodes a click names (`dialog.props.val.3`, `explorer.row.7`): the part after
//! the last dot and the index after a prefix. Pure text; nothing fails.
//!
//! Contents: `afterLast(s: []const u8, sep: u8) []const u8`,
//! `suffixIndex(node: []const u8, prefix: []const u8) ?usize`.

const std = @import("std");

/// The part of `s` after its last `sep` (all of `s` without one).
pub fn afterLast(s: []const u8, sep: u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, s, sep) orelse return s;
    return s[i + 1 ..];
}

/// `<prefix><i>` as `i`; null for another prefix or a suffix that is not a number.
pub fn suffixIndex(node: []const u8, prefix: []const u8) ?usize {
    if (!std.mem.startsWith(u8, node, prefix)) return null;
    return std.fmt.parseInt(usize, node[prefix.len..], 10) catch null;
}

test "the index after a prefix and the word after the last dot" {
    const val = "dialog.props.val.";
    try std.testing.expectEqual(@as(?usize, 3), suffixIndex("dialog.props.val.3", val));
    try std.testing.expectEqual(@as(?usize, null), suffixIndex("dialog.props.x", val));
    try std.testing.expectEqual(@as(?usize, null), suffixIndex("dialog.props.val.x", val));
    try std.testing.expectEqualStrings("3", afterLast("a.b.3", '.'));
    try std.testing.expectEqualStrings("abc", afterLast("abc", '.'));
}
