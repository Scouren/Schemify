//! Selecting text of a `prose` node with the mouse (the chat's messages): a press and a drag
//! mark the characters between, Ctrl+C copies them. One node holds the selection at a time.
//!
//! The toolkit lays text out at the frame's end and keeps, for the runs asked (`keepText`),
//! each line and each byte's x; the next frame reads them (`keptRun`), so a press lands on the
//! character drawn. Runs are asked for only in the node under the pointer or selected (the
//! toolkit keeps 64). A leaf is one text of the node, in draw order.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");

const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const Color = lcgf.types.Color;
const Event = std.meta.Elem(@TypeOf(@as(lcgf.input.Input, undefined).events));

/// Bytes a copy takes; the rest of a longer selection is left out.
const COPY_MAX = 64 << 10;
/// Bytes of a clicked word kept; a longer one is no name.
const WORD_MAX = 64;
/// USB HID code of `C`.
const KEY_C = 0x06;

/// A place in a node's texts.
const At = struct {
    leaf: u32 = 0,
    byte: u32 = 0,

    fn before(x: At, y: At) bool {
        return x.leaf < y.leaf or (x.leaf == y.leaf and x.byte < y.byte);
    }
};

/// The selection, and one frame's walk over its node's leaves.
// tidy: allow(bool-heavy-struct) one per window, never a table
pub const Select = struct {
    /// The node it is in (0: none), where the press was and where the drag is.
    key: u64 = 0,
    from: At = .{},
    to: At = .{},

    // ---- this node, this frame
    node: u64 = 0,
    live: bool = false,
    press: bool = false,
    drag: bool = false,
    copy: bool = false,
    leaf: u32 = 0,
    hit: At = .{},
    near: f32 = 0,
    out: [COPY_MAX]u8 = undefined,
    len: u32 = 0,
    /// The word under the last press, and whether this frame released it in place (a click).
    word_buf: [WORD_MAX]u8 = undefined,
    word_len: u8 = 0,
    released: bool = false,
    /// What the last Ctrl+C copied is `out[0..copied]`, until the next.
    copied: u32 = 0,

    // ---- the words looked for, marked in the node's texts
    find: []const u8 = "",
    tint: Color = .transparent,
    /// The match that is shown: its colour, which of its row's it is, the top of that row in the
    /// window (null: this node is in another), and which match it is of all (`tall.zig`).
    strong: Color = .transparent,
    nth: u32 = 0,
    row_top: ?f32 = null,
    look: u64 = 0,
    /// Matches of that row drawn this frame and the last, and where the shown one is: px under the
    /// row's top.
    drawn: u32 = 0,
    drawn_was: u32 = 0,
    mark: ?struct { look: u64, y: f32 } = null,
    keeps: bool = false,
    /// Texts with a match that are not laid out yet, this frame and the last.
    missed: u32 = 0,
    missed_was: u32 = 0,
    /// The place under the pointer in this node, while it rests on a letter.
    over: ?At = null,

    /// Before a frame's first node: matches that were not laid out are marked in one more frame.
    /// The toolkit keeps few runs, and those past them never are: only a change asks for it.
    pub fn frame(s: *Select, f: *Frame) void {
        if (s.missed != s.missed_was) f.ctx.waker.post();
        s.missed_was = s.missed;
        s.missed = 0;
        s.drawn_was = s.drawn;
        s.drawn = 0;
    }

    /// Whether anything is selected.
    pub fn any(s: *const Select) bool {
        return s.key != 0 and (s.from.before(s.to) or s.to.before(s.from));
    }

    /// Whether key event `e` is the selection's (no field has the keyboard): Ctrl+C copies it
    /// and is not the canvas's.
    pub fn takes(s: *const Select, e: Event) bool {
        if (!s.any() or e.kind != .press or e.code != KEY_C) return false;
        return (e.mods.ctrl or e.mods.cmd) and !e.mods.shift and !e.mods.alt;
    }

    /// Starts node `key`'s walk; `r` is its response, `typing` whether a field has the keyboard.
    pub fn begin(s: *Select, f: *Frame, key: u64, r: lcgf.types.Response, typing: bool) void {
        assert(key != 0);
        s.node = key;
        s.live = r.hovered or s.key == key;
        s.press = r.pressed;
        s.released = r.clicked and s.key == key;
        s.drag = r.held and s.key == key and !r.pressed;
        s.leaf = 0;
        s.over = null;
        s.find = "";
        s.row_top = null;
        s.hit = .{};
        s.near = std.math.inf(f32);
        s.len = 0;
        s.copy = false;
        if (s.key == key and !typing) for (f.in.events) |e| {
            s.copy = s.copy or s.takes(e);
        };
        f.setCursor(.text, r.hovered);
    }

    /// Opens leaf `text`'s box `id`, under the marks of the words looked for and its selection
    /// bands. The caller draws the text in it, hands it to `kept` and closes the box.
    pub fn open(s: *Select, f: *Frame, id: Id, style: lcgf.types.Style, text: []const u8, band: Color) void {
        _ = f.open(id, style);
        const k = s.leaf;
        s.leaf += 1;
        const finds = s.holds(f, id, text);
        s.keeps = s.live or finds;
        if (!s.keeps) return;
        const run = f.keptRun(runKey(s.node, k), text);
        if (finds) s.found(f, f.lastRect(id).y0, text, run);
        if (!s.live) return;
        s.aim(f, f.lastRect(id), k, text, run);
        if (s.key != s.node or !s.any()) return;
        const lo, const hi = if (s.from.before(s.to)) .{ s.from, s.to } else .{ s.to, s.from };
        if (k < lo.leaf or k > hi.leaf) return;
        const a = if (k == lo.leaf) @min(lo.byte, text.len) else 0;
        const b = if (k == hi.leaf) @min(hi.byte, text.len) else text.len;
        if (a >= b) return;
        if (s.copy) s.take(text[a..b]);
        if (run) |lines| bands(f, lines, text, a, b, band);
    }

    /// Whether leaf `text` in box `id` holds a match to mark: one in the window, or the one shown.
    /// The toolkit keeps few runs, so it is not asked for what is out of sight.
    fn holds(s: *Select, f: *const Frame, id: Id, text: []const u8) bool {
        if (s.find.len == 0) return false;
        var n: u32 = 0;
        var at: usize = 0;
        while (std.ascii.findIgnoreCasePos(text, at, s.find)) |i| : (at = i + s.find.len) n += 1;
        if (n == 0) return false;
        const box = f.lastRect(id);
        const new = box.y1 <= box.y0; // not laid out yet
        if (new or (box.y1 > 0 and box.y0 < f.in.viewport[1])) return true;
        if (s.row_top == null) return false;
        const shown = s.goal() >= s.drawn and s.goal() < s.drawn + n;
        if (!shown) s.drawn += n;
        return shown;
    }

    /// Which of its row's matches is the one shown. The row may draw fewer than were counted.
    fn goal(s: *const Select) u32 {
        return if (s.drawn_was > 0) @min(s.nth, s.drawn_was - 1) else s.nth;
    }

    /// Marks the matches in `text`, whose box begins at `top` and is laid out as `run`.
    fn found(s: *Select, f: *Frame, top: f32, text: []const u8, run: ?lcgf.kept.Kept.Run) void {
        if (run == null) s.missed += 1;
        var at: usize = 0;
        while (std.ascii.findIgnoreCasePos(text, at, s.find)) |i| : (at = i + s.find.len) {
            const shown = s.row_top != null and s.drawn == s.goal();
            s.drawn += @intFromBool(s.row_top != null);
            const lines = run orelse continue;
            bands(f, lines, text, i, i + s.find.len, if (shown) s.strong else s.tint);
            if (!shown) continue;
            var line = lines.starts.len - 1;
            while (line > 0 and lines.starts[line] > i) line -= 1;
            s.mark = .{ .look = s.look, .y = top + lines.tops[line] - s.row_top.? };
        }
    }

    /// The text leaf of the box just opened is `n`.
    pub fn kept(s: *const Select, f: *Frame, n: lcgf.types.Node) void {
        assert(s.leaf > 0);
        if (s.keeps) f.keepText(n, runKey(s.node, s.leaf - 1), null);
    }

    /// Ends the walk: the press or the drag lands, a copy is handed to the system.
    pub fn end(s: *Select, f: *Frame) void {
        if (s.press) {
            s.key = s.node;
            s.from = s.hit;
            s.to = s.hit;
            f.ctx.waker.post();
        } else if (s.drag and (s.to.leaf != s.hit.leaf or s.to.byte != s.hit.byte)) {
            s.to = s.hit;
            f.ctx.waker.post();
        }
        if (!s.copy or s.len == 0) return;
        s.copied = s.len;
        f.ctx.platform.clipboard = s.out[0..s.len];
    }

    /// The pointer's place, if leaf `k` in `box` is the nearest so far.
    fn aim(s: *Select, f: *Frame, box: lcgf.types.Rect, k: u32, text: []const u8, run: ?lcgf.kept.Kept.Run) void {
        const p = f.in.pointer;
        const inside = p[0] >= box.x0 and p[0] < box.x1 and p[1] >= box.y0 and p[1] < box.y1;
        if (inside) if (run) |lines| {
            const byte = byteAt(lines, text, p[0] - box.x0, p[1] - box.y0);
            s.over = .{ .leaf = k, .byte = byte };
        };
        if (!s.press and !s.drag) return;
        const dy = @max(box.y0 - p[1], p[1] - box.y1, 0);
        const dx = @max(box.x0 - p[0], p[0] - box.x1, 0);
        const far = dy * 4096 + dx;
        if (far >= s.near) return;
        s.near = far;
        s.hit = .{ .leaf = k };
        if (s.press) s.word_len = 0;
        const lines = run orelse return;
        s.hit.byte = byteAt(lines, text, p[0] - box.x0, p[1] - box.y0);
        if (s.press and far == 0) s.keepWord(text);
    }

    /// Whether the press was released in place, nothing selected: a click.
    pub fn clicked(s: *const Select) bool {
        return s.released and s.node != 0 and !s.any();
    }

    /// The word the click was on; null for none.
    pub fn word(s: *const Select) ?[]const u8 {
        assert(s.word_len <= WORD_MAX);
        return if (s.word_len == 0) null else s.word_buf[0..s.word_len];
    }

    fn keepWord(s: *Select, text: []const u8) void {
        const said = wordAt(text, s.hit.byte);
        if (said.len == 0 or said.len > WORD_MAX) return;
        @memcpy(s.word_buf[0..said.len], said);
        s.word_len = @intCast(said.len);
    }

    fn take(s: *Select, text: []const u8) void {
        if (s.len > 0 and s.len < COPY_MAX) {
            s.out[s.len] = '\n';
            s.len += 1;
        }
        var n = @min(text.len, COPY_MAX - s.len);
        while (n < text.len and n > 0 and text[n] & 0xc0 == 0x80) n -= 1; // at a character
        @memcpy(s.out[s.len..][0..n], text[0..n]);
        s.len += @intCast(n);
        assert(s.len <= COPY_MAX);
    }
};

/// The run of name characters around byte `at` of `text`: `X1/M5`, `M2.g`, `D<3>`.
fn wordAt(text: []const u8, at: usize) []const u8 {
    assert(at <= text.len);
    var i = at;
    while (i > 0 and nameChar(text[i - 1])) i -= 1;
    var k = at;
    while (k < text.len and nameChar(text[k])) k += 1;
    return text[i..k];
}

fn nameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_/.[]<>#@+-", c) != null;
}

test "the word at a place of a text" {
    const t = std.testing;
    const text = "X1/M5 sat, M2.g";
    try t.expectEqualStrings("X1/M5", wordAt(text, 0));
    try t.expectEqualStrings("X1/M5", wordAt(text, 5));
    try t.expectEqualStrings("M2.g", wordAt(text, 12));
    try t.expectEqualStrings("M2.g", wordAt(text, text.len));
    try t.expectEqualStrings("", wordAt(", ", 1));
    try t.expectEqualStrings("", wordAt("", 0));
}

/// A band of `color` behind bytes `a..b` of `text`, laid out as `lines`: one a line.
fn bands(
    f: *Frame,
    lines: lcgf.kept.Kept.Run,
    text: []const u8,
    a: usize,
    b: usize,
    color: Color,
) void {
    assert(a <= b);
    assert(b <= text.len);
    for (lines.starts, lines.tops, 0..) |start, top, i| {
        const last = i + 1 == lines.starts.len;
        const stop = if (last) text.len else lines.starts[i + 1];
        const x = @max(a, start);
        const y = @min(b, stop);
        if (x >= y) continue;
        const x1 = if (y == stop) lines.ends[i] else lines.xs[y];
        const bottom = if (last) lines.height else lines.tops[i + 1];
        _ = f.leaf(.none, .{
            .float = true,
            .offset = .{ lines.xs[x], top },
            .size = .{ .px(@max(x1 - lines.xs[x], 1)), .px(bottom - top) },
            .fill = color,
        });
    }
}

fn runKey(node: u64, leaf: u32) u64 {
    return std.hash.Wyhash.hash(node, std.mem.asBytes(&leaf));
}

/// The byte of `text` nearest to (`x`, `y`) in its run: the line there, then the character
/// whose middle is right of it. Above the text is its start, below it its end.
fn byteAt(run: lcgf.kept.Kept.Run, text: []const u8, x: f32, y: f32) u32 {
    if (run.starts.len == 0 or y < 0) return 0;
    if (y >= run.height) return @intCast(text.len);
    var i = run.starts.len - 1;
    while (i > 0 and run.tops[i] > y) i -= 1;
    const last = i + 1 == run.starts.len;
    const stop = if (last) text.len else run.starts[i + 1];
    var b: usize = run.starts[i];
    while (b < stop) {
        const n = b + (std.unicode.utf8ByteSequenceLength(text[b]) catch 1);
        const right = if (n >= stop) run.ends[i] else run.xs[n];
        if (x < (run.xs[b] + right) / 2) return @intCast(b);
        if (n >= stop) break;
        b = n;
    }
    // Past the line's end: before the blank or newline it broke at.
    return @intCast(if (last) stop else b);
}

test "a point of a wrapped run is the character nearest to it" {
    const t = std.testing;
    const text = "ab µd";
    // Two lines, "ab " and "µd" (µ is two bytes), 10 px a character, 20 px a line.
    const run: lcgf.kept.Kept.Run = .{
        .starts = &.{ 0, 3 },
        .tops = &.{ 0, 20 },
        .ends = &.{ 30, 20 },
        .height = 40,
        .xs = &.{ 0, 10, 20, 0, 0, 10, 20 },
        .moved = false,
    };
    try t.expectEqual(@as(u32, 0), byteAt(run, text, 2, 5));
    try t.expectEqual(@as(u32, 1), byteAt(run, text, 8, 5));
    try t.expectEqual(@as(u32, 2), byteAt(run, text, 99, 5)); // the line's end
    try t.expectEqual(@as(u32, 3), byteAt(run, text, 1, 25));
    try t.expectEqual(@as(u32, 5), byteAt(run, text, 9, 25));
    try t.expectEqual(@as(u32, 6), byteAt(run, text, 99, 25));
    try t.expectEqual(@as(u32, 0), byteAt(run, text, 9, -1));
    try t.expectEqual(@as(u32, 6), byteAt(run, text, 0, 99));
}
