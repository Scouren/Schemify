//! Canonical writer: `Document` -> bytes. Spine: `emissionOrder` (by rank, then by (kind, key)
//! inside sorted ranks, ties in document order) -> `writeRecord` per record, a blank line between
//! record words, conflict markers around merge spans. Owns nothing; appends to the caller's list.
//! Deterministic: equal documents give equal bytes. A missing header is an assert.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const lex = @import("lex.zig");
const schema = @import("schema.zig");

const Document = document.Document;
const NONE = document.NONE;
const Out = std.ArrayList(u8);

/// Records `first .. first + ours` are our side of a conflict and the next `theirs`
/// records are theirs.
pub const ConflictSpan = struct { first: u32, ours: u32, theirs: u32 };

const MARK_OURS = "<<<<<<< ours\n";
const MARK_SPLIT = "=======\n";
const MARK_THEIRS = ">>>>>>> theirs\n";

/// Returns the canonical form of `doc` (caller frees). See `writeInto`.
pub fn write(gpa: Allocator, doc: *const Document) Allocator.Error![]u8 {
    var out: Out = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, doc.arena.items.len + doc.src.len + 64);
    try writeInto(gpa, doc, &out);
    assert(std.mem.startsWith(u8, out.items, "schemify "));
    assert(out.items[out.items.len - 1] == '\n');
    return out.toOwnedSlice(gpa);
}

/// Appends the canonical form of `doc` to `out`: rank order; sorted ranks by (kind, key)
/// bytewise; other ranks in document order; a blank line between record words;
/// attributes indented two spaces, known before unknown; values quoted only when needed;
/// LF line ends and a final newline. O(n) for canonical input, O(n log n) otherwise.
pub fn writeInto(gpa: Allocator, doc: *const Document, out: *Out) Allocator.Error!void {
    assert(doc.recordCount() >= 1);
    const before = out.items.len;
    try writeSpans(gpa, doc, &.{}, null, out);
    assert(out.items.len > before);
}

/// Writes `doc` with conflict markers around `spans` and, when `eof_split` is set, around
/// the end-of-file comments (`..split` ours, `split..` theirs).
// tidy: allow-fn(allocation-in-loop) appends to the caller's output; amortized growth
pub fn writeSpans(
    gpa: Allocator,
    doc: *const Document,
    spans: []const ConflictSpan,
    eof_split: ?u32,
    out: *Out,
) Allocator.Error!void {
    assert(doc.recordCount() >= 1);
    assert(doc.recordKind(0) == .header);
    const start_len = out.items.len;
    const order = try emissionOrder(gpa, doc);
    defer gpa.free(order);
    const span_of = try gpa.alloc(u32, doc.recordCount());
    defer gpa.free(span_of);
    @memset(span_of, NONE);
    for (spans, 0..) |s, i| {
        assert(s.ours + s.theirs > 0);
        for (s.first..s.first + s.ours + s.theirs) |r| {
            assert(span_of[r] == NONE);
            span_of[r] = @intCast(i);
        }
    }
    var prev: ?[]const u8 = null;
    for (order, 0..) |r, pos| {
        const word = doc.recordWord(r);
        const span: ?ConflictSpan = if (span_of[r] != NONE) spans[span_of[r]] else null;
        const kind_changed = if (prev) |p| !std.mem.eql(u8, p, word) else false;
        if (span != null and r == span.?.first) {
            const s = span.?;
            const len = s.ours + s.theirs;
            for (order[pos..][0..len], 0..) |q, k| assert(q == s.first + k);
            if (kind_changed) try out.append(gpa, '\n');
            try out.appendSlice(gpa, MARK_OURS);
            if (s.ours == 0) try out.appendSlice(gpa, MARK_SPLIT);
        } else if (kind_changed) {
            try out.append(gpa, '\n');
        }
        try writeRecord(gpa, doc, r, out);
        prev = word;
        if (span) |s| {
            if (s.ours > 0 and r == s.first + s.ours - 1) {
                try out.appendSlice(gpa, MARK_SPLIT);
                prev = null;
            }
            if (r == s.first + s.ours + s.theirs - 1) {
                try out.appendSlice(gpa, MARK_THEIRS);
                prev = word;
            }
        }
    }
    try writeEof(gpa, doc, eof_split, out);
    assert(out.items.len > start_len);
    assert(out.items[out.items.len - 1] == '\n');
}

/// One record's sort key; `index` last, so an unstable sort orders as a stable one.
const EmitKey = struct {
    key: document.Key,
    index: u32,
    rank: u8,
    unknown: u8,
    kind: u8,
};

fn emitLess(_: void, a: EmitKey, b: EmitKey) bool {
    assert(a.index != b.index);
    assert(a.rank <= schema.RANK_MAX);
    if (a.rank != b.rank) return a.rank < b.rank;
    if (a.unknown != b.unknown) return a.unknown < b.unknown;
    if (a.kind != b.kind) return a.kind < b.kind;
    return switch (a.key.order(b.key)) {
        .lt => true,
        .gt => false,
        .eq => a.index < b.index,
    };
}

/// Returns record indices in canonical order (caller frees).
fn emissionOrder(gpa: Allocator, doc: *const Document) Allocator.Error![]u32 {
    const n = doc.recordCount();
    const ranks = try gpa.alloc(u8, n);
    defer gpa.free(ranks);
    doc.ranksInto(ranks);
    var sorted: [schema.RANK_MAX + 1]bool = undefined;
    for (&sorted, 0..) |*s, rank| s.* = doc.kind.rankSorted(@intCast(rank));
    const keys = try gpa.alloc(EmitKey, n);
    defer gpa.free(keys);
    for (keys, ranks, 0..) |*k, rank, ri| {
        const r: u32 = @intCast(ri);
        const kind = doc.recordKind(r);
        const no_key: document.Key = .{ .k0 = "", .k1 = "" };
        k.* = .{ .rank = rank, .unknown = 0, .kind = 0, .key = no_key, .index = r };
        if (!sorted[rank]) continue;
        if (kind == .unknown) {
            k.unknown = 1; // after the known kinds, in file order
            continue;
        }
        k.kind = @backingInt(kind);
        k.key = doc.recordKey(r);
    }
    std.mem.sortUnstable(EmitKey, keys, {}, emitLess);
    const order = try gpa.alloc(u32, n);
    for (order, keys) |*o, k| o.* = k.index;
    assert(order[0] == 0);
    assert(order.len == n);
    return order;
}

/// Appends record `r`: comments, the record line, attributes (known first), verbatim lines.
// tidy: allow-fn(allocation-in-loop) appends to the caller's output; amortized growth
fn writeRecord(gpa: Allocator, doc: *const Document, r: u32, out: *Out) Allocator.Error!void {
    assert(r < doc.recordCount());
    const before = out.items.len;
    const cs = doc.commentTexts(r);
    for (0..cs.len()) |i| try pushComment(gpa, cs.get(i), out);
    try out.appendSlice(gpa, doc.recordWord(r));
    const fields = doc.fieldSpans(r);
    const reversed = doc.wireReversed(r);
    for (0..fields.len) |i| {
        // A reversed wire `id x1 y1 x2 y2` is written `id x2 y2 x1 y1`.
        const j = if (reversed and i > 0) (i + 1) % 4 + 1 else i;
        try out.append(gpa, ' ');
        try pushValue(gpa, doc.text(fields[j]), out);
    }
    try out.append(gpa, '\n');
    const sch = doc.recordKind(r).schema();
    const range = doc.attrs(r);
    for ([_]bool{ true, false }) |known| {
        var a = range.start;
        while (a < range.end) : (a += 1) {
            const key = doc.attrKey(a);
            if (sch.knowsAttr(key) != known) continue;
            try out.appendSlice(gpa, "  ");
            try out.appendSlice(gpa, key);
            const vs = doc.attrValues(a);
            for (0..vs.len()) |i| {
                try out.append(gpa, ' ');
                try pushValue(gpa, vs.get(i), out);
            }
            try out.append(gpa, '\n');
        }
    }
    const vb = doc.verbatimTexts(r);
    for (0..vb.len()) |i| {
        const v = vb.get(i);
        try out.appendSlice(gpa, "  |");
        if (v.len > 0) {
            try out.append(gpa, ' ');
            try out.appendSlice(gpa, v);
        }
        try out.append(gpa, '\n');
    }
    assert(out.items.len > before);
    assert(out.items[out.items.len - 1] == '\n');
}

/// Appends the end-of-file comments after a blank line; with `eof_split`, as a conflict.
// tidy: allow-fn(allocation-in-loop) appends to the caller's output; amortized growth
fn writeEof(gpa: Allocator, doc: *const Document, eof_split: ?u32, out: *Out) Allocator.Error!void {
    const eof = doc.eofComments();
    if (eof.len() == 0) return;
    try out.append(gpa, '\n');
    const split = eof_split orelse {
        for (0..eof.len()) |i| try pushComment(gpa, eof.get(i), out);
        return;
    };
    assert(split <= eof.len());
    try out.appendSlice(gpa, MARK_OURS);
    for (0..split) |i| try pushComment(gpa, eof.get(i), out);
    try out.appendSlice(gpa, MARK_SPLIT);
    for (split..eof.len()) |i| try pushComment(gpa, eof.get(i), out);
    try out.appendSlice(gpa, MARK_THEIRS);
    assert(std.mem.endsWith(u8, out.items, MARK_THEIRS));
}

/// Appends `#text` as one line.
fn pushComment(gpa: Allocator, comment: []const u8, out: *Out) Allocator.Error!void {
    assert(std.mem.indexOfAny(u8, comment, "\r\n") == null);
    assert(
        comment.len == 0 or (comment[comment.len - 1] != ' ' and comment[comment.len - 1] != '\t'),
    );
    try out.append(gpa, '#');
    try out.appendSlice(gpa, comment);
    try out.append(gpa, '\n');
}

/// Appends `v` bare when legal, else quoted with the canonical escapes: `\"`, `\\`, `\n`,
/// `\t`, and `\u{hex}` (lowercase, no leading zeros) for CR, other C0 controls and DEL.
// tidy: allow-fn(allocation-in-loop) appends to the caller's output; amortized growth
pub fn pushValue(gpa: Allocator, v: []const u8, out: *Out) Allocator.Error!void {
    const before = out.items.len;
    if (!needsQuotes(v)) {
        try out.appendSlice(gpa, v);
        assert(out.items.len > before);
        return;
    }
    try out.append(gpa, '"');
    var run: usize = 0;
    for (v, 0..) |c, i| {
        const escape: []const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\t' => "\\t",
            0...8, 0x0b...0x1f, 0x7f => "",
            else => continue,
        };
        try out.appendSlice(gpa, v[run..i]);
        if (escape.len == 0) {
            try out.print(gpa, "\\u{{{x}}}", .{c});
        } else {
            try out.appendSlice(gpa, escape);
        }
        run = i + 1;
    }
    try out.appendSlice(gpa, v[run..]);
    try out.append(gpa, '"');
    assert(out.items.len >= before + 2 + v.len);
}

/// Returns whether `v` must be quoted: empty, starting with `#` or `|`, or holding a byte
/// that is not a bare-value byte.
fn needsQuotes(v: []const u8) bool {
    assert(v.len < 1 << 31);
    if (v.len == 0 or v[0] == '#' or v[0] == '|') return true;
    for (v) |c| if (!lex.isBareByte(c)) return true;
    return false;
}

fn quoted(buf: *Out, v: []const u8) ![]const u8 {
    buf.clearRetainingCapacity();
    try pushValue(std.testing.allocator, v, buf);
    return buf.items;
}

test "values quote only when needed" {
    const gpa = std.testing.allocator;
    var buf: Out = .empty;
    defer buf.deinit(gpa);
    const cases = [_][2][]const u8{
        .{
            "nfet_01v8",
            "nfet_01v8",
        },
        .{ "{name}", "{name}" },
        .{ "+", "+" },
        .{ "µ", "µ" },
        .{ "", "\"\"" },
        .{
            "#1",
            "\"#1\"",
        },
        .{ "|x", "\"|x\"" },
        .{ "a#b", "a#b" },
        .{ "a b", "\"a b\"" },
        .{
            "say \"hi\"\\",
            "\"say \\\"hi\\\"\\\\\"",
        },
        .{ "l1\nl2\tx\r\x00\x7f", "\"l1\\nl2\\tx\\u{d}\\u{0}\\u{7f}\"" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try quoted(&buf, c[0]));
}
