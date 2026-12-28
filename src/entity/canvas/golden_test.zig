//! Goldens (tests/fixtures/canvas/PROVENANCE): `palette.bin` and `index.bin` (exact
//! `PrimIndex.query` answers over four tables the tests rebuild with the same generator: built
//! once, every kind with kills, followed through edits, empty/dead).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;

const canvas = @import("canvas.zig");
const index_test = @import("index_test.zig");
const row = @import("row.zig");
const Rng = @import("prims_test.zig").Rng;

const CanvasPrims = canvas.CanvasPrims;
const Palette = canvas.Palette;

const Reader = struct {
    b: []const u8,
    at: usize = 0,

    fn int(r: *Reader, comptime T: type) T {
        const n = @sizeOf(T);
        assert(r.at + n <= r.b.len);
        const v = std.mem.readInt(T, r.b[r.at..][0..n], .little);
        r.at += n;
        return v;
    }

    fn opt(r: *Reader) ?u32 {
        const some = r.int(u8);
        const v = r.int(u32);
        assert(some <= 1);
        return if (some == 1) v else null;
    }

    fn palette(r: *Reader) Palette {
        var p: Palette = undefined;
        for (&p.color) |*c| c.* = r.int(u32);
        for (&p.width) |*w| w.* = @bitCast(r.int(u32));
        p.fill = r.int(u64);
        p.background = r.int(u32);
        p.grid = r.int(u32);
        return p;
    }

    fn styles(r: *Reader) canvas.Styles {
        var s: canvas.Styles = .{};
        for (&s.layer) |*c| c.* = r.opt();
        s.grid = r.opt();
        s.sel = r.opt();
        for (&s.role) |*c| c.* = r.opt();
        s.role_grid = r.opt();
        s.role_select = r.opt();
        for (&s.decor) |*c| c.* = r.opt();
        for (&s.diff) |*c| c.* = r.opt();
        return s;
    }
};

fn fixture(gpa: Allocator, name: []const u8) ![]u8 {
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/canvas/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(1 << 24));
}

fn expectPalette(want: Palette, got: Palette) !void {
    try testing.expectEqualSlices(u32, &want.color, &got.color);
    for (want.width, got.width) |w, g| {
        const wb: u32 = @bitCast(w);
        const gb: u32 = @bitCast(g);
        try testing.expectEqual(wb, gb);
    }
    try testing.expectEqual(want.fill, got.fill);
    try testing.expectEqual(want.background, got.background);
    try testing.expectEqual(want.grid, got.grid);
}

test "canvas palettes preserve the reference themes and use removed colors for move ghosts" {
    const gpa = testing.allocator;
    const b = try fixture(gpa, "palette.bin");
    defer gpa.free(b);
    var r: Reader = .{ .b = b };
    try expectPalette(r.palette(), Palette.xschemDark());
    for (0..2) |light| {
        const s = r.styles();
        var want = r.palette();
        // New review colors preserve the theme's removed hue at the old position.
        const layer = canvas.layer;
        want.color[layer.DIFF_GHOST] = (want.color[layer.DIFF_DEL] & 0xffffff00) | 0x88;
        const sel = r.int(u32);
        const got = Palette.themed(&s);
        try expectPalette(want, got.palette);
        try testing.expectEqual(sel, got.sel);
        // The modern canvas, not xschem's black.
        if (light == 0) try testing.expectEqual(@as(u32, 0x16181cff), got.palette.background);
    }
    try testing.expectEqual(b.len, r.at);
}

/// Runs the `n` queries recorded at `r` against `ix` over `t` and compares every row list.
fn expectQueries(
    gpa: Allocator,
    r: *Reader,
    t: *const CanvasPrims,
    ix: *const canvas.PrimIndex,
) !void {
    var got: canvas.Rows = .{};
    defer got.deinit(gpa);
    const n = r.int(u32);
    for (0..n) |_| {
        var b: [4]i32 = undefined;
        for (&b) |*v| v.* = r.int(i32);
        try ix.query(gpa, t, b, &got);
        for (got.kinds) |list| {
            const len = r.int(u32);
            try testing.expectEqual(len, list.items.len);
            for (list.items) |v| try testing.expectEqual(r.int(u32), v);
        }
    }
}

test "index queries equal the golden" {
    const gpa = testing.allocator;
    const b = try fixture(gpa, "index.bin");
    defer gpa.free(b);
    var r: Reader = .{ .b = b };
    {
        var rng: Rng = .init(0x9e37_79b9_7f4a_7c15);
        var t = try index_test.scatter(gpa, &rng, 3000, 4);
        defer t.deinit(gpa);
        try t.line(gpa, .{ .x0 = -5_000_000, .y0 = 0, .x1 = 5_000_000, .y1 = 0, .layer = 1 });
        var ix = try canvas.PrimIndex.build(gpa, &t);
        defer ix.deinit(gpa);
        try expectQueries(gpa, &r, &t, &ix);
    }
    {
        var rng: Rng = .init(0xdead_beef_cafe_f00d);
        var t = try index_test.scatter(gpa, &rng, 6000, 6);
        defer t.deinit(gpa);
        for (0..300) |_| {
            const kind: canvas.Table = @fromBackingInt(@intCast(rng.next(6)));
            const n = row.len(&t, kind);
            if (n > 0) try t.kill(gpa, kind, @intCast(rng.next(n)));
        }
        var ix = try canvas.PrimIndex.build(gpa, &t);
        defer ix.deinit(gpa);
        try expectQueries(gpa, &r, &t, &ix);
    }
    try followed(gpa, &r);
    var empty: CanvasPrims = .{};
    defer empty.deinit(gpa);
    var ix_empty = try canvas.PrimIndex.build(gpa, &empty);
    defer ix_empty.deinit(gpa);
    try expectQueries(gpa, &r, &empty, &ix_empty);
    var dead: CanvasPrims = .{};
    defer dead.deinit(gpa);
    try dead.line(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10, .layer = 1 });
    try dead.kill(gpa, .lines, 0);
    var ix_dead = try canvas.PrimIndex.build(gpa, &dead);
    defer ix_dead.deinit(gpa);
    try expectQueries(gpa, &r, &dead, &ix_dead);
    try testing.expectEqual(b.len, r.at);
}

fn followed(gpa: Allocator, r: *Reader) !void {
    var rng: Rng = .init(0x2545_f491_4f6c_dd1d);
    var t = try index_test.scatter(gpa, &rng, 2000, 3);
    defer t.deinit(gpa);
    var epochs: u64 = 0;
    t.stamp(&epochs);
    var ix = try canvas.PrimIndex.build(gpa, &t);
    defer ix.deinit(gpa);
    const steps = r.int(u32);
    for (0..steps) |_| {
        try index_test.edit(gpa, &t, &rng);
        try testing.expect(try ix.follow(gpa, &t));
        try expectQueries(gpa, r, &t, &ix);
    }
}
