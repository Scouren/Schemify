//! The record model: one parsed or built file as flat SoA tables (records, attribute
//! lines, values, verbatim lines, comments) and the read side over them. Rows are appended
//! by `lex.zig` and `builder.zig` only, so every index handed out stays valid for the
//! document's life. Children are CSR ranges (`start[i] .. start[i + 1]`, or `.. pool.len`
//! for the last row) into shared pools. Every row index and text offset is `u32` (a file is
//! at most 2^30 bytes); a `Str` with bit 31 set lives in the owned `arena`, else in the
//! borrowed `src`, which the caller keeps alive. A slice returned by `text` into the arena
//! is invalidated by the next push to the same document. Out-of-range indices are asserts.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const List = std.ArrayList;
const diag = @import("diag.zig");
const scalar = @import("scalar.zig");
const schema = @import("schema.zig");
const builder = @import("builder.zig");

const FileKind = schema.FileKind;
const RecordKind = schema.RecordKind;

/// Current file format version; a larger header version is read in forward-compatible mode.
pub const VERSION: u16 = 1;
/// Sentinel record or attribute index meaning "absent".
pub const NONE: u32 = std.math.maxInt(u32);
/// Bit 31 of `Str.off`: the text lives in the arena, not the source.
pub const ARENA: u32 = 1 << 31;

/// A span of document text: source bytes, or arena bytes when bit 31 of `off` is set.
pub const Str = extern struct {
    off: u32,
    len: u32,

    /// Returns the span of source bytes `start..end`.
    pub fn src(start: usize, end: usize) Str {
        assert(start <= end);
        assert(end < ARENA);
        return .{ .off = @intCast(start), .len = @intCast(end - start) };
    }

    /// Returns the span of `arena[start..]`, the text appended since `start`.
    pub fn arenaTail(arena: []const u8, start: usize) Str {
        assert(start <= arena.len);
        assert(arena.len < ARENA);
        return .{ .off = @as(u32, @intCast(start)) | ARENA, .len = @intCast(arena.len - start) };
    }

    /// Returns the source byte offset, or null for arena text.
    pub fn srcOffset(s: Str) ?usize {
        assert(s.len < ARENA);
        if (s.off & ARENA != 0) return null;
        return s.off;
    }
};

comptime {
    assert(@sizeOf(Str) == 8);
}

/// The word of one `unknown` record, which its kind cannot supply.
pub const UnknownWord = struct { record: u32, word: Str };

/// A half-open range of attribute indices.
pub const Range = struct {
    start: u32,
    end: u32,

    /// Returns the number of indices.
    pub fn len(r: Range) u32 {
        assert(r.start <= r.end);
        return r.end - r.start;
    }
};

/// A record's identity per its kind's `KeyRule` (`""` for absent parts).
pub const Key = struct {
    k0: []const u8,
    k1: []const u8,

    /// Orders keys by `k0`, then `k1`, bytewise.
    pub fn order(a: Key, b: Key) std.math.Order {
        const o = std.mem.order(u8, a.k0, b.k0);
        return if (o == .eq) std.mem.order(u8, a.k1, b.k1) else o;
    }
};

/// A run of document texts (fields, values, verbatim lines, comments).
pub const Texts = struct {
    doc: *const Document,
    spans: []const Str,

    /// Returns the number of texts.
    pub fn len(t: Texts) usize {
        assert(t.spans.len < NONE);
        return t.spans.len;
    }

    /// Returns text `i`.
    pub fn get(t: Texts, i: usize) []const u8 {
        assert(t.spans.len < NONE);
        assert(i < t.spans.len);
        return t.doc.text(t.spans[i]);
    }

    /// Returns whether both runs hold the same texts in the same order.
    pub fn eql(a: Texts, b: Texts) bool {
        assert(a.spans.len < NONE);
        if (a.spans.len != b.spans.len) return false;
        for (0..a.spans.len) |i| {
            if (!std.mem.eql(u8, a.get(i), b.get(i))) return false;
        }
        return true;
    }
};

/// Returns whether `s` is a spec `word`: an ASCII letter, then ASCII letters, digits, `_ - . :`.
pub fn isWord(s: []const u8) bool {
    assert(s.len < ARENA);
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |c| if (!isWordByte(c)) return false;
    return true;
}

/// Returns whether `c` may continue a word.
pub fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':';
}

/// One file as flat tables. Record 0 is always the header; its two fields are the version
/// and kind words. `deinit` frees the tables and the arena, never `src`.
pub const Document = struct {
    src: []const u8,
    arena: List(u8) = .empty,
    version: u16,
    kind: FileKind,
    record_kinds: List(RecordKind) = .empty,
    record_lines: List(u32) = .empty,
    record_field_start: List(u32) = .empty,
    record_attr_start: List(u32) = .empty,
    record_verbatim_start: List(u32) = .empty,
    record_comment_start: List(u32) = .empty,
    /// The word of every `unknown` record, in record order.
    unknown_words: List(UnknownWord) = .empty,
    fields: List(Str) = .empty,
    /// Milli-units of each field: a `coord` slot's value as the check pass parsed it or as
    /// `pushFieldCoord` pushed it; 0 for every other value. May lag `fields` while lexing.
    field_milli: List(i32) = .empty,
    attr_key: List(Str) = .empty,
    attr_line: List(u32) = .empty,
    attr_value_start: List(u32) = .empty,
    attr_values: List(Str) = .empty,
    /// As `field_milli`, one per attribute value.
    value_milli: List(i32) = .empty,
    verbatim: List(Str) = .empty,
    comments: List(Str) = .empty,
    eof_comments: List(Str) = .empty,
    /// `W001` only, sorted by line.
    warnings: List(diag.Diagnostic) = .empty,

    /// See `builder.init`: a document of one kind holding only its header.
    pub const init = builder.init;
    /// See `builder.bare`: no records at all (merge assembles into it).
    pub const bare = builder.bare;
    /// See `builder.beginRecord`.
    pub const beginRecord = builder.beginRecord;
    /// See `builder.beginUnknownRecord`.
    pub const beginUnknownRecord = builder.beginUnknownRecord;
    /// See `builder.pushField`.
    pub const pushField = builder.pushField;
    /// See `builder.pushFieldCoord`.
    pub const pushFieldCoord = builder.pushFieldCoord;
    /// See `builder.pushAttr`.
    pub const pushAttr = builder.pushAttr;
    /// See `builder.pushValue`.
    pub const pushValue = builder.pushValue;
    /// See `builder.pushValueCoord`.
    pub const pushValueCoord = builder.pushValueCoord;
    /// See `builder.pushVerbatim`.
    pub const pushVerbatim = builder.pushVerbatim;
    /// See `builder.pushComment`.
    pub const pushComment = builder.pushComment;
    /// See `builder.pushEofComment`.
    pub const pushEofComment = builder.pushEofComment;
    /// See `builder.copyRecord`.
    pub const copyRecord = builder.copyRecord;

    /// Frees every table and the arena (never `src`).
    pub fn deinit(doc: *Document, gpa: Allocator) void {
        const info = @typeInfo(Document).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (comptime isList(T)) @field(doc, name).deinit(gpa);
        }
        doc.* = undefined;
    }

    /// Returns a deep copy of the tables and the arena; `src` is shared.
    pub fn clone(doc: *const Document, gpa: Allocator) Allocator.Error!Document {
        var copy: Document = .{ .src = doc.src, .version = doc.version, .kind = doc.kind };
        errdefer copy.deinit(gpa);
        const info = @typeInfo(Document).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (comptime isList(T)) @field(copy, name) = try @field(doc, name).clone(gpa);
        }
        assert(copy.record_kinds.items.len == doc.record_kinds.items.len);
        assert(copy.arena.items.len == doc.arena.items.len);
        return copy;
    }

    /// Returns the header's file kind.
    pub fn fileKind(doc: *const Document) FileKind {
        if (doc.record_kinds.items.len > 0 and doc.fields.items.len >= 2) {
            assert(std.mem.eql(u8, doc.text(doc.fields.items[1]), doc.kind.asStr()));
        }
        return doc.kind;
    }

    /// Returns the header version (>= 1; larger than `VERSION` keeps unknown records).
    pub fn getVersion(doc: *const Document) u16 {
        assert(doc.record_kinds.items.len == 0 or doc.record_kinds.items[0] == .header);
        assert(doc.version >= 1);
        return doc.version;
    }

    /// Returns the number of records, header included.
    pub fn recordCount(doc: *const Document) u32 {
        assert(doc.record_kinds.items.len == 0 or doc.record_kinds.items[0] == .header);
        doc.assertColumns();
        const n = doc.record_kinds.items.len;
        assert(n < NONE);
        return @intCast(n);
    }

    /// Returns record `r`'s kind.
    pub fn recordKind(doc: *const Document, r: u32) RecordKind {
        assert(r < doc.record_kinds.items.len);
        const k = doc.record_kinds.items[r];
        if (r == 0) assert(k == .header);
        return k;
    }

    /// Returns record `r`'s word (`"schemify"` for the header, the stored word for `unknown`).
    pub fn recordWord(doc: *const Document, r: u32) []const u8 {
        assert(r < doc.record_kinds.items.len);
        const k = doc.recordKind(r);
        if (k != .unknown) return k.asStr();
        const words = doc.unknown_words.items;
        const i = searchLast(UnknownWord, words, r, unknownRecord) orelse unreachable;
        const w = doc.text(words[i].word);
        assert(isWord(w));
        return w;
    }

    /// Returns record `r`'s positional values.
    pub fn fieldTexts(doc: *const Document, r: u32) Texts {
        assert(doc.record_field_start.items.len == doc.record_kinds.items.len);
        assert(r < doc.record_kinds.items.len);
        return .{ .doc = doc, .spans = doc.fieldSpans(r) };
    }

    /// Returns field `i` of record `r`, or null past the last field.
    pub fn field(doc: *const Document, r: u32, i: usize) ?[]const u8 {
        assert(r < doc.record_kinds.items.len);
        const spans = doc.fieldSpans(r);
        if (i >= spans.len) return null;
        return doc.text(spans[i]);
    }

    /// Returns record `r`'s identity: `(id or name, "")`, `(type, name)` for `type_name`,
    /// `("", "")` for the header and positional records; `unknown` is keyed by field 0.
    pub fn recordKey(doc: *const Document, r: u32) Key {
        assert(r < doc.record_kinds.items.len);
        const first = doc.field(r, 0) orelse "";
        const key: Key = switch (doc.recordKind(r).keyRule()) {
            .id, .name => .{ .k0 = first, .k1 = "" },
            .type_name => .{ .k0 = first, .k1 = doc.field(r, 1) orelse "" },
            .header, .position => .{ .k0 = "", .k1 = "" },
        };
        // Reachable from input (`class "" x`)
        assert(key.k0.len > 0 or key.k1.len == 0);
        return key;
    }

    /// Returns the attribute indices of record `r`, in file order.
    pub fn attrs(doc: *const Document, r: u32) Range {
        assert(r < doc.record_kinds.items.len);
        const range = csr(doc.record_attr_start.items, r, doc.attr_key.items.len);
        assert(range.end < NONE);
        return .{ .start = @intCast(range.start), .end = @intCast(range.end) };
    }

    /// Returns attribute `a`'s word.
    pub fn attrKey(doc: *const Document, a: u32) []const u8 {
        assert(doc.attr_line.items.len == doc.attr_key.items.len);
        assert(a < doc.attr_key.items.len);
        return doc.text(doc.attr_key.items[a]);
    }

    /// Returns attribute `a`'s values.
    pub fn attrValues(doc: *const Document, a: u32) Texts {
        assert(doc.attr_value_start.items.len == doc.attr_key.items.len);
        assert(a < doc.attr_key.items.len);
        return .{ .doc = doc, .spans = doc.valueSpans(a) };
    }

    /// Returns value `i` of attribute `a`, or null past the last value.
    pub fn attrValue(doc: *const Document, a: u32, i: usize) ?[]const u8 {
        assert(a < doc.attr_key.items.len);
        const spans = doc.valueSpans(a);
        if (i >= spans.len) return null;
        return doc.text(spans[i]);
    }

    /// Returns record `r`'s fields in milli-units: each coordinate's value, 0 elsewhere
    /// (a coordinate pushed as text, and every copied record, read 0).
    pub fn fieldCoords(doc: *const Document, r: u32) []const i32 {
        assert(r < doc.record_kinds.items.len);
        assert(doc.field_milli.items.len == doc.fields.items.len);
        const range = csr(doc.record_field_start.items, r, doc.fields.items.len);
        return doc.field_milli.items[range.start..range.end];
    }

    /// Returns attribute `a`'s values in milli-units, as `fieldCoords`.
    pub fn valueCoords(doc: *const Document, a: u32) []const i32 {
        assert(a < doc.attr_key.items.len);
        assert(doc.value_milli.items.len == doc.attr_values.items.len);
        const range = csr(doc.attr_value_start.items, a, doc.attr_values.items.len);
        return doc.value_milli.items[range.start..range.end];
    }

    /// Returns the first attribute of record `r` with word `key`; linear in its attributes.
    pub fn findAttr(doc: *const Document, r: u32, key: []const u8) ?u32 {
        assert(r < doc.record_kinds.items.len);
        assert(key.len > 0);
        const range = doc.attrs(r);
        var a = range.start;
        while (a < range.end) : (a += 1) {
            if (std.mem.eql(u8, doc.attrKey(a), key)) return a;
        }
        return null;
    }

    /// Returns record `r`'s verbatim lines (text after `| `).
    pub fn verbatimTexts(doc: *const Document, r: u32) Texts {
        assert(doc.record_verbatim_start.items.len == doc.record_kinds.items.len);
        assert(r < doc.record_kinds.items.len);
        const range = csr(doc.record_verbatim_start.items, r, doc.verbatim.items.len);
        return .{ .doc = doc, .spans = doc.verbatim.items[range.start..range.end] };
    }

    /// Returns the comments written before record `r` (after `#`, trailing SP/TAB removed).
    pub fn commentTexts(doc: *const Document, r: u32) Texts {
        assert(doc.record_comment_start.items.len == doc.record_kinds.items.len);
        assert(r < doc.record_kinds.items.len);
        const range = csr(doc.record_comment_start.items, r, doc.comments.items.len);
        return .{ .doc = doc, .spans = doc.comments.items[range.start..range.end] };
    }

    /// Returns the comments after the last record.
    pub fn eofComments(doc: *const Document) Texts {
        assert(doc.eof_comments.items.len < NONE);
        return .{ .doc = doc, .spans = doc.eof_comments.items };
    }

    /// Returns the parse warnings (`W001`, the later duplicate in `record`).
    pub fn getWarnings(doc: *const Document) []const diag.Diagnostic {
        assert(doc.warnings.items.len < NONE);
        for (doc.warnings.items) |d| assert(d.code.isWarning());
        return doc.warnings.items;
    }

    /// Returns the 1-based source line of record `r`; 0 for a built record.
    pub fn recordLine(doc: *const Document, r: u32) u32 {
        assert(r < doc.record_lines.items.len);
        const line = doc.record_lines.items[r];
        if (line != 0) assert(doc.src.len > 0);
        return line;
    }

    /// Returns the 1-based source line of attribute `a`; 0 when built.
    pub fn attrLine(doc: *const Document, a: u32) u32 {
        assert(a < doc.attr_line.items.len);
        const line = doc.attr_line.items[a];
        if (line != 0) assert(doc.src.len > 0);
        return line;
    }

    /// Returns the text of span `s`.
    pub fn text(doc: *const Document, s: Str) []const u8 {
        assert(s.len < ARENA);
        const base = if (s.off & ARENA != 0) doc.arena.items else doc.src;
        const off = s.off & ~ARENA;
        assert(@as(usize, off) + s.len <= base.len);
        return base[off..][0..s.len];
    }

    /// Returns record `r`'s field spans.
    pub fn fieldSpans(doc: *const Document, r: u32) []const Str {
        assert(doc.record_field_start.items.len == doc.record_kinds.items.len);
        assert(r < doc.record_kinds.items.len);
        const range = csr(doc.record_field_start.items, r, doc.fields.items.len);
        return doc.fields.items[range.start..range.end];
    }

    /// Returns where record `r`'s fields sit in `fields`.
    pub fn fieldRange(doc: *const Document, r: u32) CsrRange {
        assert(r < doc.record_field_start.items.len);
        return csr(doc.record_field_start.items, r, doc.fields.items.len);
    }

    /// Returns where attribute `a`'s values sit in `attr_values`.
    pub fn valueRange(doc: *const Document, a: u32) CsrRange {
        assert(a < doc.attr_value_start.items.len);
        return csr(doc.attr_value_start.items, a, doc.attr_values.items.len);
    }

    /// Returns attribute `a`'s value spans.
    pub fn valueSpans(doc: *const Document, a: u32) []const Str {
        assert(doc.attr_value_start.items.len == doc.attr_key.items.len);
        assert(a < doc.attr_key.items.len);
        const range = doc.valueRange(a);
        return doc.attr_values.items[range.start..range.end];
    }

    /// Asserts the SoA invariant: parallel columns of one table have equal lengths.
    pub fn assertColumns(doc: *const Document) void {
        const n = doc.record_kinds.items.len;
        assert(doc.record_lines.items.len == n);
        assert(doc.record_field_start.items.len == n);
        assert(doc.record_attr_start.items.len == n);
        assert(doc.record_verbatim_start.items.len == n);
        assert(doc.record_comment_start.items.len == n);
        assert(doc.unknown_words.items.len <= n);
        assert(doc.attr_line.items.len == doc.attr_key.items.len);
        assert(doc.attr_value_start.items.len == doc.attr_key.items.len);
        assert(doc.field_milli.items.len <= doc.fields.items.len);
        assert(doc.value_milli.items.len <= doc.attr_values.items.len);
    }

    /// Returns each record's rank into `out` (one per record); `unknown` records take the
    /// rank of the closest known record before them.
    pub fn ranksInto(doc: *const Document, out: []u8) void {
        assert(out.len == doc.record_kinds.items.len);
        var current: u8 = 0;
        for (doc.record_kinds.items, out) |k, *r| {
            if (k != .unknown) current = k.rank();
            r.* = current;
        }
        for (out) |r| assert(r <= schema.RANK_MAX);
    }

    /// Returns whether wire `r` is written with its endpoints swapped so `(x1, y1) < (x2, y2)`.
    /// False for anything not a well-formed wire. Parses the text (a built wire may carry
    /// coordinates pushed as text).
    pub fn wireReversed(doc: *const Document, r: u32) bool {
        assert(r < doc.record_kinds.items.len);
        const f = doc.fieldSpans(r);
        if (doc.recordKind(r) != .wire or f.len != 5) return false;
        var c: [4]i32 = undefined;
        for (&c, 1..) |*v, i| v.* = scalar.parseCoord(doc.text(f[i])) catch return false;
        return c[2] < c[0] or (c[2] == c[0] and c[3] < c[1]);
    }

    /// Writes records in document order (not canonical order), for test failures.
    pub fn dump(doc: *const Document, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(doc.recordCount() >= 1);
        assert(doc.recordKind(0) == .header);
        try w.print("Document {s} v{d} {{\n", .{ doc.kind.asStr(), doc.version });
        for (0..doc.recordCount()) |ri| {
            const r: u32 = @intCast(ri);
            const cs = doc.commentTexts(r);
            for (0..cs.len()) |i| try w.print("  #{s}\n", .{cs.get(i)});
            try w.print("  {s}", .{doc.recordWord(r)});
            const fs = doc.fieldTexts(r);
            for (0..fs.len()) |i| try w.print(" \"{f}\"", .{std.zig.fmtString(fs.get(i))});
            try w.writeByte('\n');
            const range = doc.attrs(r);
            for (range.start..range.end) |ai| {
                const a: u32 = @intCast(ai);
                try w.print("    {s}", .{doc.attrKey(a)});
                const vs = doc.attrValues(a);
                for (0..vs.len()) |i| try w.print(" \"{f}\"", .{std.zig.fmtString(vs.get(i))});
                try w.writeByte('\n');
            }
            const vb = doc.verbatimTexts(r);
            for (0..vb.len()) |i| try w.print("    | \"{f}\"\n", .{std.zig.fmtString(vb.get(i))});
        }
        const eof = doc.eofComments();
        for (0..eof.len()) |i| try w.print("  #{s}\n", .{eof.get(i)});
        try w.writeAll("}");
    }
};

/// Returns whether record `ra` of `a` and `rb` of `b` are identical: kind, word, fields,
/// attribute lines in order, verbatim lines and comments (lines and storage ignored).
pub fn recordEq(a: *const Document, ra: u32, b: *const Document, rb: u32) bool {
    assert(ra < a.recordCount());
    assert(rb < b.recordCount());
    if (a.recordKind(ra) != b.recordKind(rb)) return false;
    if (!std.mem.eql(u8, a.recordWord(ra), b.recordWord(rb))) return false;
    if (!a.fieldTexts(ra).eql(b.fieldTexts(rb))) return false;
    const xa = a.attrs(ra);
    const xb = b.attrs(rb);
    if (xa.len() != xb.len()) return false;
    for (0..xa.len()) |k| {
        const i = xa.start + @as(u32, @intCast(k));
        const j = xb.start + @as(u32, @intCast(k));
        if (!std.mem.eql(u8, a.attrKey(i), b.attrKey(j))) return false;
        if (!a.attrValues(i).eql(b.attrValues(j))) return false;
    }
    if (!a.verbatimTexts(ra).eql(b.verbatimTexts(rb))) return false;
    return a.commentTexts(ra).eql(b.commentTexts(rb));
}

/// Semantic equality: same kind, version, records (by `recordEq`, in order) and end-of-file
/// comments. Source lines and storage are ignored.
pub fn eql(a: *const Document, b: *const Document) bool {
    assert(a.record_kinds.items.len < NONE);
    assert(b.record_kinds.items.len < NONE);
    if (a.kind != b.kind or a.version != b.version) return false;
    if (a.recordCount() != b.recordCount()) return false;
    for (0..a.recordCount()) |r| {
        if (!recordEq(a, @intCast(r), b, @intCast(r))) return false;
    }
    return a.eofComments().eql(b.eofComments());
}

fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "deinit");
}

/// A CSR row's range in its pool.
pub const CsrRange = struct { start: usize, end: usize };

/// Returns `starts[i] .. starts[i + 1]` (or `.. total` for the last row).
fn csr(starts: []const u32, i: u32, total: usize) CsrRange {
    assert(i < starts.len);
    const start: usize = starts[i];
    const end: usize = if (i + 1 < starts.len) starts[i + 1] else total;
    assert(start <= end);
    assert(end <= total);
    return .{ .start = start, .end = end };
}

fn unknownRecord(w: UnknownWord) u32 {
    return w.record;
}

/// Rust's `binary_search_by_key` (core 1.95): the index of the last element whose key is
/// <= `target` when that key equals `target`, else null. With duplicate keys it finds the
/// last of them, which merge's re-id relies on.
pub fn searchLast(
    comptime T: type,
    items: []const T,
    target: anytype,
    comptime keyOf: anytype,
) ?usize {
    if (items.len == 0) return null;
    var size = items.len;
    var base: usize = 0;
    while (size > 1) {
        const half = size / 2;
        const mid = base + half;
        if (!(keyOf(items[mid]) > target)) base = mid;
        size -= half;
    }
    assert(base < items.len);
    return if (keyOf(items[base]) == target) base else null;
}

test "searchLast finds the last equal key, as Rust's binary_search" {
    const id = struct {
        fn f(x: u32) u32 {
            return x;
        }
    }.f;
    const xs = [_]u32{ 1, 3, 3, 3, 5, 7 };
    try std.testing.expectEqual(@as(?usize, 3), searchLast(u32, &xs, @as(u32, 3), id));
    try std.testing.expectEqual(@as(?usize, 5), searchLast(u32, &xs, @as(u32, 7), id));
    try std.testing.expectEqual(@as(?usize, 0), searchLast(u32, &xs, @as(u32, 1), id));
    try std.testing.expectEqual(@as(?usize, null), searchLast(u32, &xs, @as(u32, 4), id));
    try std.testing.expectEqual(@as(?usize, null), searchLast(u32, xs[0..0], @as(u32, 4), id));
}
