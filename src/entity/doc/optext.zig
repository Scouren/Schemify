//! Ops <-> op text, the line-record form the journal stores and plugins send. Edits (op text)
//! (lexical rules).
//!
//! Text is parsed as a format `journal` file (no known record words, so every record is
//! kept as written) and written through the same format builder, so quoting, escapes,
//! verbatim lines and comments are exactly the format's. One record per op:
//!
//! ```text
//! insert <word> <fields...>            (+ attribute, | and # lines of the record)
//! insert_at <row> <word> <fields...>
//! delete <word> <key>
//! put <word> <key> <fields...>         (+ attribute, | and # lines of the replacement)
//! set_field <word> <key> <index> <value>
//! set_attr <word> <key> <attr> <values...>
//! remove_attr <word> <key> <attr> [<first value>]
//! reorder <word> <key> <row>
//! ```
//! Decoded ops and errors live in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const ops_mod = @import("ops.zig");
const record = @import("record.zig");
const code_mod = @import("code.zig");
const Op = ops_mod.Op;
const OpError = ops_mod.OpError;
const Target = ops_mod.Target;
const RecordBuf = record.RecordBuf;
const RecordKind = format.RecordKind;
const FileKind = format.FileKind;
const Code = code_mod.Code;

/// Header the journal file starts with; op text is lexed and built under it too.
pub const JOURNAL_HEADER = "schemify 1 journal\n";

/// Decoded op text: the ops, or every failing op as (op index, code).
pub const Decoded = union(enum) { ok: []Op, err: []OpError };

/// A lexical error in op text or a journal body.
pub const LexError = struct {
    /// 1-based line within the lexed body.
    line: u32,
    code: Code,
};

/// Parses op text for a document of kind `file`. `E028` lexical (attributed to the op
/// whose lines hold it), `E027` unknown op or record word, `E029` arity or a non-number.
/// Records are validated later, when the transaction applies.
pub fn opsFromText(arena: Allocator, text: []const u8, file: FileKind) Allocator.Error!Decoded {
    var lexed = try lex(arena, text);
    switch (lexed) {
        .err => |errs| {
            assert(errs.len > 0);
            const out = try arena.alloc(OpError, errs.len);
            for (out, errs) |*o, e| o.* = .{ .op = opIndexAt(text, e.line), .code = e.code };
            assert(out.len == errs.len);
            return .{ .err = out };
        },
        .ok => |*d| {
            defer d.deinit(arena);
            return decodeAll(arena, d, file);
        },
    }
}

fn decodeAll(arena: Allocator, d: *const format.Document, file: FileKind) Allocator.Error!Decoded {
    assert(d.recordCount() >= 1); // the header
    const n = d.recordCount() - 1;
    var list: std.ArrayList(Op) = try .initCapacity(arena, n);
    var errors: std.ArrayList(OpError) = .empty;
    for (1..d.recordCount()) |ri| {
        const r: u32 = @intCast(ri);
        if (decodeOp(arena, d, r, file)) |op| {
            list.appendAssumeCapacity(op);
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |c| try errors.append(arena, .{ .op = r - 1, .code = .fromError(c) }),
        }
    }
    if (errors.items.len > 0) return .{ .err = errors.items };
    assert(list.items.len == n);
    return .{ .ok = list.items };
}

/// Writes ops as op text into `gpa`-owned `out`.
pub fn opsToText(gpa: Allocator, ops: []const Op, out: *std.ArrayList(u8)) Allocator.Error!void {
    var d = try format.Document.init(gpa, .journal);
    defer d.deinit(gpa);
    for (ops) |*op| try pushOp(gpa, &d, op);
    assert(d.recordCount() == ops.len + 1);
    const before = out.items.len;
    try encodeInto(gpa, &d, out);
    assert(ops.len == 0 or out.items.len > before);
}

/// Appends the record lines of a built journal document to `out`: the writer's text
/// without the journal header (and the blank line after it).
pub fn encodeInto(
    gpa: Allocator,
    d: *const format.Document,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(d.fileKind() == .journal);
    const start = out.items.len;
    try format.writeInto(gpa, d, out);
    assert(std.mem.startsWith(u8, out.items[start..], JOURNAL_HEADER));
    const after = start + JOURNAL_HEADER.len;
    const blank: usize = if (after < out.items.len and out.items[after] == '\n') 1 else 0;
    out.replaceRangeAssumeCapacity(start, JOURNAL_HEADER.len + blank, &.{});
    assert(out.items.len == start or out.items[out.items.len - 1] == '\n');
}

/// Appends one op as one record of `d`.
fn pushOp(gpa: Allocator, d: *format.Document, op: *const Op) Allocator.Error!void {
    const records = d.recordCount();
    assert(records >= 1);
    var buf: [16]u8 = undefined;
    switch (op.*) {
        .insert => |i| {
            if (i.at) |row| {
                _ = try d.beginUnknownRecord(gpa, "insert_at");
                try d.pushField(gpa, num(&buf, row));
            } else {
                _ = try d.beginUnknownRecord(gpa, "insert");
            }
            try d.pushField(gpa, i.rec.kind.asStr());
            try pushPayload(gpa, d, &i.rec);
        },
        .delete => |t| {
            _ = try d.beginUnknownRecord(gpa, "delete");
            try pushTarget(gpa, d, t);
        },
        .put => |p| {
            _ = try d.beginUnknownRecord(gpa, "put");
            try pushTarget(gpa, d, p.target);
            try pushPayload(gpa, d, &p.rec);
        },
        .set_field => |f| {
            _ = try d.beginUnknownRecord(gpa, "set_field");
            try pushTarget(gpa, d, f.target);
            try d.pushField(gpa, num(&buf, f.index));
            try d.pushField(gpa, f.value);
        },
        .set_attr => |a| {
            _ = try d.beginUnknownRecord(gpa, "set_attr");
            try pushTarget(gpa, d, a.target);
            try d.pushField(gpa, a.key);
            for (a.values) |v| try d.pushField(gpa, v);
        },
        .remove_attr => |r| {
            _ = try d.beginUnknownRecord(gpa, "remove_attr");
            try pushTarget(gpa, d, r.target);
            try d.pushField(gpa, r.key);
            if (r.first) |f| try d.pushField(gpa, f);
        },
        .reorder => |r| {
            _ = try d.beginUnknownRecord(gpa, "reorder");
            try pushTarget(gpa, d, r.target);
            try d.pushField(gpa, num(&buf, r.to));
        },
    }
    assert(d.recordCount() == records + 1);
}

/// The result of lexing a body: the journal model (caller frees), or the errors.
pub const Lexed = union(enum) { ok: format.Document, err: []LexError };

/// Lexes `body` (record lines without a header) with the format's lexer. The model and
/// the errors live in `arena`.
pub fn lex(arena: Allocator, body: []const u8) Allocator.Error!Lexed {
    const text = try arena.alloc(u8, JOURNAL_HEADER.len + body.len);
    @memcpy(text[0..JOURNAL_HEADER.len], JOURNAL_HEADER);
    @memcpy(text[JOURNAL_HEADER.len..], body);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const d = format.parse(arena, text, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            const out = try arena.alloc(LexError, diags.items.len);
            for (out, diags.items) |*o, g| o.* = .{
                .line = g.line -| 1,
                .code = .fromFormat(g.code),
            };
            return .{ .err = out };
        },
    };
    assert(d.fileKind() == .journal);
    for (1..d.recordCount()) |r| assert(d.recordKind(@intCast(r)) == .unknown);
    return .{ .ok = d };
}

/// Parses a decimal of digits only (no sign, no `+`): rows and sequence numbers.
pub fn number(comptime T: type, t: []const u8) ?T {
    if (t.len == 0) return null;
    for (t) |b| if (!std.ascii.isDigit(b)) return null;
    assert(t.len > 0);
    const v = std.fmt.parseInt(T, t, 10) catch return null;
    assert(v >= 0);
    return v;
}

fn num(buf: *[16]u8, v: u32) []const u8 {
    const s = std.fmt.bufPrint(buf, "{d}", .{v}) catch |e| std.debug.panic("{t}", .{e});
    assert(s.len > 0);
    return s;
}

fn pushPayload(gpa: Allocator, d: *format.Document, rec: *const RecordBuf) Allocator.Error!void {
    const records = d.recordCount();
    assert(records > 1);
    for (rec.comments) |c| try d.pushComment(gpa, c);
    for (rec.fields) |f| try d.pushField(gpa, f);
    for (rec.attrs) |a| {
        _ = try d.pushAttr(gpa, a.key);
        for (a.values) |v| try d.pushValue(gpa, v);
    }
    for (rec.verbatim) |v| try d.pushVerbatim(gpa, v);
    assert(d.recordCount() == records);
}

fn pushTarget(gpa: Allocator, d: *format.Document, t: Target) Allocator.Error!void {
    assert(t.kind != .unknown);
    try d.pushField(gpa, t.kind.asStr());
    try d.pushField(gpa, t.key);
}

fn kindOf(word: []const u8, file: FileKind) code_mod.CodeError!RecordKind {
    assert(word.len > 0);
    if (std.mem.eql(u8, word, RecordKind.header.asStr())) return .header;
    const k = file.lookup(word) orelse return error.E027;
    assert(k != .unknown);
    return k;
}

fn payload(
    arena: Allocator,
    d: *const format.Document,
    r: u32,
    kind: RecordKind,
    fields: []const []const u8,
) Allocator.Error!RecordBuf {
    assert(r < d.recordCount());
    var rec = try RecordBuf.fromFormatParts(arena, d, r, kind);
    rec.fields = try record.dupeTexts(arena, fields);
    assert(rec.attrs.len == d.attrs(r).len());
    return rec;
}

fn decodeOp(
    arena: Allocator,
    d: *const format.Document,
    r: u32,
    file: FileKind,
) (Allocator.Error || code_mod.CodeError)!Op {
    assert(r < d.recordCount());
    const word = d.recordWord(r);
    const ft = d.fieldTexts(r);
    const f = try arena.alloc([]const u8, ft.len());
    for (f, 0..) |*x, i| x.* = try arena.dupe(u8, ft.get(i)); // the lexed model is freed
    const eq = std.mem.eql;
    const op: Op = if (eq(u8, word, "insert")) blk: {
        if (f.len < 1) return error.E029;
        break :blk .{ .insert = .{ .rec = try payload(
            arena,
            d,
            r,
            try kindOf(f[0], file),
            f[1..],
        ) } };
    } else if (eq(u8, word, "insert_at")) blk: {
        if (f.len < 2) return error.E029;
        const rec = try payload(arena, d, r, try kindOf(f[1], file), f[2..]);
        break :blk .{ .insert = .{ .rec = rec, .at = number(u32, f[0]) orelse return error.E029 } };
    } else if (eq(u8, word, "delete") and f.len == 2) blk: {
        break :blk .{ .delete = try target(f, file) };
    } else if (eq(u8, word, "put")) blk: {
        const t = try target(f, file);
        break :blk .{ .put = .{ .target = t, .rec = try payload(arena, d, r, t.kind, f[2..]) } };
    } else if (eq(u8, word, "set_field") and f.len == 4) blk: {
        break :blk .{ .set_field = .{
            .target = try target(f, file),
            .index = number(u32, f[2]) orelse return error.E029,
            .value = f[3],
        } };
    } else if (eq(u8, word, "set_attr") and f.len >= 3) blk: {
        break :blk .{ .set_attr = .{
            .target = try target(f, file),
            .key = f[2],
            .values = f[3..],
        } };
    } else if (eq(u8, word, "remove_attr") and f.len >= 3 and f.len <= 4) blk: {
        const first: ?[]const u8 = if (f.len == 4) f[3] else null;
        break :blk .{ .remove_attr = .{
            .target = try target(f, file),
            .key = f[2],
            .first = first,
        } };
    } else if (eq(u8, word, "reorder") and f.len == 3) blk: {
        break :blk .{ .reorder = .{
            .target = try target(f, file),
            .to = number(u32, f[2]) orelse return error.E029,
        } };
    } else {
        for ([_][]const u8{ "delete", "set_field", "set_attr", "remove_attr", "reorder" }) |w| {
            if (eq(u8, word, w)) return error.E029;
        }
        return error.E027;
    };
    const payload_op = op == .insert or op == .put;
    if (!payload_op and (d.attrs(r).len() > 0 or d.verbatimTexts(r).len() > 0)) return error.E029;
    assert(op.subject().kind != .unknown);
    return op;
}

fn target(f: []const []const u8, file: FileKind) code_mod.CodeError!Target {
    if (f.len < 2) return error.E029;
    assert(f[0].len > 0); // a record word, lexed
    const t: Target = .{ .kind = try kindOf(f[0], file), .key = f[1] };
    assert(t.kind != .unknown);
    return t;
}

/// Index of the op whose lines include 1-based `line`: record lines (column-0 letters)
/// among the first `line` lines, minus one, floored at 0.
fn opIndexAt(text: []const u8, line: u32) u32 {
    var starts: u32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: u32 = 0;
    while (it.next()) |l| : (i += 1) {
        assert(i <= text.len); // one pass per line
        if (i >= line) break;
        if (it.index == null and l.len == 0) break; // Rust `lines()` drops the last empty piece
        if (l.len > 0 and std.ascii.isAlphabetic(l[0])) starts += 1;
    }
    assert(starts <= line);
    return starts -| 1;
}

/// The op list the op text and journal tests share, in `arena`.
pub fn sampleOps(arena: Allocator) Allocator.Error![]Op {
    assert(@sizeOf(Op) > 0);
    var inst = try RecordBuf.init(.inst).field(arena, "0gsrp0");
    inst = try inst.field(arena, "sky130:nfet_01v8");
    inst = try inst.attr(arena, "at", &.{ "0", "-12.5", "R0" });
    inst = try inst.attr(arena, "name", &.{"M 1"});
    inst = try inst.attr(arena, "W", &.{"say \"hi\"\n\\"});
    inst = try inst.comment(arena, " placed by test");
    var prose = try RecordBuf.init(.prose).field(arena, "0abc");
    prose = try prose.verbatimLine(arena, "# Title");
    prose = try prose.verbatimLine(arena, "");
    prose = try prose.verbatimLine(arena, "| not a marker");
    const header = try RecordBuf.init(.header).attr(arena, "doc", &.{"x y"});
    const at_vals = try record.dupeTexts(arena, &.{ "1", "2", "MR90" });
    const out = try arena.alloc(Op, 8);
    out[0] = .{ .insert = .{ .rec = inst } };
    out[1] = .{ .insert = .{ .rec = prose, .at = 2 } };
    out[2] = .{ .delete = .{ .kind = .wire, .key = "0d2k1m" } };
    out[3] = .{ .put = .{ .target = .header, .rec = header } };
    out[4] = .{ .set_field = .{
        .target = .{ .kind = .label, .key = "2ma7xe" },
        .index = 4,
        .value = "",
    } };
    out[5] = .{ .set_attr = .{
        .target = .{ .kind = .inst, .key = "0gsrp0" },
        .key = "at",
        .values = at_vals,
    } };
    out[6] = .{ .remove_attr = .{
        .target = .{ .kind = .inst, .key = "0gsrp0" },
        .key = "inherit",
        .first = "VDD",
    } };
    out[7] = .{ .reorder = .{ .target = .{ .kind = .line, .key = "3" }, .to = 0 } };
    return out;
}

test "op text round trips" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const ops = try sampleOps(ar);
    var text: std.ArrayList(u8) = .empty;
    try opsToText(ar, ops, &text);
    const back = try opsFromText(ar, text.items, .shcomp);
    try std.testing.expect(ops_mod.opsEql(ops, back.ok));
    try std.testing.expectEqual(0, (try opsFromText(ar, "", .shcomp)).ok.len);
}

test "op text negative space" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const T = struct {
        fn err(x: Allocator, t: []const u8) ![]OpError {
            return (try opsFromText(x, t, .shbench)).err;
        }
    };
    try std.testing.expectEqual(
        OpError{ .op = 0, .code = .E027 },
        (try T.err(ar, "frob inst 0abc\n"))[0],
    );
    try std.testing.expectEqual(Code.E029, (try T.err(ar, "delete inst\n"))[0].code);
    try std.testing.expectEqual(Code.E027, (try T.err(ar, "delete pin A\n"))[0].code);
    try std.testing.expectEqual(
        OpError{ .op = 1, .code = .E029 },
        (try T.err(ar, "delete inst 0abc\nreorder var v x\n"))[0],
    );
    try std.testing.expectEqual(Code.E027, (try T.err(ar, "reorder line 1 0\n"))[0].code);
    try std.testing.expectEqual(
        Code.E029,
        (try T.err(ar, "delete inst 0abc\n  at 1 2 R0\n"))[0].code,
    );
    const lexical = try T.err(ar, "delete inst 0abc\ndelete inst \"open\n");
    try std.testing.expectEqual(OpError{ .op = 1, .code = .E028 }, lexical[0]);
}
