//! What the editor asks of the machine between frames (`Editor.out`): the files the shell panes
//! read, the pages that open in the browser, and the text for the clipboard.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const editor = @import("../interactor/commands/editor.zig");
const platform = @import("../interactor/platform/platform.zig");

const Screen = @import("../app.zig").Screen;

/// Answers this frame's rows and empties them.
pub fn give(s: *Screen) !void {
    const e = &s.ed;
    for (e.out.urls.items) |url| {
        defer e.gpa.free(url);
        if (!opens(url)) try e.sayf("not a link: {s}", .{url}) else if (!open(s.writer.io, url)) {
            try e.sayf("no browser opened: {s}", .{url});
        }
    }
    e.out.urls.clearRetainingCapacity();
    if (e.out.clip) |text| if (s.ctx) |ctx| {
        e.out.clip = null;
        defer e.gpa.free(text);
        if (try platform.clipboard.set(ctx, s.arena.allocator(), text)) |why| {
            try e.sayf("not copied: {s}", .{why});
        }
    };
    var asked = e.out.pane_reads;
    e.out.pane_reads = .empty;
    defer asked.deinit(e.gpa);
    for (asked.items) |r| switch (r) {
        inline else => |x, kind| {
            defer e.gpa.free(x);
            try if (kind == .file) file(s, x) else search(s, x);
        },
    };
    assert(e.out.pane_reads.items.len == 0);
}

fn file(s: *Screen, rel: []const u8) !void {
    const e = &s.ed;
    const a = s.arena.allocator();
    const path = try std.fs.path.join(a, &.{ e.session.root, rel });
    try editor.shell.showFile(e, rel, switch (try platform.fs.read(s.writer.io, a, path)) {
        .ok => |bytes| bytes,
        .err => |why| why,
    });
    e.flags.ui_stale = true;
}

/// The text of every project cell no tab has open, then the search over all of them.
// ponytail: reads them on each letter typed (the system keeps them cached): on the writer's
// thread once a project of thousands of cells makes typing lag.
fn search(s: *Screen, query: []const u8) !void {
    const e = &s.ed;
    const a = s.arena.allocator();
    const rows = try editor.shell.unopenedCells(a, &e.project);
    const texts = try a.alloc(editor.shell.CellText, if (query.len > 0) rows.len else 0);
    const dir = e.session.libDir(0) orelse e.session.root;
    for (texts, rows[0..texts.len]) |*t, row| {
        var rel: std.Io.Writer.Allocating = .init(a);
        editor.shell.cellRel(&rel.writer, &e.project, row) catch return error.OutOfMemory;
        const path = try std.fs.path.join(a, &.{ dir, rel.written() });
        t.* = .{ .row = row, .bytes = switch (try platform.fs.read(s.writer.io, a, path)) {
            .ok => |bytes| bytes,
            .err => null,
        } };
    }
    try editor.shell.searchWith(e, query, texts);
}

/// Whether `url` is one the system's opener may be handed: a page or a file, one plain word.
fn opens(url: []const u8) bool {
    const known = for ([_][]const u8{ "https://", "http://", "file:///" }) |p| {
        if (std.mem.startsWith(u8, url, p)) break true;
    } else false;
    for (url) |c| if (c <= ' ' or c == 0x7f) return false;
    return known;
}

/// Hands `url` to the desktop's opener, which stays on its own.
fn open(io: std.Io, url: []const u8) bool {
    const opener = if (builtin.os.tag == .macos) "open" else "xdg-open";
    // The shell starts it in the background and ends: nothing is left to wait for.
    const line = "command -v " ++ opener ++ " >/dev/null && { " ++ opener ++
        " \"$1\" >/dev/null 2>&1 & }";
    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", line, "sh", url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const end = child.wait(io) catch return false;
    return end == .exited and end.exited == 0;
}

test "a page or a file opens; nothing the shell or an opener could take for more" {
    const t = std.testing;
    try t.expect(opens("https://github.com/Scouren/Schemify#readme") and opens("file:///tmp/a.html"));
    for ([_][]const u8{ "", "-rf", "javascript:1", "https://a b", "https://a\n", "/etc" }) |x| {
        try t.expect(!opens(x));
    }
}
