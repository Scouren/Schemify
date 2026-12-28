//! The app's own update check as the editor sees it: `help.check_updates` asks, the app's session
//! (`interactor/update`) runs the check on a worker and lands the answer here, and the Updates
//! dialog shows it: a newer release, up to date, or a refusal. Notify only: nothing is downloaded
//! or installed, and a manifest no trusted key signed is refused whatever it says.
//!
//! The editor does no I/O: `State.ask` is the request row the session takes. Texts are ASCII
//! (the bitmap font). Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ed = @import("editor.zig");
const Editor = ed.Editor;

/// Where a check stands.
pub const Outcome = enum(u8) {
    /// Nothing asked yet.
    none,
    /// The worker runs.
    checking,
    /// A newer release is published (`detail` names its notes).
    offer,
    /// Nothing newer.
    current,
    /// The manifest could not be trusted or reached (`line` says why).
    refused,
    /// No release key is trusted yet: no manifest can be verified.
    unsigned,
};

/// What the check asked and found.
pub const State = struct {
    /// A check was asked: the session takes it and clears this.
    ask: bool = false,
    /// The check is the startup one: only an offer or "not signed" is told.
    quiet: bool = false,
    outcome: Outcome = .none,
    /// The one-line answer (what the status line says), `gpa`-owned.
    line: std.ArrayList(u8) = .empty,
    /// The running version, then for an offer the new version's notes URL, `gpa`-owned.
    detail: std.ArrayList(u8) = .empty,

    /// Frees the texts.
    pub fn deinit(s: *State, gpa: Allocator) void {
        s.line.deinit(gpa);
        s.detail.deinit(gpa);
        s.* = undefined;
    }

    /// Whether a check is in flight or waiting for the session.
    pub fn busy(s: *const State) bool {
        return s.ask or s.outcome == .checking;
    }
};

/// `help.check_updates`: asks the session to check now and opens the dialog. One check at a
/// time: asking again while it runs only shows the dialog.
pub fn run(e: *Editor) Allocator.Error!bool {
    const s = &e.update;
    s.quiet = false; // the person wants the answer
    if (!s.busy()) {
        s.ask = true;
        s.outcome = .checking;
        s.line.clearRetainingCapacity();
        s.detail.clearRetainingCapacity();
        try s.line.appendSlice(e.gpa, "Checking for updates...");
    }
    e.showDialog(.updates, "dialog.updates");
    try e.say(s.line.items);
    assert(s.outcome != .none);
    return true;
}

/// The session's answer: `line` is also the status line; `detail` the dialog's second line.
/// Ignored when nobody asked (a stray answer after a quit).
pub fn land(
    e: *Editor,
    outcome: Outcome,
    line: []const u8,
    detail: []const u8,
) Allocator.Error!void {
    assert(outcome != .none);
    assert(outcome != .checking);
    const s = &e.update;
    s.outcome = outcome;
    s.line.clearRetainingCapacity();
    try s.line.appendSlice(e.gpa, line);
    s.detail.clearRetainingCapacity();
    try s.detail.appendSlice(e.gpa, detail);
    const told = !s.quiet or outcome == .offer or outcome == .unsigned;
    s.quiet = false;
    if (told) try e.say(line);
    e.flags.ui_stale = true;
}

/// The ASCII-only form of `text`: a byte past 0x7e shows as `?`, so the bitmap font never
/// draws `???` for a release note's dash or quote.
pub fn ascii(a: Allocator, text: []const u8) Allocator.Error![]u8 {
    const out = try a.dupe(u8, text);
    for (out) |*c| if (c.* < 0x20 or c.* > 0x7e) {
        c.* = '?';
    };
    return out;
}

test "ascii keeps printable bytes and marks the rest" {
    const out = try ascii(std.testing.allocator, "a\xe2\x80\x94b\n");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("a???b?", out);
}
