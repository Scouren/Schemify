//! The embedded UI faces as the vector exports need them: metrics of a face, and one glyph (face,
//! id, advance) per character in the canvas's fallback order. A minimal TrueType reader over the
//! two embedded files: the table directory, `head`, `maxp`, `hhea`, `OS/2`, `hmtx` and the `cmap`
//! formats 4 and 12 (the subtables a Unicode face carries). The files are build-time constants, so
//! a malformed one is an assert, not an error. Variable fonts read their default instance.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const fonts = @import("ui_fonts");

/// Faces, in fallback order.
pub const COUNT = 2;

/// Font-wide metrics of one face in its font units (the default instance).
pub const Info = struct {
    /// Font units per em.
    upem: u16,
    /// Glyph count: ids are `0..glyphs`.
    glyphs: u16,
    /// Above the baseline, positive.
    ascent: i16,
    /// Below the baseline, negative.
    descent: i16,
    /// Height of a capital letter.
    cap_height: i16,
    /// Union of every glyph's box, `[x_min, y_min, x_max, y_max]`.
    bbox: [4]i16,
};

/// One character of exported text: the face that prints it, its glyph id (0 = `.notdef`)
/// its advance in that face's font units, and the character.
pub const Glyph = struct { face: u8, id: u16, advance: u16, ch: u32 };

/// The face files, in fallback order; each starts with the TrueType tag `0 1 0 0`.
pub fn bytes() [COUNT][]const u8 {
    const faces = [COUNT][]const u8{ fonts.noto, fonts.katex };
    assert(std.mem.startsWith(u8, faces[0], &.{ 0, 1, 0, 0 }));
    assert(std.mem.startsWith(u8, faces[1], &.{ 0, 1, 0, 0 }));
    return faces;
}

fn be16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

fn be32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

/// The table `tag` of font `f`, or null.
fn table(f: []const u8, tag: *const [4]u8) ?[]const u8 {
    const n = be16(f, 4);
    assert(12 + 16 * @as(usize, n) <= f.len);
    for (0..n) |i| {
        const rec = 12 + 16 * i;
        if (!std.mem.eql(u8, f[rec..][0..4], tag)) continue;
        const off = be32(f, rec + 8);
        const len = be32(f, rec + 12);
        assert(@as(usize, off) + len <= f.len);
        return f[off..][0..len];
    }
    return null;
}

/// The metrics of face `face`: skrifa's unscaled metrics at the default instance.
pub fn info(face: u8) Info {
    assert(face < COUNT);
    const f = bytes()[face];
    const head = table(f, "head").?;
    const hhea = table(f, "hhea").?;
    const maxp = table(f, "maxp").?;
    const s16 = struct {
        fn at(b: []const u8, o: usize) i16 {
            return std.mem.readInt(i16, b[o..][0..2], .big);
        }
    }.at;
    var ascent: i16 = s16(hhea, 4);
    var descent: i16 = s16(hhea, 6);
    var cap: ?i16 = null;
    if (table(f, "OS/2")) |os2| {
        if (os2.len >= 90 and be16(os2, 0) >= 2) cap = s16(os2, 88);
        if (os2.len >= 74 and be16(os2, 62) & 0x80 != 0) { // USE_TYPO_METRICS
            ascent = s16(os2, 68);
            descent = s16(os2, 70);
        } else if (ascent == 0 and descent == 0 and os2.len >= 78) {
            ascent = s16(os2, 68);
            descent = s16(os2, 70);
            if (ascent == 0 and descent == 0) {
                ascent = s16(os2, 74);
                descent = -s16(os2, 76);
            }
        }
    }
    const out: Info = .{
        .upem = be16(head, 18),
        .glyphs = be16(maxp, 4),
        .ascent = ascent,
        .descent = descent,
        .cap_height = cap orelse @intFromFloat(@round(@as(f32, @floatFromInt(ascent)) * 0.7)),
        .bbox = .{ s16(head, 36), s16(head, 38), s16(head, 40), s16(head, 42) },
    };
    assert(out.upem >= 16);
    assert(out.glyphs > 1);
    return out;
}

/// A face's Unicode `cmap` subtable (format 4 or 12), and its `hmtx`.
const Face = struct {
    sub: []const u8,
    hmtx: []const u8,
    metrics: u16,

    fn open(face: u8) Face {
        assert(face < COUNT);
        const f = bytes()[face];
        const cmap = table(f, "cmap").?;
        var best: ?[]const u8 = null;
        var best_rank: u8 = 0;
        for (0..be16(cmap, 2)) |i| {
            const rec = 4 + 8 * i;
            const plat = be16(cmap, rec);
            const enc = be16(cmap, rec + 2);
            const sub = cmap[be32(cmap, rec + 4)..];
            const fmt = be16(sub, 0);
            const unicode = plat == 0 or (plat == 3 and (enc == 1 or enc == 10));
            if (!unicode or (fmt != 4 and fmt != 12)) continue;
            const rank: u8 = if (fmt == 12) 2 else 1;
            if (rank > best_rank) {
                best = sub;
                best_rank = rank;
            }
        }
        const hhea = table(f, "hhea").?;
        return .{
            .sub = best.?,
            .hmtx = table(f, "hmtx").?,
            .metrics = be16(hhea, 34),
        };
    }

    /// Glyph of `c`, null when unmapped (glyph 0 is not a mapping).
    fn map(g: Face, c: u32) ?u16 {
        const s = g.sub;
        const id: u32 = if (be16(s, 0) == 12) g.map12(c) else g.map4(c);
        return if (id == 0 or id > std.math.maxInt(u16)) null else @intCast(id);
    }

    fn map12(g: Face, c: u32) u32 {
        const s = g.sub;
        var lo: usize = 0;
        var hi: usize = be32(s, 12);
        while (lo < hi) { // bound: halves each pass
            const mid = (lo + hi) / 2;
            const at = 16 + 12 * mid;
            if (c < be32(s, at)) {
                hi = mid;
            } else if (c > be32(s, at + 4)) {
                lo = mid + 1;
            } else return be32(s, at + 8) + (c - be32(s, at));
        }
        return 0;
    }

    fn map4(g: Face, c: u32) u32 {
        assert(be16(g.sub, 0) == 4);
        const s = g.sub;
        if (c > 0xFFFF) return 0;
        const segs: usize = be16(s, 6) / 2;
        const ends = 14;
        const starts = 16 + 2 * segs;
        const deltas = starts + 2 * segs;
        const ranges = deltas + 2 * segs;
        var lo: usize = 0;
        var hi: usize = segs;
        while (lo < hi) { // first segment whose end >= c; bound: halves each pass
            const mid = (lo + hi) / 2;
            if (be16(s, ends + 2 * mid) < c) lo = mid + 1 else hi = mid;
        }
        if (lo == segs or be16(s, starts + 2 * lo) > c) return 0;
        const delta = be16(s, deltas + 2 * lo);
        const range = be16(s, ranges + 2 * lo);
        if (range == 0) return (c + delta) & 0xFFFF;
        const at = ranges + 2 * lo + range + 2 * (c - be16(s, starts + 2 * lo));
        if (at + 2 > s.len) return 0;
        const raw = be16(s, at);
        return if (raw == 0) 0 else (raw + @as(u32, delta)) & 0xFFFF;
    }

    fn advance(g: Face, id: u16) u16 {
        const i: usize = @min(id, g.metrics - 1);
        return be16(g.hmtx, 4 * i);
    }
};

/// Every face's lookup tables, opened once by `openAll` and shared by many `glyphsWith` calls.
pub const Faces = [COUNT]Face;

/// Opens every face (reads their `cmap` directories).
pub fn openAll() Faces {
    return .{ .open(0), .open(1) };
}

/// `glyphsWith` on freshly opened faces.
pub fn glyphs(gpa: Allocator, text: []const u8, out: *std.ArrayList(Glyph)) Allocator.Error!void {
    return glyphsWith(&openAll(), gpa, text, out);
}

/// Appends one `Glyph` per character of `text`: the first face that maps it, else glyph 0 of
/// face 0 (`.notdef`). No shaping, no kerning. A byte that is not UTF-8 counts as U+FFFD.
pub fn glyphsWith(
    faces: *const Faces,
    gpa: Allocator,
    text: []const u8,
    out: *std.ArrayList(Glyph),
) Allocator.Error!void {
    assert(text.len < 1 << 31);
    var i: usize = 0;
    while (i < text.len) { // bound: advances at least one byte per pass
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const c: u32 = if (i + n <= text.len)
            std.unicode.utf8Decode(text[i..][0..n]) catch 0xFFFD
        else
            0xFFFD;
        i += if (i + n <= text.len) n else 1;
        var hit: Glyph = .{ .face = 0, .id = 0, .advance = faces[0].advance(0), .ch = c };
        for (faces, 0..) |face, f| {
            const id = face.map(c) orelse continue;
            hit = .{ .face = @intCast(f), .id = id, .advance = face.advance(id), .ch = c };
            break;
        }
        try out.append(gpa, hit);
    }
}
