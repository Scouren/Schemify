//! A word to the person over the drawing, for what happened without them: a config file that
//! changed and was applied, or was not. Good news goes after a while; a complaint stays until what
//! it is about is put right. The status line says it too, for a window that shows no drawing.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Editor = @import("editor.zig").Editor;

/// How long good news is shown, ms.
pub const SHOWN_MS = 8_000;

/// The notice shown; no text: none.
pub const Notice = struct {
    text: std.ArrayList(u8) = .empty,
    bad: bool = false,
    since_ms: u64 = 0,

    /// Frees the text.
    pub fn deinit(n: *Notice, gpa: Allocator) void {
        n.text.deinit(gpa);
    }

    /// Ms until it goes by itself; null: it does not.
    pub fn left(n: *const Notice, now_ms: u64) ?u32 {
        if (n.text.items.len == 0 or n.bad) return null;
        return @intCast(@max(SHOWN_MS -| (now_ms -| n.since_ms), 1));
    }
};

/// Shows `text`, a complaint when `bad`, in place of what was shown.
pub fn show(e: *Editor, text: []const u8, bad: bool) Allocator.Error!void {
    assert(text.len > 0);
    const n = &e.notice;
    n.text.clearRetainingCapacity();
    try n.text.appendSlice(e.gpa, text);
    n.bad = bad;
    n.since_ms = e.now_ms;
    e.flags.ui_stale = true;
    if (bad) try e.refuse(text) else try e.say(text);
}

/// Takes down good news that was shown long enough. Whether it did.
pub fn age(e: *Editor) bool {
    const n = &e.notice;
    if (n.text.items.len == 0 or n.bad or e.now_ms -| n.since_ms < SHOWN_MS) return false;
    n.text.clearRetainingCapacity();
    e.flags.ui_stale = true;
    return true;
}
