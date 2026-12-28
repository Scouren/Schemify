//! Round-trip oracles: `parse(write(d)) == d`, `write(parse(s)) == s` for canonical `s`, rank-3
//! reorders are invisible, messy whitespace canonicalizes, the coordinate column equals the parsed
//! text, and the reader is total on spliced junk. The proptest seeds become a loop over seeds
//! 0..512; the generator itself is pinned by generated.golden.

const std = @import("std");
const format = @import("../format.zig");
const common = @import("common.zig");
const docgen = @import("docgen.zig");

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const Rng = common.Rng;
const SEEDS = 512;

fn kindOf(seed: u64) format.FileKind {
    return if (seed % 2 == 0) .shcomp else .shbench;
}

const RANK3 = [_][]const u8{
    "inst",
    "wire",
    "label",
    "port",
    "noconn",
    "text",
    "constraint",
    "waive",
};

fn isRank3(chunk: []const []const u8) bool {
    const w = common.chunkWord(chunk);
    for (RANK3) |r| if (std.mem.eql(u8, r, w)) return true;
    return false;
}

test "generator matches the golden (docgen and messy hashes)" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const golden = try common.fixture(gpa, "golden/generated.golden");
    defer gpa.free(golden);
    var it: common.Golden = .{ .rest = golden };
    var checked: usize = 0;
    while (it.next()) |e| {
        if (!std.mem.startsWith(u8, e.key, "docgen ")) continue;
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        const seed = try std.fmt.parseInt(u64, e.key[7..], 10);
        var rng: Rng = .init(seed);
        var doc = try docgen.genDoc(ar, &rng, kindOf(seed));
        const t = try common.written(ar, &doc);
        const noisy = try common.messy(ar, &rng, t);
        var buf: [40]u8 = undefined;
        const got = try std.fmt.bufPrint(&buf, "{x:0>16} {x:0>16}", .{
            format.fnv1a64(format.FNV_OFFSET, t), format.fnv1a64(format.FNV_OFFSET, noisy),
        });
        errdefer std.debug.print("seed {d}:\n{s}\n", .{ seed, t });
        try expectEqualStrings(e.value, got);
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, SEEDS), checked);
}

test "parse of write is identity" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        var rng: Rng = .init(seed);
        var doc = try docgen.genDoc(ar, &rng, kindOf(seed));
        const t = try common.written(ar, &doc);
        var p = try common.parsed(ar, t);
        try expect(format.eql(&p, &doc));
        try expect(p.getWarnings().len == 0);
        try expectEqualStrings(t, try common.written(ar, &p));
    }
}

test "rank3 permutation is invisible" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        var rng: Rng = .init(seed);
        var doc = try docgen.genDoc(ar, &rng, kindOf(seed));
        const t = try common.written(ar, &doc);
        const parts = try common.chunks(ar, t);
        const n = parts.chunks.len;
        var first: usize = 0;
        while (first < n and !isRank3(parts.get(first))) first += 1;
        var end = first;
        while (end < n and isRank3(parts.get(end))) end += 1;
        const order = try ar.alloc(usize, n);
        for (order, 0..) |*o, i| o.* = i;
        rng.shuffle(usize, order[first..end]);
        var s: std.ArrayList(u8) = .empty;
        for (order) |ci| for (parts.get(ci)) |line| {
            try s.appendSlice(ar, line);
            try s.append(ar, '\n');
        };
        var p = try common.parsed(ar, s.items);
        try expectEqualStrings(t, try common.written(ar, &p));
    }
}

test "noncanonical whitespace canonicalizes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        var rng: Rng = .init(seed);
        var doc = try docgen.genDoc(ar, &rng, kindOf(seed));
        const t = try common.written(ar, &doc);
        var p = try common.parsed(ar, try common.messy(ar, &rng, t));
        try expectEqualStrings(t, try common.written(ar, &p));
    }
}

/// Asserts the coordinate column of every known record against its texts.
fn coordsMatch(doc: *const format.Document) !void {
    for (1..doc.recordCount()) |ri| {
        const r: u32 = @intCast(ri);
        const kind = doc.recordKind(r);
        if (kind == .unknown) continue;
        const sch = kind.schema();
        try checkCoords(sch.fields, doc.fieldTexts(r), doc.fieldCoords(r));
        const range = doc.attrs(r);
        var a = range.start;
        while (a < range.end) : (a += 1) {
            const hit = sch.attr(doc.attrKey(a)) orelse continue;
            try checkCoords(hit.schema.shape, doc.attrValues(a), doc.valueCoords(a));
        }
    }
}

fn checkCoords(shape: format.Shape, texts: format.Texts, milli: []const i32) !void {
    try std.testing.expectEqual(texts.len(), milli.len);
    for (milli, 0..) |m, i| {
        const ty = shape.ty(i);
        const coord = ty != null and ty.? == .coord;
        const want: i32 = if (coord) try format.parseCoord(texts.get(i)) else 0;
        try std.testing.expectEqual(want, m);
    }
}

test "coordinate column equals the parsed text" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        var rng: Rng = .init(seed);
        var doc = try docgen.genDoc(ar, &rng, kindOf(seed));
        const t = try common.written(ar, &doc);
        const noisy = try common.messy(ar, &rng, t);
        for ([_][]const u8{ t, noisy }) |x| {
            var p = try common.parsed(ar, x);
            try coordsMatch(&p);
        }
    }
}

/// The parse fuzz oracle: accepted input writes a text that re-parses to a fixed point;
/// rejected input has 1-64 errors and no warning; `parsePrefix(_, 1)` never fails hard.
pub fn parseOracle(ar: std.mem.Allocator, data: []const u8) !void {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    if (format.parse(ar, data, &diags)) |doc| {
        const t = try common.written(ar, &doc);
        var again = try common.parsed(ar, t);
        try expectEqualStrings(t, try common.written(ar, &again));
    } else |e| {
        try std.testing.expectEqual(error.Invalid, e);
        try expect(diags.items.len > 0);
        try expect(diags.items.len <= 64);
        for (diags.items) |d| try expect(!d.code.isWarning());
    }
    diags.clearRetainingCapacity();
    _ = format.parsePrefix(
        ar,
        data,
        1,
        &diags,
    ) catch |e| try std.testing.expectEqual(error.Invalid, e);
}

test "reader is total" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        var rng: Rng = .init(seed);
        var doc = try docgen.genDoc(ar, &rng, kindOf(seed));
        var junk_rng: Rng = .init(seed ^ 0xa5a5);
        const junk = try ar.alloc(u8, @intCast(junk_rng.below(64)));
        for (junk) |*j| j.* = @truncate(junk_rng.next());
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.appendSlice(ar, try common.written(ar, &doc));
        const at: usize = @intCast(rng.below(bytes.items.len + 1));
        const cut = @min(at + @as(usize, @intCast(rng.below(8))), bytes.items.len);
        try bytes.replaceRange(ar, at, cut - at, junk);
        try parseOracle(ar, bytes.items);
        try parseOracle(ar, junk);
    }
}

test "unknown records survive in newer versions" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const t = "schemify 2 shbench\n\nfuture 1 2\n  knob 3\n  | raw\n\ninst 0abc ./x\n" ++
        "  at 0 0 R0\n  name X1\n\nhologram zz\n\nwire 1abc 0 0 1 0\n";
    var doc = try common.parsed(ar, t);
    try expectEqualStrings("future", doc.recordWord(1));
    const want = "schemify 2 shbench\n\nfuture 1 2\n  knob 3\n  | raw\n\ninst 0abc ./x\n" ++
        "  at 0 0 R0\n  name X1\n\nwire 1abc 0 0 1 0\n\nhologram zz\n";
    try expectEqualStrings(want, try common.written(ar, &doc));
    var again = try common.parsed(ar, want);
    try expectEqualStrings(want, try common.written(ar, &again));
}

test "attributes keep order with unknown ones last" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    var doc = try common.parsed(
        ar,
        "schemify 1 shprim\n  pdk sky130\n  doc d\n\npin A in 0 0\n  zz 1\n  domain real\n" ++
            "impl sp spice\n",
    );
    try expectEqualStrings(
        "schemify 1 shprim\n  doc d\n  pdk sky130\n\npin A in 0 0\n  domain real\n  zz 1\n\n" ++
            "impl sp spice\n",
        try common.written(ar, &doc),
    );
}

test "values borrow unless escaped" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const t = "schemify 1 config\n\nset a \"x y\"\nset b \"q\\\"q\"\n";
    var doc = try common.parsed(ar, t);
    try expectEqualStrings("x y", doc.field(1, 1).?);
    try expectEqualStrings("q\"q", doc.field(2, 1).?);
    try expect(doc.fieldSpans(1)[1].srcOffset() != null);
    try expect(doc.fieldSpans(2)[1].srcOffset() == null);
    try expectEqualStrings(t, try common.written(ar, &doc));
}
