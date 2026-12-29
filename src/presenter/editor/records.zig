//! UI record writers shared by the editor's presenters: a `node` header, a quoted attribute line,
//! and the writer's canonical quoting, so any text reads back unchanged. Pure: bytes to a writer;
//! the only error is the writer's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const unicode = @import("../../entity/text/text.zig").unicode;

/// `std.fmt.allocPrint`, for the presenters' arena-allocated ids and labels.
pub fn fmt(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, f, args);
}

/// Writes a `node` record header: `id` of `kind` under `parent` (each one word).
pub fn node(w: *Writer, id: []const u8, kind: []const u8, parent: []const u8) Writer.Error!void {
    assert(id.len > 0);
    assert(!unicode.hasWhitespace(id));
    assert(kind.len > 0);
    assert(parent.len > 0);
    try w.print("node {s} {s}\n  parent {s}\n", .{ id, kind, parent });
}

/// A `label` node `id` under `parent` reading `text`, class `style` (empty: none).
pub fn label(
    w: *Writer,
    id: []const u8,
    parent: []const u8,
    text: []const u8,
    style: []const u8,
) Writer.Error!void {
    try node(w, id, "label", parent);
    try attr(w, "label", text);
    if (style.len > 0) try attr(w, "style", style);
}

/// Plain text `text` wrapped at the room it has: a `prose` node, what Markdown would read of it
/// escaped.
pub fn prose(
    w: *Writer,
    a: Allocator,
    id: []const u8,
    parent: []const u8,
    text: []const u8,
    style: []const u8,
) (Writer.Error || Allocator.Error)!void {
    var out: std.ArrayList(u8) = try .initCapacity(a, 2 * text.len);
    for (text) |c| {
        if (std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ') {
            out.appendAssumeCapacity('\\');
        }
        out.appendAssumeCapacity(c);
    }
    try node(w, id, "prose", parent);
    try attr(w, "value", out.items);
    try attr(w, "style", style);
}

/// A `panel` node `id` under `parent`, class `style`.
pub fn panel(w: *Writer, id: []const u8, parent: []const u8, style: []const u8) Writer.Error!void {
    try node(w, id, "panel", parent);
    try attr(w, "style", style);
}

/// Writes one quoted attribute line of the current node.
pub fn attr(w: *Writer, key: []const u8, value: []const u8) Writer.Error!void {
    assert(key.len > 0);
    assert(!unicode.hasWhitespace(key));
    assert(w.end == 0 or w.buffer[w.end - 1] == '\n');
    try w.print("  {s} ", .{key});
    try quote(w, value);
    try w.writeByte('\n');
}

/// Quotes a record value: `"` and `\` escaped, LF and TAB as `\n` and `\t`, CR, the other
/// C0 controls and DEL as `\u{<hex>}`; everything else (C1 controls too) raw.
pub fn quote(w: *Writer, s: []const u8) Writer.Error!void {
    const start = w.end;
    try w.writeByte('"');
    try escape(w, s);
    try w.writeByte('"');
    assert(w.end - start >= s.len + 2); // escapes only grow the text
}

/// Writes `s` bare when it is a plain word (an id), else quoted.
pub fn word(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-:", c) == null) break;
    } else if (s.len > 0) return w.writeAll(s);
    try quote(w, s);
}

/// `quote`'s escaping without the quotes (a quoted value written in parts).
pub fn escape(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11...0x1f, 0x7f => try w.print("\\u{{{x}}}", .{c}),
        else => try w.writeByte(c),
    };
}

/// Quotes a multi-line value: as `quote`, but every other control character (C0, DEL and
/// the C1 range) becomes a space.
pub fn quoteMultiline(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const cp, const n = unicode.decode(s, i);
        assert(n >= 1);
        switch (cp) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11...0x1f, 0x7f...0x9f => try w.writeByte(' '),
            else => try w.writeAll(s[i .. i + n]),
        }
        i += n;
    }
    try w.writeByte('"');
}

test "quote escapes as the writer does" {
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try quote(&w, "a\"b\\c\nd\te\r\x7f\u{85}é");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\te\\u{d}\\u{7f}\u{85}é\"", w.buffered());
    w = .fixed(&buf);
    try quoteMultiline(&w, "a\r\n\u{85}b");
    try std.testing.expectEqualStrings("\"a \\n b\"", w.buffered());
}

test "wrapped text is text: nothing of it is markup" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var w: Writer.Allocating = .init(arena.allocator());
    try prose(&w.writer, arena.allocator(), "n", "p", "a_b *c* 5.", "s");
    try t.expect(std.mem.indexOf(u8, w.written(), "\"a\\\\_b \\\\*c\\\\* 5\\\\.\"") != null);
}

test "a word is bare while it is plain, else quoted" {
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    for ([_][]const u8{ "file.save-as_2", "a b", "x\nset core.y", "", "#a" }) |s| {
        try word(&w, s);
        try w.writeByte(' ');
    }
    const want = "file.save-as_2 \"a b\" \"x\\nset core.y\" \"\" \"#a\" ";
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "panel is a panel node under its parent, then its style" {
    var buf: [96]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try panel(&w, "a.b", "root", "dock-pane");
    try std.testing.expectEqualStrings(
        "node a.b panel\n  parent root\n  style \"dock-pane\"\n",
        w.buffered(),
    );
}
