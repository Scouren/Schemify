//! Schematic records (rank 3: `inst wire label port text noconn shape`) -> their unordered SoA
//! tables, and back. Row-order rules and the shared ops shape are in `tables.zig`. Format rank 3;
//! (instance overrides: every attribute line other than `at`/`name` stays in the pool, a missing
//! line means the default).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const pool_mod = @import("pool.zig");
const strings_mod = @import("strings.zig");
const tables = @import("tables.zig");
const record = @import("record.zig");
const Pool = pool_mod.Pool;
const Span = pool_mod.Span;
const RecView = pool_mod.RecView;
const Strings = strings_mod.Strings;
const Sym = strings_mod.Sym;
const ObjId = strings_mod.ObjId;
const RecordKind = format.RecordKind;
const Orient = format.Orient;
const Owned = tables.Owned;

/// `inst` rows (unordered, capacity 2^22).
pub const Instances = std.MultiArrayList(InstOps.Row);
/// `wire` rows (unordered, capacity 2^22), endpoints normalized `(x1,y1) <= (x2,y2)`.
pub const Wires = std.MultiArrayList(WireOps.Row);
/// `label`, `port` and `text` rows (unordered, one table each, capacity 2^22).
pub const Placed = std.MultiArrayList(PlacedRow);
/// `noconn` rows (unordered, capacity 2^22).
pub const Noconns = std.MultiArrayList(NoconnOps.Row);
/// `shape` rows: schematic graphics (unordered, capacity 2^16).
pub const Shapes = std.MultiArrayList(ShapeOps.Row);

/// Returns whether an instance attribute key is a parameter override.
pub fn isOverride(key: []const u8) bool {
    assert(key.len < 1 << 30);
    for (record.INST_RESERVED) |r| if (std.mem.eql(u8, r, key)) return false;
    return true;
}

/// `inst` ops.
pub const InstOps = struct {
    /// One instance. `cell` is the cellref text; `attrs` every line except `at`/`name`.
    pub const Row = struct {
        id: ObjId,
        cell: Sym,
        x: i32,
        y: i32,
        name: Sym,
        attrs: Span,
        comments: Span,
        orient: Orient,
    };

    /// Appends a validated instance (`at` and `name` lifted into columns).
    pub fn push(
        t: *Instances,
        gpa: Allocator,
        rec: *const RecView,
        s: *Strings,
        p: *Pool,
    ) Allocator.Error!void {
        assert(rec.fields.len == 2);
        const at = rec.attr("at").?; // required
        const name = rec.attr("name").?.texts; // required
        assert(at.texts.len == 3);
        assert(at.milli.len == at.texts.len);
        assert(name.len == 1);
        try t.ensureUnusedCapacity(gpa, 1);
        const row: Row = .{
            .id = try ObjId.intern(gpa, rec.fields[0], s),
            .cell = try s.intern(gpa, rec.fields[1]),
            .x = at.milli[0],
            .y = at.milli[1],
            .orient = tables.orientOf(at.texts[2]),
            .name = try s.intern(gpa, name[0]),
            .attrs = try p.pushAttrs(gpa, rec, &.{ "at", "name" }, s),
            .comments = try p.pushLines(gpa, rec.comments, s),
        };
        t.appendAssumeCapacity(row);
    }

    /// Writes row `r`: `at` then `name` first, then the pool lines.
    pub fn emit(
        t: *const Instances,
        r: usize,
        s: *const Strings,
        p: *const Pool,
        sink: anytype,
    ) Allocator.Error!void {
        assert(r < t.len);
        const row = t.get(r);
        assert(row.id != .none);
        assert(row.cell != .none);
        try sink.begin(.inst);
        try sink.id(row.id, s);
        try sink.field(s.get(row.cell));
        try sink.attr("at");
        try sink.coordValue(row.x);
        try sink.coordValue(row.y);
        try sink.value(row.orient.asStr());
        try sink.attr("name");
        try sink.value(s.get(row.name));
        try pool_mod.emitAttrs(row.attrs, s, p, sink);
        try pool_mod.emitComments(row.comments, s, p, sink);
    }

    pub const kindAt = KindOf(Instances, .inst).kindAt;
    pub const idAt = IdOf(Instances).idAt;
    pub const nameAt = IdOf(Instances).nameAt;
    pub const owned = IdOf(Instances).owned;
};

/// `wire` ops.
pub const WireOps = struct {
    /// One wire; `(x1, y1) <= (x2, y2)` lexicographically.
    pub const Row = struct {
        id: ObjId,
        x1: i32,
        y1: i32,
        x2: i32,
        y2: i32,
        attrs: Span,
        comments: Span,
    };

    /// Appends a validated wire, normalizing its endpoints.
    pub fn push(
        t: *Wires,
        gpa: Allocator,
        rec: *const RecView,
        s: *Strings,
        p: *Pool,
    ) Allocator.Error!void {
        assert(rec.fields.len == 5);
        assert(rec.field_milli.len == rec.fields.len);
        const m = rec.field_milli;
        var a = [2]i32{ m[1], m[2] };
        var b = [2]i32{ m[3], m[4] };
        if (b[0] < a[0] or (b[0] == a[0] and b[1] < a[1])) std.mem.swap([2]i32, &a, &b);
        try t.ensureUnusedCapacity(gpa, 1);
        const row: Row = .{
            .id = try ObjId.intern(gpa, rec.fields[0], s),
            .x1 = a[0],
            .y1 = a[1],
            .x2 = b[0],
            .y2 = b[1],
            .attrs = try p.pushAttrs(gpa, rec, &.{}, s),
            .comments = try p.pushLines(gpa, rec.comments, s),
        };
        t.appendAssumeCapacity(row);
        assert(a[0] < b[0] or (a[0] == b[0] and a[1] <= b[1]));
    }

    /// Writes row `r`.
    pub fn emit(
        t: *const Wires,
        r: usize,
        s: *const Strings,
        p: *const Pool,
        sink: anytype,
    ) Allocator.Error!void {
        assert(r < t.len);
        const row = t.get(r);
        assert(row.x1 < row.x2 or (row.x1 == row.x2 and row.y1 <= row.y2));
        try sink.begin(.wire);
        try sink.id(row.id, s);
        for ([_]i32{ row.x1, row.y1, row.x2, row.y2 }) |c| try sink.coord(c);
        try pool_mod.emitAttrs(row.attrs, s, p, sink);
        try pool_mod.emitComments(row.comments, s, p, sink);
    }

    pub const kindAt = KindOf(Wires, .wire).kindAt;
    pub const idAt = IdOf(Wires).idAt;
    pub const nameAt = IdOf(Wires).nameAt;
    pub const owned = IdOf(Wires).owned;
};

/// One label, port or text: an anchor, an orientation and one text.
const PlacedRow = struct {
    id: ObjId,
    x: i32,
    y: i32,
    /// Net expression (label), pin name (port) or annotation (text).
    text: Sym,
    attrs: Span,
    comments: Span,
    orient: Orient,
};

/// `label`/`port`/`text` ops; `kind` is the table's one record kind.
pub fn PlacedOps(comptime kind: RecordKind) type {
    comptime assert(kind == .label or kind == .port or kind == .text);
    return struct {
        pub const Row = PlacedRow;

        /// Appends a validated record.
        pub fn push(
            t: *Placed,
            gpa: Allocator,
            rec: *const RecView,
            s: *Strings,
            p: *Pool,
        ) Allocator.Error!void {
            assert(rec.kind == kind);
            assert(rec.fields.len == 5);
            assert(rec.field_milli.len == rec.fields.len);
            try t.ensureUnusedCapacity(gpa, 1);
            const row: Row = .{
                .id = try ObjId.intern(gpa, rec.fields[0], s),
                .x = rec.field_milli[1],
                .y = rec.field_milli[2],
                .orient = tables.orientOf(rec.fields[3]),
                .text = try s.intern(gpa, rec.fields[4]),
                .attrs = try p.pushAttrs(gpa, rec, &.{}, s),
                .comments = try p.pushLines(gpa, rec.comments, s),
            };
            t.appendAssumeCapacity(row);
        }

        /// Writes row `r`.
        pub fn emit(
            t: *const Placed,
            r: usize,
            s: *const Strings,
            p: *const Pool,
            sink: anytype,
        ) Allocator.Error!void {
            assert(r < t.len);
            const row = t.get(r);
            assert(row.id != .none);
            try sink.begin(kind);
            try sink.id(row.id, s);
            try sink.coord(row.x);
            try sink.coord(row.y);
            try sink.field(row.orient.asStr());
            try sink.field(s.get(row.text));
            try pool_mod.emitAttrs(row.attrs, s, p, sink);
            try pool_mod.emitComments(row.comments, s, p, sink);
        }

        pub const kindAt = KindOf(Placed, kind).kindAt;
        pub const idAt = IdOf(Placed).idAt;
        pub const nameAt = IdOf(Placed).nameAt;
        pub const owned = IdOf(Placed).owned;
    };
}

/// `noconn` ops.
pub const NoconnOps = struct {
    /// One no-connect marker.
    pub const Row = struct {
        id: ObjId,
        x: i32,
        y: i32,
        attrs: Span,
        comments: Span,
    };

    /// Appends a validated noconn.
    pub fn push(
        t: *Noconns,
        gpa: Allocator,
        rec: *const RecView,
        s: *Strings,
        p: *Pool,
    ) Allocator.Error!void {
        assert(rec.fields.len == 3);
        assert(rec.field_milli.len == rec.fields.len);
        try t.ensureUnusedCapacity(gpa, 1);
        const row: Row = .{
            .id = try ObjId.intern(gpa, rec.fields[0], s),
            .x = rec.field_milli[1],
            .y = rec.field_milli[2],
            .attrs = try p.pushAttrs(gpa, rec, &.{}, s),
            .comments = try p.pushLines(gpa, rec.comments, s),
        };
        t.appendAssumeCapacity(row);
        assert(t.len > 0);
    }

    /// Writes row `r`.
    pub fn emit(
        t: *const Noconns,
        r: usize,
        s: *const Strings,
        p: *const Pool,
        sink: anytype,
    ) Allocator.Error!void {
        assert(r < t.len);
        const row = t.get(r);
        assert(row.id != .none);
        try sink.begin(.noconn);
        try sink.id(row.id, s);
        try sink.coord(row.x);
        try sink.coord(row.y);
        try pool_mod.emitAttrs(row.attrs, s, p, sink);
        try pool_mod.emitComments(row.comments, s, p, sink);
    }

    pub const kindAt = KindOf(Noconns, .noconn).kindAt;
    pub const idAt = IdOf(Noconns).idAt;
    pub const nameAt = IdOf(Noconns).nameAt;
    pub const owned = IdOf(Noconns).owned;
};

/// `shape` ops.
pub const ShapeOps = struct {
    /// One schematic shape. `form` is the rank-2 kind of the same name; `coords` holds every
    /// value after the form (an arc's start/sweep degrees as milli-degrees too).
    pub const Row = struct {
        id: ObjId,
        coords: Span,
        attrs: Span,
        comments: Span,
        form: RecordKind,
    };

    /// Appends a validated shape.
    pub fn push(
        t: *Shapes,
        gpa: Allocator,
        rec: *const RecView,
        s: *Strings,
        p: *Pool,
    ) Allocator.Error!void {
        assert(rec.fields.len >= 5);
        assert(rec.field_milli.len == rec.fields.len);
        try t.ensureUnusedCapacity(gpa, 1);
        const row: Row = .{
            .id = try ObjId.intern(gpa, rec.fields[0], s),
            .form = std.meta.stringToEnum(RecordKind, rec.fields[1]).?, // validated form word
            .coords = try p.pushCoords(gpa, rec.field_milli[2..]),
            .attrs = try p.pushAttrs(gpa, rec, &.{}, s),
            .comments = try p.pushLines(gpa, rec.comments, s),
        };
        assert(row.form.rank() == format.RANK_POSITIONAL);
        t.appendAssumeCapacity(row);
    }

    /// Writes row `r`.
    pub fn emit(
        t: *const Shapes,
        r: usize,
        s: *const Strings,
        p: *const Pool,
        sink: anytype,
    ) Allocator.Error!void {
        assert(r < t.len);
        const row = t.get(r);
        assert(row.coords.len >= 3);
        try sink.begin(.shape);
        try sink.id(row.id, s);
        try sink.field(row.form.asStr());
        for (p.coords.items[row.coords.start..row.coords.end()]) |c| try sink.coord(c);
        try pool_mod.emitAttrs(row.attrs, s, p, sink);
        try pool_mod.emitComments(row.comments, s, p, sink);
    }

    pub const kindAt = KindOf(Shapes, .shape).kindAt;
    pub const idAt = IdOf(Shapes).idAt;
    pub const nameAt = IdOf(Shapes).nameAt;

    /// Returns the pool entries row `r` owns (coordinates included).
    pub fn owned(t: *const Shapes, r: usize) Owned {
        assert(r < t.len);
        const others = t.items(.comments)[r].len + t.items(.coords)[r].len;
        return .{ .attrs = t.items(.attrs)[r], .others = others };
    }
};

/// `kindAt` of a one-kind table.
fn KindOf(comptime T: type, comptime kind: RecordKind) type {
    return struct {
        /// Returns the table's kind.
        pub fn kindAt(t: *const T, r: usize) RecordKind {
            assert(r < t.len);
            return kind;
        }
    };
}

/// Id, name and owned entries of an id-keyed table with `id attrs comments` columns.
fn IdOf(comptime T: type) type {
    return struct {
        /// Returns the row's id.
        pub fn idAt(t: *const T, r: usize, s: *const Strings) ObjId {
            assert(r < t.len);
            _ = s;
            return t.items(.id)[r];
        }
        /// Id-keyed rows have no name.
        pub fn nameAt(t: *const T, r: usize) Sym {
            assert(r < t.len);
            return .none;
        }
        /// Returns the pool entries row `r` owns.
        pub fn owned(t: *const T, r: usize) Owned {
            assert(r < t.len);
            return .{ .attrs = t.items(.attrs)[r], .others = t.items(.comments)[r].len };
        }
    };
}
