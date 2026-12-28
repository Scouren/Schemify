//! The write side of the record model: rows pushed by callers (the doc layer, merge, the lexer) ->
//! appended `Document` tables. Rows are only appended. Misuse (a push with no current record, a
//! header comment, a line break in a verbatim line, a kind the file does not allow) is an assert;
//! allocation failure returns `error.OutOfMemory` and leaves every table it did not reach
//! unchanged.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const scalar = @import("scalar.zig");
const schema = @import("schema.zig");

const Document = document.Document;
const Str = document.Str;
const NONE = document.NONE;
const RecordKind = schema.RecordKind;
const FileKind = schema.FileKind;

/// Creates a document of `kind` at `VERSION` holding only the header record. Push header
/// attributes with `pushAttr` before the first `beginRecord`.
pub fn init(gpa: Allocator, kind: FileKind) Allocator.Error!Document {
    var doc = bare("", document.VERSION, kind);
    errdefer doc.deinit(gpa);
    _ = try begin(&doc, gpa, .header, 0);
    try pushField(&doc, gpa, std.fmt.comptimePrint("{d}", .{document.VERSION}));
    try pushField(&doc, gpa, kind.asStr());
    assert(doc.recordCount() == 1);
    assert(doc.fieldTexts(0).len() == 2);
    return doc;
}

/// Creates a document with no records (not even the header) over `src`.
pub fn bare(src: []const u8, version: u16, kind: FileKind) Document {
    assert(src.len < document.ARENA);
    assert(version >= 1);
    return .{ .src = src, .version = version, .kind = kind };
}

/// Appends a record of a known kind and makes it current; returns its index. Asserts the
/// kind is neither header nor unknown and is allowed in this file kind.
pub fn beginRecord(doc: *Document, gpa: Allocator, kind: RecordKind) Allocator.Error!u32 {
    assert(kind != .header);
    assert(kind != .unknown);
    assert(std.mem.indexOfScalar(RecordKind, doc.kind.records(), kind) != null);
    const r = try begin(doc, gpa, kind, 0);
    assert(doc.recordKind(r) == kind);
    return r;
}

/// Appends a record with a word this reader does not know and makes it current. Asserts `word` is a
/// spec word and not a known word of this file kind.
pub fn beginUnknownRecord(doc: *Document, gpa: Allocator, word: []const u8) Allocator.Error!u32 {
    assert(document.isWord(word));
    assert(doc.kind.lookup(word) == null);
    try doc.unknown_words.ensureUnusedCapacity(gpa, 1);
    const w = try intern(doc, gpa, word);
    const r = try begin(doc, gpa, .unknown, 0);
    doc.unknown_words.appendAssumeCapacity(.{ .record = r, .word = w });
    assert(std.mem.eql(u8, doc.recordWord(r), word));
    return r;
}

/// Appends a positional value (milli-units 0) to the current record. Coordinates belong in
/// `pushFieldCoord`: text is written as given.
pub fn pushField(doc: *Document, gpa: Allocator, value: []const u8) Allocator.Error!void {
    assert(doc.record_kinds.items.len > 0);
    assert(value.len < document.ARENA);
    const s = try intern(doc, gpa, value);
    try pushFieldStr(doc, gpa, s, 0);
}

/// Appends a coordinate in milli-units, formatted as the shortest decimal.
pub fn pushFieldCoord(doc: *Document, gpa: Allocator, milli: i32) Allocator.Error!void {
    assert(doc.record_kinds.items.len > 0);
    assert(doc.field_milli.items.len == doc.fields.items.len);
    const s = try pushCoord(gpa, &doc.arena, milli);
    try pushFieldStr(doc, gpa, s, milli);
}

/// Appends an attribute line to the current record; returns its index. Asserts `key` is a word.
pub fn pushAttr(doc: *Document, gpa: Allocator, key: []const u8) Allocator.Error!u32 {
    assert(document.isWord(key));
    const k = try intern(doc, gpa, key);
    const a = try pushAttrStr(doc, gpa, k, 0);
    assert(std.mem.eql(u8, doc.attrKey(a), key));
    return a;
}

/// Appends a value to the last attribute of the current record (asserted to exist).
pub fn pushValue(doc: *Document, gpa: Allocator, value: []const u8) Allocator.Error!void {
    assert(doc.attr_key.items.len > 0);
    assert(value.len < document.ARENA);
    const s = try intern(doc, gpa, value);
    try pushValueStr(doc, gpa, s, 0);
}

/// Appends a coordinate value (milli-units) to the last attribute.
pub fn pushValueCoord(doc: *Document, gpa: Allocator, milli: i32) Allocator.Error!void {
    assert(doc.attr_key.items.len > 0);
    assert(doc.value_milli.items.len == doc.attr_values.items.len);
    const s = try pushCoord(gpa, &doc.arena, milli);
    try pushValueStr(doc, gpa, s, milli);
}

/// Appends a verbatim line (written `  | text`). Asserts no CR/LF and that the current
/// record's kind takes verbatim lines.
pub fn pushVerbatim(doc: *Document, gpa: Allocator, line: []const u8) Allocator.Error!void {
    assert(std.mem.indexOfAny(u8, line, "\r\n") == null);
    assert(doc.record_kinds.items.len > 0);
    const kind = doc.record_kinds.items[doc.record_kinds.items.len - 1];
    assert(kind.schema().verbatim);
    const s = try intern(doc, gpa, line);
    try pushVerbatimStr(doc, gpa, s);
}

/// Attaches a comment (the text after `#`) to the current record, which is not the header.
/// Asserts no CR/LF and no trailing SP/TAB.
pub fn pushComment(doc: *Document, gpa: Allocator, value: []const u8) Allocator.Error!void {
    assert(doc.record_kinds.items.len > 1);
    assert(value.len < document.ARENA);
    assertComment(value);
    const s = try intern(doc, gpa, value);
    try pushCommentStr(doc, gpa, s);
}

/// Appends a comment after the last record (rules as `pushComment`).
pub fn pushEofComment(doc: *Document, gpa: Allocator, value: []const u8) Allocator.Error!void {
    assert(doc.record_kinds.items.len > 0);
    assert(value.len < document.ARENA);
    assertComment(value);
    try doc.eof_comments.ensureUnusedCapacity(gpa, 1);
    const s = try intern(doc, gpa, value);
    doc.eof_comments.appendAssumeCapacity(s);
}

/// Appends a copy of record `r` of `from` (word, fields, attributes, verbatim, comments);
/// copies text, so `from` may die afterwards. Asserts `from` is another document, the
/// record is no header, and its kind is unknown or allowed here.
pub fn copyRecord(
    doc: *Document,
    gpa: Allocator,
    from: *const Document,
    r: u32,
) Allocator.Error!u32 {
    const kind = from.recordKind(r);
    assert(kind != .header);
    assert(kind == .unknown or std.mem.indexOfScalar(RecordKind, doc.kind.records(), kind) != null);
    return copyRecordAny(doc, gpa, from, r);
}

/// Appends a record row of `kind` read from source line `line` (0: built).
pub fn begin(doc: *Document, gpa: Allocator, kind: RecordKind, line: u32) Allocator.Error!u32 {
    const r = doc.record_kinds.items.len;
    assert(r < NONE - 1);
    if (r == 0) assert(kind == .header);
    try doc.record_kinds.ensureUnusedCapacity(gpa, 1);
    try doc.record_lines.ensureUnusedCapacity(gpa, 1);
    try doc.record_field_start.ensureUnusedCapacity(gpa, 1);
    try doc.record_attr_start.ensureUnusedCapacity(gpa, 1);
    try doc.record_verbatim_start.ensureUnusedCapacity(gpa, 1);
    try doc.record_comment_start.ensureUnusedCapacity(gpa, 1);
    doc.record_kinds.appendAssumeCapacity(kind);
    doc.record_lines.appendAssumeCapacity(line);
    doc.record_field_start.appendAssumeCapacity(@intCast(doc.fields.items.len));
    doc.record_attr_start.appendAssumeCapacity(@intCast(doc.attr_key.items.len));
    doc.record_verbatim_start.appendAssumeCapacity(@intCast(doc.verbatim.items.len));
    doc.record_comment_start.appendAssumeCapacity(@intCast(doc.comments.items.len));
    doc.assertColumns();
    return @intCast(r);
}

/// Starts a record with the same kind and word as record `r` of `from`.
pub fn beginLike(
    doc: *Document,
    gpa: Allocator,
    from: *const Document,
    r: u32,
) Allocator.Error!u32 {
    const kind = from.recordKind(r);
    if (kind == .unknown) {
        try doc.unknown_words.ensureUnusedCapacity(gpa, 1);
        const w = try intern(doc, gpa, from.recordWord(r));
        const new = try begin(doc, gpa, kind, 0);
        doc.unknown_words.appendAssumeCapacity(.{ .record = new, .word = w });
        assert(std.mem.eql(u8, doc.recordWord(new), from.recordWord(r)));
        return new;
    }
    const new = try begin(doc, gpa, kind, 0);
    assert(doc.recordKind(new) == kind);
    return new;
}

/// As `copyRecord`, for any kind (merge copies headers too).
pub fn copyRecordAny(
    doc: *Document,
    gpa: Allocator,
    from: *const Document,
    r: u32,
) Allocator.Error!u32 {
    assert(doc != from);
    const new = try beginLike(doc, gpa, from, r);
    try copyComments(doc, gpa, from, r);
    try copyFields(doc, gpa, from, r);
    const range = from.attrs(r);
    var a = range.start;
    while (a < range.end) : (a += 1) try copyAttr(doc, gpa, from, a);
    const vb = from.verbatimTexts(r);
    for (0..vb.len()) |i| try pushVerbatim(doc, gpa, vb.get(i));
    assert(doc.attrs(new).len() == range.len());
    assert(document.recordEq(doc, new, from, r));
    return new;
}

/// Appends record `r` of `from`'s fields to the current record.
pub fn copyFields(
    doc: *Document,
    gpa: Allocator,
    from: *const Document,
    r: u32,
) Allocator.Error!void {
    assert(r < from.recordCount());
    const before = doc.fields.items.len;
    const fs = from.fieldTexts(r);
    for (0..fs.len()) |i| try pushField(doc, gpa, fs.get(i));
    assert(doc.fields.items.len - before == fs.len());
}

/// Appends attribute `a` of `from` (key and values) to the current record.
pub fn copyAttr(
    doc: *Document,
    gpa: Allocator,
    from: *const Document,
    a: u32,
) Allocator.Error!void {
    const k = try intern(doc, gpa, from.attrKey(a));
    const new = try pushAttrStr(doc, gpa, k, 0);
    const vs = from.attrValues(a);
    for (0..vs.len()) |i| try pushValue(doc, gpa, vs.get(i));
    assert(doc.attrValues(new).len() == vs.len());
    assert(std.mem.eql(u8, doc.attrKey(new), from.attrKey(a)));
}

/// Appends record `r` of `from`'s comments to the current record.
pub fn copyComments(
    doc: *Document,
    gpa: Allocator,
    from: *const Document,
    r: u32,
) Allocator.Error!void {
    assert(r < from.recordCount());
    const before = doc.comments.items.len;
    const cs = from.commentTexts(r);
    for (0..cs.len()) |i| {
        const s = try intern(doc, gpa, cs.get(i));
        try pushCommentStr(doc, gpa, s);
    }
    assert(doc.comments.items.len - before == cs.len());
}

/// Reserves the columns for a file of `bytes` bytes from the measured shape of cell files
/// (a record per ~40 bytes, a value per ~10), so lexing a large file grows nothing.
// tidy: allow-fn(allocation-in-loop) one reservation per column, not a loop over rows
pub fn reserveFor(doc: *Document, gpa: Allocator, bytes: usize) Allocator.Error!void {
    assert(bytes <= 1 << 30);
    assert(doc.fields.items.len == 0);
    const records = bytes / 40;
    const attrs = bytes / 24;
    inline for (.{
        &doc.record_lines,          &doc.record_field_start,   &doc.record_attr_start,
        &doc.record_verbatim_start, &doc.record_comment_start,
    }) |c| try c.ensureTotalCapacity(gpa, records);
    try doc.record_kinds.ensureTotalCapacity(gpa, records);
    try doc.attr_line.ensureTotalCapacity(gpa, attrs);
    try doc.attr_value_start.ensureTotalCapacity(gpa, attrs);
    try doc.attr_key.ensureTotalCapacity(gpa, attrs);
    try doc.fields.ensureTotalCapacity(gpa, bytes / 10);
    try doc.attr_values.ensureTotalCapacity(gpa, bytes / 16);
}

/// Copies `value` into the arena; returns its span. `value` must not point into the arena.
pub fn intern(doc: *Document, gpa: Allocator, value: []const u8) Allocator.Error!Str {
    assert(value.len < document.ARENA);
    const off = doc.arena.items.len;
    try doc.arena.appendSlice(gpa, value);
    const s = Str.arenaTail(doc.arena.items, off);
    assert(s.len == value.len);
    return s;
}

/// Appends the shortest decimal for `milli` to `arena`; returns its span.
pub fn pushCoord(gpa: Allocator, arena: *std.ArrayList(u8), milli: i32) Allocator.Error!Str {
    assert(arena.items.len < document.ARENA);
    const off = arena.items.len;
    try scalar.appendCoord(gpa, milli, arena);
    assert(arena.items.len > off);
    return Str.arenaTail(arena.items, off);
}

/// Appends a field span and its milli-units to the current record.
pub fn pushFieldStr(doc: *Document, gpa: Allocator, s: Str, milli: i32) Allocator.Error!void {
    assert(doc.record_kinds.items.len > 0);
    assert(doc.fields.items.len < NONE - 1);
    // The header is `<version> <kind>`: begin a record before pushing fields.
    assert(doc.record_kinds.items.len > 1 or doc.fields.items.len < 2);
    assert(doc.field_milli.items.len == doc.fields.items.len);
    try doc.fields.ensureUnusedCapacity(gpa, 1);
    try doc.field_milli.ensureUnusedCapacity(gpa, 1);
    doc.fields.appendAssumeCapacity(s);
    doc.field_milli.appendAssumeCapacity(milli);
}

/// Appends an attribute row with key `key` from source line `line` (0: built).
pub fn pushAttrStr(doc: *Document, gpa: Allocator, key: Str, line: u32) Allocator.Error!u32 {
    assert(doc.record_kinds.items.len > 0);
    const a = doc.attr_key.items.len;
    assert(a < NONE - 1);
    try doc.attr_key.ensureUnusedCapacity(gpa, 1);
    try doc.attr_line.ensureUnusedCapacity(gpa, 1);
    try doc.attr_value_start.ensureUnusedCapacity(gpa, 1);
    doc.attr_key.appendAssumeCapacity(key);
    doc.attr_line.appendAssumeCapacity(line);
    doc.attr_value_start.appendAssumeCapacity(@intCast(doc.attr_values.items.len));
    doc.assertColumns();
    return @intCast(a);
}

/// Appends a value span and its milli-units to the last attribute of the current record.
fn pushValueStr(doc: *Document, gpa: Allocator, s: Str, milli: i32) Allocator.Error!void {
    const starts = doc.record_attr_start.items;
    assert(starts.len > 0);
    assert(doc.attr_key.items.len > starts[starts.len - 1]);
    assert(doc.value_milli.items.len == doc.attr_values.items.len);
    try doc.attr_values.ensureUnusedCapacity(gpa, 1);
    try doc.value_milli.ensureUnusedCapacity(gpa, 1);
    doc.attr_values.appendAssumeCapacity(s);
    doc.value_milli.appendAssumeCapacity(milli);
}

/// Appends a verbatim line span to the current record.
pub fn pushVerbatimStr(doc: *Document, gpa: Allocator, s: Str) Allocator.Error!void {
    assert(doc.record_kinds.items.len > 0);
    assert(doc.verbatim.items.len < NONE - 1);
    try doc.verbatim.append(gpa, s);
}

/// Appends a comment span to the current record, which is not the header.
fn pushCommentStr(doc: *Document, gpa: Allocator, s: Str) Allocator.Error!void {
    const kinds = doc.record_kinds.items;
    assert(kinds.len > 0);
    assert(kinds[kinds.len - 1] != .header);
    assert(doc.comments.items.len < NONE - 1);
    try doc.comments.append(gpa, s);
}

fn assertComment(value: []const u8) void {
    assert(std.mem.indexOfAny(u8, value, "\r\n") == null);
    assert(value.len == 0 or (value[value.len - 1] != ' ' and value[value.len - 1] != '\t'));
}
