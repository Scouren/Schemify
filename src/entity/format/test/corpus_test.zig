//! The fuzz corpora and goldens (tests/fixtures/format/): every `corpus/parse` input through the
//! parse oracle and against the parse / parsePrefix(0, 1, 2) output (every diagnostic's line, col,
//! record, code and detail, warnings, canonical bytes); every merge golden (corpus/merge3,
//! generated triples, hand-picked cases) against the merge3 text, conflict count and diff_text;
//! plus the merge3 fuzz oracle and the built-doc coordinates and id draws. Reads files with
//! `std.testing.io` (tests run from the repo root).

const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("../format.zig");
const common = @import("common.zig");
const roundtrip = @import("roundtrip_test.zig");

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

fn renderDiag(ar: Allocator, out: *std.ArrayList(u8), d: format.Diagnostic) !void {
    try out.print(
        ar,
        "{d} {d} {d} {s} {s}\n",
        .{ d.line, d.col, d.record, d.code.asStr(), d.detail },
    );
}

/// Renders a parse as the oracle does: `ok\n` + warnings + canonical text, or `err\n` + errors.
fn renderParse(ar: Allocator, data: []const u8, rank: ?u8) ![]const u8 {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var out: std.ArrayList(u8) = .empty;
    const parsed = if (rank) |r| format.parsePrefix(
        ar,
        data,
        r,
        &diags,
    ) else format.parse(ar, data, &diags);
    if (parsed) |doc| {
        try out.appendSlice(ar, "ok\n");
        for (doc.getWarnings()) |w| try renderDiag(ar, &out, w);
        try format.writeInto(ar, &doc, &out);
    } else |e| {
        if (e == error.OutOfMemory) return e;
        try out.appendSlice(ar, "err\n");
        for (diags.items) |d| try renderDiag(ar, &out, d);
    }
    return out.items;
}

/// Inputs seen so far in a golden file, by key.
const Inputs = std.StringHashMapUnmanaged([]const u8);

/// Checks every entry of one golden file; returns how many it compared. With SCHEMIFY_BLESS=1 the
/// file is written with what they are now instead.
fn checkGolden(arena: *std.heap.ArenaAllocator, name: []const u8) !usize {
    const ga = arena.allocator();
    const golden = try common.fixture(ga, name);
    var inputs: Inputs = .empty;
    var it: common.Golden = .{ .rest = golden };
    var checked: usize = 0;
    const bless = std.testing.environ.getPosix("SCHEMIFY_BLESS") != null;
    var now: std.ArrayList(u8) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    while (it.next()) |e| {
        _ = scratch.reset(.retain_capacity);
        const ar = scratch.allocator();
        const was = now.items.len;
        if (bless) try now.print(ga, "#{s} {d}\n{s}\n", .{ e.key, e.value.len, e.value });
        const sp = std.mem.indexOfScalar(u8, e.key, ' ').?;
        const op = e.key[0..sp];
        const key = e.key[sp + 1 ..];
        if (std.mem.startsWith(u8, op, "in")) {
            try inputs.put(ga, e.key, e.value);
            continue;
        }
        const got = try compute(ar, ga, &inputs, op, key) orelse {
            // Checked by "hand-picked cases" and roundtrip_test; every other entry is recomputed.
            const elsewhere = [_][]const u8{ "coords", "fresh_id", "docgen" };
            for (elsewhere) |x| {
                if (std.mem.eql(u8, op, x)) break;
            } else return error.UnknownGoldenEntry;
            continue;
        };
        errdefer std.debug.print("golden {s}: {s}\n", .{ name, e.key });
        checked += 1;
        if (!bless) {
            try expectEqualStrings(e.value, got);
            continue;
        }
        now.shrinkRetainingCapacity(was);
        try now.print(ga, "#{s} {d}\n{s}\n", .{ e.key, got.len, got });
    }
    if (bless) {
        const path = try std.mem.concat(ga, u8, &.{ "tests/fixtures/format/", name });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = now.items });
    }
    return checked;
}

fn input(ga: Allocator, inputs: *const Inputs, prefix: []const u8, key: []const u8) !?[]const u8 {
    const k = try std.mem.concat(ga, u8, &.{ prefix, " ", key });
    return inputs.get(k);
}

/// Recomputes one golden entry; null for entries this port does not recompute here.
fn compute(
    ar: Allocator,
    ga: Allocator,
    inputs: *const Inputs,
    op: []const u8,
    key: []const u8,
) !?[]const u8 {
    const eql = std.mem.eql;
    if (eql(u8, op, "parse") or std.mem.startsWith(u8, op, "prefix")) {
        const data = try input(ga, inputs, "in", key) orelse blk: {
            const path = try std.mem.concat(ar, u8, &.{ "corpus/parse/", key });
            break :blk try common.fixture(ar, path);
        };
        const rank: ?u8 = if (eql(u8, op, "parse")) null else op[6] - '0';
        if (rank == null) try roundtrip.parseOracle(ar, data);
        return try renderParse(ar, data, rank);
    }
    if (eql(u8, op, "merge") or eql(u8, op, "difftext")) {
        const o = try input(ga, inputs, "in-o", key);
        const a = (try input(ga, inputs, "in-a", key)).?;
        const b = (try input(ga, inputs, "in-b", key)).?;
        if (o == null) return try diffText(ar, a, b);
        var docs: [3]format.Document = undefined;
        for ([_][]const u8{ o.?, a, b }, &docs) |t, *d| {
            d.* = (try common.tryParse(ar, t)) orelse return "unparsed";
        }
        if (eql(u8, op, "difftext")) {
            var out: std.ArrayList(u8) = .empty;
            try format.diffText(ar, &docs[0], &docs[2], &out);
            return out.items;
        }
        try merge3Oracle(ar, &docs);
        const m = try common.merged(ar, &docs[0], &docs[1], &docs[2]);
        return try std.fmt.allocPrint(ar, "{d}\n{s}", .{ m.conflicts, m.text });
    }
    return null;
}

fn diffText(ar: Allocator, a: []const u8, b: []const u8) ![]const u8 {
    var da = (try common.tryParse(ar, a)) orelse return "unparsed";
    var db = (try common.tryParse(ar, b)) orelse return "unparsed";
    var out: std.ArrayList(u8) = .empty;
    try format.diffText(ar, &da, &db, &out);
    return out.items;
}

/// The merge3 fuzz oracle: a side equal to the base yields the other side's canonical text,
/// `diff(a, a)` is empty, `diff(o, b)` succeeds.
fn merge3Oracle(ar: Allocator, docs: *const [3]format.Document) !void {
    const o = &docs[0];
    const a = &docs[1];
    const b = &docs[2];
    try expectEqualStrings(try common.written(ar, a), (try common.merged(ar, o, a, o)).text);
    try expectEqualStrings(try common.written(ar, b), (try common.merged(ar, o, o, b)).text);
    var d = try format.diff(ar, a, a);
    try std.testing.expectEqual(@as(usize, 0), d.changes.items.len);
    var e = try format.diff(ar, o, b);
    d.deinit(ar);
    e.deinit(ar);
}

test "parse corpus matches the golden (oracle, diagnostics, canonical bytes, prefixes)" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(
        @as(usize, 2263 * 4),
        try checkGolden(&arena, "golden/corpus_parse.golden"),
    );
}

test "merge3 corpus and fixtures match the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try expect(try checkGolden(&arena, "golden/corpus_merge3.golden") >= 3 * 2 + 7 * 4);
}

test "generated merges match the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // 160 merges, plus a diff_text for each triple whose three sides parse.
    try expect(try checkGolden(&arena, "golden/generated.golden") >= 160 + 120);
}

test "hand-picked cases match the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try expect(try checkGolden(&arena, "golden/cases.golden") > 60);
    const ar = arena.allocator();
    const golden = try common.fixture(ar, "golden/cases.golden");
    var it: common.Golden = .{ .rest = golden };
    var coords: ?[]const u8 = null;
    var draws: ?[]const u8 = null;
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key, "coords built")) coords = e.value;
        if (std.mem.eql(u8, e.key, "fresh_id draws")) draws = e.value;
    }
    try expectEqualStrings(coords.?, try builtCoords(ar));
    try expectEqualStrings(draws.?, try idDraws(ar));
}

fn printCoords(ar: Allocator, out: *std.ArrayList(u8), xs: []const i32) !void {
    try out.append(ar, '[');
    for (xs, 0..) |x, i| {
        if (i > 0) try out.appendSlice(ar, ", ");
        try out.print(ar, "{d}", .{x});
    }
    try out.append(ar, ']');
}

/// `fieldCoords` / `valueCoords` of a built document and of its copy.
fn builtCoords(ar: Allocator) ![]const u8 {
    var d = try format.Document.init(ar, .shbench);
    _ = try d.beginRecord(ar, .wire);
    try d.pushField(ar, "0abc");
    try d.pushField(ar, "1.50");
    try d.pushFieldCoord(ar, -2500);
    try d.pushFieldCoord(ar, 7);
    try d.pushField(ar, "3");
    _ = try d.beginRecord(ar, .inst);
    try d.pushField(ar, "1abc");
    try d.pushField(ar, "./x");
    _ = try d.pushAttr(ar, "at");
    try d.pushValueCoord(ar, 12_000);
    try d.pushValue(ar, "4");
    try d.pushValue(ar, "R0");
    var c = try format.Document.init(ar, .shbench);
    _ = try c.copyRecord(ar, &d, 1);
    _ = try c.copyRecord(ar, &d, 2);
    var out: std.ArrayList(u8) = .empty;
    for (
        [_][]const i32{ d.fieldCoords(1), d.valueCoords(0), c.fieldCoords(1), c.valueCoords(0) },
        0..,
    ) |xs, i| {
        if (i > 0) try out.append(ar, ' ');
        try printCoords(ar, &out, xs);
    }
    try out.append(ar, '\n');
    try format.writeInto(ar, &c, &out);
    return out.items;
}

const Never = struct {
    /// Never taken: draws the raw sequence.
    pub fn isTaken(_: Never, _: []const u8) bool {
        return false;
    }
};

/// The first four `freshId` draws for seeds 0..9, then one import draw.
fn idDraws(ar: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..10) |seed| {
        var rng: format.IdRng = .init(seed);
        for (0..4) |_| {
            const id = format.freshId(&rng, Never{});
            try out.appendSlice(ar, &id.bytes);
            try out.append(ar, ' ');
        }
        try out.append(ar, '\n');
    }
    var rng = format.IdRng.forImport("lib/a.sch", 3);
    const id = format.freshId(&rng, Never{});
    try out.appendSlice(ar, &id.bytes);
    try out.append(ar, '\n');
    return out.items;
}

test "merge3 corpus files pass the merge oracle" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    var dir = try std.Io.Dir.cwd().openDir(
        std.testing.io,
        "tests/fixtures/format/corpus/merge3",
        .{ .iterate = true },
    );
    defer dir.close(std.testing.io);
    var walk = dir.iterate();
    var n: usize = 0;
    while (try walk.next(std.testing.io)) |entry| {
        const data = try dir.readFileAlloc(std.testing.io, entry.name, ar, .limited(1 << 20));
        // The `splitn(3, NUL)`: base, ours, then everything after the second NUL.
        const first = std.mem.indexOfScalar(u8, data, 0) orelse continue;
        const second = std.mem.indexOfScalarPos(u8, data, first + 1, 0) orelse continue;
        const o = data[0..first];
        const a = data[first + 1 .. second];
        const b = data[second + 1 ..];
        var docs: [3]format.Document = undefined;
        var all = true;
        for ([_][]const u8{ o, a, b }, &docs) |t, *d| {
            d.* = (try common.tryParse(ar, t)) orelse {
                all = false;
                break;
            };
        }
        if (all) {
            _ = try common.merged(ar, &docs[0], &docs[1], &docs[2]);
            try merge3Oracle(ar, &docs);
        }
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), n);
}
