//! The library tree a stream reads into and writes from, as tables: structures (cells), their
//! elements (one row each, the seven kinds in one table), and pools for points, strings,
//! optional element fields and properties. Rows are only appended: the reader appends, and a
//! writer's caller appends through the `add*` functions. The caller owns the memory (pass an
//! arena, or call `deinit` with the same allocator).
//!
//! Invariants: a structure's elements are the contiguous rows `elem_start..+elem_len`, and an
//! element's points and properties are contiguous rows of their pools. A BOX has 5 points, an
//! AREF 3, an SREF and a TEXT 1; BOUNDARY, PATH and NODE any number (closure is not checked).
//! Several structures may share a name; readers take the first.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The default units: a database unit of 1e-3 user units (1 µm) and 1e-9 m.
pub const default_units = [2]f64{ 1e-3, 1e-9 };
/// The `opt` of an element with no optional field.
pub const no_opts = std.math.maxInt(u32);

/// A string in `Library.bytes`.
pub const Str = struct {
    off: u32 = 0,
    len: u32 = 0,
};

/// A point in database units.
pub const Point = extern struct { x: i32, y: i32 };

/// The seven element kinds.
pub const Kind = enum(u8) { boundary, path, sref, aref, text, node, box };

/// A structure (cell).
pub const Struct = struct {
    name: Str,
    /// BGNSTR's twelve numbers (`date.encodePair`).
    dates: [12]i16,
    elem_start: u32,
    elem_len: u32,
};

/// One element. Fields a kind does not have are 0.
pub const Elem = struct {
    kind: Kind,
    /// LAYER (not for references).
    layer: i16 = 0,
    /// DATATYPE, TEXTTYPE, NODETYPE or BOXTYPE (not for references).
    dtype: i16 = 0,
    xy_start: u32 = 0,
    xy_len: u32 = 0,
    /// TEXT's STRING, or a reference's SNAME.
    name: Str = .{},
    /// Row in `opts`, or `no_opts`. Every AREF has one (its COLROW).
    opt: u32 = no_opts,
};

/// STRANS: byte 0 keeps only the reflection bit (0x80), byte 1 only the absolute
/// magnification (0x04) and absolute angle (0x02) bits; MAG and ANGLE are optional.
pub const Strans = struct {
    bits: [2]u8,
    mag: ?f64 = null,
    angle: ?f64 = null,
};

/// The optional (cold) fields of one element.
pub const Opts = struct {
    elflags: ?[2]u8 = null,
    plex: ?i32 = null,
    /// PATH, TEXT.
    width: ?i32 = null,
    /// PATH, TEXT.
    path_type: ?i16 = null,
    begin_extn: ?i32 = null,
    end_extn: ?i32 = null,
    /// TEXT.
    presentation: ?[2]u8 = null,
    /// TEXT, SREF, AREF.
    strans: ?Strans = null,
    /// AREF's COLROW (required there).
    cols: i16 = 0,
    rows: i16 = 0,
    prop_start: u32 = 0,
    prop_len: u32 = 0,
};

/// A property: PROPATTR, PROPVALUE.
pub const Prop = struct { attr: i16, value: Str };

/// A GDSII library: one stream's structures, database units, version and dates.
pub const Library = struct {
    name: Str = .{},
    /// GDSII version (HEADER).
    version: i16 = 3,
    /// BGNLIB's twelve numbers (`date.encodePair`).
    dates: [12]i16 = @splat(0),
    /// UNITS: a database unit in user units, then in metres.
    units: [2]f64 = default_units,
    structs: std.MultiArrayList(Struct) = .empty,
    elems: std.MultiArrayList(Elem) = .empty,
    points: std.ArrayList(Point) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    opts: std.ArrayList(Opts) = .empty,
    props: std.ArrayList(Prop) = .empty,

    /// Frees every table (`gpa` is the allocator the rows were added with).
    pub fn deinit(lib: *Library, gpa: Allocator) void {
        assert(lib.bytes.items.len <= std.math.maxInt(u32));
        lib.structs.deinit(gpa);
        lib.elems.deinit(gpa);
        lib.points.deinit(gpa);
        lib.bytes.deinit(gpa);
        lib.opts.deinit(gpa);
        lib.props.deinit(gpa);
        lib.* = undefined;
    }

    /// The text of `s`.
    pub fn str(lib: *const Library, s: Str) []const u8 {
        assert(s.off <= lib.bytes.items.len);
        assert(s.len <= lib.bytes.items.len - s.off);
        return lib.bytes.items[s.off..][0..s.len];
    }

    /// Copies `text` into the string pool (at most 4 GiB in all).
    pub fn addStr(lib: *Library, gpa: Allocator, text: []const u8) Allocator.Error!Str {
        const off = lib.bytes.items.len;
        assert(text.len <= std.math.maxInt(u32) - off);
        try lib.bytes.appendSlice(gpa, text);
        assert(lib.bytes.items.len == off + text.len);
        return .{ .off = @intCast(off), .len = @intCast(text.len) };
    }

    /// Appends points; returns the first row.
    pub fn addPoints(lib: *Library, gpa: Allocator, pts: []const Point) Allocator.Error!u32 {
        const start = lib.points.items.len;
        assert(pts.len <= std.math.maxInt(u32) - start);
        try lib.points.appendSlice(gpa, pts);
        assert(lib.points.items.len == start + pts.len);
        return @intCast(start);
    }

    /// The points of `e`.
    pub fn xy(lib: *const Library, e: Elem) []const Point {
        assert(e.xy_start <= lib.points.items.len);
        assert(e.xy_len <= lib.points.items.len - e.xy_start);
        return lib.points.items[e.xy_start..][0..e.xy_len];
    }

    /// Starts a structure; the elements added next are its own.
    pub fn addStruct(lib: *Library, gpa: Allocator, name: Str, dates: [12]i16) !void {
        const n = lib.elems.len;
        assert(n <= std.math.maxInt(u32));
        try lib.structs.append(gpa, .{
            .name = name,
            .dates = dates,
            .elem_start = @intCast(n),
            .elem_len = 0,
        });
        assert(lib.structs.len > 0);
    }

    /// Appends an element to the last structure.
    pub fn addElem(lib: *Library, gpa: Allocator, e: Elem) !void {
        assert(lib.structs.len > 0);
        assert(e.opt == no_opts or e.opt < lib.opts.items.len);
        try lib.elems.append(gpa, e);
        const lens = lib.structs.items(.elem_len);
        lens[lens.len - 1] += 1;
        assert(lib.elems.len <= std.math.maxInt(u32));
    }

    /// Appends an optional-fields row; returns its index for `Elem.opt`.
    pub fn addOpts(lib: *Library, gpa: Allocator, o: Opts) Allocator.Error!u32 {
        assert(o.prop_start <= lib.props.items.len);
        assert(lib.opts.items.len < no_opts);
        try lib.opts.append(gpa, o);
        return @intCast(lib.opts.items.len - 1);
    }

    /// The properties of an element's optional fields.
    pub fn propsOf(lib: *const Library, o: Opts) []const Prop {
        assert(o.prop_start <= lib.props.items.len);
        assert(o.prop_len <= lib.props.items.len - o.prop_start);
        return lib.props.items[o.prop_start..][0..o.prop_len];
    }
};

comptime {
    assert(@sizeOf(Point) == 8);
    assert(@sizeOf(Str) == 8);
}
