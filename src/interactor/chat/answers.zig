//! What the person answers and asks of the running turn besides its composer: the ask that
//! waits and Deny with words, Stop on a job, Retry on a failed call, the last words back; and the
//! times the pane counts. Every answer goes through the doors of `chat.zig`. Allocation failure
//! is the only error; the rest is said in the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const Fold = @import("../../entity/chat/port.zig").pane.Fold;
const harness = @import("../harness/harness.zig");
const presenter = @import("../../presenter/chat/chat.zig");
const chat_mod = @import("chat.zig");
const wants = @import("../agent/wants.zig");
const changes = @import("changes.zig");
const look = @import("look.zig");
const menu = @import("menu.zig");
const rewind = @import("rewind.zig");
const staged = @import("staged.zig");
const Chat = chat_mod.Chat;
const Editor = editor.Editor;
const Thread = @import("../agent/thread.zig").Thread;

/// `agent.toggle.<arg>` that is no row of the log: a list over the composer (`Fold`), the find bar,
/// a staged file opened (`f<id>`), a card's line on the canvas (`o<card>_<row>`), a stack's single
/// steps (`x<card>`), a name clicked in what a call shows (`w<row> <word>`). False: it is a row.
pub fn toggle(c: *Chat, e: *Editor, arg: []const u8) !bool {
    assert(arg.len < 1 << 24);
    if (std.meta.stringToEnum(Fold, arg)) |f| {
        const waits = presenter.log_rows.waiting(&c.conv.rows) != null;
        if (waits) c.pane.peek.toggle(f) else c.pane.shut.toggle(f);
    } else if (try look.click(c, e, arg)) {
        return true;
    } else if (arg.len == 0) {
        return true;
    } else switch (arg[0]) {
        'f' => try staged.show(c, e, chat_mod.num(arg[1..]) orelse return true),
        'o' => try changes.show(c, e, arg[1..]),
        'x' => {
            const k = chat_mod.num(arg[1..]) orelse return true;
            if (k >= c.pane.cards.items.len) return true;
            const card = &c.pane.cards.items[k];
            card.wide = !card.wide and card.stages.len > 1;
            card.epoch -%= 1; // made again, with or without its steps
        },
        'w' => try changes.go(c, e, arg[1..]),
        else => return false,
    }
    return true;
}

/// `agent.pick.<arg>` that is no row of a menu: the words looked for (`find?<words>`), a link of an
/// answer (`url?<address>`: a page, never a file) or Retry on a failed call (`r<row>`). False: it
/// is another's.
pub fn pick(c: *Chat, e: *Editor, arg: []const u8) !bool {
    assert(arg.len < 1 << 24);
    if (std.mem.cutPrefix(u8, arg, "url?")) |url| {
        const page = for ([_][]const u8{ "https://", "http://" }) |x| {
            if (std.mem.startsWith(u8, url, x)) break true;
        } else false;
        if (!page) {
            try e.sayf("Not a web address: {s}", .{url});
        } else try e.out.urls.append(e.gpa, try e.gpa.dupe(u8, url));
        return true;
    }
    const words = "find?";
    if (std.mem.startsWith(u8, arg, words)) {
        c.look.say(arg[words.len..]);
        c.key +%= 1;
        return true;
    }
    if (!std.mem.startsWith(u8, arg, "r")) return false;
    try retry(c, e, chat_mod.num(arg[1..]) orelse return false);
    return true;
}

/// `agent.edit.<arg>` and (`drop`) `agent.drop.<arg>`: the person's
/// last words (`recall`), a mark in the composer (`at`, `slash`), a running job (`t<id>`), else a
/// chip of the queue.
pub fn edit(c: *Chat, e: *Editor, drop: bool, arg: []const u8) !void {
    assert(arg.len < 1 << 24);
    if (!drop and std.mem.eql(u8, arg, "recall")) return recall(c, e);
    if (!drop and std.mem.eql(u8, arg, "at")) return menu.begin(c, e, '@');
    if (!drop and std.mem.eql(u8, arg, "slash")) return menu.begin(c, e, '/');
    if (!drop or !std.mem.startsWith(u8, arg, "t")) return requeue(c, e, drop, arg);
    return stopTask(c, chat_mod.num(arg[1..]) orelse return);
}

/// A chip of the shown conversation's queue: `q<id>` edits (back into the composer) or drops
/// it, `n<id>` sends it at the next step, `unqueue` drops the newest. A message that was sent
/// meanwhile stays sent.
fn requeue(c: *Chat, e: *Editor, drop: bool, arg: []const u8) !void {
    if (!drop and try rewind.edit(c, e, arg)) return; // a message that was sent
    const v = &c.conv;
    const list = v.queue.items.items;
    const newest = !drop and std.mem.eql(u8, arg, "unqueue");
    if (newest and list.len == 0) return;
    const said = chat_mod.num(arg[@min(arg.len, 1)..]) orelse 0; // no message is number 0
    const id = if (newest) list[list.len - 1].id else said;
    if (id == 0) return;
    assert(arg.len > 0); // a number, or `unqueue`
    if (!drop and arg[0] == 'n') return v.queue.hurry(id);
    if (arg[0] != 'q' and !newest) return;
    const edits = !drop and !newest;
    const words = (if (edits) v.queue.lift(id) else v.queue.take(id)) orelse return;
    defer c.gpa.free(words);
    if (edits) try c.compose(e, words);
}

/// Copies row `row` of the shown conversation, whole, to the system clipboard, through the window.
pub fn copyRow(c: *Chat, e: *Editor, row: u32) !void {
    const v = &c.conv;
    if (row >= v.rows.len()) return;
    e.out.clipboard.clearRetainingCapacity();
    try e.out.clipboard.appendSlice(e.gpa, v.rows.textOf(row));
    try c.tell("Copied the message.");
}

/// Stop on a running job's line: what `task.cancel` asks of it, by the person.
fn stopTask(c: *Chat, id: u32) !void {
    const v = &c.conv;
    if (v.h.tasks.find(id)) |t| if (t.state == .running) {
        t.cancel = true;
    };
}

/// Retry on failed row `row`: the agent is asked, in the person's words, to make the call
/// again. Only a read or a bench run offers it; nothing is run here, and nothing of the
/// tool's own text is in the words.
fn retry(c: *Chat, e: *Editor, row: u32) !void {
    const v = &c.conv;
    if (row >= v.rows.len() or v.rows.kindOf(row) != .step) return;
    const name = presenter.call_rows.retryable(&v.rows, row) orelse return;
    const a = e.frame.allocator();
    const words = try std.fmt.allocPrint(a, "Please make the failed {s} call again.", .{name});
    const draft = try a.dupe(u8, c.pane.draft.items);
    try c.say(e, words, v.busy);
    try c.pane.setDraft(c.gpa, draft); // what the person was writing stays
    c.key +%= 1;
}

/// The person's last words of the shown conversation, back in an empty composer.
fn recall(c: *Chat, e: *Editor) !void {
    const v = &c.conv;
    if (c.pane.draft.items.len > 0) return;
    var i = v.rows.len();
    while (i > 0) : (i -= 1) {
        if (v.rows.kindOf(i - 1) == .user) return c.compose(e, v.rows.textOf(i - 1));
    }
}

/// Seconds since conversation `v`'s rows last changed.
pub fn quiet(c: *Chat, v: *const Thread, now: u64) u32 {
    if (c.heard.ms == 0 or c.heard.epoch != v.rows.epoch) {
        c.heard = .{ .epoch = v.rows.epoch, .ms = now };
    }
    return @intCast(@min((now -| c.heard.ms) / 1000, 1 << 20));
}

/// Notes in `v`'s rows what they do not say yet, at `ms`: when the newest message came (it may have
/// waited in the queue), and when the answers before it, and once the turn is over its own, were
/// given. An answer's foot says how long ago that was, and its turn's line how long it took.
/// `ended`: whether the newest turn may have ended just now. The first `past` rows were read back:
/// what they do not say is not known.
pub fn stamp(v: *Thread, ms: u64, ended: bool, past: u32) !void {
    const r = &v.rows;
    assert(ms > 0);
    var u = r.len();
    while (u > 0) : (u -= 1) if (r.kindOf(u - 1) == .user) break;
    if (u == 0) return;
    u -= 1;
    if (v.busy and r.rows.items(.start_ms)[u] == 0) try at(v, u, ms);
    const end = if (v.busy) u else if (ended) r.len() else return;
    if (end > past) try answered(v, end, ms);
}

/// The answer that ends at row `end`, if it has one, its message says when it came and it does not.
fn answered(v: *Thread, end: u32, ms: u64) !void {
    const starts = v.rows.rows.items(.start_ms);
    var said: ?u32 = null;
    var i = end;
    while (i > 0) : (i -= 1) switch (v.rows.kindOf(i - 1)) {
        .text => {
            if (said == null) said = i - 1;
        },
        .note => {},
        .step, .ask => if (said == null) return,
        .user => {
            const k = said orelse return;
            assert(k > i - 1);
            if (starts[k] == 0 and starts[i - 1] > 0) try at(v, k, ms);
            return;
        },
    };
}

fn at(v: *Thread, i: u32, ms: u64) !void {
    v.rows.rows.items(.start_ms)[i] = @intCast(ms);
    v.rows.rows.items(.end_ms)[i] = @intCast(ms);
    try v.rows.patch(v.gpa, i, null, null, null); // it is drawn and kept again
}

/// The ask of `v` that waits, with the call it is about. What it says is the model's and the
/// tool's words: nothing in them is hidden from the person who answers.
pub fn askOf(a: Allocator, v: *const Thread) !?presenter.Ask {
    if (!v.busy) return null;
    const row = presenter.log_rows.waiting(&v.rows) orelse return null;
    var n: u32 = 0;
    for (v.rows.rows.items(.kind), v.rows.rows.items(.state)) |k, s| {
        n += @intFromBool(k == .ask and s == .running);
    }
    assert(n > 0); // `row` is one
    const id = v.rows.rows.items(.ask)[row];
    const why = try staged.visible(a, v.rows.textOf(row));
    var out: presenter.Ask = .{ .id = id, .why = why, .waiting = n };
    for (v.asks.items) |x| if (x.n == id) { // the program's own tool
        const q = &x.q;
        try called(a, &out, q.tool, q.args);
        if (q.always.len > 0) out.always = .{
            .words = try staged.visible(a, q.grants),
            .hash = std.hash.Wyhash.hash(0, q.always),
        };
        return out;
    };
    for (v.h.asks.items) |q| if (q.id == id) try called(a, &out, q.name, q.args);
    if (try v.h.mayAlways(a, id)) |o| {
        out.always = .{ .words = try staged.visible(a, o.words), .hash = o.hash };
    }
    return out;
}

fn called(a: Allocator, out: *presenter.Ask, tool: []const u8, args: []const u8) !void {
    const w = try wants.of(a, args);
    out.tool = try staged.visible(a, tool);
    out.command = w.command;
    out.about = w.about;
    out.args = w.args;
}

/// The click on an ask's button (`yes`: `core.agent.allow.<arg>`, else deny's): Allow or Deny of
/// ask `<id>`, Deny with the words in the box (`<id>w`), Always (`<id>a<hash>`), or an Always
/// taken back (`g<id>`).
pub fn decide(c: *Chat, e: *Editor, arg: []const u8, yes: bool) !void {
    const v = &c.conv;
    try c.focusInput(e); // the person writes on
    c.pane.peek = .empty;
    if (yes and offerOf(arg) != null) {
        _ = try always(e, v, arg);
        return;
    }
    if (!yes and try revoke(c, e, arg)) return;
    const id = chat_mod.num(if (yes) arg else std.mem.trimEnd(u8, arg, "w")) orelse return;
    assert(arg.len > 0); // it holds a number
    const words = arg[arg.len - 1] == 'w';
    if (words and std.mem.trim(u8, c.pane.draft.items, " \t\r\n").len == 0) {
        return e.say("Type here what the agent should do instead, then click that again.");
    }
    try v.answer(id, if (yes) .yes else .no);
    // Only Deny takes words: behind the denied call's result.
    if (words) try c.say(e, c.pane.draft.items, true);
}

/// The click on the pinned card's Always (`core.agent.allow.<id>a<hash>`, the hash of what the card
/// said it grants): granted, and the ask answered yes. When that is not what it would grant now,
/// nothing is granted or answered, and the card is drawn again. Whether it was granted. A key never
/// gets here (`view/gui/keyed.zig`).
pub fn always(e: *Editor, v: *Thread, arg: []const u8) !bool {
    const id, const hash = offerOf(arg) orelse return false;
    assert(id > 0);
    // Only the ask the card shows: the oldest that waits.
    const shown = try askOf(e.frame.allocator(), v) orelse return false;
    if (shown.id != id) return false;
    const own = for (v.asks.items) |q| {
        if (q.n == id) break true;
    } else false;
    const same = if (own)
        if (shown.always) |o| o.hash == hash else false
    else
        try v.h.always(e.frame.allocator(), id, hash);
    if (!same) {
        // The click draws the card again (`Chat.click`), without the button when it has none now.
        try e.say("What this would allow has changed: look at it again.");
        return false;
    }
    for (v.rows.rows.items(.kind), v.rows.rows.items(.ask), 0..) |k, n, i| {
        if (k == .ask and n == id) try v.rows.takenBy(v.gpa, @intCast(i), presenter.KEPT);
    }
    try v.answer(id, if (own) .always else .yes);
    return true;
}

/// `<id>a<16 hex digits>` as the card writes it and no other way; null for any other text.
pub fn offerOf(arg: []const u8) ?struct { u32, u64 } {
    const id, const hex = std.mem.cutScalar(u8, arg, 'a') orelse return null;
    const n = chat_mod.num(id) orelse return null;
    if (n == 0 or hex.len != 16) return null;
    const hash = std.fmt.parseInt(u64, hex, 16) catch return null;
    var buf: [32]u8 = undefined;
    // tidy: allow(swallowed-error) ten digits, a letter and sixteen more fit
    const same = std.fmt.bufPrint(&buf, "{d}a{x:0>16}", .{ n, hash }) catch unreachable;
    return if (std.mem.eql(u8, same, arg)) .{ n, hash } else null;
}

/// Simulation → Add as a design-flow block: the active cell (or the project-relative `arg`), whose
/// steps from schematic to layout the agent then checks off.
pub fn addBlock(c: *Chat, e: *Editor, arg: []const u8) !void {
    const a = e.frame.allocator();
    const h, _ = e.active() orelse return;
    const path = e.session.docs.pathOf(h) orelse return e.say("save the cell first");
    const own = std.mem.cutPrefix(u8, path, e.session.root) orelse
        return e.say("this cell is not of the project");
    const cell = if (arg.len > 0) arg else std.mem.trimStart(u8, own, "/");
    const block = std.fs.path.stem(cell);
    if (try harness.gates.addBlock(&c.h, a, block, cell)) |why| return e.say(why);
    try e.sayf("{s} is a block of the design flow: the agent checks its steps off", .{block});
}

/// The click on a ⋮ menu row that takes an Always back: of one of Schemify's tools
/// (`core.agent.deny.g<id>`), or all that the agent program was given (`gp`). Whether there was
/// one.
pub fn revoke(c: *Chat, e: *Editor, arg: []const u8) !bool {
    if (std.mem.eql(u8, arg, "gp")) {
        if (c.conv.grants.items.len == 0) return false;
        try e.say(if (c.conv.takeBack())
            "Taken back: the agent asks again."
        else
            "Taken back: the agent asks again from your next message on.");
        return true;
    }
    if (arg.len < 2 or arg[0] != 'g' or !std.ascii.isDigit(arg[1])) return false;
    const gone = c.h.grants.drop(c.h.gpa, chat_mod.num(arg[1..]) orelse return false);
    if (gone) try e.say("Taken back: the agent asks again.");
    return gone;
}

/// Each Always of Schemify's own tools, and in one row those of the agent program's, for the ⋮
/// menu, in `a`.
pub fn granted(a: Allocator, c: *const Chat) ![]const presenter.Granted {
    var out: std.ArrayList(presenter.Granted) = .empty;
    for (c.h.grants.list()) |g| try out.append(a, .{
        .id = try std.fmt.allocPrint(a, "g{d}", .{g.id}),
        .words = try staged.visible(a, g.words),
    });
    const own = c.conv.grants.items;
    if (own.len > 0) try out.append(a, .{
        .id = "gp",
        .words = try staged.visible(a, try std.mem.replaceOwned(u8, a, own, "\n", ", ")),
    });
    return out.items;
}
