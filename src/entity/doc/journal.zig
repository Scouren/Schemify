//! Committed transactions <-> the journal sidecar's records, and a parsed journal -> the undo/redo
//! stacks and unsaved tail it describes for a file of a known hash. Edits (journal, checkpoints,
//! crash recovery, torn tails).
//!
//! Records: `base <sha256>`, `hist`/`tx <seq> <unix_ms> <label>` (op lines as `|` lines)
//! each followed by `inverse <seq>`, `undo <seq>`, `redo <seq>`, `save <seq> <sha256>`.
//! Encoding borrows entries (`Rec`); parsing yields owned entries (`Parsed`; each `Entry`
//! owns its arenas, hashes live in the caller's arena). A torn tail is dropped.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const text_mod = @import("../text/text.zig");
const ops_mod = @import("ops.zig");
const optext = @import("optext.zig");
const Entry = ops_mod.Entry;
const FileKind = format.FileKind;

/// Torn-tail retries when a journal does not lex (each drops the last record).
const TORN_RETRIES_MAX = 4;

/// One record to encode, borrowing its entry.
pub const Rec = union(enum) {
    base: []const u8,
    hist: *const Entry,
    tx: *const Entry,
    undo: u64,
    redo: u64,
    save: struct { seq: u64, hash: []const u8 },
};

/// One decoded record; `hist`/`tx` entries are owned (move them or `deinit`).
pub const Parsed = union(enum) {
    base: []const u8,
    hist: Entry,
    tx: Entry,
    undo: u64,
    redo: u64,
    save: struct { seq: u64, hash: []const u8 },

    /// Frees an owned entry.
    pub fn deinit(p: *Parsed, gpa: Allocator) void {
        switch (p.*) {
            .hist, .tx => |*e| e.deinit(gpa),
            else => {},
        }
        p.* = undefined;
    }

    /// The seq of an entry, undo, redo or save record.
    pub fn seq(p: *const Parsed) ?u64 {
        return switch (p.*) {
            .hist, .tx => |e| e.seq,
            .undo, .redo => |s| s,
            .save => |s| s.seq,
            .base => null,
        };
    }
};

/// Frees a list of parsed records (and the list, a `gpa` slice).
pub fn freeParsed(gpa: Allocator, recs: []Parsed) void {
    for (recs) |*r| r.deinit(gpa);
    gpa.free(recs);
}

/// Appends journal records (no header) to `out`, one writer pass (blank lines between
/// records of different words).
pub fn encodeRecords(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    recs: []const Rec,
) Allocator.Error!void {
    assert(out.items.len == 0 or out.items[out.items.len - 1] == '\n');
    const before = out.items.len;
    var d = try format.Document.init(gpa, .journal);
    defer d.deinit(gpa);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var nb: [24]u8 = undefined;
    for (recs) |r| switch (r) {
        .base => |h| {
            _ = try d.beginUnknownRecord(gpa, "base");
            try d.pushField(gpa, h);
        },
        .hist => |e| try pushEntry(gpa, &d, "hist", e, &buf),
        .tx => |e| try pushEntry(gpa, &d, "tx", e, &buf),
        .undo => |s| {
            _ = try d.beginUnknownRecord(gpa, "undo");
            try d.pushField(gpa, num(&nb, s));
        },
        .redo => |s| {
            _ = try d.beginUnknownRecord(gpa, "redo");
            try d.pushField(gpa, num(&nb, s));
        },
        .save => |s| {
            _ = try d.beginUnknownRecord(gpa, "save");
            try d.pushField(gpa, num(&nb, s.seq));
            try d.pushField(gpa, s.hash);
        },
    };
    assert(d.recordCount() >= recs.len + 1); // a tx or hist entry adds its inverse too
    try optext.encodeInto(gpa, &d, out);
    assert(recs.len == 0 or out.items.len > before);
}

/// Parses a journal file into `gpa`-owned records (`freeParsed`); hashes live in `arena`.
/// A torn tail is dropped (the body is cut before the record with the first lexical error
/// and re-lexed, at most `TORN_RETRIES_MAX` times). `error.E028`: line 1 is not the header.
pub fn parseJournal(
    gpa: Allocator,
    arena: Allocator,
    bytes: []const u8,
    file: FileKind,
) (Allocator.Error || error{E028})![]Parsed {
    var lossy: std.ArrayList(u8) = .empty;
    try text_mod.utf8.appendLossy(arena, bytes, &lossy);
    const all = lossy.items;
    assert(std.unicode.utf8ValidateSlice(all)); // lossy decoding leaves valid UTF-8
    if (!std.mem.startsWith(u8, all, optext.JOURNAL_HEADER)) return error.E028;
    var body = all[optext.JOURNAL_HEADER.len..];
    for (0..TORN_RETRIES_MAX) |_| {
        var lexed = try optext.lex(arena, body);
        switch (lexed) {
            .ok => |*d| return decodeRecords(gpa, arena, d, file),
            .err => |errs| {
                var line: u32 = std.math.maxInt(u32);
                for (errs) |e| line = @min(line, e.line);
                if (errs.len == 0) line = 1;
                const cut = recordStartBefore(body, line);
                assert(cut < body.len);
                body = body[0..cut];
            },
        }
    }
    return gpa.alloc(Parsed, 0);
}

/// What a journal says about a file whose current hash is known. Owns its entries (`deinit`).
pub const Analysis = struct {
    /// Undo stack at the checkpoint, oldest first.
    undo: std.ArrayList(Entry) = .empty,
    /// Redo stack at the checkpoint, top last.
    redo: std.ArrayList(Entry) = .empty,
    /// Records after the checkpoint to replay (`tx`, `undo`, `redo` only).
    tail: std.ArrayList(Parsed) = .empty,
    /// A checkpoint (`base`/`save`) matched the file hash.
    matched: bool = false,
    next_seq: u64 = 1,

    /// Frees every entry left in the analysis.
    pub fn deinit(a: *Analysis, gpa: Allocator) void {
        for (a.undo.items) |*e| e.deinit(gpa);
        for (a.redo.items) |*e| e.deinit(gpa);
        for (a.tail.items) |*p| p.deinit(gpa);
        a.undo.deinit(gpa);
        a.redo.deinit(gpa);
        a.tail.deinit(gpa);
        a.* = undefined;
    }
};

/// Splits records at the last checkpoint whose hash is `file_hash` (else the last
/// checkpoint) and rebuilds the stacks the records before it describe, applying nothing.
/// Takes ownership of `recs` (a `gpa` slice).
pub fn analyze(
    gpa: Allocator,
    recs: []Parsed,
    file_hash: []const u8,
    undo_max: usize,
) Allocator.Error!Analysis {
    assert(undo_max > 0);
    var a: Analysis = .{};
    errdefer a.deinit(gpa);
    defer { // moved records were replaced by an empty `base`
        for (recs) |*r| r.deinit(gpa);
        gpa.free(recs);
    }
    var matching: ?usize = null;
    var checkpoint: ?usize = null;
    for (recs, 0..) |r, i| {
        switch (r) {
            .base => |h| {
                checkpoint = i;
                if (std.mem.eql(u8, h, file_hash)) matching = i;
            },
            .save => |s| {
                checkpoint = i;
                if (std.mem.eql(u8, s.hash, file_hash)) matching = i;
            },
            .hist, .tx => a.next_seq = @max(a.next_seq, r.seq().? + 1),
            else => {},
        }
        if (r == .save) a.next_seq = @max(a.next_seq, r.save.seq + 1);
    }
    a.matched = matching != null;
    const cp = matching orelse checkpoint;
    var split: usize = if (cp) |i| i + 1 else 0;
    while (split < recs.len and recs[split] == .hist) split += 1;
    try a.tail.ensureTotalCapacity(gpa, recs.len - split);
    try a.undo.ensureTotalCapacity(gpa, @min(split, undo_max) + 1);
    try a.redo.ensureTotalCapacity(gpa, split);
    try rebuild(gpa, &a, recs, split, undo_max);
    for (recs[split..]) |*r| {
        if (r.* == .tx or r.* == .undo or r.* == .redo) {
            a.tail.appendAssumeCapacity(r.*);
            r.* = .{ .base = "" }; // moved
        }
    }
    for (a.undo.items) |e| assert(e.seq < a.next_seq);
    assert(a.undo.items.len <= undo_max);
    return a;
}

fn rebuild(
    gpa: Allocator,
    a: *Analysis,
    recs: []Parsed,
    split: usize,
    undo_max: usize,
) Allocator.Error!void {
    assert(split <= recs.len);
    if (!a.matched) return;
    for (recs[0..split]) |*r| {
        switch (r.*) {
            .hist, .tx => |e| {
                assert(e.forward.len == e.inverse.len);
                for (a.redo.items) |*x| x.deinit(gpa);
                a.redo.clearRetainingCapacity();
                a.undo.appendAssumeCapacity(e);
                r.* = .{ .base = "" }; // moved
                if (a.undo.items.len > undo_max) {
                    var old = a.undo.orderedRemove(0);
                    old.deinit(gpa);
                }
            },
            .undo => |s| if (a.undo.items.len > 0 and a.undo.items[a.undo.items.len - 1].seq == s) {
                a.redo.appendAssumeCapacity(a.undo.pop().?);
            },
            .redo => |s| if (a.redo.items.len > 0 and a.redo.items[a.redo.items.len - 1].seq == s) {
                a.undo.appendAssumeCapacity(a.redo.pop().?);
            },
            .base, .save => {},
        }
    }
    assert(a.undo.items.len <= undo_max);
}

fn num(buf: *[24]u8, v: u64) []const u8 {
    const s = std.fmt.bufPrint(buf, "{d}", .{v}) catch |e| std.debug.panic("{t}", .{e});
    assert(s.len > 0);
    return s;
}

/// Pushes `ops` as op text, one verbatim line per text line.
fn pushOps(
    gpa: Allocator,
    d: *format.Document,
    ops: []const ops_mod.Op,
    buf: *std.ArrayList(u8),
) Allocator.Error!void {
    buf.clearRetainingCapacity();
    try optext.opsToText(gpa, ops, buf);
    assert(ops.len == 0 or buf.items.len > 0);
    var it = std.mem.splitScalar(u8, buf.items, '\n');
    var lines: usize = 0;
    while (it.next()) |line| {
        if (it.index == null and line.len == 0) break;
        try d.pushVerbatim(gpa, line);
        lines += 1;
    }
    assert(lines <= buf.items.len + 1);
}

fn pushEntry(
    gpa: Allocator,
    d: *format.Document,
    word: []const u8,
    e: *const Entry,
    buf: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(e.forward.len == e.inverse.len);
    var nb: [24]u8 = undefined;
    _ = try d.beginUnknownRecord(gpa, word);
    try d.pushField(gpa, num(&nb, e.seq));
    try d.pushField(gpa, num(&nb, e.unix_ms));
    try d.pushField(gpa, e.label);
    try pushOps(gpa, d, e.forward, buf);
    _ = try d.beginUnknownRecord(gpa, "inverse");
    try d.pushField(gpa, num(&nb, e.seq));
    try pushOps(gpa, d, e.inverse, buf);
    assert(d.recordCount() >= 3); // the header, the entry, its inverse
}

/// Decodes records, stopping at the first incomplete or malformed one (a torn tail).
fn decodeRecords(
    gpa: Allocator,
    arena: Allocator,
    d: *const format.Document,
    file: FileKind,
) Allocator.Error![]Parsed {
    assert(d.recordCount() >= 1);
    var out: std.ArrayList(Parsed) = .empty;
    errdefer {
        for (out.items) |*p| p.deinit(gpa);
        out.deinit(gpa);
    }
    try out.ensureTotalCapacity(gpa, d.recordCount() - 1);
    var r: u32 = 1;
    while (r < d.recordCount()) : (r += 1) {
        const rec = try decodeOne(gpa, arena, d, &r, file) orelse break;
        out.appendAssumeCapacity(rec);
    }
    assert(out.items.len < d.recordCount());
    return out.toOwnedSlice(gpa);
}

fn decodeOne(
    gpa: Allocator,
    arena: Allocator,
    d: *const format.Document,
    r: *u32,
    file: FileKind,
) Allocator.Error!?Parsed {
    assert(r.* < d.recordCount());
    const ft = d.fieldTexts(r.*);
    const w = d.recordWord(r.*);
    const eq = std.mem.eql;
    const n = ft.len();
    if (eq(u8, w, "base") and n == 1) return .{ .base = try arena.dupe(u8, ft.get(0)) };
    if (eq(u8, w, "undo") and n == 1) return .{ .undo = optext.number(
        u64,
        ft.get(0),
    ) orelse return null };
    if (eq(u8, w, "redo") and n == 1) return .{ .redo = optext.number(
        u64,
        ft.get(0),
    ) orelse return null };
    if (eq(u8, w, "save") and n == 2) return .{ .save = .{
        .seq = optext.number(u64, ft.get(0)) orelse return null,
        .hash = try arena.dupe(u8, ft.get(1)),
    } };
    if ((eq(u8, w, "tx") or eq(u8, w, "hist")) and n == 3) {
        const e = try decodeEntry(gpa, arena, d, r.*, file) orelse return null;
        assert(e.forward.len == e.inverse.len);
        r.* += 1; // the `inverse` record
        assert(r.* < d.recordCount());
        return if (eq(u8, w, "tx")) .{ .tx = e } else .{ .hist = e };
    }
    return null;
}

fn decodeEntry(
    gpa: Allocator,
    arena: Allocator,
    d: *const format.Document,
    r: u32,
    file: FileKind,
) Allocator.Error!?Entry {
    assert(r < d.recordCount());
    const ft = d.fieldTexts(r);
    const inv = r + 1;
    if (inv >= d.recordCount()) return null;
    if (!std.mem.eql(u8, d.recordWord(inv), "inverse")) return null;
    const f0 = d.field(inv, 0) orelse return null;
    if (!std.mem.eql(u8, f0, ft.get(0))) return null;
    const seq = optext.number(u64, ft.get(0)) orelse return null;
    const ms = optext.number(u64, ft.get(1)) orelse return null;
    const forward = try opsOf(arena, d, r, file) orelse return null;
    const inverse = try opsOf(arena, d, inv, file) orelse return null;
    if (forward.len != inverse.len) return null;
    assert(ft.len() == 3); // seq, ms, label
    return try Entry.init(gpa, seq, ms, ft.get(2), forward, inverse);
}

fn opsOf(
    arena: Allocator,
    d: *const format.Document,
    r: u32,
    file: FileKind,
) Allocator.Error!?[]ops_mod.Op {
    assert(r < d.recordCount());
    var text: std.ArrayList(u8) = .empty;
    const v = d.verbatimTexts(r);
    var total: usize = 0;
    for (0..v.len()) |i| total += v.get(i).len + 1;
    try text.ensureTotalCapacity(arena, total);
    for (0..v.len()) |i| {
        text.appendSliceAssumeCapacity(v.get(i));
        text.appendAssumeCapacity('\n');
    }
    assert(text.items.len == total);
    return switch (try optext.opsFromText(arena, text.items, file)) {
        .ok => |o| o,
        .err => null,
    };
}

/// Byte offset where the record containing 1-based `line` starts.
fn recordStartBefore(body: []const u8, line: u32) usize {
    var start: usize = 0;
    var offset: usize = 0;
    var i: u32 = 0;
    while (offset < body.len) : (i += 1) {
        if (i + 1 > line) break;
        const nl = std.mem.indexOfScalarPos(u8, body, offset, '\n');
        const end = if (nl) |x| x + 1 else body.len;
        if (std.ascii.isAlphabetic(body[offset])) start = offset;
        offset = end;
    }
    assert(start <= body.len);
    assert(start == 0 or body[start - 1] == '\n');
    return start;
}

fn testEntry(gpa: Allocator, ar: Allocator, seq: u64, with_ops: bool) !Entry {
    const ops = if (with_ops) try optext.sampleOps(ar) else &.{};
    return Entry.init(
        gpa,
        seq,
        if (with_ops) 1_700_000_000_000 else 0,
        if (with_ops) "move M1" else "",
        ops,
        ops,
    );
}

fn expectRecs(want: []const Rec, got: []const Parsed) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqualStrings(@tagName(w), @tagName(g));
        switch (w) {
            .base => |h| try std.testing.expectEqualStrings(h, g.base),
            .hist => |e| try std.testing.expect(e.eql(&g.hist)),
            .tx => |e| try std.testing.expect(e.eql(&g.tx)),
            .undo => |s| try std.testing.expectEqual(s, g.undo),
            .redo => |s| try std.testing.expectEqual(s, g.redo),
            .save => |s| {
                try std.testing.expectEqual(s.seq, g.save.seq);
                try std.testing.expectEqualStrings(s.hash, g.save.hash);
            },
        }
    }
}

test "journal round trips and drops a torn tail" {
    const gpa = std.testing.allocator;
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    var e = try testEntry(gpa, ar, 7, true);
    defer e.deinit(gpa);
    const recs = [_]Rec{
        .{ .base = "ab" },
        .{ .hist = &e },
        .{ .tx = &e },
        .{ .undo = 7 },
        .{ .redo = 7 },
        .{ .save = .{ .seq = 7, .hash = "cd" } },
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, optext.JOURNAL_HEADER);
    try encodeRecords(gpa, &text, &recs);
    const all = try parseJournal(gpa, ar, text.items, .shcomp);
    defer freeParsed(gpa, all);
    try expectRecs(&recs, all);
    const torn = try parseJournal(gpa, ar, text.items[0 .. text.items.len - 3], .shcomp);
    defer freeParsed(gpa, torn);
    try expectRecs(recs[0..5], torn);
    var tx_only: std.ArrayList(u8) = .empty;
    defer tx_only.deinit(gpa);
    try tx_only.appendSlice(gpa, optext.JOURNAL_HEADER);
    try encodeRecords(gpa, &tx_only, recs[0..3]);
    const cut = std.mem.lastIndexOf(u8, tx_only.items, "\ninverse").? + 1;
    const between = try parseJournal(gpa, ar, tx_only.items[0..cut], .shcomp);
    defer freeParsed(gpa, between);
    try expectRecs(recs[0..2], between);
    try std.testing.expectError(error.E028, parseJournal(gpa, ar, "schemify 1 lock\n", .shcomp));
}

test "analysis rebuilds stacks at the matching checkpoint" {
    const gpa = std.testing.allocator;
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    for ([_][]const u8{ "h1", "other" }) |hash| {
        const recs = try gpa.alloc(Parsed, 6);
        recs[0] = .{ .base = "h0" };
        recs[1] = .{ .tx = try testEntry(gpa, ar, 1, false) };
        recs[2] = .{ .tx = try testEntry(gpa, ar, 2, false) };
        recs[3] = .{ .undo = 2 };
        recs[4] = .{ .save = .{ .seq = 2, .hash = "h1" } };
        recs[5] = .{ .tx = try testEntry(gpa, ar, 3, false) };
        var an = try analyze(gpa, recs, hash, 16);
        defer an.deinit(gpa);
        try std.testing.expectEqual(1, an.tail.items.len);
        try std.testing.expectEqual(3, an.tail.items[0].tx.seq);
        try std.testing.expectEqual(4, an.next_seq);
        if (std.mem.eql(u8, hash, "h1")) {
            try std.testing.expect(an.matched);
            try std.testing.expectEqual(1, an.undo.items.len);
            try std.testing.expectEqual(1, an.undo.items[0].seq);
            try std.testing.expectEqual(1, an.redo.items.len);
            try std.testing.expectEqual(2, an.redo.items[0].seq);
        } else {
            try std.testing.expect(!an.matched);
            try std.testing.expectEqual(0, an.undo.items.len);
        }
    }
}
