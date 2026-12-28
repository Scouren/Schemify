//! One record as text (`RecordBuf`) -> validated against the format schema (`checkRecord`). Format
//! (kinds, attributes, shapes) (codes); edits
//!
//! `RecordBuf` is the payload of `insert`/`put` ops, the before-image an undo entry
//! restores and what `Document.record` returns. It owns nothing: every slice lives in the
//! arena of whoever built it (an undo entry, a stage, a caller's scratch), so a record is
//! freed with its arena. Cold data, never on the load/save path. Coordinates are text here.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const code_mod = @import("code.zig");
const Code = code_mod.Code;
const RecordKind = format.RecordKind;
const FileKind = format.FileKind;

/// One attribute line: key plus values.
pub const Attr = struct {
    key: []const u8,
    values: [][]const u8,
};

/// A record in the format's model: kind, positional fields, attribute lines in order,
/// verbatim lines and attached comments (text after `#`).
pub const RecordBuf = struct {
    /// `.header` only as the payload of a header `put`; never `.unknown`.
    kind: RecordKind,
    fields: [][]const u8 = &.{},
    attrs: []Attr = &.{},
    verbatim: [][]const u8 = &.{},
    comments: [][]const u8 = &.{},

    /// Creates an empty record of `kind`.
    pub fn init(kind: RecordKind) RecordBuf {
        assert(kind != .unknown);
        const r: RecordBuf = .{ .kind = kind };
        assert(r.fields.len == 0);
        return r;
    }

    /// Returns a copy with `text` appended as a field (texts copied into `arena`).
    pub fn field(r: RecordBuf, arena: Allocator, text: []const u8) Allocator.Error!RecordBuf {
        assert(r.kind != .unknown);
        var out = r;
        out.fields = try appendText(arena, r.fields, text);
        assert(out.fields.len == r.fields.len + 1);
        return out;
    }

    /// Returns a copy with an attribute line appended.
    pub fn attr(
        r: RecordBuf,
        arena: Allocator,
        key: []const u8,
        values: []const []const u8,
    ) Allocator.Error!RecordBuf {
        assert(r.kind != .unknown);
        var out = r;
        const vals = try arena.alloc([]const u8, values.len);
        for (vals, values) |*d, v| d.* = try arena.dupe(u8, v);
        const list = try arena.alloc(Attr, r.attrs.len + 1);
        @memcpy(list[0..r.attrs.len], r.attrs);
        list[r.attrs.len] = .{ .key = try arena.dupe(u8, key), .values = vals };
        out.attrs = list;
        assert(out.attrs.len == r.attrs.len + 1);
        return out;
    }

    /// Returns a copy with a verbatim line appended.
    pub fn verbatimLine(
        r: RecordBuf,
        arena: Allocator,
        line: []const u8,
    ) Allocator.Error!RecordBuf {
        assert(r.kind != .unknown);
        var out = r;
        out.verbatim = try appendText(arena, r.verbatim, line);
        assert(out.verbatim.len == r.verbatim.len + 1);
        return out;
    }

    /// Returns a copy with a comment appended.
    pub fn comment(r: RecordBuf, arena: Allocator, line: []const u8) Allocator.Error!RecordBuf {
        assert(r.kind != .unknown);
        var out = r;
        out.comments = try appendText(arena, r.comments, line);
        assert(out.comments.len == r.comments.len + 1);
        return out;
    }

    /// Returns the first attribute line with `key`.
    pub fn findAttr(r: *const RecordBuf, key: []const u8) ?*const Attr {
        assert(key.len < 1 << 30);
        for (r.attrs) |*a| if (std.mem.eql(u8, a.key, key)) return a;
        return null;
    }

    /// Returns a deep copy in `arena` (the outer slices are fresh, so the copy may be edited).
    pub fn clone(r: *const RecordBuf, arena: Allocator) Allocator.Error!RecordBuf {
        assert(r.kind != .unknown);
        var out: RecordBuf = .{ .kind = r.kind };
        out.fields = try dupeTexts(arena, r.fields);
        out.attrs = try arena.alloc(Attr, r.attrs.len);
        for (out.attrs, r.attrs) |*d, a| {
            d.* = .{ .key = try arena.dupe(u8, a.key), .values = try dupeTexts(arena, a.values) };
        }
        out.verbatim = try dupeTexts(arena, r.verbatim);
        out.comments = try dupeTexts(arena, r.comments);
        assert(out.eql(r));
        return out;
    }

    /// Returns whether both records hold the same kind and texts.
    pub fn eql(a: *const RecordBuf, b: *const RecordBuf) bool {
        assert(a.kind != .unknown);
        if (a.kind != b.kind) return false;
        if (!textsEql(a.fields, b.fields)) return false;
        if (!textsEql(a.verbatim, b.verbatim)) return false;
        if (!textsEql(a.comments, b.comments)) return false;
        if (a.attrs.len != b.attrs.len) return false;
        for (a.attrs, b.attrs) |x, y| {
            if (!std.mem.eql(u8, x.key, y.key)) return false;
            if (!textsEql(x.values, y.values)) return false;
        }
        assert(a.fields.len == b.fields.len);
        return true;
    }

    /// Copies record `r` of a parsed or built format document into `arena`. Asserts it
    /// is not an unknown record (a newer format's word has no kind to edit as).
    pub fn fromFormat(
        arena: Allocator,
        doc: *const format.Document,
        r: u32,
    ) Allocator.Error!RecordBuf {
        const kind = doc.recordKind(r);
        assert(kind != .unknown);
        var out = try fromFormatParts(arena, doc, r, kind);
        out.fields = try textsOf(arena, doc.fieldTexts(r));
        assert(out.fields.len == doc.fieldTexts(r).len());
        return out;
    }

    /// Copies the attribute, verbatim and comment lines of record `r` (any kind, op text
    /// included) as a record of `kind` with no fields.
    pub fn fromFormatParts(
        arena: Allocator,
        doc: *const format.Document,
        r: u32,
        kind: RecordKind,
    ) Allocator.Error!RecordBuf {
        assert(kind != .unknown);
        assert(r < doc.recordCount());
        var out: RecordBuf = .{ .kind = kind };
        const range = doc.attrs(r);
        out.attrs = try arena.alloc(Attr, range.len());
        for (out.attrs, range.start..) |*d, a| {
            const ai: u32 = @intCast(a);
            d.* = .{
                .key = try arena.dupe(u8, doc.attrKey(ai)),
                .values = try textsOf(arena, doc.attrValues(ai)),
            };
        }
        out.verbatim = try textsOf(arena, doc.verbatimTexts(r));
        out.comments = try textsOf(arena, doc.commentTexts(r));
        assert(out.attrs.len == range.len());
        return out;
    }
};

/// Attribute keys of an instance that are not parameter overrides.
pub const INST_RESERVED = [_][]const u8{ "at", "name", "inherit", "ignore", "cached" };

/// Why `checkRecord` refused a record: the code and rule a file with it would report.
const RecordError = struct {
    code: Code,
    detail: []const u8,
};

/// Validates `rec` as a record of a `file` document; null when it passes. Zero-length wires are
/// checked at the end of a transaction, not here.
pub fn checkRecord(rec: *const RecordBuf, file: FileKind) ?RecordError {
    const schema = rec.kind.schema();
    if (rec.kind == .header) {
        if (rec.verbatim.len != 0 or rec.comments.len != 0) {
            return bad(.E029, "the header carries no verbatim lines or comments");
        }
    } else {
        if (rec.kind == .unknown or !kindAllowed(file, rec.kind)) {
            return bad(.E027, "record kind not allowed in this file kind");
        }
        if (checkShape(schema.fields, rec.fields)) |e| return e;
    }
    if (checkAttrs(rec, schema)) |e| return e;
    if (rec.verbatim.len != 0 and !schema.verbatim) {
        return bad(.E029, "this record kind takes no verbatim lines");
    }
    if (rec.kind == .shape) assert(rec.fields.len >= 2); // the shape arity was checked above
    if (rec.kind == .shape and format.shapeArity(rec.fields[1], rec.fields.len - 2) != true) {
        return bad(.E029, "wrong number of values for this shape form");
    }
    for (rec.verbatim) |l| {
        if (hasBreak(l)) return bad(.E028, "verbatim line contains a line break");
    }
    for (rec.comments) |c| {
        const trailing = c.len > 0 and (c[c.len - 1] == ' ' or c[c.len - 1] == '\t');
        if (hasBreak(c) or trailing) {
            return bad(.E028, "comment contains a line break or trailing whitespace");
        }
    }
    assert(rec.kind == .header or kindAllowed(file, rec.kind));
    return null;
}

/// Returns whether `file` documents hold records of `kind`.
fn kindAllowed(file: FileKind, kind: RecordKind) bool {
    assert(kind != .header);
    for (file.records()) |k| if (k == kind) return true;
    return false;
}

fn checkAttrs(rec: *const RecordBuf, schema: *const format.RecordSchema) ?RecordError {
    assert(schema.attrs.len <= 32);
    var seen: u32 = 0;
    for (rec.attrs, 0..) |a, i| {
        if (!format.isWord(a.key)) return bad(.E028, "attribute key is not a word");
        if (schema.attr(a.key)) |hit| {
            const bit = @as(u32, 1) << hit.index;
            if (seen & bit != 0 and !hit.schema.repeat) return bad(.E024, "attribute given twice");
            seen |= bit;
            if (checkShape(hit.schema.shape, a.values)) |e| return e;
        } else if (schema.open) {
            for (rec.attrs[0..i]) |b| {
                if (std.mem.eql(u8, a.key, b.key)) return bad(.E024, "attribute given twice");
            }
        }
    }
    for (schema.attrs, 0..) |a, k| {
        if (a.required and seen & (@as(u32, 1) << @intCast(k)) == 0) {
            return bad(.E029, "missing required attribute");
        }
    }
    assert(@popCount(seen) <= schema.attrs.len);
    return null;
}

/// Checks `values` against a schema shape: arity, then each value's form (format's own
/// checks, so an edit is refused with the code and detail a file would get).
fn checkShape(shape: format.Shape, values: []const []const u8) ?RecordError {
    if (shape.checkArity(values.len)) |detail| return bad(.E029, detail);
    assert(values.len < 1 << 30);
    for (values, 0..) |v, i| {
        const ty = shape.ty(i).?; // arity checked above
        switch (ty.check(v)) {
            .ok, .coord => {},
            .bad => |b| return bad(Code.fromFormat(b.code), b.detail),
        }
    }
    assert(shape.checkArity(values.len) == null);
    return null;
}

fn bad(c: Code, detail: []const u8) RecordError {
    assert(detail.len > 0);
    assert(!c.isWarning());
    return .{ .code = c, .detail = detail };
}

fn hasBreak(s: []const u8) bool {
    assert(s.len < 1 << 31);
    return std.mem.indexOfAny(u8, s, "\n\r") != null;
}

fn appendText(
    arena: Allocator,
    list: []const []const u8,
    text: []const u8,
) Allocator.Error![][]const u8 {
    assert(list.len < 1 << 30);
    const out = try arena.alloc([]const u8, list.len + 1);
    @memcpy(out[0..list.len], list);
    out[list.len] = try arena.dupe(u8, text);
    assert(out.len == list.len + 1);
    return out;
}

/// Returns fresh copies of `texts` in `arena`.
pub fn dupeTexts(arena: Allocator, texts: []const []const u8) Allocator.Error![][]const u8 {
    assert(texts.len < 1 << 30);
    const out = try arena.alloc([]const u8, texts.len);
    for (out, texts) |*d, t| d.* = try arena.dupe(u8, t);
    assert(out.len == texts.len);
    return out;
}

fn textsOf(arena: Allocator, texts: format.Texts) Allocator.Error![][]const u8 {
    assert(texts.len() < 1 << 30);
    const out = try arena.alloc([]const u8, texts.len());
    for (out, 0..) |*d, i| d.* = try arena.dupe(u8, texts.get(i));
    assert(out.len == texts.len());
    return out;
}

/// Returns whether both lists hold the same texts in order.
pub fn textsEql(a: []const []const u8, b: []const []const u8) bool {
    assert(a.len < 1 << 30);
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn testInst(ar: Allocator) !RecordBuf {
    var r = RecordBuf.init(.inst);
    r = try r.field(ar, "0gsrp0");
    r = try r.field(ar, "sky130:nfet_01v8");
    r = try r.attr(ar, "at", &.{ "0", "-12.5", "R0" });
    r = try r.attr(ar, "name", &.{"M1"});
    return r.attr(ar, "W", &.{"2"});
}

test "valid records pass" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    try std.testing.expectEqual(null, checkRecord(&try testInst(ar), .shcomp));
    var wire = RecordBuf.init(.wire);
    for ([_][]const u8{ "0d2k1m", "0", "0", "10", "0" }) |f| wire = try wire.field(ar, f);
    try std.testing.expectEqual(null, checkRecord(&wire, .shbench));
    const header = try RecordBuf.init(.header).attr(ar, "doc", &.{"x"});
    try std.testing.expectEqual(null, checkRecord(&header, .shcomp));
}

test "negative space reports the right code" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const T = struct {
        fn code(r: RecordBuf, f: FileKind) Code {
            return checkRecord(&r, f).?.code;
        }
    };
    var pin = RecordBuf.init(.pin);
    for ([_][]const u8{ "A", "in", "0", "0" }) |f| pin = try pin.field(ar, f);
    try std.testing.expectEqual(Code.E027, T.code(pin, .shbench));
    var r = try (try testInst(ar)).clone(ar);
    r.attrs = r.attrs[0..1]; // drop name (and W)
    try std.testing.expectEqual(Code.E029, T.code(r, .shcomp));
    try std.testing.expectEqual(
        Code.E024,
        T.code(try (try testInst(ar)).attr(ar, "W", &.{"3"}), .shcomp),
    );
    try std.testing.expectEqual(
        Code.E024,
        T.code(try (try testInst(ar)).attr(ar, "at", &.{ "1", "1", "R0" }), .shcomp),
    );
    r = try (try testInst(ar)).clone(ar);
    r.attrs[0].values[1] = "0.0005";
    try std.testing.expectEqual(Code.E022, T.code(r, .shcomp));
    r = try (try testInst(ar)).clone(ar);
    r.attrs[0].values[2] = "R45";
    try std.testing.expectEqual(Code.E029, T.code(r, .shcomp));
    r = try (try testInst(ar)).clone(ar);
    r.fields[0] = "BAD";
    try std.testing.expectEqual(Code.E029, T.code(r, .shcomp));
    try std.testing.expectEqual(
        Code.E028,
        T.code(try (try testInst(ar)).attr(ar, "2bad", &.{}), .shcomp),
    );
    try std.testing.expectEqual(
        Code.E029,
        T.code(try (try testInst(ar)).verbatimLine(ar, "x"), .shcomp),
    );
    try std.testing.expectEqual(
        Code.E028,
        T.code(try (try testInst(ar)).comment(ar, "trailing "), .shcomp),
    );
    const prose = try (try RecordBuf.init(.prose).field(ar, "0abc")).verbatimLine(ar, "a\nb");
    try std.testing.expectEqual(Code.E028, T.code(prose, .shcomp));
}

test "edits and files report the same value error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const cases = [_]struct { at: [3][]const u8, f: []const u8 }{
        .{ .at = .{ "0", "0.0005", "R0" }, .f = "0gsrp0" },
        .{ .at = .{ "0", "x", "R0" }, .f = "0gsrp0" },
        .{ .at = .{ "0", "0", "R45" }, .f = "0gsrp0" },
        .{ .at = .{ "0", "0", "R0" }, .f = "BAD" },
    };
    for (cases) |c| {
        var r = try (try testInst(ar)).clone(ar);
        r.fields[0] = c.f;
        for (r.attrs[0].values, c.at) |*d, v| d.* = v;
        const text = try std.fmt.allocPrint(
            ar,
            "schemify 1 shbench\n\ninst {s} sky130:nfet_01v8\n  at {s} {s} {s}\n  name M1\n",
            .{ c.f, c.at[0], c.at[1], c.at[2] },
        );
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        try std.testing.expectError(error.Invalid, format.parse(ar, text, &diags));
        const d = diags.items[0];
        const edit = checkRecord(&r, .shbench).?;
        try std.testing.expectEqual(Code.fromFormat(d.code), edit.code);
        try std.testing.expectEqualStrings(d.detail, edit.detail);
    }
}
