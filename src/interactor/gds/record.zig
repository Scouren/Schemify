//! The record layer of a GDSII stream (GDSII Stream Format manual, release 6.0): what a
//! record's type byte and data-type byte mean, the payload shape each record type takes, the
//! decoded `Record`, and GDSII's eight-byte real (excess-64, base-16 exponent) to and from
//! IEEE `f64`.
//!
//! A `Record` borrows its payload from the stream bytes: numbers stay big-endian and are read
//! through the accessors; a string payload has its NUL pad dropped and is valid UTF-8.

const std = @import("std");
const assert = std.debug.assert;

/// Record types, in GDSII's numeric order: the type byte is the tag.
pub const RecordType = enum(u8) {
    header, // 0x00
    bgn_lib,
    lib_name,
    units,
    end_lib,
    bgn_struct,
    struct_name,
    end_struct,
    boundary, // 0x08
    path,
    struct_ref,
    array_ref,
    text,
    layer,
    data_type,
    width,
    xy, // 0x10
    end_element,
    struct_ref_name,
    col_row,
    text_node,
    node,
    text_type,
    presentation,
    spacing, // 0x18
    string,
    strans,
    mag,
    angle,
    uinteger,
    ustring,
    ref_libs,
    fonts, // 0x20
    path_type,
    generations,
    attr_table,
    styp_table,
    str_type,
    elem_flags,
    elem_key,
    link_type, // 0x28
    link_keys,
    nodetype,
    prop_attr,
    prop_value,
    box,
    box_type,
    plex,
    begin_extn, // 0x30
    end_extn,
    tape_num,
    tape_code,
    str_class,
    reserved,
    format,
    mask,
    end_masks, // 0x38
    lib_dir_size,
    srf_name,
    lib_secur,

    /// The type with byte `b`, or null past the last (0x3b).
    pub fn fromByte(b: u8) ?RecordType {
        assert(count < 64);
        if (b >= count) return null;
        const t: RecordType = @fromBackingInt(@intCast(b));
        assert(@backingInt(t) == b);
        return t;
    }

    /// The `GdsRecordType` variant name, for error texts.
    pub fn rustName(t: RecordType) []const u8 {
        const name = rust_names[@backingInt(t)];
        assert(name.len > 0);
        assert(name.len <= 13);
        return name;
    }
};

/// Number of record types (bytes 0x00 to 0x3b).
pub const count = 60;

/// Data types, by their byte.
pub const DataType = enum(u8) {
    no_data,
    bit_array,
    int16,
    int32,
    real32,
    real64,
    string,

    /// The `GdsDataType` variant name, for error texts.
    pub fn rustName(d: DataType) []const u8 {
        const names = [_][]const u8{ "NoData", "BitArray", "I16", "I32", "F32", "F64", "Str" };
        assert(names.len == @typeInfo(DataType).@"enum".field_names.len);
        return names[@backingInt(d)];
    }
};

/// What a record type's payload must be: its data type and length (null: any even length).
pub const Shape = struct { dtype: DataType, len: ?u16 };

/// Each record type's shape; null for the 11 types GDSII never used (refused when read).
pub const shapes: [count]?Shape = blk: {
    const S = struct {
        fn s(d: DataType, len: ?u16) ?Shape {
            assert(len == null or len.? % 2 == 0);
            return .{ .dtype = d, .len = len };
        }
    };
    const none = S.s(.no_data, 0);
    const i16x1 = S.s(.int16, 2);
    const i32x1 = S.s(.int32, 4);
    const str = S.s(.string, null);
    const bits = S.s(.bit_array, 2);
    break :blk .{
        i16x1, S.s(.int16, 24), str, S.s(.real64, 16), none, S.s(.int16, 24), str, none, // 00
        none, none, none, none, none, i16x1, i16x1, i32x1, // 08
        S.s(.int32, null), none, str, S.s(.int16, 4), null, none, i16x1, bits, // 10
        null, str, bits, S.s(.real64, 8), S.s(.real64, 8), null, null, str, // 18
        str, i16x1, i16x1, str, null, null, bits, null, // 20
        null, null, i16x1, i16x1, str, none, i16x1, i32x1, // 28
        i32x1, i32x1, i16x1, S.s(.int16, 12), null, null, i16x1, str, // 30
        none, i16x1, str, i16x1, // 38
    };
};

const rust_names = [count][]const u8{
    "Header",        "BgnLib",    "LibName",   "Units",      "EndLib",      "BgnStruct",
    "StructName",    "EndStruct", "Boundary",  "Path",       "StructRef",   "ArrayRef",
    "Text",          "Layer",     "DataType",  "Width",      "Xy",          "EndElement",
    "StructRefName", "ColRow",    "TextNode",  "Node",       "TextType",    "Presentation",
    "Spacing",       "String",    "Strans",    "Mag",        "Angle",       "Uinteger",
    "Ustring",       "RefLibs",   "Fonts",     "PathType",   "Generations", "AttrTable",
    "StypTable",     "StrType",   "ElemFlags", "ElemKey",    "LinkType",    "LinkKeys",
    "Nodetype",      "PropAttr",  "PropValue", "Box",        "BoxType",     "Plex",
    "BeginExtn",     "EndExtn",   "TapeNum",   "TapeCode",   "StrClass",    "Reserved",
    "Format",        "Mask",      "EndMasks",  "LibDirSize", "SrfName",     "LibSecur",
};

/// One decoded record: its type and payload (borrowed from the stream).
pub const Record = struct {
    rtype: RecordType,
    /// Big-endian numbers as read, or a string without its pad.
    data: []const u8,

    /// The `k`th `i16`.
    pub fn int16(r: Record, k: usize) i16 {
        assert(shapes[@backingInt(r.rtype)].?.dtype == .int16);
        assert(2 * k + 2 <= r.data.len);
        return std.mem.readInt(i16, r.data[2 * k ..][0..2], .big);
    }

    /// The `k`th `i32`; a trailing 2 bytes of an XY count as no number.
    pub fn int32(r: Record, k: usize) i32 {
        assert(shapes[@backingInt(r.rtype)].?.dtype == .int32);
        assert(4 * k + 4 <= r.data.len);
        return std.mem.readInt(i32, r.data[4 * k ..][0..4], .big);
    }

    /// The `k`th real.
    pub fn real(r: Record, k: usize) f64 {
        assert(shapes[@backingInt(r.rtype)].?.dtype == .real64);
        assert(8 * k + 8 <= r.data.len);
        return real8Decode(std.mem.readInt(u64, r.data[8 * k ..][0..8], .big));
    }
};

/// Decodes GDSII's eight-byte real. Every factor is a power of two, so it is exact but for
/// the rounding of the 56-bit mantissa to 53 bits; |value| < 16^63, always finite.
pub fn real8Decode(v: u64) f64 {
    const exp: i32 = @as(i32, @intCast((v >> 56) & 0x7f)) - 64;
    const mantissa: f64 = @as(f64, @floatFromInt(v & 0x00ff_ffff_ffff_ffff)) / 0x1p56;
    assert(mantissa <= 1.0);
    const out = mantissa * std.math.ldexp(@as(f64, 1.0), 4 * exp);
    assert(std.math.isFinite(out));
    return if (v >> 63 != 0) -out else out;
}

/// Encodes `x` as GDSII's eight-byte real (bit for bit, `log2` included). A magnitude outside
/// GDSII's range (about 1e-77 to 7e75) wraps its exponent.
// ponytail: the exponent wraps (upstream's behaviour); clamp or refuse if a caller ever
// writes reals outside 1e-77..7e75.
pub fn real8Encode(x: f64) u64 {
    assert(std.math.isFinite(x));
    if (x == 0) return 0;
    var top: u8 = if (x < 0) 0x80 else 0;
    const v = @abs(x);
    const fexp = 0.25 * @log2(v);
    var e: i32 = @intFromFloat(@ceil(fexp));
    if (fexp == @ceil(fexp)) e += 1;
    // The `powi` gives exact powers of 16, or inf past f64's range: `ldexp` gives the same.
    const scaled = @round(v * std.math.ldexp(@as(f64, 1.0), 4 * (14 - e)));
    assert(scaled >= 0);
    // Rust's `as u64` saturates.
    const m: u64 = if (scaled >= 0x1p64) std.math.maxInt(u64) else @intFromFloat(scaled);
    top +%= @truncate(@as(u32, @bitCast(64 + e)));
    const out = (@as(u64, top) << 56) | (m & 0x00ff_ffff_ffff_ffff);
    assert(out >> 63 == top >> 7);
    return out;
}

comptime {
    assert(shapes.len == count);
    assert(@typeInfo(RecordType).@"enum".field_names.len == count);
}
