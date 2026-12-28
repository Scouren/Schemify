//! The system clipboard through its programs: the first tool that works wins, in the table's order;
//! errors name the last failure, starting from `no clipboard program`.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const Context = platform.Context;
const Res = platform.Res;

/// One clipboard program pair: the argv that takes text on stdin and the one that prints it.
pub const Tool = struct { write: []const []const u8, read: []const []const u8 };

const wayland: Tool = .{ .write = &.{"wl-copy"}, .read = &.{ "wl-paste", "--no-newline" } };
const xclip: Tool = .{
    .write = &.{ "xclip", "-selection", "clipboard" },
    .read = &.{ "xclip", "-selection", "clipboard", "-o" },
};
const xsel: Tool = .{
    .write = &.{ "xsel", "--clipboard", "--input" },
    .read = &.{ "xsel", "--clipboard", "--output" },
};
const mac: Tool = .{ .write = &.{"pbcopy"}, .read = &.{"pbpaste"} };
const windows: Tool = .{
    .write = &.{ "powershell", "-NoProfile", "-Command", "$input | Set-Clipboard" },
    .read = &.{ "powershell", "-NoProfile", "-Command", "Get-Clipboard -Raw" },
};

/// The candidate tools for `os`, in order; Wayland's lead when `WAYLAND_DISPLAY` is present
/// (even empty).
pub fn tools(os: std.Target.Os.Tag, has_wayland: bool) []const Tool {
    assert(xclip.write.len == 3);
    assert(xclip.read.len == xclip.write.len + 1);
    return switch (os) {
        .macos => &.{mac},
        .windows => &.{windows},
        else => if (has_wayland) &.{ wayland, xclip, xsel } else &.{ xclip, xsel },
    };
}

fn here(ctx: *const Context) []const Tool {
    assert(ctx.environ.count() < std.math.maxInt(u32));
    assert(tools(builtin.os.tag, false).len > 0);
    return tools(builtin.os.tag, ctx.environ.get("WAYLAND_DISPLAY") != null);
}

/// The `{status}` text: `exit status: N`, else Zig's term text.
fn statusText(a: Allocator, prog: []const u8, term: std.process.Child.Term) ![]const u8 {
    assert(prog[0] != '-');
    assert(prog.len > 0);
    return switch (term) {
        .exited => |c| std.fmt.allocPrint(a, "{s}: exit status: {d}", .{ prog, c }),
        else => std.fmt.allocPrint(a, "{s}: {f}", .{ prog, term }),
    };
}

/// Puts `text` on the clipboard, blocking until the program has read it. stdout and stderr
/// go to null: X11 and Wayland tools fork servers that would hold pipes open. Null, or the
/// last failure's text in `a`.
pub fn set(ctx: *const Context, a: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    const io = ctx.io;
    var last: []const u8 = "no clipboard program";
    for (here(ctx)) |t| {
        assert(t.write.len > 0);
        var child = std.process.spawn(io, .{
            .argv = t.write,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |e| {
            last = try platform.fail(a, t.write[0], e);
            continue;
        };
        // tidy: allow(swallowed-error) a child that exits without reading its input is no error
        child.stdin.?.writeStreamingAll(io, text) catch {};
        child.stdin.?.close(io);
        child.stdin = null;
        const term = child.wait(io) catch |e| {
            last = try platform.fail(a, t.write[0], e);
            continue;
        };
        if (term == .exited and term.exited == 0) return null;
        last = try statusText(a, t.write[0], term);
    }
    return last;
}

/// The clipboard's text, cut to `CLIPBOARD_BYTES_MAX` bytes, in `a`; `clipboard is not
/// UTF-8` stops the search.
pub fn get(ctx: *const Context, a: Allocator) Allocator.Error!Res([]const u8) {
    var last: []const u8 = "no clipboard program";
    for (here(ctx)) |t| {
        assert(t.read.len > 0);
        const r = std.process.run(a, ctx.io, .{ .argv = t.read }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                last = try platform.fail(a, t.read[0], e);
                continue;
            },
        };
        if (r.term == .exited and r.term.exited == 0) {
            const b = r.stdout[0..@min(r.stdout.len, platform.CLIPBOARD_BYTES_MAX)];
            if (!std.unicode.utf8ValidateSlice(b)) return .{ .err = "clipboard is not UTF-8" };
            assert(b.len <= platform.CLIPBOARD_BYTES_MAX);
            return .{ .ok = b };
        }
        last = try statusText(a, t.read[0], r.term);
    }
    return .{ .err = last };
}
