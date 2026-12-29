//! Updating the scene in place: from the document's change log, every object a logged write touched
//! is removed (its rows die in place, logged in the primitive table) and, while the document holds
//! it, stamped again; junction dots are recomputed only where a changed wire can move them. The
//! result equals `build` as a set of live primitives per object (`test/walk_test.zig`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const scene = @import("scene.zig");
const build_mod = @import("build.zig");
const draw = @import("draw.zig");
const instance = @import("instance.zig");
const symview = @import("symview.zig");
const wiring = @import("wiring.zig");

const Scene = scene.Scene;
const Src = scene.Src;
const ObjKey = scene.ObjKey;
const Pt = scene.Pt;
const NONE = scene.NONE;

/// Brings a schematic scene built for document `h` up to date with its current rows
/// (`epoch`) from the document's change log. Values (`{W}` texts) are taken as unchanged
/// except on the touched objects and on `revalued` (instances whose values changed; keys
/// the document no longer holds are skipped): a revalued instance no write touched keeps
/// its rows and has its texts rewritten in place when each keeps its length and box.
/// Falls back to `build`, returning false, when the scene was built for another document,
/// view, symbol cache or look, the log no longer reaches the scene's cursor, most of the
/// document changed, or dead rows pass a quarter of the tables.
/// Cost: O((touched + revalued) · (log rows + their primitives)).
pub fn update(sc: *Scene, gpa: Allocator, src: Src, revalued: []const ObjKey) !bool {
    const d = src.project.doc(src.h) orelse return false;
    assert(src.syms.rows.items.len <= src.project.cells.rows.len);
    for (revalued) |k| assert(k.table() == .instances); // values change on instances only
    const b0 = sc.built;
    const current = if (b0) |b| std.meta.eql(b.h, src.h) and b.view == .schematic and
        b.symbols == src.syms.epoch and std.meta.eql(b.look, src.look) else false;
    const changes = if (current and sc.cursor != null) d.changesSince(sc.cursor.?) else null;
    const log = changes orelse return rebuild(sc, gpa, src);
    var s = src;
    s.values = build_mod.valuesOf(src, d);
    var edited: std.ArrayList(ObjKey) = .empty;
    defer edited.deinit(gpa);
    try edited.ensureTotalCapacity(gpa, log.len);
    for (log) |c| {
        if (c.what == .moved or !build_mod.drawn(c.table) or c.id == .none) continue;
        edited.appendAssumeCapacity(.init(c.table, @backingInt(c.id)));
    }
    // A port's arrow is drawn by the symbol's pin of its name.
    for (log) |c| if (c.table == .pins) {
        for (d.ports.items(.id)) |id| try edited.append(gpa, .init(.ports, @backingInt(id)));
        break;
    };
    sortUnique(&edited);
    var keys: std.ArrayList(ObjKey) = .empty;
    defer keys.deinit(gpa);
    try keys.appendSlice(gpa, edited.items);
    try keys.appendSlice(gpa, revalued);
    sortUnique(&keys);
    const total = @max(sc.objs.len(), 1);
    if (keys.items.len > total / 8 + 64 or sc.dead * 4 > sc.prims.len() + (1 << 14)) {
        // ponytail: most of the document changed, or a quarter of the rows are dead: one
        // build is cheaper than this many removals, and compacts (~30 ms at 10^5 objects).
        return rebuild(sc, gpa, src);
    }
    sc.built = null; // until the update completes
    var st: instance.Stamp = .init(gpa);
    defer st.deinit();
    var restamp: std.ArrayList(ObjKey) = .empty;
    errdefer restamp.deinit(gpa);
    try restamp.ensureTotalCapacity(gpa, keys.items.len);
    var b: build_mod.Build = .{ .sc = sc, .gpa = gpa };
    for (keys.items) |key| {
        const loc = d.findId(@fromBackingInt(key.key()));
        const row = if (loc) |l| (if (l.table == key.table()) l.row else null) else null;
        const o = sc.find(key);
        const keep = row != null and o != null and !containsKey(edited.items, key) and
            try instance.revalueTexts(&b, &s, d, row.?, o.?, &st);
        if (!keep) restamp.appendAssumeCapacity(key);
    }
    try restampAll(&b, &s, d, restamp.items, &st);
    sc.built = b0; // the same document, view, symbols and look
    sc.built.?.epoch = src.epoch;
    sc.cursor = d.cursor();
    sc.touched_keys.deinit(gpa);
    sc.touched_keys = restamp;
    sc.touched_set = true;
    sc.generation +%= 1;
    build_mod.checkTables(sc);
    return true;
}

fn rebuild(sc: *Scene, gpa: Allocator, src: Src) !bool {
    try build_mod.build(sc, gpa, src, .schematic);
    assert(sc.built != null);
    return false;
}

/// Removes the objects of `restamp`, then stamps what the document still holds of them,
/// recomputes the dots their wires can move, and indexes the new objects.
fn restampAll(
    b: *build_mod.Build,
    src: *const Src,
    d: *const doc.Document,
    restamp: []const ObjKey,
    st: *instance.Stamp,
) !void {
    const sc = b.sc;
    assert(sc.built == null);
    const gpa = b.gpa;
    // Junction points the changed wires can affect, while the old wires are still indexed.
    var points: std.ArrayList(Pt) = .empty;
    defer points.deinit(gpa);
    for (restamp) |key| {
        const o = sc.find(key) orelse continue;
        if (key.table() == .wires) {
            const w = sc.objs.geoms()[o];
            try sc.wiring.touched(gpa, w, &points);
            try sc.wiring.remove(gpa, w);
        }
        try removeObject(sc, gpa, key);
    }
    const objs0 = sc.objs.len();
    const prims0 = build_mod.counts(sc);
    var wires: std.ArrayList([4]i32) = .empty;
    defer wires.deinit(gpa);
    try wires.ensureTotalCapacity(gpa, restamp.len);
    for (restamp) |key| {
        const loc = d.findId(@fromBackingInt(key.key())) orelse continue;
        if (loc.table != key.table()) continue; // deleted
        const i = loc.row;
        switch (key.table()) {
            .instances => try instance.instance(b, src, d, i, st),
            .wires => {
                try draw.wire(b, d, i);
                const w = d.wires.get(i);
                const p = [4]i32{ w.x1, w.y1, w.x2, w.y2 };
                try sc.wiring.add(gpa, p);
                wires.appendAssumeCapacity(p);
            },
            else => |t| try draw.oneOther(b, d, t, i),
        }
    }
    for (wires.items) |w| try sc.wiring.touched(gpa, w, &points);
    std.mem.sort(Pt, points.items, {}, wiring.ptLess);
    var k: usize = 0;
    for (points.items, 0..) |p, j| {
        if (j > 0 and std.meta.eql(p, points.items[k - 1])) continue;
        points.items[k] = p;
        k += 1;
    }
    points.shrinkRetainingCapacity(k);
    try symview.redot(b, points.items);
    build_mod.fitBoxes(sc, prims0);
    sc.extent = build_mod.extentOf(&sc.objs);
    try indexNew(sc, gpa, objs0);
    assert(sc.objs.len() >= objs0);
}

/// Indexes the objects from `objs0` on and lets the grids follow them.
fn indexNew(sc: *Scene, gpa: Allocator, objs0: u32) !void {
    const keys = sc.objs.keys();
    try sc.index.ensureUnusedCapacity(gpa, sc.objs.len() - objs0);
    for (objs0..sc.objs.len()) |o| {
        const gop = sc.index.getOrPutAssumeCapacity(@backingInt(keys[o]));
        assert(!gop.found_existing); // one object per key
        gop.value_ptr.* = @intCast(o);
    }
    try sc.conn_grid.follow(gpa, sc.conn.slice());
    try sc.obj_grid.follow(gpa, &sc.objs, objs0);
    assert(sc.index.count() == sc.objs.len());
}

/// Removes object `key` (when drawn): its rows die in place (logged), its connection points
/// lose their owner, its index entry goes; the last object takes its index (swap-remove),
/// so that object's rows and points are renumbered. Cost O(log rows) per kind.
fn removeObject(sc: *Scene, gpa: Allocator, key: ObjKey) !void {
    const kv = sc.index.fetchRemove(@backingInt(key)) orelse return;
    const o = kv.value;
    const stamps = sc.objs.rows.items(.stamp);
    const s = stamps[o];
    var dead: usize = 0;
    defer sc.dead += dead;
    for (0..scene.KINDS) |kind| {
        const rows = build_mod.stamped(sc.stamps[kind].items, s);
        dead += rows.len();
        for (rows.start..rows.end) |r| {
            assert(sc.owner[kind].items[r] == o);
            try sc.prims.kill(gpa, @fromBackingInt(@intCast(kind)), @intCast(r));
            sc.owner[kind].items[r] = NONE;
        }
    }
    const conn = sc.conn.slice();
    const cs = build_mod.stamped(conn.items(.stamp), s);
    @memset(conn.items(.owner)[cs.start..cs.end], NONE);
    const moved_stamp = stamps[sc.objs.len() - 1];
    const slot = sc.objs.swapRemove(o) orelse return;
    const last = sc.objs.len();
    try sc.index.put(gpa, @backingInt(sc.objs.keys()[slot]), o);
    for (0..scene.KINDS) |kind| {
        const rows = build_mod.stamped(sc.stamps[kind].items, moved_stamp);
        const own = sc.owner[kind].items[rows.start..rows.end];
        for (own) |w| assert(w == last);
        @memset(own, o);
    }
    const ms = build_mod.stamped(conn.items(.stamp), moved_stamp);
    @memset(conn.items(.owner)[ms.start..ms.end], o);
    assert(sc.index.count() == sc.objs.len());
}

fn containsKey(sorted: []const ObjKey, k: ObjKey) bool {
    return std.sort.binarySearch(ObjKey, sorted, k, orderKey) != null;
}

fn orderKey(k: ObjKey, x: ObjKey) std.math.Order {
    return std.math.order(@backingInt(k), @backingInt(x));
}

fn sortUnique(list: *std.ArrayList(ObjKey)) void {
    const n0 = list.items.len;
    defer assert(list.items.len <= n0);
    std.mem.sort(ObjKey, list.items, {}, ObjKey.lessThan);
    var k: usize = 0;
    for (list.items, 0..) |v, i| {
        if (i > 0 and v == list.items[k - 1]) continue;
        list.items[k] = v;
        k += 1;
    }
    list.shrinkRetainingCapacity(k);
}
