//! Going back to a message of the person's: `agent.edit.<row>` opens the
//! confirm under it and `core.agent.restore.<what><row>` takes one: `<row>` the design, `c<row>`
//! the chat, `b<row>` both. The design's is `Chat.restore`, the turn's checkpoint; the chat's drops
//! the rows and the history from the message on, and the message returns to the composer. What
//! waits in the queue waits on. Runs, packages, programs and web pages are never taken back, and
//! are named before the choice and after it.
//!
//! Contents: follow, edit, click. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const chat_mod = @import("chat.zig");
const danger = @import("danger.zig");
const Chat = chat_mod.Chat;
const Checkpoint = harness.checkpoint.Checkpoint;
const Editor = editor.Editor;
const Thread = @import("../agent/thread.zig").Thread;
const queue = @import("../agent/queue.zig");

const BACK = "The person went back to this point of the conversation: what was said and done " ++
    "after it is gone from here. {s} Read before you rely on it.\n";
const BOTH = "Your changes to the design since were taken back; what they changed by hand stays.";
const CHAT = "The design was left as it is: your later changes may still be in it.";
const KEPT = " Not taken back: {s}.";

/// Takes a checkpoint for each message that came without one: one that had waited, or went into a
/// running turn. Its tools have not run when this is called, in the frame that sent it.
pub fn follow(c: *Chat, e: *Editor) !void {
    const v = &c.conv;
    assert(c.checkpoints.items.len <= chat_mod.CHECKPOINTS_MAX);
    var i = v.rows.len();
    while (i > c.pane.past) : (i -= 1) { // what was read back from a file has none
        const row = i - 1;
        if (v.rows.kindOf(row) != .user) continue;
        for (c.checkpoints.items) |k| if (k.row == row) return;
        if (c.checkpoints.items.len == chat_mod.CHECKPOINTS_MAX) return;
        const docs = try c.docsNow(e, c.cp_arena.allocator());
        var cp = try Checkpoint.take(c.cp_arena.allocator(), docs);
        cp.mark = harness.undo.mark(&c.h);
        try c.checkpoints.append(c.gpa, .{ .row = row, .cp = cp });
    }
}

/// `agent.edit.<row>` opens the confirm of going back to the person's message at `row`, or shuts
/// it; `agent.edit.design` flips its tick, `agent.edit.cancel` shuts it. Whether `arg` is one of
/// these.
pub fn edit(c: *Chat, e: *Editor, arg: []const u8) !bool {
    if (std.mem.eql(u8, arg, "cancel")) {
        c.pane.back = null;
        try c.focusInput(e); // by Escape in the box: the person writes on
        return true;
    }
    if (std.mem.eql(u8, arg, "design")) {
        c.pane.back_design = !c.pane.back_design;
        return true;
    }
    const row = std.fmt.parseInt(u32, arg, 10) catch return false;
    assert(arg.len > 0);
    const v = &c.conv;
    if (!of(v, row)) return true;
    c.pane.back = if (c.pane.back == row) null else row;
    c.pane.back_design = true; // the design with it, unless the person unticks it this time
    c.pane.back_has = try changed(c, e, row);
    try c.focusInput(e); // Escape there shuts it
    const a = e.frame.allocator();
    var out: std.ArrayList(u8) = .empty;
    try effects(v, row, a, &out);
    const n = harness.skills.clip(out.items, c.pane.back_buf.len).len; // at a character
    @memcpy(c.pane.back_buf[0..n], out.items[0..n]);
    c.pane.back_len = @intCast(n);
    return true;
}

/// Whether the agent changed anything of the design since the message at `row` that can be taken
/// back.
fn changed(c: *Chat, e: *Editor, row: u32) !bool {
    const cp = for (c.checkpoints.items) |*k| {
        if (k.row == row) break &k.cp;
    } else return false;
    const undos = c.h.undos.items;
    for (undos[@min(cp.mark, undos.len)..]) |x| if (x != .note) return true;
    const a = e.frame.allocator();
    return (try cp.restore(a, try c.docsNow(e, a))).requests.len > 0;
}

/// Whether `row` is a message of the person's.
fn of(v: *const Thread, row: u32) bool {
    return row < v.rows.len() and v.rows.kindOf(row) == .user;
}

/// The choice `arg` of `core.agent.restore.<arg>`, taken only if the chat drew it.
pub fn click(c: *Chat, e: *Editor, arg: []const u8) !void {
    if (arg.len == 0) return;
    const what = arg[0];
    const digits = arg[@intFromBool(what == 'c' or what == 'b')..];
    const row = std.fmt.parseInt(u32, digits, 10) catch return;
    if (what != 'c' and what != 'b') {
        try c.restore(e, row);
        c.pane.back = null; // it is answered, and the person writes on
        return c.focusInput(e);
    }
    const v = &c.conv;
    if (!chat_mod.drew(e, .agent_restore, arg) or !of(v, row)) return;
    if (what == 'b' and !checkpointed(c, row)) {
        return e.say("The design as it was at that message is no longer kept.");
    }
    stop(c, v);
    const a = e.frame.allocator();
    const words = try a.dupe(u8, v.rows.textOf(row));
    var kept: std.ArrayList(u8) = .empty;
    try effects(v, row, a, &kept);
    if (what == 'b') try c.restore(e, row);
    var said: std.ArrayList(u8) = .empty;
    if (what == 'b') try said.print(a, "{s} ", .{std.mem.trimEnd(u8, e.status(), "\n")});
    try cut(c, v, row);
    try v.prelude.print(c.gpa, BACK, .{if (what == 'b') BOTH else CHAT});
    try c.compose(e, words);
    try said.appendSlice(a, "Back at that message; it is in the box.");
    if (kept.items.len > 0) try said.print(a, KEPT, .{kept.items});
    try e.say(said.items);
    assert(v.rows.len() >= row);
    assert(c.pane.allow == .off);
}

fn checkpointed(c: *const Chat, row: u32) bool {
    for (c.checkpoints.items) |k| if (k.row == row) return true;
    return false;
}

/// Ends the running turn at once; what waits for it waits on.
fn stop(c: *Chat, v: *Thread) void {
    if (!v.busy) return;
    assert(v.queue.items.items.len <= queue.MAX);
    const waits = v.queue;
    v.queue = .{ .next = waits.next, .epoch = waits.epoch +% 1 };
    v.end();
    v.queue.deinit(c.gpa);
    v.queue = waits;
    v.queue.epoch +%= 2;
    assert(!v.busy);
}

/// Drops the rows from `row` on and what of the pane points at them.
fn cut(c: *Chat, v: *Thread, row: u32) !void {
    assert(row < v.rows.len());
    try v.back(row);
    var i: usize = 0;
    while (i < c.checkpoints.items.len) {
        if (c.checkpoints.items[i].row >= row) _ = c.checkpoints.swapRemove(i) else i += 1;
    }
    for (c.pane.cards.items) |*x| x.after = @min(x.after, row);
    c.pane.past = @min(c.pane.past, row);
    c.pane.back = null;
    try danger.off(c); // as a new chat; said, for the note that it is on may still be shown
    c.saved = v.rows.epoch -% 1; // the file loses them too
    c.key +%= 1;
    assert(c.pane.past <= v.rows.len());
}

/// Tools one list of effects names.
const NAMED = 12;

/// Appends what the calls from row `row` on did that going back does not take back: the tools
/// and how often, `sim.run ×3, Bash ×1`. Nothing: nothing.
fn effects(v: *const Thread, row: u32, a: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    var names: [NAMED][]const u8 = undefined;
    var times: [NAMED]u32 = @splat(0);
    var n: usize = 0;
    var others: u32 = 0;
    for (row..v.rows.len()) |k| {
        const i: u32 = @intCast(k);
        if (v.rows.kindOf(i) != .step) continue;
        if (std.mem.startsWith(u8, v.rows.resultOf(i) orelse "", "denied")) continue;
        const name = v.rows.textOf(i);
        if (!stays(v.h, name)) continue;
        const at = for (names[0..n], 0..) |x, j| {
            if (std.mem.eql(u8, x, name)) break j;
        } else n;
        if (at == NAMED) {
            others += 1;
            continue;
        }
        if (at == n) n += 1;
        names[at] = name;
        times[at] += 1;
    }
    for (names[0..n], times[0..n], 0..) |name, x, j| {
        try out.print(a, "{s}{s} ×{d}", .{ if (j > 0) ", " else "", name, x });
    }
    if (others > 0) try out.print(a, " and {d} more", .{others});
    assert(n <= NAMED);
}

/// Whether a call of tool `name` did something Restore does not undo.
fn stays(h: *const harness.Harness, name: []const u8) bool {
    // The program's own tools that write or run; what they did is not journalled here.
    const own = [_][]const u8{ "Bash", "Edit", "Write" };
    for (own) |x| if (std.mem.eql(u8, x, name)) return true;
    const t = harness.tools.rowOf(h, name) orelse return false;
    return switch (t.effect) {
        .read, .view, .stage => false,
        .spawn, .writes, .leaves, .install, .exec => true,
        .settings => false, // journalled: a Restore of the design takes it back
        .commit, .consent => false, // never the agent's
    };
}
