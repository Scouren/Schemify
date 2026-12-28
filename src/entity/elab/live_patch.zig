//! Live connectivity's patch: the ops `doc` just applied and the document after them in, `CellNets`
//! patched in place and the connectivity findings the edit removed and added out. O(touched
//! components and their bits) plus O(log n) per touched node and one compare per geometry row (the
//! id diff).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const netcheck = @import("netcheck.zig");
const violations = @import("violations.zig");
const live = @import("live.zig");
const live_index = @import("live_index.zig");
const live_comps = @import("live_comps.zig");
const touched_mod = @import("touched.zig");
const Live = live.Live;
const Edit = live.Edit;
const NONE = live.NONE;
const NO_NAME = names_mod.NONE;
const WIRES = live.WIRES;
const LABELS = live.LABELS;
const PORTS = live.PORTS;
const INSTS = live.INSTS;

const TableRow = struct { table: u8, row: u32 };
const TableNode = struct { table: u8, first: u32 };
const Moved = struct { table: u8, first: u32, row: u32 };

/// The objects one edit touched, per geometry table (`INSTS` for an instance's `at`).
const Rows = struct {
    removed: std.ArrayList(TableNode) = .empty,
    moved: std.ArrayList(Moved) = .empty,
    added: std.ArrayList(TableRow) = .empty,
    /// Objects that stayed but whose content an op changed, sorted, unique.
    modified: std.ArrayList(TableRow) = .empty,

    fn deinit(r: *Rows, gpa: Allocator) void {
        r.removed.deinit(gpa);
        r.moved.deinit(gpa);
        r.added.deinit(gpa);
        r.modified.deinit(gpa);
    }

    fn any(r: *const Rows, t: u8) bool {
        for (r.removed.items) |o| if (o.table == t) return true;
        for (r.added.items) |o| if (o.table == t) return true;
        for (r.modified.items) |o| if (o.table == t) return true;
        return false;
    }
};

/// Patches `w.cn` for `ops`, already applied to `w.cx.doc`, appending the findings removed
/// and added to `out`. False when the edit needs a full build (the state and `cn` are then
/// garbage until it runs).
pub fn update(
    lv: *Live,
    w: Edit,
    ops: []const doc.Op,
    out: *violations.Delta,
) Allocator.Error!bool {
    const gpa = w.gpa;
    const d = w.cx.doc;
    const stale = lv.dead > lv.x.items.len / 2 + (1 << 16);
    const garbage = w.cn.net_bits.items.len > 2 * lv.live_bits + (1 << 16);
    if (lv.merged or stale or garbage) {
        return false; // names merge, or compact by rebuilding
    }
    // The first object of the schematic, or the last one gone.
    if (lv.model_only != netcheck.modelOnly(w.cx, w.names)) return false;
    assert(lv.first[INSTS].items.len == d.instances.len);
    var r = try diff(lv, gpa, ops, d);
    defer r.deinit(gpa);
    if (globalChange(lv, d, &r)) return false; // the global name set may change
    begin(lv);
    try removeObjects(lv, w, r.removed.items);
    try resizeMirrors(lv, w);
    for (r.moved.items) |m| {
        lv.ids[m.table].items[m.row] = @backingInt(live.tableIds(d, m.table)[m.row]);
        lv.first[m.table].items[m.row] = m.first;
        for (m.first..m.first + nodesOf(m.table)) |v| lv.row.items[v] = m.row;
        live_comps.writeRow(lv, m.first, w.cn);
    }
    for (r.added.items) |a| try addObject(lv, w, a);
    for (r.modified.items) |m| try modifyObject(lv, w, m);
    if (!try rebuildRegion(lv, w)) return false; // names short two nets here (E003)
    if (r.any(PORTS)) {
        try lv.gone.appendSlice(gpa, lv.ports.items);
        lv.ports.clearRetainingCapacity();
        try netcheck.portFindings(gpa, d, w.cx.own, w.names, &lv.ports);
        try lv.new.appendSlice(gpa, lv.ports.items);
    }
    for (lv.touched.items) |b| {
        const sink: live_comps.Sink = .{ .gpa = gpa, .names = w.names, .out = &lv.new };
        if (w.cn.bit_name.items[b] != NO_NAME) try live_comps.bitRows(lv, b, w.cn, w.cx.own, sink);
    }
    if (std.debug.runtime_safety and lv.x.items.len < 1 << 14) check(lv, d, w.cn);
    for (lv.region.items) |v| assert(lv.comp.items[v] != NONE);
    try out.gone.appendSlice(gpa, lv.gone.items);
    try out.added.appendSlice(gpa, lv.new.items);
    return true;
}

fn nodesOf(t: u8) u32 {
    assert(t <= INSTS);
    return if (t == WIRES) 2 else 1;
}

fn globalChange(lv: *const Live, d: *const doc.Document, r: *const Rows) bool {
    for (r.added.items) |o| if (o.table == LABELS and nets.labelIsGlobal(d, o.row)) return true;
    for (r.modified.items) |o| if (o.table == LABELS and nets.labelIsGlobal(d, o.row)) return true;
    return lv.global_labels > 0 and r.any(LABELS);
}

fn removeObjects(lv: *Live, w: Edit, removed: []const TableNode) Allocator.Error!void {
    const gpa = w.gpa;
    var olds: std.ArrayList(u32) = .empty;
    defer olds.deinit(gpa);
    var total: usize = 0;
    for (removed) |o| total += nodesOf(o.table);
    try olds.ensureTotalCapacity(gpa, total);
    assert(total <= lv.x.items.len);
    var dead = lv.dead;
    for (removed) |o| {
        if (o.table == WIRES) live_index.unindexWire(lv, gpa, o.first);
        for (o.first..o.first + nodesOf(o.table)) |vv| {
            const v: u32 = @intCast(vv);
            olds.appendAssumeCapacity(lv.comp.items[v]);
            live_index.unindex(lv, gpa, v);
            lv.comp.items[v] = NONE;
            dead += 1;
        }
    }
    lv.dead = dead;
    assert(olds.items.len == total);
    for (olds.items) |c| try live_comps.makeDirty(lv, w, c);
    assert(lv.dead <= lv.x.items.len);
}

fn resizeMirrors(lv: *Live, w: Edit) Allocator.Error!void {
    const gpa = w.gpa;
    for (0..INSTS) |t| {
        const n = live.tableIds(w.cx.doc, t).len;
        try resize(gpa, &lv.ids[t], n);
        try resize(gpa, &lv.first[t], n);
        switch (t) {
            WIRES => try resize(gpa, &w.cn.wire_net, n),
            LABELS => try resize(gpa, &w.cn.label_net, n),
            PORTS => try resize(gpa, &w.cn.port_net, n),
            else => {},
        }
    }
    assert(lv.ids[WIRES].items.len == w.cx.doc.wires.len);
    assert(lv.ids[LABELS].items.len == w.cx.doc.labels.len);
}

fn resize(gpa: Allocator, l: *std.ArrayList(u32), n: usize) Allocator.Error!void {
    const old = l.items.len;
    try l.resize(gpa, n);
    if (n > old) @memset(l.items[old..], NONE);
    assert(l.items.len == n);
}

fn addObject(lv: *Live, w: Edit, a: TableRow) Allocator.Error!void {
    const gpa = w.gpa;
    const first: u32 = @intCast(lv.x.items.len);
    const kinds = [_]live.Kind{ .wire, .label, .port, .noconn };
    assert(a.table < kinds.len);
    assert(a.row < lv.first[a.table].items.len);
    const n = nodesOf(a.table);
    assert(n > 0);
    try nets.reserveEach(gpa, n, .{
        &lv.x,    &lv.y,    &lv.kind, &lv.row, &lv.sub,
        &lv.comp, &lv.next, &lv.mark, &lv.uf,
    });
    for (0..n) |sub| {
        lv.x.appendAssumeCapacity(0);
        lv.y.appendAssumeCapacity(0);
        lv.kind.appendAssumeCapacity(kinds[a.table]);
        lv.row.appendAssumeCapacity(a.row);
        lv.sub.appendAssumeCapacity(@intCast(sub));
        lv.comp.appendAssumeCapacity(NONE);
        lv.next.appendAssumeCapacity(NONE);
        lv.mark.appendAssumeCapacity(0);
        lv.uf.appendAssumeCapacity(0);
        try live_comps.enter(lv, gpa, first + @as(u32, @intCast(sub)));
    }
    lv.ids[a.table].items[a.row] = @backingInt(live.tableIds(w.cx.doc, a.table)[a.row]);
    lv.first[a.table].items[a.row] = first;
    try place(lv, w, a.table, a.row);
}

fn modifyObject(lv: *Live, w: Edit, m: TableRow) Allocator.Error!void {
    const gpa = w.gpa;
    assert(m.row < lv.first[m.table].items.len);
    const first = lv.first[m.table].items[m.row];
    const count: u32 = switch (m.table) {
        WIRES => 2,
        INSTS => if (w.cx.inst_iface[m.row] == NONE) 0 else live.geometricCount(w.cx.iface(m.row)),
        else => 1,
    };
    if (count == 0) return;
    assert(first != NONE);
    assert(first + count <= lv.x.items.len);
    if (m.table == WIRES) live_index.unindexWire(lv, gpa, first);
    for (first..first + count) |vv| {
        const v: u32 = @intCast(vv);
        live_index.unindex(lv, gpa, v);
        try live_comps.makeDirty(lv, w, lv.comp.items[v]);
    }
    try place(lv, w, m.table, m.row);
}

/// The objects `ops` (applied to `d`) removed, moved, added or modified, from a diff of
/// each geometry table's id column plus the records the ops name.
fn diff(
    lv: *const Live,
    gpa: Allocator,
    ops: []const doc.Op,
    d: *const doc.Document,
) Allocator.Error!Rows {
    var named: std.ArrayList(Named) = .empty;
    defer named.deinit(gpa);
    try namedObjects(gpa, ops, d, &named);
    var gone: std.ArrayList(Ent) = .empty;
    defer gone.deinit(gpa);
    var came: std.ArrayList(Ent) = .empty;
    defer came.deinit(gpa);
    try idChanges(lv, gpa, d, &gone, &came);
    var out: Rows = .{};
    errdefer out.deinit(gpa);
    try nets.reserveEach(gpa, gone.items.len, .{ &out.moved, &out.removed });
    try out.added.ensureTotalCapacity(gpa, came.items.len);
    var a: usize = 0;
    var b: usize = 0;
    while (a < gone.items.len or b < came.items.len) {
        const ga = if (a < gone.items.len) gone.items[a] else null;
        const cb = if (b < came.items.len) came.items[b] else null;
        if (ga != null and cb != null and ga.?.t == cb.?.t and ga.?.id == cb.?.id) {
            out.moved.appendAssumeCapacity(.{ .table = ga.?.t, .first = ga.?.v, .row = cb.?.v });
            a += 1;
            b += 1;
        } else if (cb == null or (ga != null and lessEnt(ga.?, cb.?))) {
            out.removed.appendAssumeCapacity(.{ .table = ga.?.t, .first = ga.?.v });
            a += 1;
        } else {
            out.added.appendAssumeCapacity(.{ .table = cb.?.t, .row = cb.?.v });
            b += 1;
        }
    }
    assert(out.removed.items.len + out.moved.items.len == gone.items.len);
    assert(out.added.items.len + out.moved.items.len == came.items.len);
    try modified(gpa, d, named.items, &out);
    return out;
}

/// A record an op names: its geometry table and id.
const Named = struct { u8, doc.ObjId };

/// One changed row of an id column: table, object id, and its first node (gone) or row
/// (came).
const Ent = struct { t: u8, id: u32, v: u32 };

/// The surviving records `ops` name (edits, not inserts), with their geometry table.
fn namedObjects(
    gpa: Allocator,
    ops: []const doc.Op,
    d: *const doc.Document,
    named: *std.ArrayList(Named),
) Allocator.Error!void {
    assert(named.items.len == 0);
    try named.ensureTotalCapacity(gpa, ops.len);
    for (ops) |*op| {
        const sj = touched_mod.subject(op);
        const t: u8 = switch (sj.kind) {
            .wire => WIRES,
            .label => LABELS,
            .port => PORTS,
            .noconn => live.NOCONNS,
            .inst => if (sj.attr != null and std.mem.eql(u8, sj.attr.?, "at")) INSTS else continue,
            else => continue,
        };
        if (op.* == .insert) continue;
        if (doc.ObjId.find(sj.key, &d.strings)) |id| named.appendAssumeCapacity(.{ t, id });
    }
    assert(named.items.len <= ops.len);
}

/// The rows each geometry table's id column lost (`gone`) and gained (`came`), each sorted
/// by (table, id, v).
fn idChanges(
    lv: *const Live,
    gpa: Allocator,
    d: *const doc.Document,
    gone: *std.ArrayList(Ent),
    came: *std.ArrayList(Ent),
) Allocator.Error!void {
    assert(gone.items.len == 0);
    assert(came.items.len == 0);
    var rows: std.ArrayList(usize) = .empty;
    defer rows.deinit(gpa);
    for (0..INSTS) |t| {
        const ids = live.tableIds(d, t);
        rows.clearRetainingCapacity();
        try live.changedRows(gpa, lv.ids[t].items, ids, &rows);
        try gone.ensureUnusedCapacity(gpa, rows.items.len);
        try came.ensureUnusedCapacity(gpa, rows.items.len);
        for (rows.items) |j| {
            if (j < lv.ids[t].items.len) gone.appendAssumeCapacity(
                .{ .t = @intCast(t), .id = lv.ids[t].items[j], .v = lv.first[t].items[j] },
            );
            if (j < ids.len) came.appendAssumeCapacity(
                .{ .t = @intCast(t), .id = @backingInt(ids[j]), .v = @intCast(j) },
            );
        }
    }
    const L = struct {
        fn less(_: void, a: Ent, b: Ent) bool {
            if (a.t != b.t) return a.t < b.t;
            if (a.id != b.id) return a.id < b.id;
            return a.v < b.v;
        }
    };
    std.mem.sortUnstable(Ent, gone.items, {}, L.less);
    std.mem.sortUnstable(Ent, came.items, {}, L.less);
    assert(gone.items.len <= lv.x.items.len);
}

fn lessEnt(a: Ent, b: Ent) bool {
    if (a.t != b.t) return a.t < b.t;
    return a.id < b.id;
}

fn modified(
    gpa: Allocator,
    d: *const doc.Document,
    named: anytype,
    out: *Rows,
) Allocator.Error!void {
    assert(out.modified.items.len == 0);
    try out.modified.ensureTotalCapacity(gpa, named.len);
    for (named) |n| {
        const loc = d.findId(n[1]) orelse continue; // deleted: the diff has it
        const at: TableRow = .{ .table = n[0], .row = loc.row };
        var fresh = true;
        for (out.added.items) |x| fresh = fresh and !(x.table == at.table and x.row == at.row);
        if (fresh) out.modified.appendAssumeCapacity(at);
    }
    const L = struct {
        fn less(_: void, x: TableRow, y: TableRow) bool {
            if (x.table != y.table) return x.table < y.table;
            return x.row < y.row;
        }
    };
    std.mem.sortUnstable(TableRow, out.modified.items, {}, L.less);
    var k: usize = 0;
    for (out.modified.items) |m| {
        const prev = if (k > 0) out.modified.items[k - 1] else null;
        if (prev != null and prev.?.table == m.table and prev.?.row == m.row) continue;
        out.modified.items[k] = m;
        k += 1;
    }
    out.modified.shrinkRetainingCapacity(k);
    assert(k <= named.len);
}

/// Joins the region over `connect`'s rules and rebuilds each piece as a component, in
/// region order. False when two names short (`E003`).
fn rebuildRegion(lv: *Live, w: Edit) Allocator.Error!bool {
    const gpa = w.gpa;
    assert(lv.epoch != 0); // `begin` ran
    var nb: std.ArrayList(u32) = .empty;
    defer nb.deinit(gpa);
    var i: usize = 0;
    while (i < lv.region.items.len) : (i += 1) { // a node enters once: <= nodes steps
        const v = lv.region.items[i];
        nb.clearRetainingCapacity();
        try live_index.neighbors(lv, gpa, w.cx, v, &nb);
        for (nb.items) |m| {
            if (lv.mark.items[m] != lv.epoch) {
                const c = lv.comp.items[m];
                assert(c != NONE);
                try live_comps.makeDirty(lv, w, c);
            }
            nets.@"union"(lv.uf.items, v, m);
        }
    }
    var piece: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer piece.deinit(gpa);
    var starts: std.ArrayList(u32) = .empty;
    defer starts.deinit(gpa);
    const order = try gpa.alloc(u32, lv.region.items.len);
    defer gpa.free(order);
    const tag = try gpa.alloc(u32, lv.region.items.len);
    defer gpa.free(tag);
    try piece.ensureTotalCapacity(gpa, @intCast(lv.region.items.len)); // at most one per node
    for (lv.region.items, tag) |v, *t| {
        const e = piece.getOrPutAssumeCapacity(nets.find(lv.uf.items, v));
        if (!e.found_existing) e.value_ptr.* = @intCast(piece.count() - 1);
        t.* = e.value_ptr.*;
    }
    // Members of each piece in region order: a counting sort by piece.
    try starts.appendNTimes(gpa, 0, piece.count() + 1);
    for (tag) |t| starts.items[t + 1] += 1;
    for (1..starts.items.len) |k| starts.items[k] += starts.items[k - 1];
    const fill = try gpa.dupe(u32, starts.items);
    defer gpa.free(fill);
    for (lv.region.items, tag) |v, t| {
        order[fill[t]] = v;
        fill[t] += 1;
    }
    assert(starts.items[starts.items.len - 1] == lv.region.items.len);
    for (0..piece.count()) |p| {
        const c = try live_comps.allocComp(lv, gpa, w.cn);
        if (!try live_comps.buildComp(
            lv,
            w,
            c,
            order[starts.items[p]..starts.items[p + 1]],
        )) return false;
    }
    return true;
}

/// Asserts the mirrors, node rows, member lists and row outputs agree with `d` (small
/// cells, safety builds: O(n)).
fn check(lv: *const Live, d: *const doc.Document, cn: *const nets.CellNets) void {
    for (0..INSTS) |t| {
        const ids = live.tableIds(d, t);
        assert(lv.ids[t].items.len == ids.len);
        for (ids, 0..) |id, r| {
            assert(lv.ids[t].items[r] == @backingInt(id));
            const f = lv.first[t].items[r];
            assert(lv.row.items[f] == r);
            const c = lv.comp.items[f];
            assert(c != NONE);
            assert(lv.head.items[c] != NONE);
            const o = switch (t) {
                WIRES => cn.wire_net.items[r],
                LABELS => cn.label_net.items[r],
                PORTS => cn.port_net.items[r],
                else => c,
            };
            assert(o == c);
        }
    }
    for (lv.head.items, 0..) |head, c| {
        if (head == NONE) continue;
        var v = head;
        var members: usize = 0;
        while (true) { // ends when the member cycle returns to `head`; bound: the node count
            members += 1;
            assert(members <= lv.x.items.len);
            assert(lv.comp.items[v] == c);
            v = lv.next.items[v];
            if (v == head) break;
        }
    }
    assert(lv.by_x.count == lv.by_y.count);
}

/// Starts an edit: a fresh stamp and empty scratch.
fn begin(lv: *Live) void {
    lv.epoch +%= 1;
    if (lv.epoch == 0) {
        @memset(lv.mark.items, 0);
        @memset(lv.cmark.items, 0);
        @memset(lv.bmark.items, 0);
        lv.epoch = 1;
    }
    lv.touched.clearRetainingCapacity();
    lv.region.clearRetainingCapacity();
    lv.gone.clearRetainingCapacity();
    lv.new.clearRetainingCapacity();
    assert(lv.epoch != 0);
}

/// Places the nodes of table `t`'s object at `row` from the document and indexes them.
fn place(lv: *Live, w: Edit, t: u8, row: u32) Allocator.Error!void {
    const gpa = w.gpa;
    const d = w.cx.doc;
    assert(row < lv.first[t].items.len);
    const first = lv.first[t].items[row];
    assert(first != NONE);
    switch (t) {
        WIRES => {
            const ws = d.wires.slice();
            try placeAt(lv, gpa, first, ws.items(.x1)[row], ws.items(.y1)[row]);
            try placeAt(lv, gpa, first + 1, ws.items(.x2)[row], ws.items(.y2)[row]);
            try live_index.indexWire(lv, gpa, first);
        },
        LABELS => try placeAt(lv, gpa, first, d.labels.items(.x)[row], d.labels.items(.y)[row]),
        PORTS => try placeAt(lv, gpa, first, d.ports.items(.x)[row], d.ports.items(.y)[row]),
        live.NOCONNS => try placeAt(
            lv,
            gpa,
            first,
            d.noconns.items(.x)[row],
            d.noconns.items(.y)[row],
        ),
        else => {
            const f = w.cx.iface(row);
            const inst = d.instances.slice();
            var k: u32 = 0;
            for (0..f.pin_name.items.len) |p| {
                if (f.pin_inherit.items[p] != NO_NAME) continue;
                const xy = nets.place(
                    f.pin_x.items[p],
                    f.pin_y.items[p],
                    inst.items(.orient)[row],
                    inst.items(.x)[row],
                    inst.items(.y)[row],
                );
                try placeAt(lv, gpa, first + k, xy[0], xy[1]);
                k += 1;
            }
        },
    }
}

fn placeAt(lv: *Live, gpa: Allocator, v: u32, x: i32, y: i32) Allocator.Error!void {
    assert(v < lv.x.items.len);
    assert(lv.y.items.len == lv.x.items.len);
    lv.x.items[v] = x;
    lv.y.items[v] = y;
    try live_index.index(lv, gpa, v);
}
