//! Two versions of one document -> the objects added, removed, modified (which properties, old ->
//! new) and moved (old -> new anchor), keyed by stable identity: the visual diff. Built on format's
//! record diff, whose identity rules it keeps.
//!
//! A `DocDiff` is SoA, one row per differing object in identity order, plus a CSR table of
//! changed properties. It owns one arena (`deinit`) holding every text and record. `since`
//! diffs only the rows a change log names, giving the same rows as `of`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const document = @import("document.zig");
const tables = @import("tables.zig");
const ops_mod = @import("ops.zig");
const record = @import("record.zig");
const pool_mod = @import("pool.zig");
const changes = @import("changes.zig");
const source = @import("source_hunks.zig");
const strings_mod = @import("strings.zig");
const Document = document.Document;
const TableId = tables.TableId;
const Op = ops_mod.Op;
const Target = ops_mod.Target;
const RecordBuf = record.RecordBuf;
const RecordKind = format.RecordKind;
const ObjId = strings_mod.ObjId;
const NONE = format.NONE;

/// How one object differs.
pub const ObjChange = enum(u8) { added, removed, modified, moved };

/// One changed property: role name (`x`, `orient`, an attribute key, `text`...), old, new.
pub const Prop = struct { name: []const u8, old: []const u8, new: []const u8 };

/// The objects that differ between two versions (see module docs).
pub const DocDiff = struct {
    arena: std.heap.ArenaAllocator.State = .{},
    change: []ObjChange = &.{},
    kind: []RecordKind = &.{},
    key: [][]const u8 = &.{},
    /// Table rows old/new; `NONE` on the missing side; header 0.
    row: [][2]u32 = &.{},
    old: []?RecordBuf = &.{},
    new: []?RecordBuf = &.{},
    /// Anchors (milli-units).
    from: [][2]i32 = &.{},
    to: [][2]i32 = &.{},
    prop_end: []u32 = &.{},
    prop: []Prop = &.{},
    /// Changed line ranges in embedded model bodies and testbench source, in record order.
    source_hunks: []const source.Hunk = &.{},

    /// Frees the arena.
    pub fn deinit(d: *DocDiff, gpa: Allocator) void {
        assert(d.change.len == d.kind.len);
        assert(d.key.len == d.kind.len);
        var a = d.arena.promote(gpa);
        a.deinit();
        d.* = undefined;
    }

    /// The diff of two whole versions (same kind, neither read-only).
    pub fn of(gpa: Allocator, old: *const Document, new: *const Document) Allocator.Error!DocDiff {
        assert(old.kind == new.kind);
        assert(!old.readOnly());
        assert(!new.readOnly());
        var a = try old.toFormat(gpa);
        defer a.deinit(gpa);
        var b = try new.toFormat(gpa);
        defer b.deinit(gpa);
        const ra = try tableRows(gpa, &a);
        defer gpa.free(ra);
        const rb = try tableRows(gpa, &b);
        defer gpa.free(rb);
        return diffFormat(gpa, &a, &b, ra, rb);
    }

    /// The diff of `new` (a copy of `old` edited since `cursor`) restricted to the rows its
    /// change log names; null when the log no longer reaches the cursor.
    pub fn since(
        gpa: Allocator,
        old: *const Document,
        new: *const Document,
        cursor: changes.Cursor,
    ) Allocator.Error!?DocDiff {
        assert(old.kind == new.kind);
        const list = new.changesSince(cursor) orelse return null;
        var ids: std.ArrayList(ObjId) = .empty;
        defer ids.deinit(gpa);
        var whole: u32 = 0;
        try ids.ensureTotalCapacity(gpa, list.len);
        for (list) |c| {
            if (c.id == .none) {
                whole |= @as(u32, 1) << @intCast(@backingInt(c.table));
            } else if (c.what != .moved) ids.appendAssumeCapacity(c.id);
        }
        assert(ids.items.len <= list.len);
        std.mem.sort(ObjId, ids.items, {}, idLess);
        var a = try subset(gpa, old, ids.items, whole);
        defer a.deinit(gpa);
        var b = try subset(gpa, new, ids.items, whole);
        defer b.deinit(gpa);
        return try diffFormat(gpa, &a.doc, &b.doc, a.rows.items, b.rows.items);
    }

    /// Returns the number of rows.
    pub fn len(d: *const DocDiff) usize {
        assert(d.kind.len == d.change.len);
        return d.change.len;
    }

    /// Returns row `i`'s properties.
    pub fn props(d: *const DocDiff, i: usize) []const Prop {
        assert(i < d.len());
        const start = if (i == 0) 0 else d.prop_end[i - 1];
        return d.prop[start..d.prop_end[i]];
    }

    /// Returns the row of the object (kind, key).
    pub fn find(d: *const DocDiff, kind: RecordKind, key: []const u8) ?usize {
        assert(d.key.len == d.len());
        for (0..d.len()) |i| if (d.kind[i] == kind and std.mem.eql(u8, d.key[i], key)) return i;
        return null;
    }

    /// The ops that apply the picked rows to the old version: deletes by old row
    /// descending, inserts by new row ascending, then puts. Ops borrow this diff's texts.
    pub fn ops(d: *const DocDiff, arena: Allocator, pick: []const bool) Allocator.Error![]Op {
        assert(pick.len == d.len());
        const Ranked = struct { row: u32, op: Op };
        var deletes: std.ArrayList(Ranked) = .empty;
        var inserts: std.ArrayList(Ranked) = .empty;
        var puts: std.ArrayList(Op) = .empty;
        try deletes.ensureTotalCapacity(arena, d.len());
        try inserts.ensureTotalCapacity(arena, d.len());
        try puts.ensureTotalCapacity(arena, d.len());
        for (0..d.len()) |i| {
            if (!pick[i]) continue;
            const kind = d.kind[i];
            const old_row = d.row[i][0];
            const new_row = d.row[i][1];
            const ordered = if (TableId.of(kind)) |t| t.ordered() else false;
            const shifted = ordered and old_row != new_row;
            const del, const ins = switch (d.change[i]) {
                .removed => .{ true, false },
                .added => .{ false, true },
                .modified, .moved => .{ shifted, shifted },
            };
            if (del) {
                // tidy: allow(allocation-in-loop) a position key's text lives in the ops' arena
                const key = if (kind.keyRule() == .position) try std.fmt.allocPrint(
                    arena,
                    "{d}",
                    .{old_row},
                ) else d.key[i];
                deletes.appendAssumeCapacity(
                    .{ .row = old_row, .op = .{ .delete = targetOf(kind, key) } },
                );
            }
            if (ins) {
                const at: ?u32 = if (ordered) new_row else null;
                inserts.appendAssumeCapacity(
                    .{ .row = new_row, .op = .{ .insert = .{ .rec = d.new[i].?, .at = at } } },
                );
            } else if (!del) {
                puts.appendAssumeCapacity(
                    .{ .put = .{ .target = targetOf(kind, d.key[i]), .rec = d.new[i].? } },
                );
            }
        }
        const S = struct {
            fn desc(_: void, x: Ranked, y: Ranked) bool {
                return x.row > y.row;
            }
            fn asc(_: void, x: Ranked, y: Ranked) bool {
                return x.row < y.row;
            }
        };
        std.mem.sort(Ranked, deletes.items, {}, S.desc); // stable: equal rows keep diff order
        std.mem.sort(Ranked, inserts.items, {}, S.asc);
        var out: std.ArrayList(Op) = .empty;
        try out.ensureTotalCapacity(arena, deletes.items.len + inserts.items.len + puts.items.len);
        for (deletes.items) |x| out.appendAssumeCapacity(x.op);
        for (inserts.items) |x| out.appendAssumeCapacity(x.op);
        out.appendSliceAssumeCapacity(puts.items);
        assert(out.items.len == deletes.items.len + inserts.items.len + puts.items.len);
        return out.items;
    }
};

fn targetOf(kind: RecordKind, key: []const u8) Target {
    assert(kind != .unknown);
    return if (kind == .header) .header else .{ .kind = kind, .key = key };
}

fn idLess(_: void, a: ObjId, b: ObjId) bool {
    return @backingInt(a) < @backingInt(b);
}

const Builder = struct {
    change: std.ArrayList(ObjChange) = .empty,
    kind: std.ArrayList(RecordKind) = .empty,
    key: std.ArrayList([]const u8) = .empty,
    row: std.ArrayList([2]u32) = .empty,
    old: std.ArrayList(?RecordBuf) = .empty,
    new: std.ArrayList(?RecordBuf) = .empty,
    from: std.ArrayList([2]i32) = .empty,
    to: std.ArrayList([2]i32) = .empty,
    prop_end: std.ArrayList(u32) = .empty,
    prop: std.ArrayList(Prop) = .empty,
    source_hunks: std.ArrayList(source.Hunk) = .empty,
};

// tidy: allow-fn(allocation-in-loop) each change's key and records live in the diff's arena
fn diffFormat(
    gpa: Allocator,
    a: *const format.Document,
    b: *const format.Document,
    rows_a: []const u32,
    rows_b: []const u32,
) Allocator.Error!DocDiff {
    assert(rows_a.len == a.recordCount());
    assert(rows_b.len == b.recordCount());
    var d = try format.diff(gpa, a, b);
    defer d.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const ar = arena_state.allocator();
    var o: Builder = .{};
    for (d.changes.items) |c| {
        const side_doc = if (c.b == NONE) a else b;
        const side_r = if (c.b == NONE) c.a else c.b;
        const kind = side_doc.recordKind(side_r);
        if (kind == .unknown) continue;
        const row = [2]u32{ sideRow(rows_a, c.a), sideRow(rows_b, c.b) };
        const key: []const u8 = switch (kind.keyRule()) {
            .header => "0",
            .position => try std.fmt.allocPrint(ar, "{d}", .{if (c.b == NONE) row[0] else row[1]}),
            .id, .name, .type_name => try ar.dupe(u8, side_doc.recordKey(side_r).k0),
        };
        const old: ?RecordBuf = if (c.a == NONE) null else try RecordBuf.fromFormat(ar, a, c.a);
        const new: ?RecordBuf = if (c.b == NONE) null else try RecordBuf.fromFormat(ar, b, c.b);
        var from = if (c.a == NONE) [2]i32{ 0, 0 } else anchor(a, c.a);
        const to = if (c.b == NONE) from else anchor(b, c.b);
        if (c.a == NONE) from = to;
        const keys = d.changeKeys(c);
        const change: ObjChange = switch (c.kind) {
            .added => .added,
            .removed => .removed,
            .changed => if (try moved(ar, a, c.a, b, c.b, c.parts, keys)) .moved else .modified,
        };
        if (c.kind == .changed) try props(ar, a, c.a, b, c.b, c.parts, keys, &o.prop);
        if (kind == .body or kind == .code)
            try source.append(gpa, ar, &o.source_hunks, @intCast(o.change.items.len), old, new);
        try o.change.append(ar, change);
        try o.kind.append(ar, kind);
        try o.key.append(ar, key);
        try o.row.append(ar, row);
        try o.old.append(ar, old);
        try o.new.append(ar, new);
        try o.from.append(ar, from);
        try o.to.append(ar, to);
        try o.prop_end.append(ar, @intCast(o.prop.items.len));
    }
    for (o.change.items, o.old.items, o.new.items) |ch, ol, nw| {
        assert((ol != null) == (ch != .added));
        assert((nw != null) == (ch != .removed));
    }
    return .{
        .arena = arena_state.state,
        .change = o.change.items,
        .kind = o.kind.items,
        .key = o.key.items,
        .row = o.row.items,
        .old = o.old.items,
        .new = o.new.items,
        .from = o.from.items,
        .to = o.to.items,
        .prop_end = o.prop_end.items,
        .prop = o.prop.items,
        .source_hunks = o.source_hunks.items,
    };
}

fn sideRow(rows: []const u32, r: u32) u32 {
    if (r == NONE) return NONE;
    assert(r < rows.len);
    return rows[r];
}

const Subset = struct {
    doc: format.Document,
    rows: std.ArrayList(u32),

    fn deinit(s: *Subset, gpa: Allocator) void {
        assert(s.rows.items.len == s.doc.recordCount());
        s.doc.deinit(gpa);
        s.rows.deinit(gpa);
    }
};

/// A format model of the header, the rows of `ids` (outside `whole` tables) and every row
/// of the `whole` tables, in (table, row) order, with their real rows.
fn subset(
    gpa: Allocator,
    doc: *const Document,
    ids: []const ObjId,
    whole: u32,
) Allocator.Error!Subset {
    const Pair = struct { t: u8, row: u32 };
    var locs: std.ArrayList(Pair) = .empty;
    defer locs.deinit(gpa);
    const bit = struct {
        fn has(w: u32, t: TableId) bool {
            return w & (@as(u32, 1) << @intCast(@backingInt(t))) != 0;
        }
    }.has;
    try locs.ensureTotalCapacity(gpa, ids.len);
    for (ids, 0..) |id, i| {
        if (i > 0 and ids[i - 1] == id) continue;
        const l = doc.findId(id) orelse continue;
        if (!bit(whole, l.table)) locs.appendAssumeCapacity(
            .{ .t = @backingInt(l.table), .row = l.row },
        );
    }
    for (TableId.ALL) |t| {
        if (!bit(whole, t)) continue;
        try locs.ensureUnusedCapacity(gpa, doc.tableLen(t));
        for (0..doc.tableLen(t)) |r| locs.appendAssumeCapacity(
            .{ .t = @backingInt(t), .row = @intCast(r) },
        );
    }
    const S = struct {
        fn less(_: void, x: Pair, y: Pair) bool {
            return if (x.t != y.t) x.t < y.t else x.row < y.row;
        }
    };
    std.mem.sort(Pair, locs.items, {}, S.less);
    var out: Subset = .{ .doc = try format.Document.init(gpa, doc.kind), .rows = .empty };
    errdefer out.deinit(gpa);
    try out.rows.ensureTotalCapacity(gpa, locs.items.len + 1);
    out.rows.appendAssumeCapacity(0);
    const sink: pool_mod.FormatSink = .{ .doc = &out.doc, .gpa = gpa };
    try pool_mod.emitAttrs(doc.header, &doc.strings, &doc.pool, sink);
    for (locs.items) |p| {
        switch (@as(TableId, @fromBackingInt(@intCast(p.t)))) {
            inline else => |ct| try tables.Ops(ct).emit(
                doc.tableConst(ct),
                p.row,
                &doc.strings,
                &doc.pool,
                sink,
            ),
        }
        out.rows.appendAssumeCapacity(p.row);
    }
    assert(out.rows.items.len == out.doc.recordCount());
    return out;
}

fn tableRows(gpa: Allocator, d: *const format.Document) Allocator.Error![]u32 {
    var next: [TableId.ALL.len]u32 = @splat(0);
    assert(d.recordCount() >= 1);
    const rows = try gpa.alloc(u32, d.recordCount());
    for (rows, 0..) |*r, i| {
        r.* = if (TableId.of(d.recordKind(@intCast(i)))) |t| blk: {
            next[@backingInt(t)] += 1;
            break :blk next[@backingInt(t)] - 1;
        } else 0;
    }
    assert(rows.len == d.recordCount());
    return rows;
}

fn anchor(d: *const format.Document, r: u32) [2]i32 {
    if (d.findAttr(r, "at")) |at| {
        const c = d.valueCoords(at);
        return .{ if (c.len > 0) c[0] else 0, if (c.len > 1) c[1] else 0 };
    }
    assert(r < d.recordCount());
    const shape = d.recordKind(r).schema().fields;
    const coords = d.fieldCoords(r);
    var sum = [2]i64{ 0, 0 };
    var n = [2]i64{ 0, 0 };
    var axis: usize = 0;
    for (coords, 0..) |v, i| {
        const ty = shape.ty(i) orelse continue;
        if (ty != .coord) continue;
        sum[axis] += v;
        n[axis] += 1;
        axis ^= 1;
    }
    assert(n[0] >= n[1]);
    return .{
        @intCast(@divTrunc(sum[0], @max(n[0], 1))),
        @intCast(@divTrunc(sum[1], @max(n[1], 1))),
    };
}

fn isTy(shape: format.Shape, i: usize, tag: std.meta.Tag(format.Ty)) bool {
    const ty = shape.ty(i) orelse return false;
    return ty == tag;
}

// tidy: allow(too-many-parameters) both sides of one record pair
fn moved(
    ar: Allocator,
    a: *const format.Document,
    ra: u32,
    b: *const format.Document,
    rb: u32,
    parts: format.Parts,
    keys: []const []const u8,
) Allocator.Error!bool {
    assert(parts.bits != 0);
    if (parts.contains(format.Parts.VERBATIM)) return false;
    if (parts.contains(format.Parts.COMMENTS)) return false;
    if (parts.contains(format.Parts.ATTRS) and !(keys.len == 1 and std.mem.eql(
        u8,
        keys[0],
        "at",
    ))) return false;
    const shape = a.recordKind(ra).schema().fields;
    const fa = a.fieldTexts(ra);
    const fb = b.fieldTexts(rb);
    if (fa.len() != fb.len()) return false;
    for (0..fa.len()) |i| {
        if (std.mem.eql(u8, fa.get(i), fb.get(i))) continue;
        if (!isTy(shape, i, .coord) and !isTy(shape, i, .orient)) return false;
    }
    const ca = a.fieldCoords(ra);
    const cb = b.fieldCoords(rb);
    var coords: std.ArrayList(usize) = .empty;
    try coords.ensureTotalCapacity(ar, fa.len());
    for (0..fa.len()) |i| if (isTy(shape, i, .coord)) coords.appendAssumeCapacity(i);
    const c = coords.items;
    for (0..c.len) |k| {
        if (cb[c[k]] - ca[c[k]] != cb[c[k % 2]] - ca[c[k % 2]]) return false;
    }
    assert(c.len <= fa.len());
    return true;
}

fn roleName(ty: ?format.Ty, coord: usize) []const u8 {
    const t = ty orelse return "value";
    return switch (t) {
        .coord => if (coord % 2 == 0) "x" else "y",
        .orient => "orient",
        .id, .id_ref => "id",
        .bool => "flag",
        .choice => "kind",
        .any, .number => "value",
    };
}

// tidy: allow(too-many-parameters) both sides of one record pair plus the output list
// tidy: allow-fn(allocation-in-loop) each prop's texts live in the diff's arena
fn props(
    ar: Allocator,
    a: *const format.Document,
    ra: u32,
    b: *const format.Document,
    rb: u32,
    parts: format.Parts,
    keys: []const []const u8,
    out: *std.ArrayList(Prop),
) Allocator.Error!void {
    const start = out.items.len;
    assert(a.recordKind(ra) == b.recordKind(rb)); // a modified record keeps its kind
    const shape = a.recordKind(ra).schema().fields;
    const fa = a.fieldTexts(ra);
    const fb = b.fieldTexts(rb);
    var coord: usize = 0;
    for (0..@max(fa.len(), fb.len())) |i| {
        const ty = shape.ty(i);
        const name = roleName(ty, coord);
        if (ty != null and ty.? == .coord) coord += 1;
        const x = if (i < fa.len()) fa.get(i) else "";
        const y = if (i < fb.len()) fb.get(i) else "";
        if (!std.mem.eql(u8, x, y)) try out.append(
            ar,
            .{ .name = name, .old = try ar.dupe(u8, x), .new = try ar.dupe(u8, y) },
        );
    }
    for (keys) |key| {
        try out.append(
            ar,
            .{
                .name = try ar.dupe(u8, key),
                .old = try attrText(ar, a, ra, key),
                .new = try attrText(ar, b, rb, key),
            },
        );
    }
    if (parts.contains(format.Parts.VERBATIM)) {
        try out.append(
            ar,
            .{
                .name = "text",
                .old = try joined(ar, a.verbatimTexts(ra)),
                .new = try joined(ar, b.verbatimTexts(rb)),
            },
        );
    }
    if (parts.contains(format.Parts.COMMENTS)) {
        try out.append(
            ar,
            .{
                .name = "comment",
                .old = try joined(ar, a.commentTexts(ra)),
                .new = try joined(ar, b.commentTexts(rb)),
            },
        );
    }
    assert(out.items.len > start or !parts.contains(format.Parts.FIELDS));
}

/// The key's lines' values joined by " ", lines joined by "; ".
// tidy: allow-fn(missing-reserve) one key's lines: their total length is not known up front
fn attrText(
    ar: Allocator,
    d: *const format.Document,
    r: u32,
    key: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines: usize = 0;
    assert(key.len > 0);
    const range = d.attrs(r);
    for (range.start..range.end) |k| {
        const ki: u32 = @intCast(k);
        if (!std.mem.eql(u8, d.attrKey(ki), key)) continue;
        if (lines > 0) try out.appendSlice(ar, "; ");
        lines += 1;
        const v = d.attrValues(ki);
        for (0..v.len()) |i| {
            if (i > 0) try out.append(ar, ' ');
            try out.appendSlice(ar, v.get(i));
        }
    }
    assert(lines <= range.len());
    return out.items;
}

fn joined(ar: Allocator, t: format.Texts) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    assert(t.len() < 1 << 30);
    var total: usize = t.len() -| 1;
    for (0..t.len()) |i| total += t.get(i).len;
    try out.ensureTotalCapacity(ar, total);
    for (0..t.len()) |i| {
        if (i > 0) out.appendAssumeCapacity('\n');
        out.appendSliceAssumeCapacity(t.get(i));
    }
    assert(out.items.len == total);
    return out.items;
}
