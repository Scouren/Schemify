//! Records of one document -> typed SoA tables per record family, and back. Each table is a
//! `std.MultiArrayList` of its row struct (presenters read `t.items(.x)`); each family has an ops
//! namespace (`Ops(t)`) that pushes a `RecView` and emits a row into a sink;
//!
//! Row order: tables of ranks 1, 2, 4, 5 are in file order (port order, draw order,
//! document order); rank 3 and 6 tables are unordered (the writer sorts them). A row index
//! is valid until the next edit of its table. Capacities: `TableId.capacity`.
//! The rank-3 tables live in `schematic.zig`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const pool_mod = @import("pool.zig");
const strings_mod = @import("strings.zig");
const schematic = @import("schematic.zig");
const Pool = pool_mod.Pool;
const Span = pool_mod.Span;
const RecView = pool_mod.RecView;
const Strings = strings_mod.Strings;
const Sym = strings_mod.Sym;
const ObjId = strings_mod.ObjId;
const RecordKind = format.RecordKind;
const Orient = format.Orient;

/// One table of a document. Declaration order is rank order; the tag names are the
/// `Document` field names.
pub const TableId = enum(u8) {
    pins,
    params,
    impls,
    graphics,
    instances,
    wires,
    labels,
    ports,
    noconns,
    texts,
    shapes,
    constraints,
    waivers,
    doc_blocks,
    bodies,
    corners,
    configs,
    sweeps,
    montecarlos,
    optimizes,
    outputs,
    specs,
    codes,

    /// Every table, in rank order.
    pub const ALL = std.enums.values(TableId);

    /// Returns the table holding records of `kind`; null for the header, unknown records
    /// and project/lock/config kinds.
    pub fn of(kind: RecordKind) ?TableId {
        const t: TableId = switch (kind) {
            .pin => .pins,
            .param => .params,
            .impl => .impls,
            .line, .rect, .arc, .circle, .poly, .stext => .graphics,
            .inst => .instances,
            .wire => .wires,
            .label => .labels,
            .port => .ports,
            .noconn => .noconns,
            .text => .texts,
            .shape => .shapes,
            .constraint => .constraints,
            .waive => .waivers,
            .prose, .@"var" => .doc_blocks,
            .body => .bodies,
            .corner => .corners,
            .config => .configs,
            .sweep => .sweeps,
            .montecarlo => .montecarlos,
            .optimize => .optimizes,
            .output => .outputs,
            .spec => .specs,
            .code => .codes,
            .header, .lib, .plugin, .set, .locked, .key, .sim => return null,
            .plugin_order, .class, .unknown => return null,
        };
        assert(@backingInt(t) < ALL.len);
        assert(kind != .unknown);
        return t;
    }

    /// Returns whether row order is file order (ranks 1, 2, 4, 5).
    pub fn ordered(t: TableId) bool {
        assert(@backingInt(t) < ALL.len);
        return switch (t) {
            .pins, .params, .impls, .graphics, .doc_blocks, .bodies => true,
            else => false,
        };
    }

    /// Returns the row capacity; an insert past it is `E043`, a load past it panics.
    pub fn capacity(t: TableId) u32 {
        const c: u32 = switch (t) {
            .params => 1 << 8,
            .impls, .bodies => 1 << 4,
            .pins, .doc_blocks => 1 << 12,
            .graphics, .shapes, .constraints, .waivers => 1 << 16,
            .instances, .wires, .labels, .ports, .noconns, .texts => 1 << 22,
            .corners, .configs, .sweeps, .montecarlos => 1 << 12,
            .optimizes, .outputs, .specs, .codes => 1 << 12,
        };
        assert(c >= 16);
        assert(std.math.isPowerOfTwo(c));
        return c;
    }
};

comptime {
    for (TableId.ALL, 0..) |t, i| assert(@backingInt(t) == i);
    assert(@sizeOf(TableId) == 1);
    assert(@sizeOf(Loc) == 8);
    assert(@sizeOf(PinDir) == 1);
}

/// A row: table plus index. Stale after the table's next edit.
pub const Loc = extern struct {
    row: u32,
    table: TableId,
    _pad: [3]u8 = .{ 0, 0, 0 },

    /// Returns the location of `row` in `table`.
    pub fn at(table: TableId, row: u32) Loc {
        assert(row < table.capacity());
        return .{ .row = row, .table = table };
    }

    /// Returns whether both name the same row.
    pub fn eql(a: Loc, b: Loc) bool {
        assert(@sizeOf(Loc) == 8);
        return a.row == b.row and a.table == b.table;
    }
};

/// Pin direction (`pin <name> <dir> ...`).
pub const PinDir = enum(u8) {
    in,
    out,
    inout,

    /// Returns the file word.
    pub fn asStr(d: PinDir) []const u8 {
        const s = @tagName(d);
        assert(s.len <= 5);
        return s;
    }

    /// Parses the file word.
    pub fn parse(word: []const u8) error{UnknownWord}!PinDir {
        const d = std.meta.stringToEnum(PinDir, word) orelse return error.UnknownWord;
        assert(std.mem.eql(u8, d.asStr(), word));
        return d;
    }
};

/// The pool entries one row owns.
pub const Owned = struct { attrs: Span, others: u32 };

/// The ops namespace of table `t`.
pub fn Ops(comptime t: TableId) type {
    return switch (t) {
        .pins => PinOps,
        .graphics => GraphicOps,
        .instances => schematic.InstOps,
        .wires => schematic.WireOps,
        .labels => schematic.PlacedOps(.label),
        .ports => schematic.PlacedOps(.port),
        .texts => schematic.PlacedOps(.text),
        .noconns => schematic.NoconnOps,
        .shapes => schematic.ShapeOps,
        else => RecordOps,
    };
}

/// The table type of `t`.
pub fn Table(comptime t: TableId) type {
    return std.MultiArrayList(Ops(t).Row);
}

/// `pin` records (rank 1): file order = port order. Capacity 2^12.
pub const Pins = std.MultiArrayList(PinOps.Row);
/// Symbol graphics (rank 2) in draw order across all six kinds. Capacity 2^16.
pub const Graphics = std.MultiArrayList(GraphicOps.Row);
/// Text-only records (`param impl constraint waive prose var body` and bench kinds).
pub const Records = std.MultiArrayList(RecordOps.Row);

/// `pin` rows.
const PinOps = struct {
    /// One pin. `attrs` keeps `domain inherit number alias`.
    pub const Row = struct {
        name: Sym,
        x: i32,
        y: i32,
        attrs: Span,
        comments: Span,
        dir: PinDir,
    };

    /// Appends a validated pin.
    pub fn push(
        t: *Pins,
        gpa: Allocator,
        rec: *const RecView,
        s: *Strings,
        p: *Pool,
    ) Allocator.Error!void {
        assert(rec.fields.len == 4);
        assert(rec.field_milli.len == rec.fields.len);
        try t.ensureUnusedCapacity(gpa, 1);
        const row: Row = .{
            .name = try s.intern(gpa, rec.fields[0]),
            .dir = std.meta.stringToEnum(PinDir, rec.fields[1]).?, // validated
            .x = rec.field_milli[2],
            .y = rec.field_milli[3],
            .attrs = try p.pushAttrs(gpa, rec, &.{}, s),
            .comments = try p.pushLines(gpa, rec.comments, s),
        };
        t.appendAssumeCapacity(row);
        assert(t.len <= TableId.pins.capacity());
    }

    /// Writes row `r`.
    pub fn emit(
        t: *const Pins,
        r: usize,
        s: *const Strings,
        p: *const Pool,
        sink: anytype,
    ) Allocator.Error!void {
        assert(r < t.len);
        const row = t.get(r);
        assert(row.name != .none);
        try sink.begin(.pin);
        try sink.field(s.get(row.name));
        try sink.field(row.dir.asStr());
        try sink.coord(row.x);
        try sink.coord(row.y);
        try pool_mod.emitAttrs(row.attrs, s, p, sink);
        try pool_mod.emitComments(row.comments, s, p, sink);
    }

    /// Returns `.pin`.
    pub fn kindAt(t: *const Pins, r: usize) RecordKind {
        assert(r < t.len);
        return .pin;
    }
    /// Pins have no id.
    pub fn idAt(t: *const Pins, r: usize, s: *const Strings) ObjId {
        assert(r < t.len);
        _ = s;
        return .none;
    }
    /// Returns the pin name.
    pub fn nameAt(t: *const Pins, r: usize) Sym {
        assert(r < t.len);
        return t.items(.name)[r];
    }
    /// Returns the pool entries row `r` owns.
    pub fn owned(t: *const Pins, r: usize) Owned {
        assert(r < t.len);
        return .{ .attrs = t.items(.attrs)[r], .others = t.items(.comments)[r].len };
    }
};

/// Symbol graphics rows.
pub const GraphicOps = struct {
    /// One graphic. `coords`: line/rect `x1 y1 x2 y2`, arc/circle `cx cy r`, poly pairs,
    /// stext `x y`. `text`/`orient` for stext only, `angles` (number text) for arcs only.
    pub const Row = struct {
        coords: Span,
        text: Sym,
        angles: [2]Sym,
        attrs: Span,
        comments: Span,
        shape: RecordKind,
        orient: Orient,
    };

    /// Appends a validated graphic.
    pub fn push(
        t: *Graphics,
        gpa: Allocator,
        rec: *const RecView,
        s: *Strings,
        p: *Pool,
    ) Allocator.Error!void {
        const f = rec.fields;
        const m = rec.field_milli;
        assert(m.len == f.len);
        try t.ensureUnusedCapacity(gpa, 1);
        var row: Row = .{
            .coords = undefined,
            .text = .none,
            .angles = .{ .none, .none },
            .attrs = undefined,
            .comments = undefined,
            .shape = rec.kind,
            .orient = .R0,
        };
        switch (rec.kind) {
            .arc => {
                assert(f.len == 5);
                row.angles = .{ try s.intern(gpa, f[3]), try s.intern(gpa, f[4]) };
                row.coords = try p.pushCoords(gpa, m[0..3]);
            },
            .stext => {
                assert(f.len == 4);
                row.text = try s.intern(gpa, f[3]);
                row.orient = orientOf(f[2]);
                row.coords = try p.pushCoords(gpa, m[0..2]);
            },
            .line, .rect, .circle, .poly => row.coords = try p.pushCoords(gpa, m),
            else => unreachable, // not a graphic
        }
        row.attrs = try p.pushAttrs(gpa, rec, &.{}, s);
        row.comments = try p.pushLines(gpa, rec.comments, s);
        t.appendAssumeCapacity(row);
        assert((row.text == .none) == (rec.kind != .stext));
    }

    /// Writes row `r`: coords, then (arc) the angle texts or (stext) orient and text.
    pub fn emit(
        t: *const Graphics,
        r: usize,
        s: *const Strings,
        p: *const Pool,
        sink: anytype,
    ) Allocator.Error!void {
        assert(r < t.len);
        const row = t.get(r);
        switch (row.shape) {
            .arc => assert(row.coords.len == 3),
            .stext => assert(row.coords.len == 2),
            .poly => assert(row.coords.len % 2 == 0),
            else => {},
        }
        assert((row.angles[0] == .none) == (row.shape != .arc));
        try sink.begin(row.shape);
        for (p.coords.items[row.coords.start..row.coords.end()]) |c| try sink.coord(c);
        if (row.shape == .arc) {
            try sink.field(s.get(row.angles[0]));
            try sink.field(s.get(row.angles[1]));
        } else if (row.shape == .stext) {
            try sink.field(row.orient.asStr());
            try sink.field(s.get(row.text));
        }
        try pool_mod.emitAttrs(row.attrs, s, p, sink);
        try pool_mod.emitComments(row.comments, s, p, sink);
    }

    /// Returns the graphic kind.
    pub fn kindAt(t: *const Graphics, r: usize) RecordKind {
        assert(r < t.len);
        return t.items(.shape)[r];
    }
    /// Graphics have no id.
    pub fn idAt(t: *const Graphics, r: usize, s: *const Strings) ObjId {
        assert(r < t.len);
        _ = s;
        return .none;
    }
    /// Graphics have no name.
    pub fn nameAt(t: *const Graphics, r: usize) Sym {
        assert(r < t.len);
        return .none;
    }
    /// Returns the pool entries row `r` owns.
    pub fn owned(t: *const Graphics, r: usize) Owned {
        assert(r < t.len);
        const others = t.items(.comments)[r].len + t.items(.coords)[r].len;
        return .{ .attrs = t.items(.attrs)[r], .others = others };
    }
};

/// Text-only record rows (one table per kind; `doc_blocks` holds `prose` and `var`).
const RecordOps = struct {
    /// `fields` holds up to 3 positional values (unused slots `.none`); the key is
    /// `fields[0]`. `waive`'s instance id is `fields[1]` as text.
    pub const Row = struct {
        fields: [3]Sym,
        verbatim: Span,
        attrs: Span,
        comments: Span,
        kind: RecordKind,
    };

    /// Appends a validated record.
    pub fn push(
        t: *Records,
        gpa: Allocator,
        rec: *const RecView,
        s: *Strings,
        p: *Pool,
    ) Allocator.Error!void {
        assert(rec.fields.len <= 3);
        assert(rec.kind != .unknown);
        try t.ensureUnusedCapacity(gpa, 1);
        var f: [3]Sym = .{ .none, .none, .none };
        for (rec.fields, 0..) |text, i| f[i] = try s.intern(gpa, text);
        const row: Row = .{
            .fields = f,
            .verbatim = try p.pushLines(gpa, rec.verbatim, s),
            .attrs = try p.pushAttrs(gpa, rec, &.{}, s),
            .comments = try p.pushLines(gpa, rec.comments, s),
            .kind = rec.kind,
        };
        t.appendAssumeCapacity(row);
        assert(t.len > 0);
    }

    /// Writes row `r`.
    pub fn emit(
        t: *const Records,
        r: usize,
        s: *const Strings,
        p: *const Pool,
        sink: anytype,
    ) Allocator.Error!void {
        assert(r < t.len);
        const row = t.get(r);
        try sink.begin(row.kind);
        const arity = row.kind.schema().fields.fixed.len;
        assert(arity <= 3);
        for (row.fields[0..arity]) |f| try sink.field(s.get(f));
        try pool_mod.emitAttrs(row.attrs, s, p, sink);
        for (p.lines.items[row.verbatim.start..row.verbatim.end()]) |l| try sink.verbatim(s.get(l));
        try pool_mod.emitComments(row.comments, s, p, sink);
    }

    /// Returns the record kind of row `r`.
    pub fn kindAt(t: *const Records, r: usize) RecordKind {
        assert(r < t.len);
        return t.items(.kind)[r];
    }
    /// Returns the id of an id-keyed row, else `.none`.
    pub fn idAt(t: *const Records, r: usize, s: *const Strings) ObjId {
        assert(r < t.len);
        if (t.items(.kind)[r].keyRule() != .id) return .none;
        const f = t.items(.fields)[r][0];
        assert(f != .none);
        return ObjId.find(s.get(f), s).?; // interned when the row was pushed
    }
    /// Returns the name of a name-keyed row, else `.none`.
    pub fn nameAt(t: *const Records, r: usize) Sym {
        assert(r < t.len);
        return if (t.items(.kind)[r].keyRule() == .name) t.items(.fields)[r][0] else .none;
    }
    /// Returns the pool entries row `r` owns.
    pub fn owned(t: *const Records, r: usize) Owned {
        assert(r < t.len);
        const others = t.items(.comments)[r].len + t.items(.verbatim)[r].len;
        return .{ .attrs = t.items(.attrs)[r], .others = others };
    }
};

/// Moves row `from` to `to` in every column (rotating the rows between).
pub fn moveRow(comptime Row: type, t: *std.MultiArrayList(Row), from: usize, to: usize) void {
    assert(from < t.len);
    assert(to < t.len);
    const sl = t.slice();
    inline for (comptime std.enums.values(std.MultiArrayList(Row).Field)) |f| {
        const col = sl.items(f);
        if (from < to) {
            std.mem.rotate(@TypeOf(col[0]), col[from .. to + 1], 1);
        } else {
            std.mem.rotate(@TypeOf(col[0]), col[to .. from + 1], from - to);
        }
    }
}

/// Parses a validated orientation word.
pub fn orientOf(text: []const u8) Orient {
    assert(text.len <= 5);
    return Orient.parse(text) catch |e| std.debug.panic("orientation validated: {t}", .{e});
}

test "move rotates every column" {
    const gpa = std.testing.allocator;
    var t: Pins = .{};
    defer t.deinit(gpa);
    for (0..4) |i| try t.append(gpa, .{
        .name = Sym.of(@intCast(i)),
        .x = @intCast(i),
        .y = 0,
        .attrs = .{},
        .comments = .{},
        .dir = .in,
    });
    moveRow(PinOps.Row, &t, 0, 2);
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 0, 3 }, t.items(.x));
    moveRow(PinOps.Row, &t, 2, 0);
    try std.testing.expectEqualSlices(i32, &.{ 0, 1, 2, 3 }, t.items(.x));
}
