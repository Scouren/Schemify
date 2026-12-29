//! Edit gestures as `doc` op lists: pure maps from (document tables, selection, gesture parameters)
//! to ops. Every gesture becomes one transaction, so one undo; nothing here mutates a document.
//!
//! New objects get ids drawn here (`Ids`) so the editor can select what it just made. Ops,
//! records and key lists live in the caller's arena `a`. Allocation failure is the only
//! error; a stale key is skipped, never an error.

// tidy: allow-file(allocation-in-loop, missing-reserve) cold edit gestures: op, key and point
// lists grow in the caller's arena by what the selection holds
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const format = @import("../format/format.zig");
const selection = @import("../selection/selection.zig");
const xrecord = @import("xrecord.zig");
const Xform = xrecord.Xform;

const Document = doc.Document;
const Loc = doc.Loc;
const Op = doc.Op;
const RecordBuf = doc.RecordBuf;
const Target = doc.Target;
const TableId = doc.TableId;
const ObjKey = selection.ObjKey;
const Pt = [2]i32;

/// The id field placeholder doc replaces on insert.
pub const AUTO_ID = doc.ops.NEW_ID;

/// Draws fresh ids free in a document and not yet drawn by this transaction.
pub const Ids = struct {
    rng: *format.IdRng,
    a: Allocator,
    used: std.AutoHashMapUnmanaged(u32, void) = .empty,

    /// A fresh 6-char id (text in `a`) and its key value.
    pub fn draw(
        ids: *Ids,
        d: *const Document,
    ) Allocator.Error!struct { text: []const u8, key: u32 } {
        try ids.used.ensureUnusedCapacity(ids.a, 1);
        const Taken = struct {
            ids: *const Ids,
            d: *const Document,
            pub fn isTaken(t: @This(), s: []const u8) bool {
                const v = doc.ObjId.decode(s).?;
                if (t.ids.used.contains(@backingInt(v))) return true;
                const id = doc.ObjId.find(s, &t.d.strings) orelse return false;
                return t.d.findId(id) != null;
            }
        };
        const id = format.freshId(ids.rng, Taken{ .ids = ids, .d = d });
        const key: u32 = @backingInt(doc.ObjId.decode(&id.bytes).?);
        assert(!ids.used.contains(key));
        ids.used.putAssumeCapacity(key, {});
        return .{ .text = try ids.a.dupe(u8, &id.bytes), .key = key };
    }
};

/// Records inserted by one gesture and the selection keys of those with ids.
pub const Inserted = struct { ops: []Op = &.{}, keys: []ObjKey = &.{} };

/// One selected record that still exists.
pub const Sel = struct { loc: Loc, target: Target, rec: RecordBuf };

/// Where a selected object lives, if it still exists.
pub fn locOf(d: *const Document, key: ObjKey) ?Loc {
    const t = key.table();
    const loc: ?Loc = switch (t) {
        .pins, .graphics => if (key.key() < d.tableLen(t)) .{
            .table = t,
            .row = key.key(),
        } else null,
        else => blk: {
            const l = d.findId(@fromBackingInt(key.key())) orelse break :blk null;
            break :blk if (l.table == t) l else null;
        },
    };
    if (loc) |l| assert(l.row < d.tableLen(l.table));
    return loc;
}

/// The records of `sel` that still exist, with their targets, in selection order.
pub fn selectedRecords(a: Allocator, d: *const Document, sel: []const ObjKey) ![]Sel {
    var out: std.ArrayList(Sel) = try .initCapacity(a, sel.len);
    for (sel) |k| {
        const loc = locOf(d, k) orelse continue;
        const rec = try d.record(a, loc);
        out.appendAssumeCapacity(.{ .loc = loc, .target = try target(a, &rec, loc), .rec = rec });
    }
    assert(out.items.len <= sel.len);
    return out.items;
}

/// Keys of every drawn rank-3 object, table by table in row order (instances, wires,
/// labels, ports, noconns, texts, shapes): what select-all and align see.
pub fn schematicKeys(a: Allocator, d: *const Document) ![]ObjKey {
    const tables = [_]TableId{ .instances, .wires, .labels, .ports, .noconns, .texts, .shapes };
    var n: usize = 0;
    for (tables) |t| n += d.tableLen(t);
    var out: std.ArrayList(ObjKey) = try .initCapacity(a, n);
    inline for (tables) |t| {
        for (d.tableConst(t).items(.id)) |id| out.appendAssumeCapacity(.init(t, @backingInt(id)));
    }
    assert(out.items.len == n);
    return out.items;
}

/// Deletes the selection; graphics go highest row first so the rows still to delete stay
/// valid inside the transaction.
pub fn delete(a: Allocator, d: *const Document, sel: []const ObjKey) ![]Op {
    const recs = try selectedRecords(a, d, sel);
    std.mem.sort(Sel, recs, {}, deleteOrder);
    const ops = try a.alloc(Op, recs.len);
    for (ops, recs) |*o, r| o.* = .{ .delete = r.target };
    assert(ops.len <= sel.len);
    return ops;
}

/// Moves, turns or flips the selection as a group: one `put` per record.
pub fn transform(a: Allocator, d: *const Document, sel: []const ObjKey, x: Xform) ![]Op {
    const recs = try selectedRecords(a, d, sel);
    var ops: std.ArrayList(Op) = try .initCapacity(a, recs.len);
    for (recs) |*r| {
        if (!try xrecord.transform(a, &r.rec, x)) continue;
        ops.appendAssumeCapacity(.{ .put = .{ .target = r.target, .rec = r.rec } });
    }
    assert(ops.items.len <= sel.len);
    return ops.items;
}

/// Turns or flips every selected object about its own anchor (xschem Alt+R / Alt+F).
pub fn transformEach(
    a: Allocator,
    d: *const Document,
    sel: []const ObjKey,
    about: *const fn (Pt) Xform,
) ![]Op {
    const recs = try selectedRecords(a, d, sel);
    var ops: std.ArrayList(Op) = try .initCapacity(a, recs.len);
    for (recs) |*r| {
        const at = xrecord.anchor(&r.rec) orelse continue;
        if (!try xrecord.transform(a, &r.rec, about(at))) continue;
        ops.appendAssumeCapacity(.{ .put = .{ .target = r.target, .rec = r.rec } });
    }
    assert(ops.items.len <= sel.len);
    return ops.items;
}

/// Toggles `ignore` on the selected instances: removed where set, else `ignore true`.
pub fn toggleIgnore(a: Allocator, d: *const Document, sel: []const ObjKey) ![]Op {
    const recs = try selectedRecords(a, d, sel);
    var ops: std.ArrayList(Op) = try .initCapacity(a, recs.len);
    for (recs) |r| {
        if (r.rec.kind != .inst) continue;
        ops.appendAssumeCapacity(if (r.rec.findAttr("ignore") != null)
            .{ .remove_attr = .{ .target = r.target, .key = "ignore" } }
        else
            .{ .set_attr = .{
                .target = r.target,
                .key = "ignore",
                .values = try a.dupe([]const u8, &.{"true"}),
            } });
    }
    assert(ops.items.len <= sel.len);
    return ops.items;
}

/// Picks `<prefix><n>`, the smallest `n ≥ 1` no instance of `d` nor `taken` uses, and
/// adds it to `taken`. Asserts a non-empty prefix.
pub fn uniqueName(
    a: Allocator,
    d: *const Document,
    prefix: []const u8,
    taken: *std.StringHashMapUnmanaged(void),
) ![]const u8 {
    assert(prefix.len > 0);
    const names = d.instances.items(.name);
    var n: usize = 1;
    // Bounded: at most one more candidate than there are names.
    while (n <= names.len + taken.count() + 1) : (n += 1) {
        const cand = try std.fmt.allocPrint(a, "{s}{d}", .{ prefix, n });
        if (taken.contains(cand)) continue;
        if (used(d, names, cand)) continue;
        try taken.put(a, cand, {});
        return cand;
    }
    unreachable; // pigeonhole: one candidate is free
}

/// Whether one of `names` (symbols of `d`) reads `text`: interning makes it a symbol compare.
fn used(d: *const Document, names: []const doc.Sym, text: []const u8) bool {
    const sym = d.strings.find(text) orelse return false;
    return std.mem.indexOfScalar(doc.Sym, names, sym) != null;
}

/// Copies the selection through `x` with fresh ids, renumbered instance names and
/// suffixed pin names.
pub fn duplicate(
    a: Allocator,
    d: *const Document,
    sel: []const ObjKey,
    x: Xform,
    ids: *Ids,
) !Inserted {
    const recs = try selectedRecords(a, d, sel);
    const bufs = try a.alloc(RecordBuf, recs.len);
    for (bufs, recs) |*b, r| b.* = r.rec;
    return insertCopies(a, d, bufs, x, ids);
}

/// Inserts `recs` (copies of this or another document, e.g. the clipboard) through `x`,
/// skipping records the document kind does not allow or `x` cannot carry. The records are
/// rewritten in place.
pub fn insertCopies(
    a: Allocator,
    d: *const Document,
    recs: []RecordBuf,
    x: Xform,
    ids: *Ids,
) !Inserted {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var ops: std.ArrayList(Op) = try .initCapacity(a, recs.len);
    var keys: std.ArrayList(ObjKey) = try .initCapacity(a, recs.len);
    for (recs) |*rec| {
        const table = TableId.of(rec.kind) orelse continue;
        const legal = switch (rec.kind.schema().rank) {
            3 => d.kind != .shprim,
            1 => rec.kind == .pin and d.kind != .shbench,
            2 => d.kind != .shbench,
            else => false,
        };
        if (!legal or !try xrecord.transform(a, rec, x)) continue;
        switch (rec.kind.keyRule()) {
            .id => {
                const id = try ids.draw(d);
                rec.fields[0] = id.text;
                keys.appendAssumeCapacity(.init(table, id.key));
            },
            .name => if (rec.kind == .pin) {
                rec.fields[0] = try freePinName(a, d, rec.fields[0], &names);
            } else continue,
            .position => {},
            .header, .type_name => continue,
        }
        if (rec.kind == .inst) try renumber(a, d, rec, &names);
        ops.appendAssumeCapacity(.{ .insert = .{ .rec = rec.* } });
    }
    assert(ops.items.len <= recs.len);
    assert(keys.items.len <= ops.items.len);
    return .{ .ops = ops.items, .keys = keys.items };
}

/// Wire segments along `pts` (zero-length ones skipped), each with a fresh id.
pub fn wires(a: Allocator, d: *const Document, pts: []const Pt, ids: *Ids) !Inserted {
    const n = if (pts.len > 0) pts.len - 1 else 0;
    var ops: std.ArrayList(Op) = try .initCapacity(a, n);
    var keys: std.ArrayList(ObjKey) = try .initCapacity(a, n);
    for (0..n) |i| {
        if (std.meta.eql(pts[i], pts[i + 1])) continue;
        const id = try ids.draw(d);
        const rec = try wireRec(a, id.text, pts[i], pts[i + 1], &.{});
        ops.appendAssumeCapacity(.{ .insert = .{ .rec = rec } });
        keys.appendAssumeCapacity(.init(.wires, id.key));
    }
    assert(ops.items.len == keys.items.len);
    assert(ops.items.len < @max(pts.len, 1));
    return .{ .ops = ops.items, .keys = keys.items };
}

/// A wire record from `p` to `q` carrying `attrs`.
pub fn wireRec(a: Allocator, id: []const u8, p: Pt, q: Pt, attrs: []doc.record.Attr) !RecordBuf {
    var r = try RecordBuf.init(.wire).field(a, id);
    for ([_]i32{ p[0], p[1], q[0], q[1] }) |v| r = try r.field(a, try xrecord.coord(a, v));
    r.attrs = attrs;
    assert(r.fields.len == 5);
    return r;
}

/// A new instance of `cellref` at `at` named `name` (`id`: an id or `AUTO_ID`).
pub fn instance(
    a: Allocator,
    cellref: []const u8,
    at: Pt,
    o: format.Orient,
    name: []const u8,
    id: []const u8,
) !RecordBuf {
    assert(cellref.len > 0);
    assert(name.len > 0);
    assert(id.len > 0);
    const r = try (try RecordBuf.init(.inst).field(a, id)).field(a, cellref);
    const xy = [_][]const u8{ try xrecord.coord(a, at[0]), try xrecord.coord(a, at[1]), o.asStr() };
    return (try r.attr(a, "at", &xy)).attr(a, "name", &.{name});
}

/// A new `label`, `port` or `text` record.
pub fn placed(
    a: Allocator,
    kind: format.RecordKind,
    at: Pt,
    o: format.Orient,
    text: []const u8,
    id: []const u8,
) !RecordBuf {
    assert(kind == .label or kind == .port or kind == .text);
    assert(id.len > 0);
    var r = try RecordBuf.init(kind).field(a, id);
    r = try (try r.field(a, try xrecord.coord(a, at[0]))).field(a, try xrecord.coord(a, at[1]));
    return (try r.field(a, o.asStr())).field(a, text);
}

/// A net whose label draws as a symbol (`draw.zig`).
pub const Net = enum { ground, supply };

/// A new label of `net`, which points as its symbol does under `x`: ground down, a supply up.
pub fn netLabel(a: Allocator, net: Net, at: Pt, x: xrecord.Xform, id: []const u8) !RecordBuf {
    const ground = net == .ground;
    const o = xrecord.orient(x, if (ground) .R90 else .R270);
    const rec = try placed(a, .label, at, o, if (ground) "0" else "VDD", id);
    return if (ground) rec else rec.attr(a, "global", &.{"true"}); // `0` is global by its name
}

/// A new symbol pin `name` at `at`.
pub fn pin(a: Allocator, name: []const u8, at: Pt) !RecordBuf {
    assert(name.len > 0);
    const r = try (try RecordBuf.init(.pin).field(a, name)).field(a, "inout");
    return (try r.field(a, try xrecord.coord(a, at[0]))).field(a, try xrecord.coord(a, at[1]));
}

/// A new text of a symbol, in which `{name}` and the parameters stand for what an instance has.
pub fn symbolText(a: Allocator, at: Pt, o: format.Orient, text: []const u8) !RecordBuf {
    assert(text.len > 0);
    var r = try RecordBuf.init(.stext).field(a, try xrecord.coord(a, at[0]));
    r = try (try r.field(a, try xrecord.coord(a, at[1]))).field(a, o.asStr());
    return r.field(a, text);
}

/// A new symbol `line` or `rect` graphic from `p` to `q`.
pub fn shape(a: Allocator, kind: format.RecordKind, p: Pt, q: Pt) !RecordBuf {
    assert(kind == .line or kind == .rect);
    var r = RecordBuf.init(kind);
    for ([_]i32{ p[0], p[1], q[0], q[1] }) |v| r = try r.field(a, try xrecord.coord(a, v));
    assert(r.fields.len == 4);
    return r;
}

/// The edit target addressing `rec` at `loc` (id, name, or graphic row).
pub fn target(a: Allocator, rec: *const RecordBuf, loc: Loc) !Target {
    assert(TableId.of(rec.kind) == loc.table);
    const key = switch (rec.kind.keyRule()) {
        .position => try std.fmt.allocPrint(a, "{d}", .{loc.row}),
        else => if (rec.fields.len > 0) rec.fields[0] else "",
    };
    assert(key.len > 0);
    return .{ .kind = rec.kind, .key = key };
}

/// Leading letters of an instance name (`M12` → `M`; none → `X`).
pub fn namePrefix(name: []const u8) []const u8 {
    var end: usize = 0;
    while (end < name.len and std.ascii.isAlphabetic(name[end])) end += 1;
    const prefix = if (end == 0) "X" else name[0..end];
    assert(prefix.len > 0);
    return prefix;
}

/// Graphics first, highest row first; the rest after, highest row first.
fn deleteOrder(_: void, x: Sel, y: Sel) bool {
    const gx = x.loc.table == .graphics;
    const gy = y.loc.table == .graphics;
    if (gx != gy) return gx;
    return x.loc.row > y.loc.row;
}

fn freePinName(
    a: Allocator,
    d: *const Document,
    base: []const u8,
    names: *std.StringHashMapUnmanaged(void),
) ![]const u8 {
    const pins = d.pins.items(.name);
    var n: usize = 1;
    // Bounded: at most one candidate more than there are names taken.
    while (true) : (n += 1) {
        assert(n <= pins.len + names.count() + 1);
        const c = try std.fmt.allocPrint(a, "{s}_{d}", .{ base, n });
        if (names.contains(c)) continue;
        if (used(d, pins, c)) continue;
        try names.put(a, c, {});
        return c;
    }
}

/// Renames a copied instance `<prefix><n>` with a name free in `d` and `names`.
fn renumber(
    a: Allocator,
    d: *const Document,
    rec: *RecordBuf,
    names: *std.StringHashMapUnmanaged(void),
) !void {
    for (rec.attrs) |*at| {
        if (!std.mem.eql(u8, at.key, "name")) continue;
        if (at.values.len == 0) return;
        at.values[0] = try uniqueName(a, d, namePrefix(at.values[0]), names);
        return;
    }
}

test "name prefixes and unique names" {
    try std.testing.expectEqualStrings("M", namePrefix("M12"));
    try std.testing.expectEqualStrings("x", namePrefix("x1[3:0]"));
    try std.testing.expectEqualStrings("X", namePrefix("12"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Document = .init(.shcomp, 1);
    defer d.deinit(std.testing.allocator);
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    try std.testing.expectEqualStrings("R1", try uniqueName(a, &d, "R", &taken));
    try std.testing.expectEqualStrings("R2", try uniqueName(a, &d, "R", &taken));
}
