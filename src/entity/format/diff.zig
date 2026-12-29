//! Two-way record diff: documents a, b -> the records added, removed and changed, with the
//! components and attribute keys that changed, and the same as text (`schemify diff`). Owns the
//! `Diff` it returns (free with `deinit`); its keys borrow the two documents, which must outlive
//! it. Allocation failure is `error.OutOfMemory`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const identity = @import("identity.zig");

const Document = document.Document;
const NONE = document.NONE;

/// How a record differs between the two sides.
pub const ChangeKind = enum(u8) {
    /// Only in `b`.
    added,
    /// Only in `a`.
    removed,
    /// In both, with different content.
    changed,
};

/// Which components of a changed record differ (bits).
pub const Parts = struct {
    bits: u8 = 0,

    /// The record line.
    pub const FIELDS: Parts = .{ .bits = 1 };
    /// At least one attribute line was added, removed or changed.
    pub const ATTRS: Parts = .{ .bits = 2 };
    /// The verbatim block.
    pub const VERBATIM: Parts = .{ .bits = 4 };
    /// The attached comments.
    pub const COMMENTS: Parts = .{ .bits = 8 };

    /// Returns whether every bit of `other` is set.
    pub fn contains(p: Parts, other: Parts) bool {
        assert(p.bits <= 15);
        assert(other.bits <= 15);
        return p.bits & other.bits == other.bits;
    }
};

/// One added, removed or changed record.
pub const Change = struct {
    /// Record index in `a`, or `NONE` when added.
    a: u32,
    /// Record index in `b`, or `NONE` when removed.
    b: u32,
    /// Range into `Diff.keys`: attribute words added, removed or changed.
    keys_start: u32,
    keys_end: u32,
    kind: ChangeKind,
    /// Differing components; empty unless `changed`.
    parts: Parts,
};

/// Record-level differences from `a` to `b`, in identity order (kind, then key).
pub const Diff = struct {
    changes: std.ArrayList(Change) = .empty,
    /// Changed attribute words, shared by all changes; borrowed from the documents.
    keys: std.ArrayList([]const u8) = .empty,

    /// Frees the two lists.
    pub fn deinit(d: *Diff, gpa: Allocator) void {
        for (d.changes.items) |c| assert(c.keys_end <= d.keys.items.len);
        assert(d.keys.items.len <= d.keys.capacity);
        d.changes.deinit(gpa);
        d.keys.deinit(gpa);
        d.* = undefined;
    }

    /// Returns change `c`'s attribute words.
    pub fn changeKeys(d: *const Diff, c: Change) []const []const u8 {
        assert(c.keys_start <= c.keys_end);
        assert(c.keys_end <= d.keys.items.len);
        return d.keys.items[c.keys_start..c.keys_end];
    }
};

/// Lists the records added, removed and changed from `a` to `b`, matched by identity as in
/// `merge3`. Symbol graphics match by occurrence within their kind; order changes alone are
/// not reported. O(n log n) in records.
// tidy: allow-fn(allocation-in-loop) appends to the caller's output lists; amortized growth
pub fn diff(gpa: Allocator, a: *const Document, b: *const Document) Allocator.Error!Diff {
    assert(a.recordCount() >= 1);
    assert(b.recordCount() >= 1);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const docs = [_]*const Document{ a, b };
    const joined = try identity.join(ar, &docs);
    var out: Diff = .{};
    errdefer out.deinit(gpa);
    for (0..joined.len + 1) |i| {
        const recs: identity.Ident = if (i == 0) .{ 0, 0, NONE } else joined[i - 1];
        assert(recs[2] == NONE);
        const ra = recs[0];
        const rb = recs[1];
        const kind: ChangeKind = if (rb == NONE) .removed else if (ra == NONE) .added else .changed;
        const keys_start: u32 = @intCast(out.keys.items.len);
        var parts: u8 = 0;
        if (kind == .changed) {
            const fields = !a.fieldTexts(ra).eql(b.fieldTexts(rb));
            const verbatim = !a.verbatimTexts(ra).eql(b.verbatimTexts(rb));
            const comments = !a.commentTexts(ra).eql(b.commentTexts(rb));
            parts |= @intFromBool(fields) * Parts.FIELDS.bits;
            parts |= @intFromBool(verbatim) * Parts.VERBATIM.bits;
            parts |= @intFromBool(comments) * Parts.COMMENTS.bits;
            for (try identity.joinAttrs(ar, &docs, .{ ra, rb, NONE })) |ids| {
                const both = ids[0] != NONE and ids[1] != NONE;
                const same = both and a.attrValues(ids[0]).eql(b.attrValues(ids[1]));
                if (same) continue;
                const key = if (ids[0] != NONE) a.attrKey(ids[0]) else b.attrKey(ids[1]);
                const keys = out.keys.items;
                if (keys.len == keys_start or !std.mem.eql(
                    u8,
                    keys[keys.len - 1],
                    key,
                )) try out.keys.append(gpa, key);
                parts |= Parts.ATTRS.bits;
            }
            if (parts == 0) continue;
        }
        try out.changes.append(gpa, .{
            .kind = kind,
            .a = ra,
            .b = rb,
            .parts = .{ .bits = parts },
            .keys_start = keys_start,
            .keys_end = @intCast(out.keys.items.len),
        });
    }
    for (out.changes.items) |c| assert((c.kind == .changed) == (c.parts.bits != 0));
    return out;
}

/// Appends the semantic diff of `a` (old) and `b` (new) to `out`, a line a change: `+`, `-` or
/// `~`, the record's word and key, its `name`, and after a colon what it holds (its other fields)
/// or, for a changed one, each field run and attribute as `old -> new` (`(none)`: not there), and
/// `text` or `comments` where those differ. Nothing when they are equal.
// tidy: allow-fn(allocation-in-loop) appends to the caller's output lists; amortized growth
pub fn diffText(
    gpa: Allocator,
    a: *const Document,
    b: *const Document,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    var d = try diff(gpa, a, b);
    defer d.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const before = out.items.len;
    errdefer out.shrinkRetainingCapacity(before);
    for (d.changes.items) |c| {
        const sign: u8, const doc: *const Document, const r = switch (c.kind) {
            .added => .{ '+', b, c.b },
            .removed => .{ '-', a, c.a },
            .changed => .{ '~', b, c.b },
        };
        assert(r != NONE);
        const key = doc.recordKey(r);
        try out.append(gpa, sign);
        try out.append(gpa, ' ');
        try out.appendSlice(gpa, doc.recordWord(r));
        for ([_][]const u8{ key.k0, key.k1, nameOf(doc, r) }) |k| {
            if (k.len == 0) continue;
            try out.append(gpa, ' ');
            try pushText(gpa, out, k);
        }
        var l: Line = .{ .gpa = gpa, .out = out };
        if (c.kind == .changed) {
            _ = arena.reset(.retain_capacity);
            try pushChanges(arena.allocator(), &l, .{ a, b }, c);
        } else if (doc.fieldTexts(r).len() > keyLen(doc, r)) {
            try l.part();
            try pushFields(gpa, out, doc, r);
        }
        try out.append(gpa, '\n');
    }
    assert((out.items.len == before) == (d.changes.items.len == 0));
}

/// A line's parts: a colon before the first, a comma before each other.
const Line = struct {
    gpa: Allocator,
    out: *std.ArrayList(u8),
    any: bool = false,

    fn part(l: *Line) Allocator.Error!void {
        try l.out.appendSlice(l.gpa, if (l.any) ", " else ": ");
        l.any = true;
    }
};

/// Appends what differs in changed record `c`, a part each.
fn pushChanges(
    ar: Allocator,
    l: *Line,
    docs: [2]*const Document,
    c: Change,
) Allocator.Error!void {
    assert(c.kind == .changed);
    assert(c.parts.bits != 0);
    const a, const b = docs;
    if (c.parts.contains(Parts.FIELDS)) {
        try l.part();
        try pushFields(l.gpa, l.out, a, c.a);
        try l.out.appendSlice(l.gpa, " -> ");
        try pushFields(l.gpa, l.out, b, c.b);
    }
    if (c.parts.contains(Parts.ATTRS)) {
        for (try identity.joinAttrs(ar, &docs, .{ c.a, c.b, NONE })) |ids| {
            const both = ids[0] != NONE and ids[1] != NONE;
            if (both and a.attrValues(ids[0]).eql(b.attrValues(ids[1]))) continue;
            try l.part();
            const key = if (ids[0] != NONE) a.attrKey(ids[0]) else b.attrKey(ids[1]);
            try l.out.appendSlice(l.gpa, key);
            try l.out.append(l.gpa, ' ');
            for (docs, ids[0..2], [_][]const u8{ "", " -> " }) |d, id, between| {
                try l.out.appendSlice(l.gpa, between);
                if (id == NONE) try l.out.appendSlice(l.gpa, "(none)") else {
                    try pushTexts(l.gpa, l.out, d.attrValues(id), 0);
                }
            }
        }
    }
    for ([_]struct { Parts, []const u8 }{
        .{ Parts.VERBATIM, "text" }, .{ Parts.COMMENTS, "comments" },
    }) |x| if (c.parts.contains(x[0])) {
        try l.part();
        try l.out.appendSlice(l.gpa, x[1]);
    };
}

/// The `name` of record `r`, as an instance has one; "" none.
fn nameOf(doc: *const Document, r: u32) []const u8 {
    const span = doc.attrs(r);
    for (span.start..span.end) |i| {
        const at: u32 = @intCast(i);
        if (std.mem.eql(u8, doc.attrKey(at), "name")) return doc.attrValue(at, 0) orelse "";
    }
    return "";
}

/// How many of record `r`'s first fields are its key.
fn keyLen(doc: *const Document, r: u32) usize {
    const key = doc.recordKey(r);
    return @as(usize, @intFromBool(key.k0.len > 0)) + @intFromBool(key.k1.len > 0);
}

/// Appends record `r`'s fields after its key.
fn pushFields(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    doc: *const Document,
    r: u32,
) Allocator.Error!void {
    try pushTexts(gpa, out, doc.fieldTexts(r), keyLen(doc, r));
}

fn pushTexts(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    texts: document.Texts,
    from: usize,
) Allocator.Error!void {
    if (texts.len() <= from) return out.appendSlice(gpa, "(none)");
    for (from..texts.len()) |i| {
        if (i > from) try out.append(gpa, ' ');
        try pushText(gpa, out, texts.get(i));
    }
}

/// Appends `s` on the line: a control character is a space, an empty text `""`.
fn pushText(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    if (s.len == 0) return out.appendSlice(gpa, "\"\"");
    const at = out.items.len;
    try out.appendSlice(gpa, s);
    for (out.items[at..]) |*c| {
        if (std.ascii.isControl(c.*)) c.* = ' ';
    }
}

test "equal files have no lines and a changed attr has one" {
    const gpa = std.testing.allocator;
    const reader = @import("reader.zig");
    var diags: std.ArrayList(@import("diag.zig").Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const ta = "schemify 1 shcomp\n\nimpl sch schematic\n\ninst m1 dev:nfet\n  at 0 0 R0\n" ++
        "  name M1\n  W 4u\n";
    const tb = "schemify 1 shcomp\n\nimpl sch schematic\n\ninst m1 dev:nfet\n  at 0 0 R0\n" ++
        "  name M1\n  W 6u\n";
    var da = try reader.parse(gpa, ta, &diags);
    defer da.deinit(gpa);
    var db = try reader.parse(gpa, tb, &diags);
    defer db.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try diffText(gpa, &da, &da, &out);
    try std.testing.expectEqualStrings("", out.items);
    try diffText(gpa, &da, &db, &out);
    try std.testing.expectEqualStrings("~ inst m1 M1: W 4u -> 6u\n", out.items);
}
