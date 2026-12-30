//! The agent pane as UI records: the head (`head.zig`), then one of: the conversation, or, while no
//! agent program can answer, the screen that says what is missing (`programs.zig`). The
//! conversation is its log (`log.zig`: the turns, their cards, what runs; or a greeting with
//! suggestions) and what stands under it, each a box of its own: the ask that waits, Dangerously
//! Allow, the files with changes, the queue, the composer. Over it, while it is open, the drawer of
//! the past conversations or the one of the activity. The editor composes the records into the
//! `agent` dock.
//!
//! Every look is a `chat-*` class a theme restyles; the consent buttons are `core.` nodes
//! (`core.agent.<verb>.<arg>`, the node's own id as its command), which no plugin or theme
//! can reach. Buttons carry commands: the view returns them as intents, never a callback.
//!
//! Pure: `Inputs` in, records out. Transcript text is already scrubbed by the harness.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const rows_mod = @import("rows.zig");
const cards = @import("cards.zig");
const calls = @import("calls.zig");
const log_mod = @import("log.zig");
const todo = @import("todo.zig");
const turn = @import("turn.zig");
const queue = @import("queue.zig");
const ask_mod = @import("ask.zig");
pub const activity = @import("activity.zig");
/// Find's bar and its scan of the rows.
pub const find = @import("find.zig");
const icons = @import("icons.zig");
const agents = @import("../../entity/agent/agents.zig");
const programs = @import("programs.zig");
/// The ask the pinned card shows, and an Always of the shown conversation.
pub const Ask = ask_mod.Ask;
pub const Granted = ask_mod.Granted;
/// What is looked for in the log.
pub const Look = find.Look;
/// What the calls' and the other rows' records are made of.
pub const call_rows = calls;
pub const log_rows = rows_mod;
/// A message of the person's, which may be folded.
pub const said_rows = @import("said.zig");
/// Dangerously Allow's nodes (the interactor answers them).
pub const danger = @import("danger.zig");

/// What a running turn is doing, in a word or two.
pub const doing = rows_mod.doing;

/// The log's records as written last, and whether something in it counts time.
pub const Log = log_mod.Log;
/// Whether the pane is presented again each second.
pub const ticking = log_mod.ticking;
/// The turn whose line hides a row.
pub const hiddenIn = turn.hiddenIn;

const Transcript = harness.transcript.Transcript;
pub const Program = programs.Program;

/// Whether the pane can be talked to.
pub const Gate = union(enum) {
    /// The organisation keeps agents off.
    off,
    /// Its agent program is not installed, or not signed in.
    need: programs.Need,
    open,
};
/// The pane while the organisation keeps agents off.
const OFF = "Your organisation has turned agents off in Schemify.";

/// What an empty log says, above and below the fold of its suggestions.
const HELLO = "What are we designing?";
// The model providers' terms ask that people be told, at each chat's start and beside the
// answers, that this is AI and must be checked.
const HELLO_SUB = "This is AI. Check its work, then Accept.";
/// What an answer's foot says beside its time, on every answer: the same terms.
pub const NOTICE = "AI, check its work";
/// What an empty log offers (`agent.pick.<k>` puts the k-th in the composer).
pub const SUGGESTIONS = [_][]const u8{
    "Explain this schematic",
    "Check this design for problems",
    "Write a testbench for this cell",
    "Size the transistors for a target gm/Id",
};
/// Seconds of silence after which the running turn's line counts them.
const QUIET_MIN = 3;

/// What became of an ask or a change that Dangerously Allow took.
pub const AUTO = "accepted automatically";
/// What took an ask that the person answered with Always.
pub const KEPT = "allowed for this chat";

/// A past conversation: its title, how long ago it was, its number (`agent.history.<n>`) and its
/// file's (`agent.history.name<ms>`, `drop<ms>`).
pub const Past = struct { title: []const u8, when: []const u8, n: u32 = 0, ms: u64 = 0 };

/// A row of the composer's `@` or `/` menu: the name it writes, and a word about it.
pub const Choice = struct { label: []const u8, note: []const u8 = "" };

/// What the pane shows.
// tidy: allow-fn(bool-heavy-struct) one row per frame, never a table
pub const Inputs = struct {
    pane: *const chat.Pane,
    gate: Gate,
    /// The conversation's rows and whether its turn runs.
    rows: ?*const Transcript = null,
    busy: bool = false,
    /// The person's agent programs, and what the last sign-in to one said ("" nothing).
    programs: []const Program = &.{},
    login_said: []const u8 = "",
    /// The person asked for the sign-in themselves: it has a way back.
    login_back: bool = false,
    /// What is used of their plan (none: an API key, or the program does not say).
    usage: []const agents.Limit = &.{},
    /// The models the program offers (none until it started), and the words for how hard one can
    /// be told to think, its own choice first.
    models: []const agents.Model = &.{},
    efforts: []const []const u8 = &.{""},
    /// The past conversations' overlay is open: those that match its search, newest first (of
    /// `chats_all`), what is searched, and the number of the one the pane shows.
    picking: bool = false,
    /// The overlay has its search field.
    seeking: bool = false,
    activity_drawer: ?activity.State = null,
    past: []const Past = &.{},
    chats_all: usize = 0,
    project: []const u8 = "",
    find: []const u8 = "",
    open_past: ?u32 = null,
    /// Another number for each conversation shown.
    chat_no: u32 = 0,
    /// The one of `past` whose name is edited.
    naming: ?u32 = null,
    /// What the shown conversation is called.
    title: []const u8 = "New chat",
    /// What the pane says of the person's last click ("" nothing).
    notice: []const u8 = "",
    /// The pane lies under the canvas: wide and low.
    wide: bool = false,
    /// And so low that an ask takes the place of what waits.
    low: bool = false,
    /// The picked model takes an effort, as far as is known.
    thinks: bool = true,
    /// The composer's menu (empty: shut), its highlighted row, and how many more names fit.
    menu: []const Choice = &.{},
    menu_at: u32 = 0,
    menu_more: u32 = 0,
    /// The wall clock, Unix ms (what a running call's time is counted to); 0: no times run.
    now_ms: i64 = 0,
    /// The log as it was written last (null: it is written whole), and a number the caller
    /// changes with anything the log shows beside its rows.
    log: ?*Log = null,
    key: u64 = 0,
    /// The shown conversation's jobs: how far each is.
    tasks: ?*const harness.tasks.Tasks = null,
    /// The ask that waits in the shown conversation (the chat fills it).
    ask: ?Ask = null,
    /// Seconds the running turn has said nothing.
    quiet_s: u32 = 0,
    /// What is looked for in the log (null: the find bar is shut).
    look: ?Look = null,
    /// What the person always allows in the shown conversation.
    granted: []const Granted = &.{},
    /// The pane's open rows of the shown conversation (`records` sets it).
    open: *const chat.pane.Rows = &NONE_OPEN,
};

const NONE_OPEN: chat.pane.Rows = .empty;

/// Writes the pane's records for `given`.
pub fn records(w: *Writer, given: Inputs) Writer.Error!void {
    var in = given;
    in.open = in.pane.opened();
    const start = w.end;
    try node(w, "agent.pane", "panel", "", "chat-pane");
    if (in.gate == .off) return off(w, in);
    if (in.gate == .need) return programs.screen(w, in, in.gate.need);
    try @import("history_drawer.zig").draw(w, in);
    if (in.activity_drawer) |s| try activity.draw(w, in, s);
    try @import("head.zig").draw(w, in);
    try find.bar(w, in);
    const n = if (in.rows) |r| r.len() else 0;
    if (n == 0 and in.pane.cards.items.len == 0) {
        try hello(w, in);
        if (in.busy or going(in) > 0) {
            try node(w, "agent.foot", "panel", "agent.pane", "chat-foot");
            try status(w, in, "agent.foot");
        }
    } else {
        try node(w, "agent.log", "scroll", "agent.pane", "chat-log");
        var no: [12]u8 = undefined; // another chat is read from its end (`view/gui/tall.zig`)
        try rec.attr(w, "label", print(&no, "{d}", .{in.chat_no}));
        if (in.pane.back) |i| {
            var id: [32]u8 = undefined; // its question is seen whole
            try rec.attr(w, "value", print(&id, "agent.r{d}", .{i}));
        } else if (in.look) |l| try find.show(w, l);
        try log(w, in);
    }
    if (n > 0) {
        // Drawn over the log while it is not at its end, with how many messages came since it left
        // it (`view/gui/scroll.zig` counts from `value`).
        try node(w, "agent.jump", "button", "agent.pane", "chat-jump");
        var count: [12]u8 = undefined;
        try rec.attr(w, "value", print(&count, "{d}", .{messages(in.rows.?)}));
        try rec.attr(w, "label", "Scroll to bottom");
        try rec.attr(w, "icon", icons.ICON_DOWN);
        try rec.attr(w, "tooltip", "Scroll to bottom");
    }
    try dock(w, in);
    assert(w.end > start);
    assert(w.buffer[w.end - 1] == '\n');
}

// ---- private ----

/// The messages of `r`, the person's and the agent's.
fn messages(r: *const Transcript) u32 {
    var n: u32 = 0;
    for (r.rows.items(.kind)) |k| n += @intFromBool(k == .user or k == .text);
    return n;
}

/// What is in the log: its turns, the cards behind them, and while a turn
/// runs its plan and what it is doing, always last.
fn log(w: *Writer, in: Inputs) Writer.Error!void {
    const n = if (in.rows) |r| r.len() else 0;
    if (in.rows) |r| try log_mod.rows(w, in, r);
    if (n == 0) try cards.before(w, in, 0);
    // A settled turn has written its own.
    if (n == 0 or in.busy) try cards.between(w, in, n -| 1, std.math.maxInt(u32));
    if (in.busy and n > 0) {
        const r = in.rows.?;
        const from = turn.live(r, true);
        if (todo.newest(r, from, n)) |args| try todo.card(w, args, from, true);
    }
    try status(w, in, "agent.log");
}

/// An empty conversation: the greeting, and what to ask, in the middle of the pane; two of them to
/// a row where it is low.
fn hello(w: *Writer, in: Inputs) Writer.Error!void {
    const start = w.end;
    try node(w, "agent.empty", "scroll", "agent.pane", "chat-empty");
    try node(w, "agent.empty.top", "panel", "agent.empty", "spacer");
    if (!in.wide) {
        try node(w, "agent.empty.mark", "label", "agent.empty", "chat-empty-mark");
        try rec.attr(w, "icon", icons.ICON_SPARK);
    }
    try label(w, "agent.hello", "agent.empty", "chat-empty-title", HELLO);
    try label(w, "agent.hello.sub", "agent.empty", "chat-empty-sub", HELLO_SUB);
    var id: [32]u8 = undefined;
    var row: []const u8 = "agent.empty";
    for (SUGGESTIONS, 0..) |text, k| {
        if (in.wide and k % 2 == 0) {
            row = if (k == 0) "agent.empty.row0" else "agent.empty.row2";
            try node(w, row, "panel", "agent.empty", "chat-suggest-row");
        }
        const name = print(&id, "agent.pick.{d}", .{k});
        try node(w, name, "button", row, if (in.wide) "chat-suggest-half" else "chat-suggest");
        try rec.attr(w, "label", text);
        try rec.attr(w, "command", name);
    }
    try node(w, "agent.empty.end", "panel", "agent.empty", "spacer");
    assert(w.end > start);
}

/// Background tasks that run. A running turn's own are lines of it: they are not counted.
pub fn going(in: Inputs) u32 {
    if (in.busy) return 0;
    var n: u32 = 0;
    for (if (in.tasks) |x| x.rows.items else &.{}) |*k| n += @intFromBool(k.state == .running);
    return n;
}

/// "3 tasks running" in `parent`, while some do; a click lists them.
pub fn running(w: *Writer, in: Inputs, parent: []const u8) Writer.Error!void {
    const n = going(in);
    if (n == 0) return;
    var buf: [64]u8 = undefined;
    const text = print(&buf, "{d} task{s} running", .{ n, if (n == 1) "" else "s" });
    try node(w, "agent.running", "button", parent, "chat-running");
    try rec.attr(w, "label", text);
    try rec.attr(w, "tooltip", "Show the background tasks");
    try rec.attr(w, "command", "agent.history.activity");
    assert(w.buffer[w.end - 1] == '\n');
}

/// The end of the log while a turn runs: what else does, and what the turn is doing.
fn status(w: *Writer, in: Inputs, parent: []const u8) Writer.Error!void {
    assert(in.gate == .open);
    if (in.busy or in.rows == null or in.rows.?.len() == 0) try running(w, in, parent);
    if (!in.busy) return; // an idle chat's newest turn has said what runs
    try node(w, "agent.working", "label", parent, "chat-working");
    const does = if (in.rows) |r| doing(r) else "Thinking…";
    if (in.quiet_s < QUIET_MIN) return rec.attr(w, "label", does);
    var said: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&said, "{s} {d} s", .{ does, in.quiet_s }) catch does;
    try rows_mod.value(w, "agent.working", "label", text);
}

/// Over the composer what waits or holds (Dangerously Allow, staged changes, the queue), the ask
/// that waits, and what the last click had to say. In a low pane one of them gives way and scrolls:
/// the ask's text, else what waits; the answers and the composer never do. While the composer's
/// menu is up, or an ask in a pane that is low, it stands in the place of what waits.
fn dock(w: *Writer, in: Inputs) Writer.Error!void {
    assert(in.gate != .off);
    assert(in.pane.cards.items.len <= chat.pane.CARDS_MAX);
    try node(w, "agent.dockwrap", "panel", "agent.pane", "chat-dock-wrap");
    try node(w, "agent.dock", "panel", "agent.dockwrap", "chat-dock");
    const room = in.menu.len == 0 and !(in.low and in.ask != null);
    if (room and waits(in)) {
        const kind = if (in.ask == null or in.pane.peek.count() > 0) "scroll" else "panel";
        try node(w, "agent.over", kind, "agent.dock", "chat-over");
        try danger.bar(w, in);
        try cards.bar(w, in);
        try queue.list(w, in);
    }
    try ask_mod.pinned(w, in);
    try says(w, in, "agent.dock");
    try @import("composer.zig").draw(w, in);
    // More room under the composer than over it.
    try node(w, "agent.dock.end", "panel", "agent.dockwrap", "chat-drawer-end");
    assert(w.buffer[w.end - 1] == '\n');
}

/// Whether a list over the composer is unfolded.
pub fn unfolded(in: Inputs, list: chat.pane.Fold) bool {
    return if (in.ask != null) in.pane.peek.contains(list) else !in.pane.shut.contains(list);
}

/// What the last click had to say, in `parent`.
pub fn says(w: *Writer, in: Inputs, parent: []const u8) Writer.Error!void {
    if (in.notice.len == 0) return;
    try node(w, "agent.notice", "prose", parent, "chat-notice");
    try rec.attr(w, "value", in.notice);
    try rec.attr(w, "command", "agent.pick"); // a click on a link in it: its address
}

fn waits(in: Inputs) bool {
    if (in.pane.allow != .off or in.pane.queued.len > 0) return true;
    for (in.pane.cards.items) |c| if (c.state == .open) return true;
    return false;
}

/// The pane without the assistant.
fn off(w: *Writer, in: Inputs) Writer.Error!void {
    assert(in.pane.cards.items.len <= chat.pane.CARDS_MAX);
    assert(in.gate == .off);
    try node(w, "agent.head", "panel", "agent.pane", "chat-head");
    try label(w, "agent.title", "agent.head", "chat-title", "Agent");
    try node(w, "agent.spacer", "panel", "agent.head", "spacer");
    try node(w, "agent.log", "panel", "agent.pane", "chat-log");
    try node(w, "agent.offcard", "panel", "agent.log", "chat-user");
    try node(w, "agent.off", "prose", "agent.offcard", "chat-off");
    try rec.attr(w, "value", OFF);
}

/// `f` with `args` in `buf`, which is sized for it (ids and short static words only).
pub fn print(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    assert(buf.len > 0);
    // tidy: allow(swallowed-error) every caller sizes `buf` for its ids and words
    return std.fmt.bufPrint(buf, f, args) catch unreachable;
}

/// `node <id> <kind>`, its parent (none for "") and style.
pub fn node(
    w: *Writer,
    id: []const u8,
    kind: []const u8,
    parent: []const u8,
    style: []const u8,
) Writer.Error!void {
    assert(id.len > 0);
    assert(style.len > 0);
    try w.print("node {s} {s}\n", .{ id, kind });
    if (parent.len > 0) try w.print("  parent {s}\n", .{parent});
    try w.print("  style {s}\n", .{style});
}

/// A label `id` under `parent` saying `text`.
pub fn label(
    w: *Writer,
    id: []const u8,
    parent: []const u8,
    style: []const u8,
    text: []const u8,
) Writer.Error!void {
    assert(id.len > 0);
    assert(parent.len > 0);
    try node(w, id, "label", parent, style);
    try rec.attr(w, "label", text);
}

/// An icon button `id` of `parent` running `command`; `name` is its tooltip.
pub fn icon(
    w: *Writer,
    id: []const u8,
    parent: []const u8,
    name: []const u8,
    path: []const u8,
    command: []const u8,
) Writer.Error!void {
    try node(w, id, "button", parent, "chat-icon");
    try rec.attr(w, "label", name);
    try rec.attr(w, "icon", path);
    try rec.attr(w, "tooltip", name);
    try rec.attr(w, "command", command);
}

/// Item `id` of the `⋮` menu.
pub fn item(w: *Writer, id: []const u8, text: []const u8, command: []const u8) Writer.Error!void {
    assert(command.len > 0);
    try node(w, id, "item", "agent.more", "chat-item");
    try rec.attr(w, "label", text);
    try rec.attr(w, "command", command);
}

/// A core-owned button `id` running `command` (consent: only a click on it answers).
pub fn button(
    w: *Writer,
    parent: []const u8,
    id: []const u8,
    text: []const u8,
    command: []const u8,
    primary: bool,
) Writer.Error!void {
    assert(std.mem.startsWith(u8, id, "core.")); // core-owned: no plugin or theme reaches it
    assert(command.len > 0);
    try node(w, id, "button", parent, if (primary) "core.chat-primary" else "core.chat");
    try rec.attr(w, "label", text);
    try rec.attr(w, "command", command);
}
