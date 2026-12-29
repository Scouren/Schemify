//! The text tab: a file's body as one node, which the view draws as numbered lines that can be
//! marked and copied (`gui/lines.zig`). Tabs become four spaces and a CR is dropped. Pure writes
//! into the contribution text. Failure is the writer's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const unicode = @import("../../entity/text/text.zig").unicode;
const TextView = @import("../../entity/session/tabs.zig").TextView;
const records = @import("records.zig");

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
    try w.writeAll("node textview scroll\n  parent textview.pane\n  style text-view\n");
    const diff = std.mem.endsWith(u8, v.title, "(diff)"); // a version control package's
    const all = if (diff) "textview.diff" else "textview.body";
    const id = if (v.found != null) "textview.hits" else all;
    try records.node(w, id, "prose", "textview");
    try records.attr(w, "style", "text-view-body");
    try records.attr(w, "value", try plain(a, if (v.found) |f| f.lines else v.body));
}

/// `text` as it is drawn, a letter to a cell.
fn plain(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const spaced = try std.mem.replaceOwned(u8, a, text, "\t", "    ");
    return std.mem.replaceOwned(u8, a, spaced, "\r", "");
}

test "tabs expand and a CR is dropped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try plain(arena.allocator(), "R1\ta b\r\n\r\n");
    try std.testing.expectEqualStrings("R1    a b\n\n", got);
}
