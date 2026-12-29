//! The text tab. A file's body is one label row per line, numbered, in the tab's scroll node, as
//! the sw renderer draws no newline inside one label (a fenced prose block showed `?` for each).
//! Up to `ROWS_MAX` lines are composed (the UI's record tables hold 65,534 nodes in all), the rest
//! named in a last row (find lists them); the scroll node is windowed (`gui.ui.WINDOWED`), the view
//! builds the lines on screen. Tabs become four spaces and a CR is dropped; ASCII-only until the
//! renderer's font grows (a glyph it lacks draws `?`). Pure writes into the contribution text.
//! Failure is the writer's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const unicode = @import("../../entity/text/text.zig").unicode;
const TextView = @import("../../entity/session/tabs.zig").TextView;
const records = @import("records.zig");

/// Rows composed at most.
pub const ROWS_MAX = 50_000;

/// The open text tab `v` in the canvas's place: its find field over the found lines or the body;
/// the app's own pages (Help, About) as a page of Markdown.
pub fn contribute(w: *Writer, a: Allocator, v: *const TextView) !void {
    const start = w.end;
    try w.writeAll("remove canvas\n" ++
        "node textview.pane panel\n  parent work\n  style text-pane\n");
    defer assert(w.end > start);
    const name = std.fs.path.basename(v.path);
    const ours = std.mem.endsWith(u8, std.fs.path.dirname(v.path) orelse "", "/.schemify/text");
    if (ours and (std.mem.eql(u8, name, "help") or std.mem.eql(u8, name, "about"))) {
        try w.writeAll("node textview.page scroll\n  parent textview.pane\n  style docs-page\n" ++
            "node textview.prose prose\n  parent textview.page\n");
        return records.attr(w, "value", v.body);
    }
    try w.writeAll("node textview.find text_input\n  parent textview.pane\n  label Find\n" ++
        "  command text.find\n");
    try records.attr(w, "value", v.find);
    try records.attr(w, "tooltip", "Find (Enter): the lines containing the text, numbered");
    if (v.found) |f| {
        const said = "{d} line(s) contain {f}";
        const found: unicode.DebugStr = .{ .s = v.find };
        try w.writeAll("node textview.found label\n  parent textview.pane\n");
        try records.attr(w, "label", try std.fmt.allocPrint(a, said, .{ f.count, found }));
    }
    // The lines alone are the scroll pane, windowed (`gui.ui.WINDOWED`).
    try w.writeAll("node textview scroll\n  parent textview.pane\n  style text-view\n");
    const how: How = if (v.found != null)
        .found
    else if (std.mem.endsWith(u8, v.title, "(diff)")) .diff else .file;
    try rows(w, a, if (v.found) |f| f.lines else v.body, how);
}

/// What the lines are: a file's; the found ones, which carry their numbers; a version control
/// package's diff, whose added and removed lines have the colours a diff has.
const How = enum { file, found, diff };

/// The class of line `raw` of a diff: by its first character, but the heads of a file's names.
fn diffClass(raw: []const u8) []const u8 {
    if (raw.len == 0 or std.mem.startsWith(u8, raw, "+++") or std.mem.startsWith(u8, raw, "---")) {
        return "text-view-body";
    }
    return switch (raw[0]) {
        '+' => "text-view-plus",
        '-' => "text-view-minus",
        '@', '~' => "text-view-at",
        else => "text-view-body",
    };
}

/// Writes `text` as rows `textview.line.<i>` under `textview`, numbered but for the found ones.
/// Rows are in `a`'s scratch.
fn rows(w: *Writer, a: Allocator, text: []const u8, how: How) !void {
    const start = w.end;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (n < ROWS_MAX) {
        const raw = it.next() orelse break;
        if (it.peek() == null and raw.len == 0) break; // the final newline
        var line: std.ArrayList(u8) = .empty;
        if (how != .found) try line.print(a, "{d:>5}  ", .{n + 1});
        for (std.mem.trimEnd(u8, raw, "\r")) |c| {
            if (c == '\t') try line.appendSlice(a, "    ") else try line.append(a, c);
        }
        if (line.items.len == 0) try line.append(a, ' ');
        try w.print("node textview.line.{d} label\n  parent textview\n", .{n});
        try records.attr(w, "label", line.items);
        try records.attr(w, "style", if (how == .diff) diffClass(raw) else "text-view-body");
        n += 1;
    }
    var left: usize = 0;
    while (it.next()) |raw| left += @intFromBool(it.peek() != null or raw.len > 0);
    if (left > 0) {
        const fmt = "... {d} more line(s): Find lists the matches";
        const msg = try std.fmt.allocPrint(a, fmt, .{left});
        try w.writeAll("node textview.more label\n  parent textview\n");
        try records.attr(w, "label", msg);
        try records.attr(w, "style", "text-view-body");
    }
    assert(w.end >= start);
}

test "one row per line, numbered, tabs expanded, none left out" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [1 << 12]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try rows(&w, arena.allocator(), "* top\nR1\ta b\n\nend\n", .file);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "node textview.line.3 label") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "node textview.line.4 ") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "label \"    2  R1    a b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "label \"    3  \"") != null);
    try std.testing.expectEqualStrings("text-view-plus", diffClass("+R1 a b"));
    try std.testing.expectEqualStrings("text-view-body", diffClass("+++ b/README.md"));
}
