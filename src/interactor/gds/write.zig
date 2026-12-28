//! The library tree in, stream bytes out, in the record order: each record is its four header bytes
//! (length, type, data type from `record.shapes`) then its payload; a string is padded to an even
//! length with one NUL. One pass, O(elements). The caller's writer buffers; the caller flushes and
//! checks the flush.
//!
//! Order per element (brackets: written when present):
//! `KIND [ELFLAGS] [PLEX]`, then LAYER and the type record (not for references), or SNAME
//! `[strans]` (AREF: COLROW); PATH `[PATHTYPE] [WIDTH] [BGNEXTN] [ENDEXTN]`; TEXT
//! `[PRESENTATION] [PATHTYPE] [WIDTH] [strans]`; then XY, TEXT's STRING, the properties, ENDEL.

const std = @import("std");
const assert = std.debug.assert;
const record = @import("record.zig");
const err = @import("err.zig");
const tree = @import("tree.zig");
const date = @import("date.zig");
const RecordType = record.RecordType;
const Diag = err.Diag;
const Error = err.Error;
const Library = tree.Library;
const Writer = std.Io.Writer;

/// Longest record payload: 65535 bytes less the four header bytes.
const payload_max = 65531;

/// Writes `lib` as a stream to `w`. Errors: a string or XY too long for a record
/// (`RecordLen`, with the payload length in `diag`), or `w` fails (`WriteFailed`).
/// Bytes before the failing record are already written.
pub fn write(lib: *const Library, w: *Writer, diag: *Diag) Error!void {
    assert(lib.structs.len <= lib.elems.len + lib.structs.len);
    try int16Rec(w, .header, lib.version);
    try datesRec(w, .bgn_lib, lib.dates);
    try strRec(w, .lib_name, lib.str(lib.name), diag);
    try header(w, .units, 16);
    for (lib.units) |u| try w.writeInt(u64, record.real8Encode(u), .big);
    const s = lib.structs.slice();
    assert(s.len == lib.structs.len);
    for (s.items(.name), s.items(.dates), s.items(.elem_start), s.items(.elem_len)) |
        name,
        dates,
        start,
        len,
    | {
        assert(start + len <= lib.elems.len);
        try datesRec(w, .bgn_struct, dates);
        try strRec(w, .struct_name, lib.str(name), diag);
        for (start..start + len) |i| try writeElem(lib, lib.elems.get(i), w, diag);
        try header(w, .end_struct, 0);
    }
    try header(w, .end_lib, 0);
}

fn writeElem(lib: *const Library, e: tree.Elem, w: *Writer, diag: *Diag) Error!void {
    const o: tree.Opts = if (e.opt == tree.no_opts) .{} else lib.opts.items[e.opt];
    assert(e.opt == tree.no_opts or e.opt < lib.opts.items.len);
    const pts = lib.xy(e);
    assert(pts.len == switch (e.kind) {
        .box => 5,
        .aref => 3,
        .sref, .text => 1,
        else => pts.len,
    });
    try header(w, kind_records[@backingInt(e.kind)], 0);
    if (o.elflags) |f| try bitsRec(w, .elem_flags, f);
    if (o.plex) |v| try int32Rec(w, .plex, v);
    if (e.kind == .sref or e.kind == .aref) {
        try strRec(w, .struct_ref_name, lib.str(e.name), diag);
        if (o.strans) |t| try stransRecs(w, t);
        if (e.kind == .aref) {
            try header(w, .col_row, 4);
            try w.writeInt(i16, o.cols, .big);
            try w.writeInt(i16, o.rows, .big);
        }
    } else {
        try int16Rec(w, .layer, e.layer);
        try int16Rec(w, dtype_records[@backingInt(e.kind)], e.dtype);
    }
    if (e.kind == .text) if (o.presentation) |v| try bitsRec(w, .presentation, v);
    if (e.kind == .path or e.kind == .text) {
        if (o.path_type) |v| try int16Rec(w, .path_type, v);
        if (o.width) |v| try int32Rec(w, .width, v);
    }
    if (e.kind == .path) {
        if (o.begin_extn) |v| try int32Rec(w, .begin_extn, v);
        if (o.end_extn) |v| try int32Rec(w, .end_extn, v);
    }
    if (e.kind == .text) if (o.strans) |t| try stransRecs(w, t);
    try xyRec(w, pts, diag);
    if (e.kind == .text) try strRec(w, .string, lib.str(e.name), diag);
    for (lib.propsOf(o)) |p| {
        try int16Rec(w, .prop_attr, p.attr);
        try strRec(w, .prop_value, lib.str(p.value), diag);
    }
    try header(w, .end_element, 0);
}

/// Each kind's opening record, by `Kind`.
const kind_records = [_]RecordType{ .boundary, .path, .struct_ref, .array_ref, .text, .node, .box };
/// Each kind's type record, by `Kind` (references have none).
const dtype_records = [_]RecordType{
    .data_type, .data_type, .data_type, .data_type, .text_type, .nodetype, .box_type,
};

fn header(w: *Writer, t: RecordType, len: usize) Error!void {
    const shape = record.shapes[@backingInt(t)].?;
    assert(len <= payload_max);
    assert(shape.len == null or shape.len.? == len);
    try w.writeInt(u16, @intCast(len + 4), .big);
    try w.writeAll(&.{ @backingInt(t), @backingInt(shape.dtype) });
}

fn int16Rec(w: *Writer, t: RecordType, v: i16) Error!void {
    assert(record.shapes[@backingInt(t)].?.dtype == .int16);
    assert(record.shapes[@backingInt(t)].?.len.? == 2);
    try header(w, t, 2);
    try w.writeInt(i16, v, .big);
}

fn int32Rec(w: *Writer, t: RecordType, v: i32) Error!void {
    assert(record.shapes[@backingInt(t)].?.dtype == .int32);
    assert(record.shapes[@backingInt(t)].?.len.? == 4);
    try header(w, t, 4);
    try w.writeInt(i32, v, .big);
}

fn bitsRec(w: *Writer, t: RecordType, v: [2]u8) Error!void {
    assert(record.shapes[@backingInt(t)].?.dtype == .bit_array);
    assert(record.shapes[@backingInt(t)].?.len.? == 2);
    try header(w, t, 2);
    try w.writeAll(&v);
}

fn datesRec(w: *Writer, t: RecordType, d: [12]i16) Error!void {
    assert(t == .bgn_lib or t == .bgn_struct);
    assert(date.check(d) == null); // dates come from `DateTime`
    try header(w, t, 24);
    for (d) |v| try w.writeInt(i16, v, .big);
}

fn realRec(w: *Writer, t: RecordType, v: f64) Error!void {
    assert(t == .mag or t == .angle);
    assert(std.math.isFinite(v));
    try header(w, t, 8);
    try w.writeInt(u64, record.real8Encode(v), .big);
}

fn stransRecs(w: *Writer, s: tree.Strans) Error!void {
    assert(s.bits[0] & 0x7f == 0);
    assert(s.bits[1] & 0xf9 == 0);
    try bitsRec(w, .strans, s.bits);
    if (s.mag) |v| try realRec(w, .mag, v);
    if (s.angle) |v| try realRec(w, .angle, v);
}

fn strRec(w: *Writer, t: RecordType, s: []const u8, diag: *Diag) Error!void {
    assert(record.shapes[@backingInt(t)].?.dtype == .string);
    const len = s.len + s.len % 2;
    assert(len % 2 == 0);
    if (len > payload_max) return diag.fail(.{ .record_len = len });
    try header(w, t, len);
    try w.writeAll(s);
    if (s.len % 2 != 0) try w.writeByte(0);
}

fn xyRec(w: *Writer, pts: []const tree.Point, diag: *Diag) Error!void {
    assert(pts.len <= std.math.maxInt(u32));
    const len = 8 * pts.len;
    if (len > payload_max) return diag.fail(.{ .record_len = len });
    try header(w, .xy, len);
    for (pts) |p| {
        try w.writeInt(i32, p.x, .big);
        try w.writeInt(i32, p.y, .big);
    }
    assert(len % 8 == 0);
}
