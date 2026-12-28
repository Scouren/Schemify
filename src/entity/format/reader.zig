//! Reader: bytes -> `Document` or every error in them. Spine: size/BOM/UTF-8 gate -> `lex`
//! (E027/E028) -> `checkRecords` (ranks, shapes, attributes; coordinates rewritten to their
//! shortest decimal, wire endpoints ordered) -> `checkKeys` (ids, names) -> `checkKindRules`. Owns
//! nothing. Failure is `error.Invalid` with 1-64 diagnostics, sorted by (line, col, code), in the
//! caller's list; allocation failure is `OutOfMemory`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../text/text.zig");
const diag = @import("diag.zig");
const document = @import("document.zig");
const builder = @import("builder.zig");
const id = @import("id.zig");
const lex = @import("lex.zig");
const scalar = @import("scalar.zig");
const schema = @import("schema.zig");

const Diagnostic = diag.Diagnostic;
const Document = document.Document;
const Str = document.Str;
const NONE = document.NONE;
const RecordKind = schema.RecordKind;
const DIAGNOSTICS_MAX = lex.DIAGNOSTICS_MAX;

/// Why a parse failed: the diagnostics are in the caller's list.
pub const Error = error{ Invalid, OutOfMemory };

/// Largest file the reader accepts (`E021`).
pub const MAX_FILE_BYTES = 1 << 30;

/// Parses a whole file into a canonical `Document` that borrows `src` (keep it alive).
/// CRLF and a missing final newline are accepted; duplicate ids are `W001` warnings on the
/// document. On `error.Invalid`, `diags` (empty on entry) holds the errors.
pub fn parse(gpa: Allocator, src: []const u8, diags: *std.ArrayList(Diagnostic)) Error!Document {
    assert(diags.items.len == 0);
    assert(src.len < std.math.maxInt(usize));
    return parseWith(gpa, src, MAX_FILE_BYTES, schema.RANK_MAX, diags);
}

/// Parses the header and every record of rank <= `max_rank` (asserted <= 6), stopping at
/// the first record of a higher rank; costs the size of the prefix. Comments just before
/// the cut become end-of-file comments; kind rules are skipped when `max_rank` is 0.
pub fn parsePrefix(
    gpa: Allocator,
    src: []const u8,
    max_rank: u8,
    diags: *std.ArrayList(Diagnostic),
) Error!Document {
    assert(max_rank <= schema.RANK_MAX);
    const cut = prefixLen(src, max_rank);
    assert(cut <= src.len);
    const doc = try parseWith(gpa, src[0..cut], MAX_FILE_BYTES, max_rank, diags);
    for (doc.record_kinds.items[1..]) |k| assert(k == .unknown or k.rank() <= max_rank);
    return doc;
}

/// Spec kind rules (`E025`), appended to `diags`: `.shprim` has >= 1 pin and >= 1 impl, none
/// schematic; `.shcomp` has exactly one schematic impl; more than one impl needs a `default` header
/// attribute.
pub fn checkKindRules(
    gpa: Allocator,
    doc: *const Document,
    diags: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    assert(doc.recordKind(0) == .header);
    const before = diags.items.len;
    var pins: u32 = 0;
    var impls: u32 = 0;
    var schematic: u32 = 0;
    for (doc.record_kinds.items, 0..) |k, r| {
        if (k == .pin) pins += 1;
        if (k == .impl) {
            impls += 1;
            const f1 = doc.field(@intCast(r), 1) orelse "";
            schematic += @intFromBool(std.mem.eql(u8, f1, "schematic"));
        }
    }
    const detail: ?[]const u8 = switch (doc.kind) {
        .shprim => if (pins == 0)
            ".shprim needs at least one pin"
        else if (impls == 0)
            ".shprim needs at least one impl"
        else if (schematic > 0)
            ".shprim cannot have a schematic impl"
        else
            null,
        .shcomp => if (schematic != 1) ".shcomp needs exactly one schematic impl" else null,
        else => null,
    };
    if (detail) |d| try diags.append(gpa, kindRule(d));
    const cell = doc.kind == .shprim or doc.kind == .shcomp;
    if (cell and impls > 1 and doc.findAttr(0, "default") == null) {
        try diags.append(gpa, kindRule("more than one impl needs a `default` header attribute"));
    }
    assert(schematic <= impls);
    if (!cell) assert(diags.items.len == before);
}

fn kindRule(detail: []const u8) Diagnostic {
    assert(detail.len > 0);
    assert(detail[0] == '.' or detail[0] == 'm');
    return .{ .code = .E025, .line = 1, .col = 1, .record = 0, .detail = detail };
}

/// Parses `src` (at most `limit` bytes) keeping records of rank <= `max_rank`.
fn parseWith(
    gpa: Allocator,
    src: []const u8,
    limit: usize,
    max_rank: u8,
    diags: *std.ArrayList(Diagnostic),
) Error!Document {
    assert(limit <= MAX_FILE_BYTES);
    assert(max_rank <= schema.RANK_MAX);
    assert(diags.items.len == 0);
    if (gate(src, limit)) |d| {
        try diags.append(gpa, d);
        return error.Invalid;
    }
    var doc = switch (try lex.lex(gpa, src, diags)) {
        .doc => |d| d,
        .header => |d| {
            try diags.append(gpa, d);
            return error.Invalid;
        },
    };
    errdefer doc.deinit(gpa);
    if (diags.items.len < DIAGNOSTICS_MAX) {
        try checkRecords(gpa, &doc, diags);
        try checkKeys(gpa, &doc, diags);
        if (max_rank >= 1) try checkKindRules(gpa, &doc, diags);
    }
    if (diags.items.len == 0) {
        for (doc.warnings.items) |w| assert(w.code.isWarning());
        return doc;
    }
    sortDiagnostics(diags.items);
    diags.shrinkRetainingCapacity(@min(diags.items.len, DIAGNOSTICS_MAX));
    for (diags.items) |d| assert(!d.code.isWarning());
    return error.Invalid;
}

/// Returns the byte offset of the first line starting a known record of rank > `max_rank`.
fn prefixLen(src: []const u8, max_rank: u8) usize {
    const header_end = std.mem.indexOfScalar(u8, src, '\n') orelse return src.len;
    const header = src[0..header_end];
    if (text.utf8.validUpTo(header) != null) return src.len;
    var tokens = std.mem.tokenizeAny(u8, header, " \t\n\r\x0c");
    _ = tokens.next();
    _ = tokens.next();
    const kind_word = tokens.next() orelse return src.len;
    const kind = schema.FileKind.parse(kind_word) catch return src.len;
    var pos = header_end + 1;
    while (pos < src.len) {
        const end = std.mem.indexOfScalarPos(u8, src, pos, '\n') orelse src.len;
        const line = src[pos..end];
        if (line.len > 0 and std.ascii.isAlphabetic(line[0])) {
            var w: usize = 0;
            while (w < line.len and document.isWordByte(line[w])) w += 1;
            if (kind.lookup(line[0..w])) |k| {
                if (k.rank() > max_rank) return pos;
            }
        }
        assert(end + 1 > pos);
        pos = end + 1;
    }
    assert(pos >= src.len);
    return src.len;
}

/// The file gate: size (`E021`), BOM and UTF-8 (`E028`); null when the bytes pass.
fn gate(src: []const u8, limit: usize) ?Diagnostic {
    assert(limit <= MAX_FILE_BYTES);
    const mk = struct {
        fn f(code: diag.Code, line: u32, col: u32, detail: []const u8) Diagnostic {
            return .{
                .code = code,
                .line = line,
                .col = col,
                .record = diag.NO_RECORD,
                .detail = detail,
            };
        }
    }.f;
    if (src.len > limit) return mk(.E021, 1, 1, "file exceeds 2^30 bytes");
    if (std.mem.startsWith(u8, src, "\xef\xbb\xbf")) return mk(
        .E028,
        1,
        1,
        "byte order mark is not allowed",
    );
    const bad = text.utf8.validUpTo(src) orelse return null;
    assert(bad < src.len);
    const line = 1 + std.mem.count(u8, src[0..bad], "\n");
    const line_start = if (std.mem.lastIndexOfScalar(u8, src[0..bad], '\n')) |i| i + 1 else 0;
    return mk(.E028, @intCast(line), @intCast(bad - line_start + 1), "invalid UTF-8");
}

/// The first offending value of a `checkShape` call.
const ShapeError = struct {
    /// Index of the value within its list; `NONE` for an arity error.
    value: u32,
    code: diag.Code,
    detail: []const u8,
};

/// Per-pass scratch of `checkRecords`: each slot's coordinate of the last shape checked.
const Coords = struct {
    buf: [9]?i32 = undefined,
    len: usize = 0,

    fn wire(c: *const Coords) ?[4]i32 {
        assert(c.len < 1 << 30);
        if (c.len != 5) return null;
        var out: [4]i32 = undefined;
        for (&out, c.buf[1..5]) |*o, v| o.* = v orelse return null;
        return out;
    }
};

// tidy: allow-fn(allocation-in-loop) diagnostics are rare and few; amortized growth
fn checkRecords(
    gpa: Allocator,
    doc: *Document,
    diags: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    assert(doc.recordKind(0) == .header);
    const before = diags.items.len;
    var rank_max: u8 = 0;
    try doc.field_milli.resize(gpa, doc.fields.items.len);
    @memset(doc.field_milli.items, 0);
    try doc.value_milli.resize(gpa, doc.attr_values.items.len);
    @memset(doc.value_milli.items, 0);
    for (0..doc.recordCount()) |ri| {
        const r: u32 = @intCast(ri);
        const kind = doc.recordKind(r);
        if (kind == .unknown) continue;
        if (kind != .header) {
            const rank = kind.schema().rank;
            if (rank < rank_max) {
                try diags.append(
                    gpa,
                    at(doc, r, .E023, 1, "record of a lower rank after a higher-rank record"),
                );
            }
            rank_max = @max(rank_max, rank);
            try checkFields(gpa, doc, r, diags);
        }
        try checkAttrs(gpa, doc, r, diags);
        // Last: diagnostics with equal (line, col, code) keep this order.
        if (kind == .shape) if (doc.field(r, 1)) |form| {
            const n = doc.fieldSpans(r).len -| 2;
            if (schema.shapeArity(form, n) == false) {
                try diags.append(
                    gpa,
                    at(doc, r, .E029, 1, "wrong number of values for this shape form"),
                );
            }
        };
    }
    for (diags.items[before..]) |d| assert(d.record != diag.NO_RECORD);
    assert(doc.field_milli.items.len == doc.fields.items.len);
    assert(doc.value_milli.items.len == doc.attr_values.items.len);
}

fn at(doc: *const Document, r: u32, code: diag.Code, col: u32, detail: []const u8) Diagnostic {
    assert(r < doc.recordCount());
    assert(detail.len > 0);
    return .{ .code = code, .line = doc.recordLine(r), .col = col, .record = r, .detail = detail };
}

/// Checks record `r`'s fields and normalizes a wire's endpoints.
// tidy: allow-fn(allocation-in-loop) diagnostics are rare and few; amortized growth
fn checkFields(
    gpa: Allocator,
    doc: *Document,
    r: u32,
    diags: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    const kind = doc.recordKind(r);
    const sch = kind.schema();
    assert(kind != .header);
    const f = doc.fieldRange(r);
    var coords: Coords = .{};
    if (try checkShape(gpa, doc, sch.fields, .fields, f, &coords)) |e| {
        const col = if (e.value == NONE) 1 else column(doc, doc.fields.items[f.start + e.value]);
        try diags.append(gpa, at(doc, r, e.code, col, e.detail));
    }
    // Spec: a wire has length, and is written `(x1, y1) < (x2, y2)`.
    if (kind == .wire) if (coords.wire()) |c| {
        if (c[0] == c[2] and c[1] == c[3]) {
            try diags.append(gpa, at(doc, r, .E026, 1, "wire endpoints are equal"));
        } else if (c[2] < c[0] or (c[2] == c[0] and c[3] < c[1])) {
            for ([_][2]usize{ .{ 1, 3 }, .{ 2, 4 } }) |p| {
                std.mem.swap(
                    Str,
                    &doc.fields.items[f.start + p[0]],
                    &doc.fields.items[f.start + p[1]],
                );
                std.mem.swap(
                    i32,
                    &doc.field_milli.items[f.start + p[0]],
                    &doc.field_milli.items[f.start + p[1]],
                );
            }
            assert(!doc.wireReversed(r));
        }
    };
}

/// Checks record `r`'s verbatim lines and attribute lines, then its required attributes.
// tidy: allow-fn(allocation-in-loop) diagnostics are rare and few; amortized growth
fn checkAttrs(
    gpa: Allocator,
    doc: *Document,
    r: u32,
    diags: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    assert(doc.recordCount() >= 1);
    assert(r < doc.recordCount());
    const sch = doc.recordKind(r).schema();
    if (doc.verbatimTexts(r).len() > 0 and !sch.verbatim) {
        try diags.append(gpa, at(doc, r, .E029, 1, "this record kind takes no `|` verbatim lines"));
    }
    var seen: u32 = 0; // bit i: sch.attrs[i] already present
    const range = doc.attrs(r);
    var a = range.start;
    while (a < range.end) : (a += 1) {
        const hit = sch.attr(doc.attrKey(a)) orelse continue;
        const bit = @as(u32, 1) << hit.index;
        const key = doc.attr_key.items[a];
        if (seen & bit != 0 and !hit.schema.repeat) {
            var d = at(doc, r, .E024, column(doc, key), "attribute given twice");
            d.line = doc.attrLine(a);
            try diags.append(gpa, d);
        }
        seen |= bit;
        const v = doc.valueRange(a);
        var coords: Coords = .{};
        if (try checkShape(gpa, doc, hit.schema.shape, .values, v, &coords)) |e| {
            const span = if (e.value == NONE) key else doc.attr_values.items[v.start + e.value];
            var d = at(doc, r, e.code, column(doc, span), e.detail);
            d.line = doc.attrLine(a);
            try diags.append(gpa, d);
        }
    }
    for (sch.attrs, 0..) |attr, i| {
        if (attr.required and seen & (@as(u32, 1) << @intCast(i)) == 0) {
            try diags.append(gpa, at(doc, r, .E029, 1, "missing required attribute"));
        }
    }
}

const Pool = enum { fields, values };

/// Checks one value list against a shape and makes its coordinates canonical: a value that
/// is not its shortest decimal is re-formatted into the arena and its span replaced. Fills
/// the pool's milli column and `coords` per slot; every value is visited even after an
/// error. Returns the first offending value.
fn checkShape(
    gpa: Allocator,
    doc: *Document,
    shape: schema.Shape,
    pool: Pool,
    range: document.CsrRange,
    coords: *Coords,
) Allocator.Error!?ShapeError {
    assert(range.start <= range.end);
    const all_spans = if (pool == .fields) doc.fields.items else doc.attr_values.items;
    const all_milli = if (pool == .fields) doc.field_milli.items else doc.value_milli.items;
    const spans = all_spans[range.start..range.end];
    const milli = all_milli[range.start..range.end];
    assert(spans.len == milli.len);
    coords.len = 0;
    if (shape.checkArity(spans.len)) |detail| return .{
        .value = NONE,
        .code = .E029,
        .detail = detail,
    };
    var first: ?ShapeError = null;
    for (spans, milli, 0..) |*s, *m, i| {
        const ty = shape.ty(i) orelse unreachable; // arity checked above
        const value = doc.text(s.*);
        var coord: ?i32 = null;
        switch (ty.check(value)) {
            .ok => {},
            .coord => |c| {
                if (!scalar.isShortestCoord(value)) s.* = try builder.pushCoord(gpa, &doc.arena, c);
                coord = c;
            },
            .bad => |b| {
                if (first == null) first = .{
                    .value = @intCast(i),
                    .code = b.code,
                    .detail = b.detail,
                };
            },
        }
        m.* = coord orelse 0;
        if (i < coords.buf.len) coords.buf[i] = coord;
    }
    coords.len = spans.len;
    return first;
}

/// Returns the 1-based column of a source span, or 0 for arena (unescaped) text.
fn column(doc: *const Document, s: Str) u32 {
    const off = s.srcOffset() orelse return 0;
    assert(off <= doc.src.len);
    const line_start = if (std.mem.lastIndexOfScalar(u8, doc.src[0..off], '\n')) |i| i + 1 else 0;
    assert(line_start <= off);
    return @intCast(off - line_start + 1);
}

fn diagLess(_: void, a: Diagnostic, b: Diagnostic) bool {
    assert(a.detail.len > 0);
    assert(b.detail.len > 0);
    if (a.line != b.line) return a.line < b.line;
    if (a.col != b.col) return a.col < b.col;
    return @backingInt(a.code) < @backingInt(b.code);
}

/// Sorts diagnostics by (line, col, code), stably.
fn sortDiagnostics(diags: []Diagnostic) void {
    assert(diags.len < std.math.maxInt(u32));
    std.mem.sort(Diagnostic, diags, {}, diagLess);
    for (1..@max(diags.len, 1)) |i| assert(!diagLess({}, diags[i], diags[i - 1]));
}

const IdRow = id.IdRow;
const NameRow = struct { name: document.Key, record: u32, kind: RecordKind };

fn nameLess(_: void, a: NameRow, b: NameRow) bool {
    assert(a.kind != .unknown);
    assert(b.kind != .unknown);
    if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
    return switch (a.name.order(b.name)) {
        .lt => true,
        .gt => false,
        .eq => a.record < b.record,
    };
}

/// Reports duplicate ids (`W001`, into the document's warnings) and duplicate names within
/// a kind (`E024`). Two sorts, O(n log n) in records.
// tidy: allow-fn(allocation-in-loop) diagnostics are rare and few; amortized growth
fn checkKeys(
    gpa: Allocator,
    doc: *Document,
    diags: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    assert(doc.warnings.items.len == 0);
    var ids: std.ArrayList(IdRow) = .empty;
    defer ids.deinit(gpa);
    var names: std.ArrayList(NameRow) = .empty;
    defer names.deinit(gpa);
    const n = doc.recordCount();
    try ids.ensureTotalCapacity(gpa, n);
    try names.ensureTotalCapacity(gpa, n);
    for (doc.record_kinds.items, 0..) |kind, ri| {
        const r: u32 = @intCast(ri);
        if (kind == .unknown) continue;
        switch (kind.keyRule()) {
            .id => if (id.idSortKey(doc.field(r, 0) orelse "")) |key| {
                ids.appendAssumeCapacity(.{ .key = key, .record = r });
            },
            .name, .type_name => names.appendAssumeCapacity(.{
                .kind = kind,
                .name = doc.recordKey(r),
                .record = r,
            }),
            else => {},
        }
    }
    std.mem.sortUnstable(IdRow, ids.items, {}, id.idRowLess);
    std.mem.sortUnstable(NameRow, names.items, {}, nameLess);
    for (1..@max(ids.items.len, 1)) |i| {
        const later = ids.items[i];
        if (ids.items[i - 1].key != later.key) continue;
        try doc.warnings.append(gpa, .{
            .code = .W001,
            .line = doc.recordLine(later.record),
            .col = 1,
            .record = later.record,
            .detail = "id already used earlier in the file",
        });
    }
    for (1..@max(names.items.len, 1)) |i| {
        const e = names.items[i - 1];
        const l = names.items[i];
        if (e.kind != l.kind or !std.mem.eql(
            u8,
            e.name.k0,
            l.name.k0,
        ) or !std.mem.eql(u8, e.name.k1, l.name.k1)) continue;
        try diags.append(gpa, at(doc, l.record, .E024, 1, "name already used by this record kind"));
    }
    sortDiagnostics(doc.warnings.items);
    assert(doc.warnings.items.len < @max(ids.items.len, 1));
}

test "size cap is E021" {
    const gpa = std.testing.allocator;
    const t = "schemify 1 config\nset grid 10\n";
    var diags: std.ArrayList(Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var doc = try parseWith(gpa, t, t.len, schema.RANK_MAX, &diags);
    doc.deinit(gpa);
    try std.testing.expectError(
        error.Invalid,
        parseWith(gpa, t, t.len - 1, schema.RANK_MAX, &diags),
    );
    try std.testing.expectEqual(diag.Code.E021, diags.items[0].code);
}

test "prefix stops at the first higher rank record" {
    const gpa = std.testing.allocator;
    const t = "schemify 1 shcomp\npin A in 0 0\nimpl sch schematic\n# graphics\n" ++
        "line 0 0 1 1\ninst 0abc ./x\n  at 0 0 R0\n  name X1\n";
    try std.testing.expectEqualStrings("line", t[prefixLen(t, 1)..][0..4]);
    var diags: std.ArrayList(Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var doc = try parsePrefix(gpa, t, 1, &diags);
    defer doc.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 3), doc.recordCount());
    try std.testing.expectEqual(@as(usize, 1), doc.eofComments().len());
    try std.testing.expectEqualStrings(" graphics", doc.eofComments().get(0));
    var full = try parsePrefix(gpa, t, 6, &diags);
    defer full.deinit(gpa);
    var whole = try parse(gpa, t, &diags);
    defer whole.deinit(gpa);
    try std.testing.expect(document.eql(&full, &whole));
}

test "a zero-length wire is E026" {
    const gpa = std.testing.allocator;
    var diags: std.ArrayList(Diagnostic) = .empty;
    defer diags.deinit(gpa);
    try std.testing.expectError(
        error.Invalid,
        parse(gpa, "schemify 1 shbench\nwire 0abc 0 0 0 0\n", &diags),
    );
    try std.testing.expect(diag.has(diags.items, .E026));
}
