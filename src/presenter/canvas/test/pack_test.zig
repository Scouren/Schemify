//! Oracles of the pack: a pack that followed a random walk of kills, retexts and appends holds the
//! same live instance rows as a fresh pack of the final table; an edit dirties only its rows; an
//! unchanged table packs nothing.
// tidy: allow-file(missing-assertion) oracle tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test tables, built per step

const std = @import("std");
const testing = std.testing;
const lcgf = @import("lcgf");
const canvas = @import("../../../entity/canvas/canvas.zig");
const pack = @import("../pack.zig");
const presenter = @import("../canvas.zig");

const gpa = testing.allocator;

const Rng = struct {
    s: u64,
    fn below(r: *Rng, n: u64) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s % n;
    }
    fn at(r: *Rng) i32 {
        return @as(i32, @intCast(r.below(2001))) - 1000;
    }
};

fn styleOf(r: *Rng) canvas.LineStyle {
    const st = canvas.LineStyle.new(@intCast(r.below(5)), @intCast(r.below(4)));
    return if (r.below(4) == 0) st.filled() else st;
}

/// Appends one random row of a random kind.
fn appendOne(t: *canvas.CanvasPrims, r: *Rng) !void {
    const layer: u8 = @intCast(r.below(40));
    switch (r.below(6)) {
        0 => try t.line(gpa, .{
            .x0 = r.at(),
            .y0 = r.at(),
            .x1 = r.at(),
            .y1 = r.at(),
            .layer = layer,
            .style = styleOf(r),
        }),
        1 => try t.rect(gpa, .{
            .x0 = r.at(),
            .y0 = r.at(),
            .x1 = r.at(),
            .y1 = r.at(),
            .layer = layer,
            .style = styleOf(r),
        }),
        2 => {
            const sweep: i32 = if (r.below(2) == 0) 360_000 else @intCast(r.below(360_000));
            try t.arc(gpa, .{
                .cx = r.at(),
                .cy = r.at(),
                .r = @intCast(r.below(500)),
                .start = @intCast(r.below(360_000)),
                .sweep = sweep,
                .layer = layer,
                .style = styleOf(r),
            });
        },
        3, 4 => {
            var pts: [6][2]i32 = undefined;
            const n = 2 + r.below(5);
            for (pts[0..n]) |*p| p.* = .{ r.at(), r.at() };
            try t.poly(gpa, pts[0..n], r.below(2) == 0, layer, styleOf(r));
        },
        else => {
            const words = [_][]const u8{ "R1", "out", "VDD", "a longer label" };
            const s = words[r.below(words.len)];
            try t.text(gpa, .{
                .x = r.at(),
                .y = r.at(),
                .size = 1000 + @as(i32, @intCast(r.below(9000))),
                .layer = layer,
                .rot = @intCast(r.below(2)),
            }, s);
        },
    }
}

/// Live instance rows of `pk` (pos, look and the pen its palette slot names, marks ignored;
/// the slot byte itself is cleared, since slots follow the order pens were first used), sorted.
fn live(a: std.mem.Allocator, pk: *const pack.Pack) ![][9]u32 {
    const s = &pk.shapes;
    const pens = pk.pensInUse();
    var out: std.ArrayList([9]u32) = .empty;
    for (0..s.len) |i| {
        var look = s.c.look[i];
        if (look[0] & lcgf.canvas.bit.dead != 0) continue;
        const pen = pens[look[0] >> 24];
        look[0] &= 0x00ff_ffff;
        const p: [4]u32 = @bitCast(s.c.pos[i]);
        const key = @as(u32, pen.layer) | (@as(u32, pen.weight) << 8) | (@as(u32, pen.dash) << 16);
        var row = p ++ look ++ [1]u32{key};
        // A polygon's first vertex is where its points landed: compare the points instead.
        if (lcgf.canvas.kindOf(look) == .polygon) {
            var h = std.hash.Wyhash.init(0);
            h.update(std.mem.sliceAsBytes(s.verts[look[1]..][0..look[2]]));
            row[5] = @truncate(h.final());
        }
        try out.append(a, row);
    }
    std.mem.sort([9]u32, out.items, {}, rowLess);
    return out.items;
}

fn rowLess(_: void, a: [9]u32, b: [9]u32) bool {
    return std.mem.order(u32, &a, &b) == .lt;
}

test "a followed pack equals a fresh pack of the same table" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var r: Rng = .{ .s = 0x9e37_79b9_7f4a_7c15 };
    var t: canvas.CanvasPrims = .{};
    defer t.deinit(gpa);
    var epochs: u64 = 0;
    for (0..200) |_| try appendOne(&t, &r);
    t.stamp(&epochs);
    var kept: pack.Pack = .{};
    defer kept.deinit(gpa);
    const fill: u64 = (1 << 5) | (1 << 22);
    for (0..300) |step| {
        try kept.pack(gpa, &t, fill);
        switch (r.below(3)) {
            0 => for (0..1 + r.below(4)) |_| try appendOne(&t, &r),
            1 => {
                const kind: canvas.Table = @fromBackingInt(@intCast(r.below(6)));
                const n = t.lens()[@backingInt(kind)];
                if (n > 0) try t.kill(gpa, kind, @intCast(r.below(n)));
            },
            else => {
                const n = t.texts.labels.len;
                if (n > 0) {
                    const k: u32 = @intCast(r.below(n));
                    const c = canvas.chain(t.texts.labels.items(.end), k);
                    var buf: [64]u8 = undefined;
                    const s = buf[0..c.len()];
                    @memset(s, @intCast('a' + r.below(26)));
                    const alive = t.texts.labels.items(.layer)[k] != canvas.LAYER_DEAD;
                    if (alive) try t.retext(gpa, k, s);
                }
            },
        }
        t.stamp(&epochs);
        if (step % 10 != 0) continue;
        try kept.pack(gpa, &t, fill);
        var fresh: pack.Pack = .{};
        defer fresh.deinit(gpa);
        try fresh.pack(gpa, &t, fill);
        const a = try live(arena.allocator(), &kept);
        const b = try live(arena.allocator(), &fresh);
        try testing.expectEqual(b.len, a.len);
        for (a, b) |x, y| try testing.expectEqual(y, x);
    }
}

test "an edit dirties its rows; an idle frame packs nothing" {
    var r: Rng = .{ .s = 7 };
    var t: canvas.CanvasPrims = .{};
    defer t.deinit(gpa);
    var epochs: u64 = 0;
    for (0..5000) |_| try appendOne(&t, &r);
    t.stamp(&epochs);
    var p: pack.Pack = .{};
    defer p.deinit(gpa);
    try p.pack(gpa, &t, 0);
    p.shapes.clearDirty();
    const rev = p.shapes.revision;
    try p.pack(gpa, &t, 0);
    try testing.expectEqual(rev, p.shapes.revision);
    try testing.expectEqual(@as(u32, 0), p.shapes.dirty_len);
    try t.kill(gpa, .lines, 3);
    try t.line(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10, .layer = 1 });
    t.stamp(&epochs);
    try p.pack(gpa, &t, 0);
    try testing.expect(!p.shapes.dirty_all);
    var rows: u32 = 0;
    for (p.shapes.dirty[0..p.shapes.dirty_len]) |d| rows += d.count;
    try testing.expect(rows <= 2);
}

test "palette rows and camera" {
    const pal = canvas.Palette.xschemDark();
    // Layer 1 plain, then layer 1 at weight 3 dashed 2 (2n px on and off).
    const pens = [_]presenter.pack.Pen{
        .{ .layer = 1, .weight = 1, .dash = 0 },
        .{ .layer = 1, .weight = 3, .dash = 2 },
    };
    var rows: [pens.len]lcgf.canvas.Layer = undefined;
    presenter.paletteRows(&rows, &pal, &pens);
    try testing.expectEqual(@byteSwap(pal.color[1]), rows[0].stroke);
    try testing.expectEqual(@as(u32, 3), rows[0].flags);
    try testing.expectEqual(pal.width[1], rows[0].width);
    try testing.expectEqual(pal.width[1] * 3, rows[1].width);
    try testing.expectEqual([2]f32{ 4, 4 }, rows[1].dashLengths());
    const cam = presenter.cameraOf(.{ .cx = 10.25, .cy = -3.5, .scale = 2 }, .{
        .x0 = 0,
        .y0 = 0,
        .x1 = 100,
        .y1 = 50,
    });
    try testing.expectEqual([2]i64{ 10, -4 }, cam.origin);
    // World (10.25, -3.5) lands on the view centre.
    try testing.expectEqual(@as(f32, 50), cam.offset[0] + 0.25 * 2);
    try testing.expectEqual(@as(f32, 25), cam.offset[1] + 0.5 * 2);
}

test "marks of a bigger pack do not outlive a whole pack of a smaller table" {
    // The GUI's Clear Schematic with a selection: the selection's instance rows are gone.
    var epochs: u64 = 0;
    var big: canvas.CanvasPrims = .{};
    defer big.deinit(gpa);
    for (0..100) |k| try big.line(gpa, .{ .x0 = @intCast(k), .y0 = 0, .x1 = 0, .y1 = 10, .layer = 1 });
    big.stamp(&epochs);
    var sel: canvas.Marks = .{};
    defer sel.deinit(gpa);
    try sel.push(gpa, .line, 99, 0xff0000ff);
    sel.stamp(&epochs);
    var p: pack.Pack = .{};
    defer p.deinit(gpa);
    try p.pack(gpa, &big, 0);
    try p.mark(gpa, &.{&sel});
    var small: canvas.CanvasPrims = .{};
    defer small.deinit(gpa);
    try small.line(gpa, .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1, .layer = 1 });
    small.stamp(&epochs);
    try p.pack(gpa, &small, 0);
    var none: canvas.Marks = .{};
    defer none.deinit(gpa);
    try p.mark(gpa, &.{&none});
    try testing.expectEqual(@as(usize, 0), p.marked.items.len);
}

test "a moved selection is drawn in as few runs as it has gaps, in the scene's order" {
    var epochs: u64 = 0;
    var prims: canvas.CanvasPrims = .{};
    defer prims.deinit(gpa);
    var r: Rng = .{ .s = 0x5eed };
    for (0..200) |k| {
        try appendOne(&prims, &r);
        try prims.line(gpa, .{ .x0 = @intCast(k), .y0 = 0, .x1 = 0, .y1 = 10, .layer = 1 });
    }
    prims.stamp(&epochs);
    var p: pack.Pack = .{};
    defer p.deinit(gpa);
    try p.pack(gpa, &prims, 0);
    var out: std.ArrayList(lcgf.canvas.Range) = .empty;
    defer out.deinit(gpa);
    // Every line, marked last to first and one of them twice.
    var all: canvas.Marks = .{};
    defer all.deinit(gpa);
    const lines: u32 = @intCast(p.runs[@backingInt(canvas.PrimKind.line)].items.len);
    for (0..lines) |k| try all.push(gpa, .line, @intCast(lines - 1 - k), 0xff0000ff);
    try all.push(gpa, .line, 7, 0xff0000ff);
    try p.runsOf(gpa, &all, &out);
    try testing.expectEqual(1, out.items.len);
    var rows: u32 = 0;
    for (p.runs[@backingInt(canvas.PrimKind.line)].items) |x| rows += x.n;
    try testing.expectEqual(rows, out.items[0].count);
    // Every second one: as many runs, none touching the next.
    var some: canvas.Marks = .{};
    defer some.deinit(gpa);
    for (0..lines / 2) |k| try some.push(gpa, .line, @intCast(2 * k), 0xff0000ff);
    out.clearRetainingCapacity();
    try p.runsOf(gpa, &some, &out);
    try testing.expectEqual(lines / 2, out.items.len);
    for (out.items[0 .. out.items.len - 1], out.items[1..]) |a, b| {
        try testing.expect(a.first + a.count < b.first);
    }
}
