//! Find in the shown conversation (U3): the words looked for and which match is shown. The scan
//! is the presenter's (`find.zig`); a match inside a folded turn, run of reads or message opens it.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const chat = @import("../../entity/chat/port.zig");
const pane = chat.pane;
const editor = @import("../commands/editor.zig");
const presenter = @import("../../presenter/chat/chat.zig");
const Chat = @import("chat.zig").Chat;

/// Bytes of words kept.
const WORDS_MAX = 256;

/// The find bar of one chat.
pub const Look = struct {
    on: bool = false,
    words: [WORDS_MAX]u8 = undefined,
    len: u16 = 0,
    /// The match shown, counted from the newest; null: none yet.
    back: ?u32 = null,
    /// How many there were last.
    all: u32 = 0,
    node: [32]u8 = undefined,

    /// The words looked for.
    pub fn text(l: *const Look) []const u8 {
        assert(l.len <= WORDS_MAX);
        return l.words[0..l.len];
    }

    /// Other words: the newest match is shown.
    pub fn say(l: *Look, words: []const u8) void {
        var n = @min(words.len, WORDS_MAX);
        while (n < words.len and n > 0 and words[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(l.words[0..n], words[0..n]);
        l.len = @intCast(n);
        l.back = 0;
    }
};

/// `agent.toggle.<arg>` of the find bar: `find` opens or shuts it, `find_on` opens it, or gives the
/// caret back to the open one, `find_next` and `find_prev` step (next is the newer match), round the
/// ends. False: not one of them.
pub fn click(c: *Chat, e: *editor.Editor, arg: []const u8) !bool {
    const l = &c.look;
    const on = std.mem.eql(u8, arg, "find_on");
    if (on or std.mem.eql(u8, arg, "find")) {
        if (!on or !l.on) l.back = null;
        l.on = on or !l.on;
        if (l.on) e.dialogs.focus_next = "agent.find.text" else try c.focusInput(e);
    } else if (std.mem.eql(u8, arg, "find_prev")) {
        l.back = if (l.back) |b| (if (b + 1 < l.all) b + 1 else 0) else 0;
    } else if (std.mem.eql(u8, arg, "find_next")) {
        l.back = if (l.back) |b| (if (b > 0) b - 1 else l.all -| 1) else 0;
    } else return false;
    return true;
}

/// Opens `bit` of the shown conversation.
fn show(p: *chat.Pane, bit: u32) void {
    if (bit < pane.Rows.bit_length and !p.opened().isSet(bit)) p.toggle(bit);
}

/// What the pane shows of it; opens the turn, the run of reads and the message the match is folded
/// in.
pub fn view(c: *Chat) ?presenter.Look {
    const l = &c.look;
    if (!l.on) return null;
    const v = &c.conv;
    l.all = presenter.find.count(&v.rows, l.text());
    if (l.all == 0) return .{ .words = l.text() };
    const back = @min(l.back orelse 0, l.all - 1);
    if (l.back != null) l.back = back;
    const hit = presenter.find.at(&v.rows, l.text(), back).?;
    if (presenter.hiddenIn(&v.rows, v.busy, hit.row)) |u| show(&c.pane, pane.WORK + u);
    if (presenter.call_rows.foldOf(&v.rows, hit.row)) |f| show(&c.pane, pane.FOLD + f);
    const said = v.rows.kindOf(hit.row) == .user;
    if (said and presenter.said_rows.folds(v.rows.textOf(hit.row))) show(&c.pane, hit.row);
    // tidy: allow(swallowed-error) a row's number is at most ten digits
    const node = std.fmt.bufPrint(&l.node, "agent.r{d}", .{hit.row}) catch unreachable;
    const to = if (l.back == null) "" else node;
    const at = l.all - back;
    assert(at > 0);
    return .{ .words = l.text(), .at = at, .all = l.all, .node = to, .nth = hit.nth };
}
