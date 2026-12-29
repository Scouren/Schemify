//! Find in the shown conversation (U3): the words looked for and which match is shown. The scan
//! is the presenter's (`find.matches`); a match inside a folded turn or run of reads opens it.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const chat = @import("../../entity/chat/port.zig");
const pane = chat.pane;
const harness = @import("../harness/harness.zig");
const editor = @import("../commands/editor.zig");
const presenter = @import("../../presenter/chat/chat.zig");
const Chat = @import("chat.zig").Chat;

const ROWS_MAX = harness.transcript.ROWS_MAX + 1;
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

/// `agent.toggle.<arg>` of the find bar: `find` opens or shuts it, `find_next` and `find_prev`
/// step (next is the newer match), round the ends. False: not one of them.
pub fn click(c: *Chat, e: *editor.Editor, arg: []const u8) !bool {
    const l = &c.look;
    if (std.mem.eql(u8, arg, "find")) {
        l.on = !l.on;
        l.back = null;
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

/// What the pane shows of it; opens the turn and the run of reads the match is folded in.
pub fn view(c: *Chat) ?presenter.Look {
    const l = &c.look;
    if (!l.on) return null;
    const v = &c.conv;
    var buf: [ROWS_MAX]u32 = undefined;
    const found = presenter.find.matches(&v.rows, l.text(), &buf);
    l.all = @intCast(found.len);
    if (found.len == 0) return .{ .words = l.text() };
    const back = @min(l.back orelse 0, @as(u32, @intCast(found.len - 1)));
    if (l.back != null) l.back = back;
    const at: u32 = @intCast(found.len - 1 - back);
    const row = found[at];
    if (presenter.hiddenIn(&v.rows, v.busy, row)) |u| show(&c.pane, pane.WORK + u);
    if (presenter.call_rows.foldOf(&v.rows, row)) |f| show(&c.pane, pane.FOLD + f);
    // tidy: allow(swallowed-error) a row's number is at most ten digits
    const node = std.fmt.bufPrint(&l.node, "agent.r{d}", .{row}) catch unreachable;
    const all: u32 = @intCast(found.len);
    assert(at < all);
    const to = if (l.back == null) "" else node;
    return .{ .words = l.text(), .at = at + 1, .all = all, .node = to };
}
