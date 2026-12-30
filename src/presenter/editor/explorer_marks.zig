//! What stands at the right edge of an Explorer row: a plugin's mark of the file (`label`), and how
//! much the agent changes of it (`agent`). Records out; the writer's failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const rec = @import("records.zig");
const fmt = rec.fmt;
const Error = Writer.Error || Allocator.Error;

/// Row `id`'s text `mark`, at the right edge of its `line`.
pub fn label(
    w: *Writer,
    a: Allocator,
    id: []const u8,
    line: []const u8,
    mark: []const u8,
) Error!void {
    assert(mark.len > 0);
    try rec.node(w, try fmt(a, "{s}.mark", .{id}), "label", line);
    try rec.attr(w, "label", mark);
    try rec.attr(w, "style", classOf(mark));
    try rec.attr(w, "order", "1");
}

/// The class of a mark: what a version-control system calls added, removed or changed (`M A D R U`)
/// has its colour, any other is dim.
fn classOf(mark: []const u8) []const u8 {
    if (mark.len != 1) return "tree-mark";
    return switch (mark[0]) {
        'A', 'U' => "tree-mark-add",
        'D' => "tree-mark-del",
        'M', 'R' => "tree-mark-mod",
        else => "tree-mark",
    };
}

/// How much the agent changes of row `id`'s file (`+1 -2 ~3`), a label each, right in `line`.
pub fn agent(
    w: *Writer,
    a: Allocator,
    id: []const u8,
    line: []const u8,
    text: []const u8,
) Error!void {
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    var k: u32 = 0;
    while (it.next()) |x| : (k += 1) {
        try rec.node(w, try fmt(a, "{s}.agent.{d}", .{ id, k }), "label", line);
        try rec.attr(w, "label", x);
        try rec.attr(w, "style", switch (x[0]) {
            '+' => "tree-add",
            '-' => "tree-del",
            else => "tree-mod",
        });
        try rec.attr(w, "order", "1");
    }
}
