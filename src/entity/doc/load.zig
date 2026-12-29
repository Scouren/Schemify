//! A parsed format model -> a document's tables (load), the tables -> a format model (save), and
//! the rebuild that does both to drop garbage (compaction). Format (newer versions read-only)
//! (`W001`, `E024`, `E042`);
//!
//! Load: header attributes -> one `pushRow` per record -> `reidDups` (`W001`, deterministic
//! ids from `IdRng.forImport`) -> `loadDiags` (`E024`, `E042`). Never fails on content;
//! allocation failure frees the partial document. Save: header, every table in rank order,
//! end-of-file comments; the format writer sorts ranks 3 and 6.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const document = @import("document.zig");
const tables = @import("tables.zig");
const pool_mod = @import("pool.zig");
const strings_mod = @import("strings.zig");
const code_mod = @import("code.zig");
const Document = document.Document;
const TableId = tables.TableId;
const Loc = tables.Loc;
const Diag = code_mod.Diag;

/// Loads a standalone document from file text (an older revision for the visual diff). No
/// project, no journal; load findings are dropped. `error.Invalid`: `why` holds the
/// reader's first diagnostic as one line (`"unreadable"` if none), or `"a newer format
/// version"` when the document would be read-only.
pub fn fromText(
    gpa: Allocator,
    text: []const u8,
    origin: u64,
    why: *std.ArrayList(u8),
) (Allocator.Error || error{Invalid})!Document {
    assert(why.items.len == 0);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var src = format.parse(gpa, text, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            if (diags.items.len == 0) {
                try why.appendSlice(gpa, "unreadable");
            } else {
                try why.print(gpa, "{f}", .{diags.items[0]});
            }
            return error.Invalid;
        },
    };
    defer src.deinit(gpa);
    var doc = try fromFormat(gpa, &src, origin, null);
    if (doc.readOnly()) {
        doc.deinit(gpa);
        try why.appendSlice(gpa, "a newer format version");
        return error.Invalid;
    }
    assert(doc.kind == src.fileKind());
    return doc;
}

/// Loads tables from a parsed cell-file model, re-iding `W001` duplicates and appending
/// semantic findings to `diags` (when given).
pub fn fromFormat(
    gpa: Allocator,
    src: *const format.Document,
    origin: u64,
    diags: ?*std.ArrayList(Diag),
) Allocator.Error!Document {
    assert(src.recordCount() >= 1);
    var doc: Document = .init(src.fileKind(), origin);
    errdefer doc.deinit(gpa);
    doc.version = src.getVersion();
    if (doc.readOnly()) doc.newer = try gpa.dupe(u8, src.src);
    try doc.by_id.ensureTotalCapacity(gpa, src.recordCount());
    try doc.scratch.fillFormat(gpa, src, 0);
    const hv = doc.scratch.view(.header);
    assert(hv.verbatim.len == 0);
    assert(hv.comments.len == 0);
    doc.header = try doc.pool.pushAttrs(gpa, &hv, &.{}, &doc.strings);
    const locs = try gpa.alloc(?Loc, src.recordCount());
    defer gpa.free(locs);
    locs[0] = null;
    for (1..src.recordCount()) |ri| {
        const r: u32 = @intCast(ri);
        const rk = src.recordKind(r);
        const t = TableId.of(rk) orelse {
            assert(rk == .unknown); // cell files hold only cell kinds
            doc.unknown_records += 1;
            locs[r] = null;
            continue;
        };
        try doc.scratch.fillFormat(gpa, src, r);
        const view = doc.scratch.view(rk);
        locs[r] = try doc.pushRow(gpa, t, &view);
    }
    const eof = src.eofComments();
    try doc.eof_comments.ensureTotalCapacity(gpa, eof.len());
    for (0..eof.len()) |i| doc.eof_comments.appendAssumeCapacity(try doc.strings.intern(
        gpa,
        eof.get(i),
    ));
    try reidDups(&doc, gpa, src, locs, diags);
    if (diags) |d| try loadDiags(&doc, gpa, d);
    doc.log.rows.clearRetainingCapacity(); // a loaded document starts its log empty
    doc.log.start = 0;
    doc.strings.settle();
    assert(doc.unknown_records == 0 or doc.readOnly());
    return doc;
}

/// Builds the format model of this document (instances write `at` then `name` first).
/// Asserts the document is not read-only. The caller frees the result.
pub fn toFormat(doc: *const Document, gpa: Allocator) Allocator.Error!format.Document {
    assert(!doc.readOnly());
    var out = try format.Document.init(gpa, doc.kind);
    errdefer out.deinit(gpa);
    const sink: pool_mod.FormatSink = .{ .doc = &out, .gpa = gpa };
    try pool_mod.emitAttrs(doc.header, &doc.strings, &doc.pool, sink);
    inline for (TableId.ALL) |t| {
        const tab = doc.tableConst(t);
        for (0..tab.len) |r| try tables.Ops(t).emit(tab, r, &doc.strings, &doc.pool, sink);
    }
    for (doc.eof_comments.items) |c| try out.pushEofComment(gpa, doc.strings.get(c));
    assert(out.fileKind() == doc.kind);
    return out;
}

/// Returns whether garbage is at least `k` times the live data (and at least `k`*2^16
/// entries), or the arena outgrew its load by `k`: `compact` is due. O(1).
pub fn compactDue(doc: *const Document, k: u32) bool {
    assert(k >= 1);
    const dead: u64 = doc.pool.dead;
    const size: u64 = doc.pool.size();
    assert(dead <= size);
    const pool_due = dead >= @as(u64, k) << 16 and dead * (k + 1) >= size * k;
    return pool_due or doc.strings.outgrown(k);
}

/// Rebuilds the arena and pool from the live rows. Row order and ids are kept; every
/// `Sym` and `Span` changes and the change log breaks (readers rebuild). O(document).
pub fn compact(doc: *Document, gpa: Allocator) Allocator.Error!void {
    var fd = try toFormat(doc, gpa);
    defer fd.deinit(gpa);
    var rebuilt = try fromFormat(gpa, &fd, doc.log.origin, null);
    assert(rebuilt.instances.len == doc.instances.len);
    rebuilt.log.deinit(gpa);
    rebuilt.log = doc.log;
    rebuilt.log.breakHere();
    doc.log = .init(doc.log.origin);
    doc.deinit(gpa);
    doc.* = rebuilt;
    assert(doc.pool.dead == 0);
    assert(!compactDue(doc, 1));
}

/// Gives every `W001` duplicate a fresh id, deterministically (seeded from the old id
/// text and the duplicate's ordinal), so reloading the same bytes yields the same ids.
fn reidDups(
    doc: *Document,
    gpa: Allocator,
    src: *const format.Document,
    locs: []const ?Loc,
    diags: ?*std.ArrayList(Diag),
) Allocator.Error!void {
    assert(locs.len == src.recordCount());
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (src.getWarnings(), 0..) |w, ordinal| {
        assert(w.code == .W001);
        const loc = locs[w.record] orelse continue;
        var rec = try doc.record(arena, loc);
        var rng = format.IdRng.forImport(rec.fields[0], @intCast(ordinal));
        const new = format.freshId(&rng, document.Taken{ .doc = doc });
        rec.fields[0] = try arena.dupe(u8, new.asStr());
        try doc.replaceRow(gpa, loc, &rec);
        // tidy: allow(allocation-in-loop) per duplicate id: rare
        if (diags) |d| try d.append(
            gpa,
            .{ .code = .W001, .line = w.line, .detail = "duplicate id re-assigned" },
        );
    }
    assert(src.getWarnings().len < 1 << 30);
}

/// Findings the format layer cannot see: duplicate override keys on one instance
/// (`E024`, `inherit` keyed by its pin) and dangling in-file references (`E042`).
fn loadDiags(
    doc: *const Document,
    gpa: Allocator,
    diags: *std.ArrayList(Diag),
) Allocator.Error!void {
    const inherit = doc.strings.find("inherit");
    for (doc.instances.items(.attrs)) |sp| {
        if (dupKeys(doc, sp, inherit)) {
            // tidy: allow(allocation-in-loop) per bad instance: rare
            try diags.append(
                gpa,
                .{ .code = .E024, .line = 0, .detail = "instance overrides the same key twice" },
            );
        }
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const list = try doc.dangling(arena_state.allocator());
    for (list) |_| {
        // tidy: allow(allocation-in-loop) per dangling ref: rare
        try diags.append(
            gpa,
            .{ .code = .E042, .line = 0, .detail = "reference to a record that does not exist" },
        );
    }
    for (diags.items) |d| assert(!d.code.isWarning() or d.code == .W001);
    assert(diags.items.len >= list.len);
}

/// Returns whether two attribute lines of `sp` share a key (`inherit` lines by pin too).
fn dupKeys(doc: *const Document, sp: pool_mod.Span, inherit: ?strings_mod.Sym) bool {
    assert(sp.end() <= doc.pool.attr_key.items.len);
    const keys = doc.pool.attr_key.items;
    assert(sp.start <= sp.end());
    // ponytail: O(n^2) over one instance's lines (a handful); a set if instances grow huge.
    for (sp.start..sp.end()) |i| {
        for (sp.start..i) |j| {
            if (keys[i] != keys[j]) continue;
            if (inherit == null or keys[i] != inherit.?) return true;
            const a = doc.pool.values(@intCast(i));
            const b = doc.pool.values(@intCast(j));
            const pa: ?strings_mod.Sym = if (a.len > 0) a[0] else null;
            const pb: ?strings_mod.Sym = if (b.len > 0) b[0] else null;
            if (pa == pb) return true;
        }
    }
    return false;
}

test "replaced coordinates are garbage and compact away" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    var doc: Document = .init(.shcomp, 1);
    defer doc.deinit(gpa);
    const loc = try doc.insert(gpa, &try testPoly(ar, 0), null);
    const dead = doc.pool.dead;
    _ = try doc.put(gpa, loc, &try testPoly(ar, 1));
    try std.testing.expectEqual(256, doc.pool.dead - dead);
    for (2..1000) |k| {
        _ = try doc.put(gpa, loc, &try testPoly(ar, @intCast(k)));
        if (compactDue(&doc, 1)) try compact(&doc, gpa);
    }
    try std.testing.expect(doc.pool.coords.items.len <= 2 * (1 << 16) + 512);
    const want = try testPoly(ar, 999);
    try std.testing.expect((try doc.record(ar, loc)).eql(&want));
}

test "replaced strings are garbage and compact away" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    var doc: Document = .init(.shcomp, 1);
    defer doc.deinit(gpa);
    const loc = try doc.insert(gpa, &try testProse(ar, 0), null);
    for (1..200) |k| {
        _ = try doc.put(gpa, loc, &try testProse(ar, k));
        if (compactDue(&doc, 1)) try compact(&doc, gpa);
    }
    try std.testing.expect(doc.strings.len() <= 32);
    const want = try testProse(ar, 199);
    try std.testing.expect((try doc.record(ar, loc)).eql(&want));
}

fn testPoly(ar: Allocator, dx: i32) !@import("record.zig").RecordBuf {
    var r = try @import("record.zig").RecordBuf.init(.shape).field(ar, "0abcde");
    r = try r.field(ar, "poly");
    for (0..256) |i| r = try r.field(
        ar,
        // tidy: allow(allocation-in-loop) test helper: 256 fields in the test arena
        try std.fmt.allocPrint(ar, "{d}", .{@as(i32, @intCast(i)) + dx}),
    );
    return r;
}

fn testProse(ar: Allocator, k: usize) !@import("record.zig").RecordBuf {
    const r = try @import("record.zig").RecordBuf.init(.prose).field(ar, "0abcde");
    const big = try ar.alloc(u8, 1 << 16);
    @memset(big, 'x');
    return r.verbatimLine(ar, try std.fmt.allocPrint(ar, "{d} {s}", .{ k, big }));
}
