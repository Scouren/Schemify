//! The scene: the active document drawn as canvas primitive tables (`canvas.CanvasPrims`), plus the
//! tables the editor reads back: the owner object of each primitive, every object's geometry for
//! hit tests and box selection, connection points and junction dots.
//!
//! Data: up to `CanvasPrims.CAPACITY` (2^22) objects, 10^5 typical. Coordinates `i32` milli-units,
//! object index `u32`, layer `u8`. `owner` and `stamps` are parallel to the primitive tables (SoA,
//! one column per kind in `canvas.Table` order). An update (`update.zig`) edits in place: a removed
//! object's rows stay dead (`LAYER_DEAD`, owner `NONE`) so every other row keeps its index, and new
//! rows append; a build compacts on a new table. `prims` carries its own change log; the scene's
//! owner stamps it after every step. Allocation failure leaves `built` null (the next step
//! rebuilds); misuse is an assert.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../canvas/canvas.zig");
const doc = @import("../doc/doc.zig");
const elab = @import("../elab/elab.zig");
const selection = @import("../selection/selection.zig");

/// Placement math (`place`, `compose`, `arcPlaced`).
pub const geometry = @import("geometry.zig");
/// The symbol cache and text metrics.
pub const symbols = @import("symbols.zig");
/// Whole builds and the `Build` appender.
pub const build_mod = @import("build.zig");
/// Incremental updates from the document log.
const update_mod = @import("update.zig");
/// One document row as primitives.
pub const draw = @import("draw.zig");
/// Hit tests, box selection, the selected set and marks.
pub const select = @import("select.zig");
/// Records through grid symmetries (transform, anchor, snap).
pub const xrecord = @import("xrecord.zig");
/// Edit gestures as op lists.
pub const edit = @import("edit.zig");
/// Wire topology: connected wires, align, routes, connection points.
pub const wiring = @import("wiring.zig");
/// Cutting wires at points and through pins.
pub const cut = @import("cut.zig");
/// Join and trim.
pub const join = @import("join.zig");
/// Stretch and kissing moves.
pub const stretch = @import("stretch.zig");
/// The fixture projects and their dump (tests only; tests/fixtures/scene).
pub const fixture = @import("test/fixture.zig");
const dots = @import("dots.zig");
const conns = @import("conns.zig");
const objgrid = @import("objgrid.zig");

/// A selectable object: its table and its id (rank-3 kinds) or row (pins, graphics).
pub const ObjKey = selection.ObjKey;
/// A point in milli-units.
pub const Pt = [2]i32;
/// See `symbols.Symbols`.
pub const Symbols = symbols.Symbols;
/// See `select.Selected`.
pub const Selected = select.Selected;
/// See `build.build`.
pub const build = build_mod.build;
/// See `build.buildOf`.
pub const buildOf = build_mod.buildOf;
/// See `update.update`.
pub const update = update_mod.update;
/// See `select.hit`.
pub const hit = select.hit;
/// See `select.boxSelect`.
pub const boxSelect = select.boxSelect;
/// See `select.selectedPrims`.
pub const selectedPrims = select.selectedPrims;
/// See `select.marks`.
pub const marks = select.marks;

/// One xschem unit in milli-units.
pub const UNIT = symbols.UNIT;
/// Half side of a pin square.
pub const PIN_HALF = symbols.PIN_HALF;
/// Junction dot radius (xschem `cadhalfdotsize` at snap 10).
pub const DOT_R: i32 = 3_700;
/// Owner of a junction dot or a dead row; the object index nothing has.
pub const NONE: u32 = std.math.maxInt(u32);
/// Primitive kinds (`canvas.Table` order).
pub const KINDS = 6;

/// What a scene is drawn from: the project, the document's handle, the symbol cache (every
/// resolvable cell the document instantiates), the document's edit epoch and, optionally, its elab
/// state at that epoch.
pub const Src = struct {
    project: *const doc.project.Project,
    h: doc.open.DocHandle,
    syms: *const Symbols,
    epoch: u32 = 0,
    values: ?*const elab.state.CellState = null,
    look: Look = .{},
};

/// How instances are drawn: every one as its symbol, or those with a schematic of their own or all
/// of them as boxes; and whether the texts of a symbol show.
pub const Look = struct {
    boxes: enum(u2) { none, cells, all } = .none,
    texts: bool = true,
};

/// A palette layer and stroke style.
pub const Pen = struct { layer: u8, style: canvas.LineStyle = .plain };

/// A label's size (milli-units), layer and clockwise quarter turns.
pub const Font = struct { size: i32, layer: u8, rot: u8 = 0 };

/// See `elab.state.CellState`.
pub const CellState = elab.state.CellState;

/// Which side of a cell the scene draws: its schematic (rank 3) or its symbol (ranks 1–2).
pub const View = enum(u8) { schematic, symbol };

/// How a click hits an object: by distance to a segment, or inside its box.
pub const Hit = enum(u8) { box, segment };

/// One selectable object. `geom` is a segment's ends (`seg`), else its bounding box;
/// `stamp` is unique for the scene's life and carried by every row the object drew.
pub const Obj = struct { key: ObjKey, geom: [4]i32, stamp: u32, seg: bool };

/// Selectable objects (SoA): hit tests and box selection read these, never the document.
pub const Objects = struct {
    rows: std.MultiArrayList(Obj) = .empty,
    next_stamp: u32 = 0,

    /// Appends an object with a fresh stamp; returns its index.
    pub fn push(o: *Objects, gpa: Allocator, key: ObjKey, geom: [4]i32, h: Hit) !u32 {
        assert(o.rows.len < canvas.CanvasPrims.CAPACITY);
        const s = o.freshStamp();
        try o.rows.append(gpa, .{ .key = key, .geom = geom, .stamp = s, .seg = h == .segment });
        assert(o.rows.items(.stamp)[o.rows.len - 1] == s);
        return @intCast(o.rows.len - 1);
    }

    /// A stamp no row of the scene carries yet.
    pub fn freshStamp(o: *Objects) u32 {
        const s = o.next_stamp;
        o.next_stamp = std.math.add(u32, s, 1) catch @panic("stamps outlast 2^32 stampings");
        return s;
    }

    /// Removes object `i`; the last object takes its index (returned when there was one).
    pub fn swapRemove(o: *Objects, i: u32) ?u32 {
        assert(i < o.rows.len);
        const last = o.rows.len - 1;
        o.rows.swapRemove(i);
        assert(o.rows.len == last);
        return if (i != last) i else null;
    }

    /// Number of objects.
    pub fn len(o: *const Objects) u32 {
        return @intCast(o.rows.len);
    }

    /// The normalized bounding box of object `i`.
    pub fn bbox(o: *const Objects, i: usize) [4]i32 {
        assert(i < o.rows.len);
        const g = o.rows.items(.geom)[i];
        return .{ @min(g[0], g[2]), @min(g[1], g[3]), @max(g[0], g[2]), @max(g[1], g[3]) };
    }

    /// The keys column.
    pub fn keys(o: *const Objects) []const ObjKey {
        return o.rows.items(.key);
    }

    /// The geometry column.
    pub fn geoms(o: *const Objects) [][4]i32 {
        return o.rows.items(.geom);
    }
};

/// A connection point (pin, wire end, label anchor, noconn) and its owner (`NONE`: dead).
pub const Conn = struct { p: Pt, owner: u32, stamp: u32 };

/// What a scene was built from: document, view, document epoch, symbol cache epoch, look.
pub const Built = struct {
    h: doc.open.DocHandle,
    view: View,
    epoch: u32,
    symbols: u32,
    look: Look = .{},
};

/// Object key → object index, keys packed in a `u64`, one multiply per hash (never iterated,
/// so the order is never seen).
pub const KeyMap = std.HashMapUnmanaged(u64, u32, struct {
    /// One multiply: object ids are random 30-bit values.
    pub fn hash(_: @This(), n: u64) u64 {
        return (n ^ (n >> 32)) *% 0x9e37_79b9_7f4a_7c15;
    }
    /// Key equality.
    pub fn eql(_: @This(), a: u64, b: u64) bool {
        return a == b;
    }
}, 80);

/// The drawn document and its derived lookup tables (see the module doc).
pub const Scene = struct {
    prims: canvas.CanvasPrims = .{},
    owner: [KINDS]std.ArrayList(u32) = @splat(.empty),
    objs: Objects = .{},
    conn: std.MultiArrayList(Conn) = .empty,
    /// World bounds of everything drawn (`[0; 4]` when empty).
    extent: [4]i32 = @splat(0),
    built: ?Built = null,
    /// +1 per build or update (wrapping).
    generation: u64 = 0,
    index: KeyMap = .empty,
    /// The stamp of each primitive row (non-decreasing per kind), parallel to `owner`.
    stamps: [KINDS]std.ArrayList(u32) = @splat(.empty),
    /// The document log position of the last build or update (schematic view only).
    cursor: ?doc.Cursor = null,
    /// The objects the last update removed or stamped, sorted; unset after a build.
    touched_keys: std.ArrayList(ObjKey) = .empty,
    touched_set: bool = false,
    /// Dead primitive rows, for compaction.
    dead: usize = 0,
    wiring: dots.Wiring = .{},
    conn_grid: conns.ConnGrid = .{},
    obj_grid: objgrid.ObjGrid = .{},

    /// Frees every table.
    pub fn deinit(sc: *Scene, gpa: Allocator) void {
        assert(sc.dead <= sc.prims.len());
        assert(sc.index.count() == sc.objs.len() or sc.built == null);
        sc.prims.deinit(gpa);
        for (&sc.owner, &sc.stamps) |*o, *s| {
            o.deinit(gpa);
            s.deinit(gpa);
        }
        sc.objs.rows.deinit(gpa);
        sc.conn.deinit(gpa);
        sc.index.deinit(gpa);
        sc.touched_keys.deinit(gpa);
        sc.wiring.deinit(gpa);
        sc.conn_grid.deinit(gpa);
        sc.obj_grid.deinit(gpa);
        sc.* = undefined;
    }

    /// Object index of `key`, if drawn.
    pub fn find(sc: *const Scene, key: ObjKey) ?u32 {
        const o = sc.index.get(@backingInt(key)) orelse return null;
        assert(sc.objs.keys()[o] == key);
        return o;
    }

    /// The objects the last update removed or stamped (sorted; a key may no longer be
    /// drawn), or null after a build.
    pub fn touched(sc: *const Scene) ?[]const ObjKey {
        if (!sc.touched_set) return null;
        assert(std.sort.isSorted(ObjKey, sc.touched_keys.items, {}, ObjKey.lessThan));
        return sc.touched_keys.items;
    }

    /// The connection point of a drawn object nearest `p` (Euclidean; the first in `conn`
    /// order among equals), null when nothing is drawn. A ring search of the grid.
    pub fn nearestConn(sc: *const Scene, p: Pt) ?Pt {
        const q = sc.conn_grid.nearest(sc.conn.slice(), p);
        assert(q == null or sc.conn.len > 0);
        return q;
    }

    /// See `select.pick`.
    pub const pick = select.pick;
    /// See `select.selectBox`.
    pub const selectBox = select.selectBox;
};
