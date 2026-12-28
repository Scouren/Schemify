//! The read-only text tabs: a body shown over a file path, the tab refreshed when the same path is
//! shown again, and `text.find` over the tab's file. Every tab is a `session.tabs.TextView` of
//! copies the tabs own. Allocation failure is the only error.
//!
//! Contents: `LINES`, `BYTES`, `show(e, title, key, body) !void`,
//! `open(e, title, path, body) !void`, `cut(text) []const u8`, `find(e, query) !void`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const session_mod = @import("../../entity/session/session.zig");
const ed = @import("editor.zig");
const Editor = ed.Editor;
const DebugStr = @import("../../entity/text/text.zig").unicode.DebugStr;

/// Lines a text tab shows (the prose widget's source cap); the file has them all.
pub const LINES = 1 << 14;
/// Bytes of a text a tab shows.
pub const BYTES = 256 << 10;

/// Shows `body` in a read-only text tab titled `title`; `key` names it, so asking again
/// refreshes the same tab.
pub fn show(
    e: *Editor,
    title: []const u8,
    key: []const u8,
    body: []const u8,
) Allocator.Error!void {
    assert(title.len > 0);
    assert(key.len > 0);
    assert(std.mem.indexOfAny(u8, key, "/\\") == null);
    const path = try std.fmt.allocPrint(e.gpa, "{s}/.schemify/text/{s}", .{ e.session.root, key });
    defer e.gpa.free(path);
    try open(e, title, path, body);
}

/// Shows `body` in a read-only text tab titled `title` over file `path` (`text.find` reads
/// the file); a tab over the same path is refreshed.
pub fn open(
    e: *Editor,
    title: []const u8,
    path: []const u8,
    body: []const u8,
) Allocator.Error!void {
    assert(e.session.tabs.tabs.items.len <= session_mod.tabs.TABS_MAX);
    const gpa = e.gpa;
    // Each copy is freed if a later one fails; `openTextTab` owns the view from the call on.
    const view: session_mod.tabs.TextView = blk: {
        const own_title = try gpa.dupe(u8, title);
        errdefer gpa.free(own_title);
        const own_path = try gpa.dupe(u8, path);
        errdefer gpa.free(own_path);
        const own_body = try gpa.dupe(u8, body);
        errdefer gpa.free(own_body);
        break :blk .{
            .title = own_title,
            .path = own_path,
            .body = own_body,
            .find = try gpa.dupe(u8, ""),
        };
    };
    e.session.tabs.openTextTab(gpa, &e.sel, view) catch return error.OutOfMemory;
    e.flags.ui_stale = true;
}

/// `text` cut to a text tab's bytes, at a character boundary.
pub fn cut(text: []const u8) []const u8 {
    var n = @min(text.len, BYTES);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    assert(n <= text.len);
    return text[0..n];
}

/// `text.find`: the lines of the text tab's file (all of it, not only the part the tab
/// shows; the tab's text when the file cannot be read) containing `query`, ASCII
/// case-insensitively, numbered, at most a tab's worth shown; an empty query shows the
/// text again.
pub fn find(e: *Editor, query: []const u8) Allocator.Error!void {
    assert(query.len < 1 << 20);
    const q = std.mem.trim(u8, query, " \t\r\n");
    const tabs = &e.session.tabs;
    if (tabs.tabs.items.len == 0 or tabs.tabs.items[tabs.active].text == null) {
        return e.say("find: no text tab");
    }
    const v = &tabs.tabs.items[tabs.active].text.?;
    e.gpa.free(v.find);
    v.find = try e.gpa.dupe(u8, q);
    if (v.found) |f| e.gpa.free(f.lines);
    v.found = null;
    if (q.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var full: []const u8 = v.body;
    if (e.sim.ctx) |ctx| switch (try platform.fs.read(ctx.io, a, v.path)) {
        .ok => |b| full = b,
        .err => {},
    };
    var out: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, full, '\n');
    var i: usize = 0;
    while (lines.next()) |l| : (i += 1) {
        if (lines.peek() == null and l.len == 0) break;
        if (std.ascii.findIgnoreCase(l, q) == null) continue;
        count += 1;
        if (count <= LINES) try out.print(a, "{d:>6}: {s}\n", .{ i + 1, l });
    }
    v.found = .{ .count = count, .lines = try e.gpa.dupe(u8, out.items) };
    try e.sayf("find {f}: {d} line(s)", .{ DebugStr{ .s = q }, count });
}

test "a cut text keeps whole characters and a short one is left alone" {
    const gpa = std.testing.allocator;
    const t = std.testing;
    // `é` (0xC3 0xA9) straddles the byte limit: the cut backs off to before it.
    const long = try gpa.alloc(u8, BYTES + 2);
    defer gpa.free(long);
    @memset(long, 'a');
    long[BYTES - 1] = 0xC3;
    long[BYTES] = 0xA9;
    try t.expectEqual(@as(usize, BYTES - 1), cut(long).len);
    long[BYTES - 1] = 'a';
    long[BYTES] = 'a';
    try t.expectEqual(@as(usize, BYTES), cut(long).len);
    try t.expectEqualStrings("one", cut("one"));
}
