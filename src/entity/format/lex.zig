//! Lexical layer: source text -> document rows: the header record, then one record, attribute,
//! verbatim or comment row per line, with `E027`/`E028` findings. Shapes, ranks and keys are
//! checked afterwards by `reader.zig`. Owns nothing; fills the caller's document and diagnostics
//! (at most `DIAGNOSTICS_MAX` line errors). A header failure is the only diagnostic. Allocation
//! failure returns `error.OutOfMemory`. The only wide scan is the LF search (`indexOfScalar`,
//! vectorized by std).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../text/text.zig");
const diag = @import("diag.zig");
const document = @import("document.zig");
const builder = @import("builder.zig");
const schema = @import("schema.zig");

const Diagnostic = diag.Diagnostic;
const Document = document.Document;
const Str = document.Str;
const RecordKind = schema.RecordKind;

/// Errors collected before the reader stops looking for more.
pub const DIAGNOSTICS_MAX = 64;

/// The outcome of `lex`: a document, or the header's one diagnostic.
pub const Lexed = union(enum) { doc: Document, header: Diagnostic };

/// An error inside one line: byte index within the line and detail.
const LexError = struct { col: usize, detail: []const u8 };

/// Lexes the whole file: the header, then every line. Appends line errors to `diags`
/// (empty on entry). The caller owns the returned document.
pub fn lex(
    gpa: Allocator,
    src: []const u8,
    diags: *std.ArrayList(Diagnostic),
) Allocator.Error!Lexed {
    assert(diags.items.len == 0);
    assert(src.len <= 1 << 30);
    var body: usize = 0;
    const header = try lexHeader(gpa, src, &body);
    var doc = switch (header) {
        .doc => |d| d,
        .header => return header,
    };
    errdefer doc.deinit(gpa);
    var lexer: Lexer = .{ .doc = &doc, .gpa = gpa, .diags = diags };
    defer lexer.pending.deinit(gpa);
    try lexer.lexLines(body);
    assert(diags.items.len <= DIAGNOSTICS_MAX);
    assert(lexer.pending.items.len == 0);
    return .{ .doc = doc };
}

/// Returns whether `c` may appear in a bare value (bytes >= 0x80 are allowed).
pub fn isBareByte(c: u8) bool {
    return c > ' ' and c != '"' and c != '\\' and c != 0x7f;
}

const HEADER_FORM = "line 1 must be `schemify <version> <kind>`";

fn headerError(col: usize, detail: []const u8) Lexed {
    assert(col < 1 << 30);
    assert(detail.len > 0);
    return .{ .header = .{
        .code = .E028,
        .line = 1,
        .col = @intCast(col + 1),
        .record = diag.NO_RECORD,
        .detail = detail,
    } };
}

/// Lexes line 1, `schemify <version> <kind>`; sets `body` to where line 2 starts.
fn lexHeader(gpa: Allocator, src: []const u8, body: *usize) Allocator.Error!Lexed {
    const nl = std.mem.indexOfScalar(u8, src, '\n');
    body.* = if (nl) |i| i + 1 else src.len;
    var line = src[0 .. nl orelse src.len];
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    if (!std.mem.startsWith(u8, line, "schemify")) return headerError(0, HEADER_FORM);
    var tokens = std.mem.tokenizeAny(u8, line, " \t");
    _ = tokens.next();
    const version = tokens.next() orelse return headerError(0, HEADER_FORM);
    const kind_word = tokens.next() orelse return headerError(0, HEADER_FORM);
    if (tokens.next()) |extra| return headerError(
        colOf(line, extra),
        "unexpected text after the header kind",
    );
    if (line[8] != ' ' and line[8] != '\t') return headerError(8, HEADER_FORM);
    const number = parseVersion(version) orelse
        return headerError(colOf(line, version), "version must be a positive integer below 65536");
    const kind = schema.FileKind.parse(kind_word) catch return headerError(
        colOf(line, kind_word),
        "unknown file kind",
    );
    var doc = builder.bare(src, number, kind);
    errdefer doc.deinit(gpa);
    try builder.reserveFor(&doc, gpa, src.len);
    _ = try builder.begin(&doc, gpa, .header, 1);
    // Stored canonical (`01` -> `1`) so the writer needs no special case for the header.
    var buf: [5]u8 = undefined;
    const digits = std.fmt.printInt(&buf, number, 10, .lower, .{});
    const v = try builder.intern(&doc, gpa, buf[0..digits]);
    const k = try builder.intern(&doc, gpa, kind.asStr());
    try builder.pushFieldStr(&doc, gpa, v, 0);
    try builder.pushFieldStr(&doc, gpa, k, 0);
    assert(doc.recordCount() == 1);
    assert(body.* > 8);
    return .{ .doc = doc };
}

fn colOf(line: []const u8, token: []const u8) usize {
    const col = @intFromPtr(token.ptr) - @intFromPtr(line.ptr);
    assert(col < line.len);
    return col;
}

/// Digits only (Rust: `all(is_ascii_digit)` then `parse::<u16>`), and at least 1.
fn parseVersion(word: []const u8) ?u16 {
    assert(word.len > 0);
    for (word) |b| if (!std.ascii.isDigit(b)) return null;
    const v = text.int.parse(u16, word, 10) catch return null;
    return if (v >= 1) v else null;
}

/// Lexing state of one file.
const Lexer = struct {
    doc: *Document,
    gpa: Allocator,
    diags: *std.ArrayList(Diagnostic),
    /// Comments waiting for the next record.
    pending: std.ArrayList(Str) = .empty,
    /// Inside a rejected record: its indented lines are dropped, not misattributed.
    skipping: bool = false,

    fn lexLines(lx: *Lexer, body: usize) Allocator.Error!void {
        const src = lx.doc.src;
        assert(body <= src.len);
        assert(lx.doc.recordCount() == 1);
        var pos = body;
        var line_no: u32 = 1;
        while (pos < src.len and lx.diags.items.len < DIAGNOSTICS_MAX) {
            line_no += 1;
            const end = if (std.mem.indexOfScalarPos(u8, src, pos, '\n')) |i| i else src.len;
            const text_end = if (end > pos and src[end - 1] == '\r') end - 1 else end;
            try lx.lexLine(pos, text_end, line_no);
            assert(end + 1 > pos);
            pos = end + 1;
        }
        try lx.doc.eof_comments.appendSlice(lx.gpa, lx.pending.items);
        lx.pending.clearRetainingCapacity();
        assert(lx.diags.items.len <= DIAGNOSTICS_MAX);
    }

    fn report(
        lx: *Lexer,
        code: diag.Code,
        line: u32,
        col: usize,
        detail: []const u8,
    ) Allocator.Error!void {
        assert(line >= 2);
        assert(!code.isWarning());
        try lx.diags.append(
            lx.gpa,
            .{
                .code = code,
                .line = line,
                .col = @intCast(col + 1),
                .record = diag.NO_RECORD,
                .detail = detail,
            },
        );
    }

    fn lexLine(lx: *Lexer, start: usize, end: usize, line_no: u32) Allocator.Error!void {
        const src = lx.doc.src;
        assert(start <= end);
        assert(end <= src.len);
        const line = src[start..end];
        var indent: usize = 0;
        while (indent < line.len and (line[indent] == ' ' or line[indent] == '\t')) indent += 1;
        if (indent == line.len) return; // blank
        if (line[indent] == '#') {
            const comment = std.mem.trimEnd(u8, line[indent + 1 ..], " \t");
            if (std.mem.indexOfScalar(u8, comment, '\r')) |i| {
                return lx.report(.E028, line_no, indent + 1 + i, "bare CR in a comment");
            }
            const off = start + indent + 1;
            try lx.pending.append(lx.gpa, Str.src(off, off + comment.len));
        } else if (indent == 0) {
            try lx.lexRecord(start, line, line_no);
        } else if (lx.skipping) {
            // Indented line of a rejected record: already reported once.
        } else if (line[indent] == '|') {
            try lx.lexVerbatim(start, line, indent, line_no);
        } else {
            try lx.lexAttr(start, line, indent, line_no);
        }
    }

    fn lexRecord(lx: *Lexer, start: usize, line: []const u8, line_no: u32) Allocator.Error!void {
        assert(line.len > 0);
        assert(line[0] != ' ');
        assert(line[0] != '\t');
        lx.skipping = true;
        const word_end = switch (lexWord(line, 0)) {
            .ok => |e| e,
            .err => |e| return lx.report(.E028, line_no, e.col, e.detail),
        };
        // Values lex straight into the field pool; a rejected line truncates them away.
        const doc = lx.doc;
        const first = doc.fields.items.len;
        const values: Values = .{
            .gpa = lx.gpa,
            .start = start,
            .line = line,
            .arena = &doc.arena,
            .out = &doc.fields,
        };
        const lexed = try values.lex(word_end);
        const word = line[0..word_end];
        const kind: RecordKind = if (lexed) |e| {
            doc.fields.shrinkRetainingCapacity(first);
            return lx.report(.E028, line_no, e.col, e.detail);
        } else if (doc.kind.lookup(word)) |k|
            k
        else if (doc.version > document.VERSION or doc.kind == .journal)
            .unknown // a newer version or a journal: kept as written
        else {
            doc.fields.shrinkRetainingCapacity(first);
            if (std.mem.eql(u8, word, "schemify")) return lx.report(
                .E028,
                line_no,
                0,
                "second header line",
            );
            return lx.report(.E027, line_no, 0, "record word not known for this file kind");
        };
        try doc.unknown_words.ensureUnusedCapacity(lx.gpa, 1);
        try doc.comments.ensureUnusedCapacity(lx.gpa, lx.pending.items.len);
        const r = try builder.begin(doc, lx.gpa, kind, line_no);
        doc.record_field_start.items[r] = @intCast(first);
        const word_span = Str.src(start, start + word_end);
        const unknown: document.UnknownWord = .{ .record = r, .word = word_span };
        if (kind == .unknown) doc.unknown_words.appendAssumeCapacity(unknown);
        doc.comments.appendSliceAssumeCapacity(lx.pending.items);
        lx.pending.clearRetainingCapacity();
        assert(doc.fieldSpans(r).len <= line.len);
        lx.skipping = false;
    }

    fn lexAttr(
        lx: *Lexer,
        start: usize,
        line: []const u8,
        indent: usize,
        line_no: u32,
    ) Allocator.Error!void {
        assert(indent > 0);
        assert(indent < line.len);
        assert(!lx.skipping);
        const key_end = switch (lexWord(line, indent)) {
            .ok => |e| e,
            .err => |e| return lx.report(.E028, line_no, e.col, e.detail),
        };
        const doc = lx.doc;
        const first = doc.attr_values.items.len;
        const values: Values = .{
            .gpa = lx.gpa,
            .start = start,
            .line = line,
            .arena = &doc.arena,
            .out = &doc.attr_values,
        };
        if (try values.lex(key_end)) |e| {
            doc.attr_values.shrinkRetainingCapacity(first);
            return lx.report(.E028, line_no, e.col, e.detail);
        }
        const a = try builder.pushAttrStr(
            doc,
            lx.gpa,
            Str.src(start + indent, start + key_end),
            line_no,
        );
        doc.attr_value_start.items[a] = @intCast(first);
        assert(doc.valueSpans(a).len <= line.len);
    }

    fn lexVerbatim(
        lx: *Lexer,
        start: usize,
        line: []const u8,
        indent: usize,
        line_no: u32,
    ) Allocator.Error!void {
        assert(line[indent] == '|');
        assert(indent > 0);
        assert(!lx.skipping);
        const rest = line[indent + 1 ..];
        var off: usize = indent + 1;
        if (rest.len > 0 and rest[0] == ' ') {
            off = indent + 2;
        } else if (rest.len > 0) {
            return lx.report(.E028, line_no, indent + 1, "verbatim text must follow `| `");
        }
        const body = line[off..];
        if (std.mem.indexOfScalar(u8, body, '\r')) |i| {
            return lx.report(.E028, line_no, off + i, "bare CR in a verbatim line");
        }
        const span = Str.src(start + off, start + off + body.len);
        try builder.pushVerbatimStr(lx.doc, lx.gpa, span);
        assert(span.len == body.len);
    }
};

/// Lexes `*(WS value) *WSP` of one line onto `out`; unescaped values go to `arena`.
const Values = struct {
    gpa: Allocator,
    /// Source offset of the line.
    start: usize,
    line: []const u8,
    arena: *std.ArrayList(u8),
    out: *std.ArrayList(Str),

    /// Returns null on success, else the first error (the caller truncates `out`).
    fn lex(v: Values, from: usize) Allocator.Error!?LexError {
        const b = v.line;
        assert(from <= b.len);
        assert(v.start + b.len < document.ARENA);
        var i = from;
        while (true) { // bound: each pass consumes a value, until the line ends
            const ws = i;
            while (i < b.len and (b[i] == ' ' or b[i] == '\t')) i += 1;
            if (i == b.len) return null;
            if (i == ws) return .{ .col = i, .detail = "values must be separated by whitespace" };
            if (b[i] == '"') {
                i = switch (try v.quoted(i)) {
                    .ok => |next| next,
                    .err => |e| return e,
                };
                continue;
            }
            if (b[i] == '#' or b[i] == '|') {
                return .{
                    .col = i,
                    .detail = "a bare value cannot start with `#` or `|`; quote it",
                };
            }
            const value_start = i;
            while (i < b.len and b[i] != ' ' and b[i] != '\t') : (i += 1) {
                if (!isBareByte(b[i])) return .{
                    .col = i,
                    .detail = "character not allowed in a bare value; quote it",
                };
            }
            try v.out.append(v.gpa, Str.src(v.start + value_start, v.start + i));
        }
    }

    /// Lexes the quoted value at the `"` at `q`; returns the index after the closing quote.
    /// A value without escapes borrows the source.
    fn quoted(v: Values, q: usize) Allocator.Error!Step {
        const b = v.line;
        assert(b[q] == '"');
        var i = q + 1;
        while (i < b.len and b[i] != '"' and b[i] != '\\' and b[i] != '\r') i += 1;
        if (i < b.len and b[i] == '"') {
            try v.out.append(v.gpa, Str.src(v.start + q + 1, v.start + i));
            return .{ .ok = i + 1 };
        }
        const arena_start = v.arena.items.len;
        try v.arena.appendSlice(v.gpa, b[q + 1 .. i]);
        const step = try v.unescape(i, q);
        switch (step) {
            .ok => |close| {
                assert(b[close] == '"');
                try v.out.append(v.gpa, Str.arenaTail(v.arena.items, arena_start));
                return .{ .ok = close + 1 };
            },
            .err => {
                v.arena.shrinkRetainingCapacity(arena_start);
                return step;
            },
        }
    }

    /// Appends the rest of a quoted value from `from` to the arena, resolving escapes;
    /// returns the index of the closing quote.
    fn unescape(v: Values, from: usize, q: usize) Allocator.Error!Step {
        const b = v.line;
        assert(from > q);
        assert(from <= b.len);
        var i = from;
        while (i < b.len) {
            switch (b[i]) {
                '"' => return .{ .ok = i },
                '\r' => return .{ .err = .{ .col = i, .detail = "bare CR in a quoted value" } },
                '\\' => {
                    var utf8: [4]u8 = undefined;
                    const c: []const u8, const len: usize = if (i + 1 >= b.len) {
                        return .{ .err = unknownEscape(i) };
                    } else switch (b[i + 1]) {
                        '"' => .{ "\"", 2 },
                        '\\' => .{ "\\", 2 },
                        'n' => .{ "\n", 2 },
                        't' => .{ "\t", 2 },
                        'u' => blk: {
                            const bad: Step = .{ .err = .{
                                .col = i,
                                .detail = "`\\u{...}` needs 1-6 hex digits naming a Unicode scalar",
                            } };
                            const u = unicodeEscape(b[i..]) orelse return bad;
                            // A scalar (checked by unicodeEscape) always encodes.
                            const n = std.unicode.utf8Encode(u.scalar, &utf8) catch return bad;
                            break :blk .{ utf8[0..n], u.len };
                        },
                        else => return .{ .err = unknownEscape(i) },
                    };
                    try v.arena.appendSlice(v.gpa, c);
                    i += len;
                },
                else => {
                    const run = i;
                    while (i < b.len and b[i] != '"' and b[i] != '\\' and b[i] != '\r') i += 1;
                    try v.arena.appendSlice(v.gpa, b[run..i]);
                },
            }
        }
        return .{ .err = .{ .col = q, .detail = "unterminated quoted value" } };
    }
};

const Step = union(enum) { ok: usize, err: LexError };

fn unknownEscape(i: usize) LexError {
    assert(i < 1 << 30);
    return .{ .col = i, .detail = "unknown escape; use \\\" \\\\ \\n \\t or \\u{...}" };
}

const Escape = struct { scalar: u21, len: usize };

/// Decodes `\u{h...}` at the start of `b`: the `}` within the escape's first 10 bytes,
/// 1-6 hex digits (no sign), a Unicode scalar (<= 0x10FFFF, not a surrogate).
fn unicodeEscape(b: []const u8) ?Escape {
    assert(std.mem.startsWith(u8, b, "\\u"));
    if (b.len < 3 or b[2] != '{') return null;
    const close = std.mem.indexOfScalar(u8, b[0..@min(b.len, 10)], '}') orelse return null;
    const hex = b[3..close];
    if (hex.len == 0 or hex.len > 6) return null;
    for (hex) |c| if (!std.ascii.isHex(c)) return null;
    const value = text.int.parse(u32, hex, 16) catch return null; // 1-6 hex digits fit

    assert(close + 1 >= 5);
    assert(close + 1 <= 10);
    if (value > 0x10ffff or (value >= 0xd800 and value <= 0xdfff)) return null;
    return .{ .scalar = @intCast(value), .len = close + 1 };
}

const WordEnd = union(enum) { ok: usize, err: LexError };

/// Lexes a word at byte `i`; its end is whitespace or the line end.
fn lexWord(b: []const u8, i: usize) WordEnd {
    if (i >= b.len or !std.ascii.isAlphabetic(b[i])) {
        return .{ .err = .{
            .col = i,
            .detail = "expected a word (a letter, then letters, digits, `_ - . :`)",
        } };
    }
    var j = i + 1;
    while (j < b.len and document.isWordByte(b[j])) j += 1;
    if (j < b.len and b[j] != ' ' and b[j] != '\t') return .{ .err = .{
        .col = j,
        .detail = "character not allowed in a word",
    } };
    assert(j > i);
    assert(j <= b.len);
    return .{ .ok = j };
}
