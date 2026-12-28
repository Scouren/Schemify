//! Selection oracles: the `unselect_is_the_set_difference_on_both_paths` (64 xorshift rounds
//! against a naive set difference, odd rounds adding an undrawn key; over a synthetic scene instead
//! of the `ota` fixture's), `select`/`setEnds` rules, and the clip golden
//! `tests/fixtures/editor/clip.golden`. Runs from the repository root.

const std = @import("std");
const assert = std.debug.assert;
const t = std.testing;
const sel_mod = @import("selection.zig");
const clip = sel_mod.clip;
const ObjKey = sel_mod.ObjKey;
const End = sel_mod.End;

const Rng = struct {
    s: u64 = 0x9e37_79b9,
    fn next(r: *Rng, m: u32) u32 {
        assert(m > 0);
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return @intCast(r.s % m);
    }
};

test "unselect is the set difference on both paths" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const n: u32 = 300;
    const keys = try ar.alloc(ObjKey, n);
    for (keys, 0..) |*k, i| k.* = .init(if (i % 3 == 0) .wires else .instances, @intCast(i * 7));
    const ghost: ObjKey = .init(.wires, std.math.maxInt(u32));
    var rng: Rng = .{};
    var table: sel_mod.Selection = .{};
    defer table.deinit(t.allocator);
    for (0..64) |round| {
        var picked: std.ArrayList(ObjKey) = .empty;
        for (0..rng.next(n)) |_| try picked.append(ar, keys[rng.next(n)]);
        if (round % 2 == 1) try picked.append(ar, ghost); // not drawn: the fallback path
        _ = try table.select(t.allocator, 0, picked.items);
        const sel = table.keys(0);
        const hits = try ar.alloc(u32, rng.next(n));
        for (hits) |*h| h.* = rng.next(n);
        var want: std.ArrayList(ObjKey) = .empty;
        for (sel) |k| {
            const gone = for (hits) |h| {
                if (keys[h] == k) break true;
            } else false;
            if (!gone) try want.append(ar, k);
        }
        // Without the ghost the scene's selected set is current: the bitset path too.
        var bits: ?[]u64 = null;
        if (round % 2 == 0) {
            const b = try ar.alloc(u64, (n + 63) / 64);
            @memset(b, 0);
            for (keys, 0..) |k, i| {
                if (std.sort.binarySearch(ObjKey, sel, k, order) == null) continue;
                b[i / 64] |= @as(u64, 1) << @intCast(i % 64);
            }
            bits = b;
        }
        inline for (.{ false, true }) |fast| {
            if (!fast or bits != null) {
                var got: std.ArrayList(ObjKey) = .empty;
                const view: sel_mod.SceneView = .{
                    .obj_keys = keys,
                    .selected = if (fast) bits else null,
                };
                try sel_mod.unselected(&got, ar, ar, sel, hits, view);
                std.mem.sort(ObjKey, got.items, {}, ObjKey.lessThan);
                try t.expectEqualSlices(ObjKey, want.items, got.items);
                const has_ghost = std.mem.indexOfScalar(ObjKey, got.items, ghost) != null;
                try t.expectEqual(round % 2 == 1, has_ghost);
            }
        }
    }
}

fn order(a: ObjKey, b: ObjKey) std.math.Order {
    return std.math.order(@backingInt(a), @backingInt(b));
}

test "select sorts, dedups and reports change; ends keep wires only" {
    var s: sel_mod.Selection = .{};
    defer s.deinit(t.allocator);
    const a: ObjKey = .init(.wires, 2);
    const b: ObjKey = .init(.instances, 9);
    try t.expect(try s.select(t.allocator, 3, &.{ a, b, a }));
    try t.expectEqualSlices(ObjKey, &.{ b, a }, s.keys(3));
    try t.expect(!try s.select(t.allocator, 3, &.{ a, b }));
    try t.expectEqual(@as(usize, 0), s.keys(1).len);
    const ends = [_]End{
        .{ .obj = a, .at = .{ 10, 0 } },
        .{ .obj = b, .at = .{ 0, 0 } },
        .{ .obj = a, .at = .{ 0, 0 } },
        .{ .obj = a, .at = .{ 10, 0 } },
    };
    try s.setEnds(t.allocator, 3, &ends);
    try t.expectEqual(@as(usize, 2), s.ends(3).len);
    try t.expectEqual(@as(i32, 0), s.ends(3)[0].at[0]);
    try t.expect(s.clear(3));
    try t.expect(!s.clear(3));
}

test "pivot is the snapped centroid, bbox the union" {
    try t.expectEqual(sel_mod.Pt{ 7, 7 }, sel_mod.pivot(&.{}, 10, .{ 7, 7 }));
    const two = [_]sel_mod.Pt{ .{ 0, 0 }, .{ 30, 0 } };
    try t.expectEqual(sel_mod.Pt{ 20, 0 }, sel_mod.pivot(&two, 10, .{ 0, 0 }));
    try t.expectEqual(@as(i32, -20), sel_mod.snap(-15, 10)); // half away from zero
    try t.expectEqual(@as(i32, 0), sel_mod.snap(std.math.nan(f64), 10));
    try t.expectEqual(@as(i32, std.math.maxInt(i32)), sel_mod.snap(1e300, 10));
    const b = sel_mod.bbox(&.{ .{ 0, 0, 5, 5 }, .{ -3, 2, 1, 9 } }).?;
    try t.expectEqual([4]i32{ -3, 0, 5, 9 }, b);
    try t.expectEqual(@as(?[4]i32, null), sel_mod.bbox(&.{}));
}

fn readFixture(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    const dirs = [_][]const u8{
        "tests/fixtures/editor/clip/",
        "tests/fixtures/format/",
        "tests/fixtures/format/corpus/parse/",
    };
    var buf: [256]u8 = undefined;
    for (dirs) |d| {
        const path = try std.fmt.bufPrint(&buf, "{s}{s}", .{ d, name });
        return std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(1 << 22)) catch continue;
    }
    return error.FileNotFound;
}

test "clip decode then encode matches the golden (clip.golden)" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const golden = try std.Io.Dir.cwd().readFileAlloc(
        t.io,
        "tests/fixtures/editor/clip.golden",
        ar,
        .limited(1 << 22),
    );
    var sections = std.mem.splitSequence(u8, golden[3..], "\n== ");
    var n: usize = 0;
    while (sections.next()) |sec| : (n += 1) {
        const nl = std.mem.indexOfScalar(u8, sec, '\n') orelse sec.len;
        const name = sec[0..nl];
        const want = if (nl < sec.len) sec[nl + 1 ..] else "";
        const raw = try readFixture(ar, name);
        // The oracle read with `read_to_string(..).unwrap_or_default()`: invalid UTF-8 is "".
        const input = if (std.unicode.utf8ValidateSlice(raw)) raw else "";
        var got: std.Io.Writer.Allocating = .init(ar);
        switch (try clip.decode(ar, input)) {
            .err => |e| {
                try got.writer.print("ERR {s}\n", .{e});
            },
            .ok => |recs| try got.writer.writeAll(try clip.encode(ar, ar, recs)),
        }
        const g = got.written();
        // Sections are split on "\n== ", which eats the newline that ends each output.
        const trimmed = if (sections.peek() != null) g[0 .. g.len - 1] else g;
        t.expectEqualStrings(want, trimmed) catch |e| {
            std.debug.print("clip golden: {s}\n", .{name});
            return e;
        };
    }
    try t.expect(n > 100);
}
