//! A conversation's transcript: the rows the chat screen shows. Rows are columns over one byte
//! slab; every write bumps `epoch` and stamps the row, so a presenter asks `changedSince(epoch)`
//! (contracts.md rule 2). Text here is already scrubbed: the transcript is display, never replayed.
//!
//! Capacity: `ROWS_MAX`; the row past it is a single note and later pushes are dropped. A patch
//! appends the new bytes and repoints the row (the slab only grows until `clear`). Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Rows one transcript holds.
pub const ROWS_MAX: u32 = 2048;
/// The note at the cap.
pub const FULL = "This chat is too long to show more: start a new one (/clear).";

pub const Kind = enum(u3) {
    /// The person's message.
    user,
    /// The model's text (`live` while it streams).
    text,
    /// One tool call: `text` the step line, `detail` args and result.
    step,
    /// An app note (a refusal, a stop, a restore); `failed`: something went wrong.
    note,
    /// A call that waits for the person's yes or no; `ask` is the harness's ask id.
    ask,
};

/// A row's outcome: still running, ok, failed.
pub const State = enum(u2) { running, ok, failed };

pub const Span = struct { off: u32 = 0, len: u32 = 0 };

pub const Row = struct {
    kind: Kind,
    state: State = .ok,
    /// The epoch of the row's last write.
    epoch: u32,
    /// The ask id (kind `ask`) or the call's index in its step (kind `step`).
    ask: u32 = 0,
    /// The task the call of a `step` row started (`Harness.tasks`; 0: none). The row runs until
    /// that task ends.
    task: u32 = 0,
    /// A `failed` step whose task was cancelled.
    cancelled: bool = false,
    /// When a step's call came and when it ended, Unix ms (0: not yet).
    start_ms: i64 = 0,
    end_ms: i64 = 0,
    text: Span,
    /// A `step`: `args: <json>\n\nresult: <text>`; an `ask`: what took it ("" the person's plain
    /// yes or no), the tool it is about and what that would run, a line each (`Asked`).
    detail: Span = .{},
    /// Parts of a step's `detail` (`result.off` 0: none yet).
    args: Span = .{},
    result: Span = .{},
    /// What a step's call shows, projected from its whole result (`setShow`).
    show: Span = .{},
};

/// Bytes of a row's `show`.
pub const SHOW_MAX = 8 << 10;
const ARGS = "args: ";
const RESULT = "\n\nresult: ";

comptime {
    assert(@sizeOf(Span) == 8);
    // One row is ten columns and five spans: a wider one is a column nobody budgeted.
    assert(@sizeOf(Row) <= 80);
}

/// What a step row shows beside its line: the thing it is about, one line of summary and a
/// Markdown body, each "" when it has none.
pub const Show = struct { target: []const u8 = "", sum: []const u8 = "", body: []const u8 = "" };

/// The parts of an ask row's `detail`: "" what an older file does not say.
pub const Asked = struct { how: []const u8, tool: []const u8, what: []const u8 };

/// Whether code point `c` draws nothing or turns the text around it: never shown as itself.
pub fn hidden(c: u21) bool {
    return switch (c) {
        '\n', '\t' => false,
        0...8, 11...0x1f, 0x7f...0x9f, 0xad, 0x061c, 0x180e => true,
        0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => true,
        0xe0000...0xe007f => true,
        else => false,
    };
}

/// `text` with what would not be seen, or would reorder what is (controls, marks that turn the
/// direction of writing, blanks of no width), written as `‹U+202E›`.
pub fn visible(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return "(not text)";
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const c = std.unicode.utf8Decode(text[i..][0..n]) catch 0xfffd;
        if (hidden(c)) {
            try out.appendSlice(a, text[from..i]);
            try out.print(a, "‹U+{X:0>4}›", .{c});
            from = i + n;
        }
        i += n;
    }
    assert(i == text.len);
    if (from == 0) return text;
    try out.appendSlice(a, text[from..]);
    return out.items;
}

/// Whether `bytes` may be a row's `show`: short, UTF-8 and nothing hidden in it. A file's is
/// checked when it is read back (it lies in the project).
pub fn showable(bytes: []const u8) bool {
    if (bytes.len > SHOW_MAX or std.mem.count(u8, bytes, "\n") < 2) return false;
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (hidden(c)) return false;
    return true;
}

pub const Transcript = struct {
    rows: std.MultiArrayList(Row) = .empty,
    slab: std.ArrayList(u8) = .empty,
    epoch: u32 = 0,

    pub fn deinit(t: *Transcript, gpa: Allocator) void {
        t.rows.deinit(gpa);
        t.slab.deinit(gpa);
        t.* = undefined;
    }

    /// Drops every row (`/clear`); the epoch moves on.
    pub fn clear(t: *Transcript) void {
        t.rows.shrinkRetainingCapacity(0);
        t.slab.clearRetainingCapacity();
        t.epoch += 1;
        assert(t.rows.len == 0);
    }

    /// Drops row `n` and all after it; the epoch moves on.
    pub fn truncate(t: *Transcript, n: u32) void {
        assert(n <= t.rows.len);
        t.rows.shrinkRetainingCapacity(n);
        t.epoch += 1;
        assert(t.len() == n);
    }

    pub fn len(t: *const Transcript) u32 {
        return @intCast(t.rows.len);
    }

    fn span(t: *Transcript, gpa: Allocator, bytes: []const u8) Allocator.Error!Span {
        const off = t.slab.items.len;
        try t.slab.appendSlice(gpa, bytes);
        assert(t.slab.items.len <= std.math.maxInt(u32));
        return .{ .off = @intCast(off), .len = @intCast(bytes.len) };
    }

    /// Appends a row; returns its index, or null past the cap.
    pub fn push(
        t: *Transcript,
        gpa: Allocator,
        kind: Kind,
        state: State,
        text: []const u8,
        detail: []const u8,
    ) Allocator.Error!?u32 {
        if (t.rows.len > ROWS_MAX) return null;
        t.epoch += 1;
        const full = t.rows.len == ROWS_MAX;
        try t.rows.append(gpa, .{
            .kind = if (full) .note else kind,
            .state = if (full) .failed else state,
            .epoch = t.epoch,
            .text = try t.span(gpa, if (full) FULL else text),
            .detail = if (full) .{} else try t.span(gpa, detail),
        });
        if (full) return null;
        const i: u32 = @intCast(t.rows.len - 1);
        t.part(i);
        return i;
    }

    /// Rewrites row `i`'s state, text and detail (a null leaves that part).
    pub fn patch(
        t: *Transcript,
        gpa: Allocator,
        i: u32,
        state: ?State,
        text: ?[]const u8,
        detail: ?[]const u8,
    ) Allocator.Error!void {
        assert(i < t.rows.len);
        t.epoch += 1;
        if (text) |x| t.rows.items(.text)[i] = try t.span(gpa, x);
        if (detail) |x| {
            t.rows.items(.detail)[i] = try t.span(gpa, x);
            t.part(i);
        }
        if (state) |s| t.rows.items(.state)[i] = s;
        t.rows.items(.epoch)[i] = t.epoch;
    }

    /// Points a step's `args` and `result` into its `detail`. The arguments are JSON, which holds
    /// no raw newline: the first mark is the result's.
    fn part(t: *Transcript, i: u32) void {
        if (t.kindOf(i) != .step) return;
        const d = t.rows.items(.detail)[i];
        const all = t.at(d);
        const cut = std.mem.indexOf(u8, all, RESULT);
        const head = cut orelse d.len;
        const n: u32 = if (std.mem.startsWith(u8, all[0..head], ARGS)) ARGS.len else @intCast(head);
        t.rows.items(.args)[i] = .{ .off = d.off + n, .len = @intCast(head - n) };
        const from: u32 = @intCast(if (cut) |c| c + RESULT.len else 0);
        const result: Span = .{ .off = d.off + from, .len = d.len - from };
        t.rows.items(.result)[i] = if (cut == null) .{} else result;
    }

    /// Keeps `bytes` (`<target>\n<summary>\n<Markdown>`, `showable`) as what row `i` shows.
    pub fn setShow(t: *Transcript, gpa: Allocator, i: u32, bytes: []const u8) Allocator.Error!void {
        assert(t.kindOf(i) == .step);
        assert(bytes.len == 0 or showable(bytes));
        if (std.mem.eql(u8, t.at(t.rows.items(.show)[i]), bytes)) return;
        t.rows.items(.show)[i] = try t.span(gpa, bytes);
        t.epoch += 1;
        t.rows.items(.epoch)[i] = t.epoch;
    }

    /// A step's arguments, as JSON ("" when none).
    pub fn argsOf(t: *const Transcript, i: u32) []const u8 {
        return t.at(t.rows.items(.args)[i]);
    }

    /// A step's result as text, cut; null while there is none.
    pub fn resultOf(t: *const Transcript, i: u32) ?[]const u8 {
        const s = t.rows.items(.result)[i];
        return if (s.off == 0) null else t.at(s);
    }

    /// What row `i` shows.
    pub fn showOf(t: *const Transcript, i: u32) Show {
        const all = t.at(t.rows.items(.show)[i]);
        const target, const rest = std.mem.cutScalar(u8, all, '\n') orelse return .{};
        const sum, const body = std.mem.cutScalar(u8, rest, '\n') orelse return .{};
        return .{ .target = target, .sum = sum, .body = body };
    }

    /// What ask row `i` was about, and what took it.
    pub fn askedOf(t: *const Transcript, i: u32) Asked {
        assert(t.kindOf(i) == .ask);
        const how, const rest = std.mem.cutScalar(u8, t.detailOf(i), '\n') orelse
            .{ t.detailOf(i), "" };
        const tool, const what = std.mem.cutScalar(u8, rest, '\n') orelse .{ rest, "" };
        return .{ .how = how, .tool = tool, .what = what };
    }

    /// Says that `how` took ask row `i`.
    pub fn takenBy(t: *Transcript, gpa: Allocator, i: u32, how: []const u8) Allocator.Error!void {
        const x = t.askedOf(i);
        assert(std.mem.indexOfScalar(u8, how, '\n') == null);
        const detail = try std.mem.join(gpa, "\n", &.{ how, x.tool, x.what });
        defer gpa.free(detail);
        try t.patch(gpa, i, null, null, detail);
    }

    /// Appends `piece` to row `i`'s text (a streamed delta).
    pub fn grow(t: *Transcript, gpa: Allocator, i: u32, piece: []const u8) Allocator.Error!void {
        assert(i < t.rows.len);
        const old = t.rows.items(.text)[i];
        if (old.off + old.len == t.slab.items.len) {
            try t.slab.appendSlice(gpa, piece);
            t.rows.items(.text)[i].len += @intCast(piece.len);
        } else {
            const off: u32 = @intCast(t.slab.items.len);
            // Reserved first: the copied bytes are the slab's own, and a growth would free them.
            try t.slab.ensureUnusedCapacity(gpa, old.len + piece.len);
            t.slab.appendSliceAssumeCapacity(t.slab.items[old.off..][0..old.len]);
            try t.slab.appendSlice(gpa, piece);
            const n: u32 = @intCast(piece.len);
            t.rows.items(.text)[i] = .{ .off = off, .len = old.len + n };
        }
        t.epoch += 1;
        t.rows.items(.epoch)[i] = t.epoch;
    }

    pub fn at(t: *const Transcript, s: Span) []const u8 {
        assert(s.off + s.len <= t.slab.items.len);
        return t.slab.items[s.off..][0..s.len];
    }

    pub fn textOf(t: *const Transcript, i: u32) []const u8 {
        return t.at(t.rows.items(.text)[i]);
    }

    pub fn detailOf(t: *const Transcript, i: u32) []const u8 {
        return t.at(t.rows.items(.detail)[i]);
    }

    pub fn kindOf(t: *const Transcript, i: u32) Kind {
        return t.rows.items(.kind)[i];
    }

    /// The first row written after `epoch` (`len()` when none): rows from it on are stale.
    pub fn changedSince(t: *const Transcript, epoch: u32) u32 {
        for (t.rows.items(.epoch), 0..) |e, i| if (e > epoch) return @intCast(i);
        return t.len();
    }
};

/// The title's length cap, in bytes.
const TITLE_MAX = 40;

/// The conversation's title: its first message's first line, cut at a word to `TITLE_MAX`.
pub fn title(r: ?*const Transcript) []const u8 {
    assert(TITLE_MAX > 0);
    const t = r orelse return "New chat";
    const first = for (0..t.len()) |i| {
        if (t.kindOf(@intCast(i)) == .user) break t.textOf(@intCast(i));
    } else return "New chat";
    const line = std.mem.sliceTo(first, '\n');
    if (line.len <= TITLE_MAX) return line;
    var cut = std.mem.lastIndexOfScalar(u8, line[0..TITLE_MAX], ' ') orelse TITLE_MAX;
    while (cut > 0 and line[cut] & 0xc0 == 0x80) cut -= 1; // at a character
    assert(cut <= TITLE_MAX);
    return std.mem.trimEnd(u8, line[0..cut], " ,.;:");
}

test "rows push, grow, patch and report what changed" {
    const gpa = std.testing.allocator;
    var t: Transcript = .{};
    defer t.deinit(gpa);
    _ = try t.push(gpa, .user, .ok, "hi", "");
    const e = t.epoch;
    const live = (try t.push(gpa, .text, .running, "Hel", "")).?;
    try t.grow(gpa, live, "lo");
    try std.testing.expectEqualStrings("Hello", t.textOf(live));
    _ = try t.push(gpa, .note, .ok, "x", "");
    try t.grow(gpa, live, "!");
    try std.testing.expectEqualStrings("Hello!", t.textOf(live));
    try std.testing.expectEqual(live, t.changedSince(e));
    try t.patch(gpa, live, .ok, "Bye", null);
    try std.testing.expectEqualStrings("Bye", t.textOf(live));
}

test "rows cut off are gone, and those pushed after them are new to a reader" {
    const gpa = std.testing.allocator;
    var t: Transcript = .{};
    defer t.deinit(gpa);
    for ([_][]const u8{ "a", "b", "c" }) |x| _ = try t.push(gpa, .user, .ok, x, "");
    const e = t.epoch;
    t.truncate(1);
    try std.testing.expect(t.epoch > e);
    try std.testing.expectEqual(@as(u32, 1), t.len());
    _ = try t.push(gpa, .user, .ok, "d", "");
    try std.testing.expectEqual(@as(u32, 1), t.changedSince(e));
    try std.testing.expectEqualStrings("d", t.textOf(1));
}

test "a step's arguments and result are parts of its detail, and it keeps what it shows" {
    const t_ = std.testing;
    const gpa = t_.allocator;
    var t: Transcript = .{};
    defer t.deinit(gpa);
    const i = (try t.push(gpa, .step, .running, "doc.read", "args: {\"path\":\"a\"}")).?;
    try t_.expectEqualStrings("{\"path\":\"a\"}", t.argsOf(i));
    try t_.expectEqual(@as(?[]const u8, null), t.resultOf(i));
    try t.patch(gpa, i, .ok, null, "args: {}\n\nresult: a\n\nresult: b");
    try t_.expectEqualStrings("{}", t.argsOf(i));
    try t_.expectEqualStrings("a\n\nresult: b", t.resultOf(i).?);
    try t_.expectEqualStrings("", t.showOf(i).body);
    try t.setShow(gpa, i, "a\n2 lines\n~~~\nx\n~~~");
    const s = t.showOf(i);
    try t_.expectEqualStrings("a", s.target);
    try t_.expectEqualStrings("2 lines", s.sum);
    try t_.expectEqualStrings("~~~\nx\n~~~", s.body);
    const e = t.epoch;
    try t.setShow(gpa, i, "a\n2 lines\n~~~\nx\n~~~"); // nothing new: no row is stale
    try t_.expectEqual(e, t.epoch);
    try t.setShow(gpa, i, "b\n\n");
    try t_.expectEqual(i, t.changedSince(e));
    for ([_][]const u8{ "", "a\nb", "a\nb\n\u{202e}", "a\x00\n\n", "a\n\xff\n" }) |bad| {
        try t_.expect(!showable(bad));
    }
    const ask = (try t.push(gpa, .ask, .ok, "allow?", "accepted automatically")).?;
    try t_.expectEqualStrings("", t.argsOf(ask));
    const odd = (try t.push(gpa, .step, .ok, "x", "")).?; // a file's row without a detail
    try t_.expectEqualStrings("", t.argsOf(odd));
}

test "the row past the cap is one note" {
    const gpa = std.testing.allocator;
    var t: Transcript = .{};
    defer t.deinit(gpa);
    for (0..ROWS_MAX) |_| _ = try t.push(gpa, .note, .ok, "n", "");
    try std.testing.expect((try t.push(gpa, .note, .ok, "n", "")) == null);
    try std.testing.expect((try t.push(gpa, .note, .ok, "n", "")) == null);
    try std.testing.expectEqual(ROWS_MAX + 1, t.len());
    try std.testing.expectEqualStrings(FULL, t.textOf(ROWS_MAX));
}

fn growNotLast(gpa: Allocator) !void {
    var t: Transcript = .{};
    defer t.deinit(gpa);
    var first: [130]u8 = undefined;
    @memset(&first, 'a');
    var piece: [8192]u8 = undefined;
    @memset(&piece, 'b');
    _ = try t.push(gpa, .text, .running, &first, "");
    _ = try t.push(gpa, .note, .ok, "mid", "");
    // The piece is far past the slab's capacity: the copy of row 0 must reallocate.
    t.grow(gpa, 0, &piece) catch |e| {
        try std.testing.expectEqualStrings(&first, t.textOf(0));
        try std.testing.expectEqualStrings("mid", t.textOf(1));
        return e;
    };
    try std.testing.expectEqualSlices(u8, &first, t.textOf(0)[0..first.len]);
    try std.testing.expectEqualSlices(u8, &piece, t.textOf(0)[first.len..]);
    try std.testing.expectEqualStrings("mid", t.textOf(1));
}

test "growing a row that is not the last survives every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, growNotLast, .{});
}

test "the title is the first message's first line, cut at a word" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqualStrings("New chat", title(null));
    var t: Transcript = .{};
    defer t.deinit(gpa);
    _ = try t.push(gpa, .note, .ok, "a note comes first", "");
    try std.testing.expectEqualStrings("New chat", title(&t));
    _ = try t.push(gpa, .user, .ok, "size the tail\nsecond line", "");
    try std.testing.expectEqualStrings("size the tail", title(&t));
    t.clear();
    // 41 bytes before " then more": the last space within TITLE_MAX (40) is the one before "bias,".
    _ = try t.push(gpa, .user, .ok, "size the tail current source of the bias, then more", "");
    try std.testing.expectEqualStrings("size the tail current source of the", title(&t));
    t.clear();
    // One long word: byte 40 falls inside a 2-byte character, so the cut backs up to its start.
    _ = try t.push(gpa, .user, .ok, "aµµµµµµµµµµµµµµµµµµµµµµµµµ", "");
    try std.testing.expectEqualStrings("aµµµµµµµµµµµµµµµµµµµ", title(&t));
}
