//! A row's label as it fits its room: whole, or cut at a character and ended with an ellipsis; a
//! long name of one word is cut in its middle, as names that differ often do so at their end. The
//! window's faces are proportional, so the room is compared with the advances of the face's own
//! glyphs (no kerning: a fraction of a pixel a letter); the bitmap font the tests and a window with
//! no text service draw with has one width for all. What is drawn is kerned, so it is a little
//! narrower than the advances say (`KERN`): a row as wide as its words was measured too narrow
//! for them, lost their end and, in a dialog, made the dialog narrower again.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui_fonts = @import("ui_fonts");

const Face = lcgf.opentype.Face;

/// Bytes of a cut label (`cut`'s buffer).
pub const MAX = 256;
/// Advance of a bitmap glyph, font px (LCGF's `Mono`, which the frames measure with), and of the
/// monospace face's.
const MONO = 0.6;

/// The most kerning takes off a label: this part of it (`Tools`), and never more than this many px,
/// which a row's own padding has.
const KERN = 0.03;
const KERN_MAX = 3;

/// Whether the window draws text through the text service (real faces, UTF-8): `Screen.layout`
/// sets it. The bundled bitmap font is a byte to a cell and would draw U+2026 as three cells.
// ponytail: process-global, one window per process.
pub var real_text = false;

/// A face and the advances of its ASCII letters, in font sizes: what nearly every label is.
const Known = struct { face: Face, ascii: [128]f32 };
/// The regular and the bold one, read the first time either is asked for.
// ponytail: process-global too; they are the program's own bytes.
var faces: [2]?Known = .{ null, null };
var mono_face: ?Face = null;

/// A label's text: its size and whether it is bold or monospace.
pub const Type = struct { px: f32, bold: bool = false, mono: bool = false };

/// What ends a cut label: `…` (1 glyph) in real faces, else three dots.
fn ellipsis() []const u8 {
    return if (real_text) "\u{2026}" else "...";
}

/// Whether nothing but that is left of a label that was cut.
pub fn isBare(label: []const u8) bool {
    return std.mem.eql(u8, label, ellipsis());
}

/// The advance of character `c`, in font sizes; a character of another face counts as a digit.
fn advance(c: u21, bold: bool) f32 {
    if (!real_text) return MONO;
    const known = &faces[@intFromBool(bold)];
    if (known.* == null) known.* = read(if (bold) ui_fonts.bold else ui_fonts.ui);
    const k = &known.*.?;
    return if (c < k.ascii.len) k.ascii[c] else ofFace(&k.face, c);
}

/// The advance of the monospace face, in font sizes.
pub fn monoAdvance() f32 {
    if (!real_text) return MONO;
    // tidy: allow(swallowed-error) the window parsed the same bytes to draw any text at all
    if (mono_face == null) mono_face = Face.parse(ui_fonts.mono, 0) catch unreachable;
    return ofFace(&mono_face.?, '0');
}

/// The byte of `text`, `to` at most, up to which from `from` on the monospace face has every
/// character.
pub fn monoEnd(text: []const u8, from: usize, to: usize) usize {
    assert(from <= to);
    assert(to <= text.len);
    if (!real_text) return to;
    _ = monoAdvance();
    var at = from;
    while (at < to) {
        const n = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        if (n == 1) {
            at += 1;
            continue;
        }
        const c = std.unicode.utf8Decode(text[at..@min(at + n, to)]) catch return at;
        if (mono_face.?.cmap.glyph(c) == 0) return at;
        at += n;
    }
    return to;
}

/// How much lower a row of the window's own face has its baseline than one of the monospace face,
/// in font sizes.
pub fn monoDrop() f32 {
    if (!real_text) return 0;
    _ = extent("0", .{ .px = 1 });
    _ = monoAdvance();
    return rise(&faces[0].?.face) - rise(&mono_face.?);
}

fn rise(f: *const Face) f32 {
    const up: f32 = @floatFromInt(f.ascender);
    return up / @as(f32, @floatFromInt(f.units_per_em));
}

fn read(bytes: []const u8) Known {
    assert(bytes.len > 0);
    // tidy: allow(swallowed-error) the window parsed the same bytes to draw any text at all
    var out: Known = .{ .face = Face.parse(bytes, 0) catch unreachable, .ascii = undefined };
    for (&out.ascii, 0..) |*a, c| a.* = ofFace(&out.face, @intCast(c));
    return out;
}

fn ofFace(f: *const Face, c: u21) f32 {
    const g = f.cmap.glyph(c);
    if (g == 0) return MONO;
    const units: f32 = @floatFromInt(f.hMetrics(g).advance);
    return units / @as(f32, @floatFromInt(f.units_per_em));
}

/// Px `text` takes on one line.
pub fn extent(text: []const u8, t: Type) f32 {
    assert(t.px > 0);
    var sum: f32 = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |c| sum += if (t.mono) MONO else advance(c, t.bold);
    return sum * t.px;
}

/// `label_utf8` as it fits `width` px: whole, or cut at a character and ended with `ellipsis()` in
/// `buf`. A fit-sized row is as wide as its label, so only a row narrower than its label (a fixed
/// or shared width) is cut.
pub fn cut(label_utf8: []const u8, width: f32, t: Type, buf: *[MAX]u8) []const u8 {
    assert(t.px > 0);
    if (!real_text and !isAscii(label_utf8)) return cutCells(label_utf8, width, t.px, buf);
    const wide = extent(label_utf8, t);
    if (wide - @min(wide * KERN, KERN_MAX) <= width + 0.5) return label_utf8;
    var room = width - extent(ellipsis(), t);
    if (isName(label_utf8)) return cutName(label_utf8, room, t, buf);
    var it = std.unicode.Utf8View.initUnchecked(label_utf8).iterator();
    var k: usize = 0;
    while (it.nextCodepointSlice()) |c| {
        room -= extent(c, t);
        if (room < 0 or k + c.len + ellipsis().len > buf.len) break;
        @memcpy(buf[k..][0..c.len], c);
        k += c.len;
    }
    @memcpy(buf[k..][0..ellipsis().len], ellipsis());
    return buf[0 .. k + ellipsis().len];
}

/// Whether `label` is a long name (a file's, a cell's): one word, after the blanks that line it up.
fn isName(label: []const u8) bool {
    const word = std.mem.trimStart(u8, label, " ");
    return word.len >= NAME_MIN and isAscii(word) and std.mem.indexOfScalar(u8, word, ' ') == null;
}

/// Letters of a name that is cut in its middle, and the part of the room its end gets.
const NAME_MIN = 12;
const NAME_TAIL = 0.45;

/// `name`, ASCII and too wide, with its middle left out for `ellipsis()`; the ends take `room` px.
fn cutName(name: []const u8, room: f32, t: Type, buf: *[MAX]u8) []const u8 {
    const dots = ellipsis();
    var left = @max(room, 0) * NAME_TAIL;
    var tail: usize = 0;
    while (tail < @min(name.len, MAX / 2 - dots.len)) : (tail += 1) {
        left -= advance(name[name.len - 1 - tail], t.bold) * t.px;
        if (left < 0) break;
    }
    left = room - extent(name[name.len - tail ..], t);
    var head: usize = 0;
    while (head < @min(name.len - tail, MAX / 2)) : (head += 1) {
        left -= advance(name[head], t.bold) * t.px;
        if (left < 0) break;
    }
    assert(head + dots.len + tail <= buf.len);
    @memcpy(buf[0..head], name[0..head]);
    @memcpy(buf[head..][0..dots.len], dots);
    @memcpy(buf[head + dots.len ..][0..tail], name[name.len - tail ..]);
    return buf[0 .. head + dots.len + tail];
}

/// `cut` for the bitmap font, which is a byte to a cell: UTF-8 (µ, …) goes through `Mono.encode`
/// first, so a cell is a byte.
fn cutCells(label_utf8: []const u8, width: f32, px: f32, buf: *[MAX]u8) []const u8 {
    assert(!real_text);
    var enc: [MAX]u8 = undefined;
    const label = lcgf.protocol.Mono.encode(label_utf8, &enc);
    // Unbounded before the row was laid out: a label has `MAX` cells at most.
    const room = std.math.clamp(@floor((width + 0.5) / (px * MONO)), 0, MAX);
    const cells: usize = @intFromFloat(room);
    if (label.len <= cells) {
        @memcpy(buf[0..label.len], label);
        return buf[0..label.len];
    }
    const n = @min(cells -| ellipsis().len, buf.len - ellipsis().len);
    @memcpy(buf[0..n], label[0..n]);
    @memcpy(buf[n..][0..ellipsis().len], ellipsis());
    return buf[0 .. n + ellipsis().len];
}

fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

test "a label wider than its room is cut with an ellipsis" {
    const t = std.testing;
    var buf: [MAX]u8 = undefined;
    const ten: Type = .{ .px = 10 };
    try t.expectEqualStrings("Explorer", cut("Explorer", 1000, ten, &buf));
    try t.expectEqualStrings("E...", cut("Explorer", 24, ten, &buf)); // 4 glyphs of 6 px
    try t.expectEqualStrings("...", cut("Explorer", 3, ten, &buf));
    try t.expectEqualStrings("5\xb5s", cut("5\u{b5}s", 1000, ten, &buf)); // the cell's byte
    try t.expectEqualStrings("5...", cut("5\u{b5}s\u{b5}s", 24, ten, &buf));
}

test "a long name of one word keeps its end, which is what tells it from the next" {
    const t = std.testing;
    var buf: [MAX]u8 = undefined;
    const ten: Type = .{ .px = 10 };
    const a = "a_cell_with_a_long_name_rev_17.shcomp";
    const b = "a_cell_with_a_long_name_rev_17_v2.shcomp";
    const cut_a = cut(a, 150, ten, &buf); // 25 glyphs of 6 px
    try t.expectEqualStrings("a_cell_with_a...17.shcomp"[0..11], cut_a[0..11]);
    try t.expect(cut_a.len <= 25 and std.mem.endsWith(u8, cut_a, "_17.shcomp"[1..]));
    try t.expect(std.mem.endsWith(u8, cut(b, 150, ten, &buf), "v2.shcomp"));
    const words = cut("Stop at the next junction of it", 60, ten, &buf);
    try t.expect(std.mem.endsWith(u8, words, "..."));
    try t.expectEqualStrings("...", cut(a, 3, ten, &buf));
}

test "the monospace face ends before a character it lacks" {
    const t = std.testing;
    real_text = true;
    defer real_text = false;
    try t.expectEqual(6, monoEnd("4.2\u{b5}A", 0, 6)); // it has the micro sign
    try t.expectEqual(3, monoEnd("4.2\u{2211}A", 0, 7));
    try t.expectEqual(7, monoEnd("4.2\u{2211}A", 6, 7));
    try t.expect(monoDrop() != 0);
}

test "in the window's own face a label is cut by what its letters take" {
    const t = std.testing;
    real_text = true;
    defer real_text = false;
    var buf: [MAX]u8 = undefined;
    const ten: Type = .{ .px = 10 };
    // Narrow letters take less than wide ones, and bold more than regular.
    try t.expect(extent("illi", ten) < 0.5 * extent("mmmm", ten));
    try t.expect(extent("Agent", .{ .px = 10, .bold = true }) > extent("Agent", ten));
    const room = extent("Explorer", ten);
    try t.expectEqualStrings("Explorer", cut("Explorer", room, ten, &buf));
    // As wide as it was drawn, kerned: still whole.
    try t.expectEqualStrings("Explorer", cut("Explorer", room * (1 - KERN), ten, &buf));
    const less = cut("Explorer", room - 3, ten, &buf);
    try t.expect(std.mem.endsWith(u8, less, "\u{2026}") and extent(less, ten) <= room - 3);
    try t.expect(std.mem.startsWith(u8, less, "Expl"));
    try t.expectEqualStrings("\u{2026}", cut("Explorer", 3, ten, &buf));
}
