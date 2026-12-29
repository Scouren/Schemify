//! The text of a text tab, and what a job wrote in the Results pane: numbered lines in the
//! monospace face, one wider than the pane broken at its edge, any of it marked with the mouse
//! (Shift+click, Ctrl+A) and copied with Ctrl+C. The node stands as tall as all its rows in the
//! pane around it and builds those in sight, so a netlist of 16,000 lines costs a screenful.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const cut = @import("cut.zig");
const look = @import("look.zig");
const prose = @import("prose.zig");
const view = @import("ui.zig");

const NodeIx = ui.NodeIx;
const Walk = view.Walk;
const Event = std.meta.Elem(@TypeOf(@as(lcgf.input.Input, undefined).events));

/// The nodes this draws: a tab's text, and without numbers the lines a search found (they carry
/// their own).
const BODY = "textview.body";
const HITS = "textview.hits";
/// The same of a diff, whose added and removed lines have their colours (`text-view-plus`, …).
const DIFF = "textview.diff";
/// What a layout check said that could not run.
const SAID = "layout.said";
/// Of the job picked: a file of it (from the byte its `label` says on it is `results-logerr`: what
/// the simulator said of errors), its operating point, and why jobs failed.
const OF_JOB = [_][]const u8{ "results.log.text", "waves.values.text", "results.errs.text" };
/// A row's height, in font sizes.
const PITCH = 1.35;
/// Px between the numbers and the text.
const GAP = 14;
/// Rows built past each edge.
const SPARE = 2;
/// USB HID codes of A and C.
const KEY_A = 0x04;
const KEY_C = 0x06;

/// What is marked of the texts shown: one of them has marks, the one last pressed.
pub const Mark = struct {
    /// Bytes of the text: where the press was, where the pointer went.
    from: u32 = 0,
    to: u32 = 0,
    /// The text they are bytes of: its hash (another tab's text has no marks).
    of: ?u64 = null,
    /// What was drawn this frame, and the last one.
    drawn: Drawn = .{},
    live: Drawn = .{},

    /// That text, and a text tab's, which stands where the canvas does: its keys are its own
    /// before any press.
    const Drawn = struct { marked: bool = false, tab: bool = false };

    /// Whether key event `e` is a text's (no field has the keyboard): Ctrl+C with something
    /// marked and Ctrl+A are not the canvas's.
    pub fn takes(m: *const Mark, e: Event) bool {
        if (e.kind != .press) return false;
        if (!(e.mods.ctrl or e.mods.cmd) or e.mods.shift or e.mods.alt) return false;
        if (e.code == KEY_A) return m.live.marked or m.live.tab;
        return e.code == KEY_C and m.live.marked and m.from != m.to;
    }

    /// Starts a frame.
    pub fn next(m: *Mark) void {
        m.live = m.drawn;
        m.drawn = .{};
    }
};

/// How the text lies in the pane.
const Grid = struct {
    /// Letters to a row, px of a letter, of a row, and before the text.
    cols: u32,
    wide: f32,
    pitch: f32,
    left: f32,
    /// The space before the text holds the lines' numbers.
    numbered: bool,
};

/// One row on the screen: its place in the text, the bytes in it, the line it begins (0: it goes
/// on with one).
const Row = struct { from: u32, to: u32, line: u32 };

/// The rows of a text one after the other.
const Rows = struct {
    text: []const u8,
    cols: u32,
    at: u32 = 0,
    line: u32 = 0,
    /// Where the line being broken ends; null before a line.
    end: ?u32 = null,

    fn next(r: *Rows) ?Row {
        const n: u32 = @intCast(r.text.len);
        var starts = false;
        if (r.end == null) {
            if (r.at > n or (r.at == n and r.line > 0)) return null; // past the final newline
            const nl = std.mem.indexOfScalarPos(u8, r.text, r.at, '\n') orelse n;
            r.end = @intCast(nl);
            r.line += 1;
            starts = true;
        }
        const from = r.at;
        const to = chars(r.text[0..r.end.?], from, r.cols);
        r.at = to;
        if (to == r.end.?) {
            r.at = to + 1;
            r.end = null;
        }
        return .{ .from = from, .to = to, .line = if (starts) r.line else 0 };
    }
};

/// The byte `n` characters after `from`, at most the end.
fn chars(text: []const u8, from: u32, n: u32) u32 {
    var at: usize = from;
    for (0..n) |_| {
        if (at >= text.len) break;
        at += 1;
        while (at < text.len and text[at] & 0xc0 == 0x80) at += 1;
    }
    return @intCast(at);
}

/// Whether node `id` is drawn here.
pub fn owns(id: []const u8) bool {
    if (ofTab(id) or std.mem.eql(u8, id, SAID)) return true;
    for (OF_JOB) |x| if (std.mem.eql(u8, id, x)) return true;
    return false;
}

fn ofTab(id: []const u8) bool {
    for ([_][]const u8{ BODY, HITS, DIFF }) |x| if (std.mem.eql(u8, id, x)) return true;
    return false;
}

/// Draws node `i`'s `value` in the scroll pane it stands in.
pub fn node(w: *Walk, i: NodeIx, p: look.Props) void {
    const f = w.f;
    const text = w.str(i, .value);
    assert(text.len < std.math.maxInt(u32));
    const hash = std.hash.Wyhash.hash(0, text);
    const id = view.idOf(w.m.t, i);
    const box = f.lastRect(id);
    const px = p.fontPx();
    const wide = cut.monoAdvance() * px;
    const digits = std.fmt.count("{d}", .{std.mem.count(u8, text, "\n") + 1});
    const name = w.m.s.get(w.m.t.nodes.items(.id)[i]);
    const diff = std.mem.eql(u8, name, DIFF);
    const bad = std.fmt.parseInt(u32, w.str(i, .label), 10) catch std.math.maxInt(u32);
    const numbered = diff or std.mem.eql(u8, name, BODY);
    const gutter = @round(@as(f32, @floatFromInt(@max(digits, 3))) * wide) + GAP;
    // What stands in a list keeps its rows' inset.
    const inset: f32 = if (std.mem.eql(u8, name, SAID)) 14 else 0;
    const left = if (numbered) gutter else inset;
    const room = @max(box.x1 - box.x0 - left - inset, 0) / wide;
    const g: Grid = .{
        .cols = if (room < 8) 80 else @intFromFloat(@floor(room)), // 80: not laid out yet
        .wide = wide,
        .pitch = @round(px * PITCH),
        .left = left,
        .numbered = numbered,
    };
    // ponytail: the whole text is walked each frame, 256 KB of a tab at most (`text_tab.BYTES`)
    // and 1 MB of a job's file; keep the rows' starts between frames when that shows in a profile.
    var count: u32 = 0;
    var it: Rows = .{ .text = text, .cols = g.cols };
    while (it.next()) |_| count += 1;
    const high = @as(f32, @floatFromInt(count)) * g.pitch;
    const n = f.open(id, .{ .size = .{ .fill, .px(high) } });
    defer f.close();
    const r = f.interact(n, .button);
    f.setCursor(.text, r.hovered);
    const pane = f.lastRect(view.idOf(w.m.t, w.parent().?.node));
    const above = @max(pane.y0 - box.y0, 0) / g.pitch;
    const first = @as(u32, @intFromFloat(@floor(above))) -| SPARE;
    const shown = @as(u32, @intFromFloat(@ceil((pane.y1 - pane.y0) / g.pitch))) + 2 * SPARE;
    const mine = marks(w, r, .{ box, pane }, g, .{ .all = text, .hash = hash, .tab = ofTab(name) });
    var ink: Ink = .{
        .all = text,
        .marked = mine,
        .grid = g,
        .text = .{ .px = px, .font = prose.MONO, .color = p.color(.fg) },
        .number = p.color(.@"accel-fg"),
        .band = p.color(.@"active-bg"),
    };
    it = .{ .text = text, .cols = g.cols };
    var k: u32 = 0;
    while (it.next()) |row| : (k += 1) {
        if (k < first) continue;
        if (k >= first + shown) break;
        if (diff and row.line > 0) ink.text.color = lineColor(w, p, text[row.from..row.to]);
        if (row.from >= bad) ink.text.color = colorOf(w, "results-logerr", p.color(.fg));
        draw(f, &ink, row, @as(f32, @floatFromInt(k)) * g.pitch);
    }
}

/// The press, the drag and the keys of text `t`, at `at` (its box, and the pane's): the bytes of it
/// marked then.
fn marks(
    w: *Walk,
    r: lcgf.types.Response,
    at: [2]lcgf.types.Rect,
    g: Grid,
    t: struct { all: []const u8, hash: u64, tab: bool },
) [2]u32 {
    const m = &w.ch.lines;
    const f = w.f;
    const box, const pane = at;
    if (r.pressed or (r.held and m.of == t.hash)) {
        const more = m.of == t.hash and f.in.mods.shift;
        m.of = t.hash;
        mark(w, box, pane, g, t.all);
        if (r.pressed and !more) m.from = m.to;
    } else if (!t.tab and m.of == t.hash and w.ch.ptr.pressed[0] and !within(pane, f.in.pointer)) {
        m.of = null; // the keys go where the person went on
    }
    if (w.ch.focus == .none and w.m.dialog == ui.NO_NODE) for (f.in.events) |e| {
        if (!m.takes(e) or !(m.of == t.hash or (t.tab and !m.live.marked))) continue;
        if (e.code == KEY_A) {
            m.from, m.to, m.of = .{ 0, @intCast(t.all.len), t.hash };
        } else f.ctx.platform.clipboard = t.all[@min(m.from, m.to)..@max(m.from, m.to)];
    };
    const mine = m.of == t.hash;
    m.drawn = .{ .marked = m.drawn.marked or mine, .tab = m.drawn.tab or t.tab };
    return if (mine) .{ @min(m.from, m.to), @max(m.from, m.to) } else .{ 0, 0 };
}

/// The colour of line `s` of a diff, by its first character; the heads that name the files are
/// text.
fn lineColor(w: *const Walk, p: look.Props, s: []const u8) lcgf.types.Color {
    const plain = p.color(.fg);
    if (s.len == 0) return plain;
    for ([_][]const u8{ "+++", "---" }) |head| if (std.mem.startsWith(u8, s, head)) return plain;
    const class = switch (s[0]) {
        '+' => "text-view-plus",
        '-' => "text-view-minus",
        '@', '~' => "text-view-at",
        else => return plain,
    };
    return colorOf(w, class, plain);
}

fn colorOf(w: *const Walk, class: []const u8, plain: lcgf.types.Color) lcgf.types.Color {
    const sym = w.m.s.find(class) orelse return plain;
    return look.Props.ofClass(w.m.t, w.m.t.styles.row(sym), .prose).color(.fg);
}

fn within(r: lcgf.types.Rect, at: [2]f32) bool {
    return at[0] >= r.x0 and at[0] < r.x1 and at[1] >= r.y0 and at[1] < r.y1;
}

const Ink = struct {
    /// All of the text, its marks and how it lies.
    all: []const u8,
    marked: [2]u32,
    grid: Grid,
    text: lcgf.types.TextStyle,
    number: lcgf.types.Color,
    band: lcgf.types.Color,
};

/// One row at `y`: its marked part, its line's number, its text.
fn draw(f: *lcgf.frame.Frame, ink: *const Ink, row: Row, y: f32) void {
    const g, const text = .{ ink.grid, ink.all };
    assert(row.from <= row.to);
    const lo = @max(ink.marked[0], row.from);
    const hi = @min(ink.marked[1], row.to + 1); // the newline marks a sliver past the end
    if (lo < hi) {
        const x = letters(text[row.from..lo]);
        const past = @intFromBool(hi > row.to);
        const n = letters(text[lo..@min(hi, row.to)]) + @as(f32, @floatFromInt(past)) / 2;
        _ = f.leaf(.none, .{
            .float = true,
            .offset = .{ g.left + x * g.wide, y },
            .size = .{ .px(n * g.wide), .px(g.pitch) },
            .fill = ink.band,
        });
    }
    const base = y + @round((g.pitch - ink.text.px * 1.1) / 2);
    if (row.line > 0 and g.numbered) {
        var buf: [16]u8 = undefined;
        const number = std.fmt.bufPrint(&buf, "{d}", .{row.line}) catch @panic("ten digits fit");
        const x = g.left - GAP - @as(f32, @floatFromInt(number.len)) * g.wide;
        var ts = ink.text;
        ts.color = ink.number;
        _ = f.textStyled(number, ts, .{ .float = true, .offset = .{ x, base } });
    }
    var at = row.from;
    var x = g.left;
    while (at < row.to) {
        // A character the monospace face lacks comes from another one, whose rows are taller: alone
        // in its cell, it moves neither the letters after it nor the row's baseline.
        const own: u32 = @intCast(cut.monoEnd(text, at, row.to));
        const end = if (own > at) own else chars(text, at, 1);
        var ts = ink.text;
        if (own == at) ts.font = .default;
        const y0 = if (own == at) base - cut.monoDrop() * ts.px else base;
        _ = f.textStyled(text[at..end], ts, .{ .float = true, .offset = .{ x, y0 } });
        x += letters(text[at..end]) * g.wide;
        at = end;
    }
}

fn letters(text: []const u8) f32 {
    var n: u32 = 0;
    for (text) |c| n += @intFromBool(c & 0xc0 != 0x80);
    return @floatFromInt(n);
}

/// The press and the drag: the mark goes to the letter under the pointer, and a drag past the
/// pane's edge turns it.
fn mark(
    w: *Walk,
    box: lcgf.types.Rect,
    pane: lcgf.types.Rect,
    g: Grid,
    text: []const u8,
) void {
    const m = &w.ch.lines;
    const at = w.f.in.pointer;
    const y = std.math.clamp(at[1], pane.y0, pane.y1 - 1) - box.y0;
    const want: u32 = @intFromFloat(@max(@floor(y / g.pitch), 0));
    const col: u32 = @intFromFloat(@max(@round((at[0] - box.x0 - g.left) / g.wide), 0));
    var it: Rows = .{ .text = text, .cols = g.cols };
    var k: u32 = 0;
    m.to = while (it.next()) |row| : (k += 1) {
        if (k == want) break chars(text[0..row.to], row.from, col);
    } else @intCast(text.len);
    const turn: f32 = if (at[1] < pane.y0) -1 else if (at[1] >= pane.y1) 1 else return;
    const id = w.m.t.nodes.items(.id)[w.parent().?.node];
    const limit = @max(box.y1 - box.y0 - (pane.y1 - pane.y0), 0);
    w.ch.keep(id, std.math.clamp(w.ch.kept(id, 0) + turn * g.pitch, 0, limit));
    w.f.ctx.waker.post();
}

test "rows break at the pane's width, number their lines and end at the final newline" {
    const t = std.testing;
    var it: Rows = .{ .text = "abcde\n\nµµ\n", .cols = 3 };
    const want = [_]Row{
        .{ .from = 0, .to = 3, .line = 1 }, .{ .from = 3, .to = 5, .line = 0 },
        .{ .from = 6, .to = 6, .line = 2 }, .{ .from = 7, .to = 11, .line = 3 },
    };
    for (want) |x| try t.expectEqual(x, it.next().?);
    try t.expectEqual(@as(?Row, null), it.next());
    var none: Rows = .{ .text = "", .cols = 3 };
    try t.expectEqual(@as(u32, 1), none.next().?.line); // an empty text is one empty line
    try t.expect(none.next() == null);
}

test "the keys that copy and mark all are the text's while it is shown" {
    const t = std.testing;
    const c: Event = .{ .kind = .press, .code = KEY_C, .mods = .{ .ctrl = true } };
    const a: Event = .{ .kind = .press, .code = KEY_A, .mods = .{ .ctrl = true } };
    var m: Mark = .{ .from = 1, .to = 1, .of = 7, .drawn = .{ .marked = true } };
    try t.expect(!m.takes(c) and !m.takes(a));
    m.next();
    try t.expect(!m.takes(c)); // nothing marked: the canvas's
    try t.expect(m.takes(a));
    m.to = 4;
    try t.expect(m.takes(c));
    m.next(); // it was not drawn again
    try t.expect(!m.takes(c) and !m.takes(a));
    m.live = .{ .tab = true }; // a text tab has them before any press; its marks are gone
    try t.expect(!m.takes(c) and m.takes(a));
}
