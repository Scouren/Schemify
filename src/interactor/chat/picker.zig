//! The past conversations' overlay (`dialog.chats`): the one used last first, narrowed by what the
//! person types to those whose title or words hold all of it. What each said is read when the
//! overlay opens, off the frame (50 long chats are 20 ms): until it is there, the titles are
//! searched. The rows are the presenter's. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const history = @import("history.zig");
const Chat = @import("chat.zig").Chat;
const Editor = editor.Editor;

/// What the listed conversations say, being read on a thread of its own: it has its own copy of
/// the list, and nothing of it is read before `done`.
const Reading = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    root: []const u8,
    past: []const history.Past,
    texts: [][]const u8,
    done: std.atomic.Value(bool) = .init(false),
    task: std.Io.Future(void) = undefined,

    fn work(r: *Reading) void {
        assert(r.texts.len == r.past.len);
        defer r.done.store(true, .release);
        // Scratch per file: only its words are kept.
        var scratch: std.heap.ArenaAllocator = .init(r.arena.child_allocator);
        defer scratch.deinit();
        for (r.texts, r.past) |*t, p| {
            _ = scratch.reset(.retain_capacity);
            t.* = p.title;
            const said = history.words(r.io, scratch.allocator(), r.root, p) catch return;
            t.* = r.arena.allocator().dupe(u8, said) catch return;
        }
    }

    fn end(r: *Reading, gpa: Allocator) void {
        assert(r.texts.len == r.past.len);
        r.task.await(r.io);
        r.arena.deinit();
        gpa.destroy(r);
    }
};

/// The overlay's state: one row per chat.
pub const Picker = struct {
    /// Holds `texts` while the overlay is open.
    arena: std.heap.ArenaAllocator,
    /// What each listed conversation says, in `Chat.past`'s order.
    texts: []const []const u8 = &.{},
    /// Its titles, until `reading` is done.
    reading: ?*Reading = null,
    /// The next dismissal returns the keyboard to this conversation.
    open_drawer: bool = false,
    /// It has the search field.
    seek: bool = false,
    /// The listed conversation whose name is edited in place.
    naming: ?u32 = null,
    query: std.ArrayList(u8) = .empty,

    /// Nothing read, nothing searched.
    pub fn init(gpa: Allocator) Picker {
        return .{ .arena = .init(gpa) };
    }

    /// Frees what was read and the query.
    pub fn deinit(p: *Picker, gpa: Allocator) void {
        if (p.reading) |r| r.end(gpa);
        p.arena.deinit();
        p.query.deinit(gpa);
        p.* = undefined;
    }

    /// The person typed `text` in the search.
    pub fn search(p: *Picker, gpa: Allocator, text: []const u8) Allocator.Error!void {
        assert(text.len < 1 << 24);
        p.query.clearRetainingCapacity();
        try p.query.appendSlice(gpa, text);
    }

    /// Whether the search keeps conversation `i` of the list.
    pub fn has(p: *const Picker, i: usize) bool {
        if (i >= p.texts.len) return p.query.items.len == 0;
        return history.matches(p.texts[i], p.query.items);
    }
};

/// Opens the overlay over the pane: to browse, or (`seek`) with an empty search field that has the
/// keyboard. Escape, its close button and a press beside it close it.
pub fn open(c: *Chat, e: *Editor, seek: bool) !void {
    if (e.dialogs.modal()) return;
    try c.listPast();
    const p = &c.picker;
    _ = p.arena.reset(.retain_capacity);
    p.texts = &.{};
    const a = p.arena.allocator();
    const texts = try a.alloc([]const u8, c.past.len);
    for (texts, c.past) |*t, past| t.* = try a.dupe(u8, past.title);
    p.texts = texts;
    if (p.reading) |r| r.end(c.gpa);
    p.reading = null;
    p.reading = try begin(c);
    p.query.clearRetainingCapacity();
    p.open_drawer = true;
    p.seek = seek;
    p.naming = null;
    e.showDialog(.chats, "dialog.chats");
    if (seek) e.dialogs.focus_next = "dialog.chats.search";
    assert(p.texts.len == c.past.len);
}

/// Starts reading what the listed conversations say.
fn begin(c: *Chat) Allocator.Error!?*Reading {
    const r = try c.gpa.create(Reading);
    r.* = .{ .arena = .init(c.gpa), .io = c.ctx.io, .root = "", .past = &.{}, .texts = &.{} };
    errdefer c.gpa.destroy(r);
    errdefer r.arena.deinit();
    const a = r.arena.allocator();
    const past = try a.dupe(history.Past, c.past);
    for (past) |*p| p.title = try a.dupe(u8, p.title);
    r.past = past;
    r.root = try a.dupe(u8, c.setup.root);
    r.texts = try a.alloc([]const u8, past.len);
    for (r.texts, past) |*t, p| t.* = p.title;
    assert(r.texts.len == c.past.len);
    r.task = c.ctx.io.concurrent(Reading.work, .{r}) catch {
        r.arena.deinit(); // no thread: the titles are searched
        c.gpa.destroy(r);
        return null;
    };
    return r;
}

/// One frame: the words that were read are searched from now on.
pub fn poll(c: *Chat, e: *Editor) !void {
    const p = &c.picker;
    assert(c.past.len <= history.LISTED);
    if (p.open_drawer and e.dialogs.open != .chats and e.dialogs.open != .chat_activity) {
        p.open_drawer = false;
        if (!e.dialogs.modal()) try c.focusInput(e);
    }
    const r = p.reading orelse return;
    if (!r.done.load(.acquire)) return;
    defer {
        r.end(c.gpa);
        p.reading = null;
        c.key +%= 1;
    }
    if (p.texts.len != r.texts.len) return; // the list is another one
    const a = p.arena.allocator();
    const texts = try a.alloc([]const u8, r.texts.len);
    for (texts, r.texts) |*t, x| t.* = try a.dupe(u8, x);
    p.texts = texts;
    assert(p.texts.len == r.past.len);
}

/// Opens conversation `n` of the list and shuts the overlay.
pub fn pick(c: *Chat, e: *Editor, n: u32) !void {
    if (e.dialogs.open == .chats) e.closeDialog();
    c.key +%= 1;
    try c.openPast(e, n);
    try c.focusInput(e);
}

/// Enter in the search: the first row.
pub fn first(c: *Chat, e: *Editor) !void {
    if (e.dialogs.open != .chats) return;
    for (0..c.past.len) |i| if (c.picker.has(i)) return pick(c, e, @intCast(i));
}
