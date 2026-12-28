//! Records in, the library tree out: the one-record-lookahead descent over the library, structure
//! and element grammar, one pass, O(records). The descent is three fixed levels (library,
//! structure, element), never recursion on input depth; every loop either consumes a record or
//! stops, so `records_max` bounds it.
//!
//! The context stack only reaches error texts, and keeps upstream's quirk: a boundary pushes no
//! context but pops one. Once the lookahead is ENDLIB, `next` returns ENDLIB forever, so bytes
//! after it are ignored. `fail` names the peeked record, one too far (upstream's FIXME, kept for
//! the texts).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const record = @import("record.zig");
const err = @import("err.zig");
const tree = @import("tree.zig");
const date = @import("date.zig");
const Reader = @import("decode.zig").Reader;
const Record = record.Record;
const RecordType = record.RecordType;
const Context = err.Context;
const Diag = err.Diag;
const Error = err.Error;
const Library = tree.Library;
const Kind = tree.Kind;

const odd_xy = "GdsPoint coordinate vector: Invalid number of elements";

/// Reads stream `bytes` into the empty `lib` (rows added with `gpa`). On error `diag` says
/// why and `lib` holds the rows read so far (free them with `deinit` or the arena).
pub fn read(gpa: Allocator, bytes: []const u8, lib: *Library, diag: *Diag) Error!void {
    assert(lib.structs.len == 0);
    assert(lib.elems.len == 0);
    if (bytes.len > std.math.maxInt(u32)) return diag.fail(.stream_too_long);
    var p: Parser = .{
        .gpa = gpa,
        .lib = lib,
        .diag = diag,
        .rdr = .{ .bytes = bytes },
        .nxt = undefined,
        .records_max = bytes.len / 4 + 2,
    };
    p.nxt = try p.rdr.next(diag);
    assert(p.rdr.pos >= 4);
    try p.parseLib();
}

const Parser = struct {
    gpa: Allocator,
    lib: *Library,
    diag: *Diag,
    rdr: Reader,
    /// The lookahead record.
    nxt: Record,
    /// Records read, the lookahead included.
    numread: usize = 1,
    ctx: [err.ctx_depth_max]Context = undefined,
    ctx_len: u8 = 0,
    /// Bounds every loop: a record is at least 4 bytes.
    records_max: usize,

    /// Returns the lookahead and reads the next record (none once it is ENDLIB).
    fn next(p: *Parser) Error!Record {
        assert(p.ctx_len <= err.ctx_depth_max);
        if (p.nxt.rtype == .end_lib) return p.nxt;
        const numread = p.numread;
        const rv = p.nxt;
        p.nxt = try p.rdr.next(p.diag);
        p.numread += 1;
        assert(p.numread == numread + 1);
        return rv;
    }

    fn push(p: *Parser, c: Context) void {
        assert(p.ctx_len < err.ctx_depth_max);
        p.ctx[p.ctx_len] = c;
        p.ctx_len += 1;
        assert(p.ctx_len <= err.ctx_depth_max);
    }

    /// Pops a context; a no-op on an empty stack (the boundary quirk).
    fn pop(p: *Parser) void {
        assert(p.ctx_len <= err.ctx_depth_max);
        p.ctx_len -|= 1;
        assert(p.ctx_len < err.ctx_depth_max);
    }

    /// "Invalid GDS Record", naming `r`.
    fn invalid(p: *Parser, r: Record) Error {
        assert(p.numread >= 1);
        assert(r.data.len <= 65531);
        return p.parseError("Invalid GDS Record", r);
    }

    /// `msg`, naming the lookahead.
    fn fail(p: *Parser, msg: []const u8) Error {
        assert(msg.len > 0);
        assert(p.nxt.data.len <= 65531);
        return p.parseError(msg, p.nxt);
    }

    fn parseError(p: *Parser, msg: []const u8, r: Record) Error {
        assert(msg.len > 0);
        var e: err.Parse = .{
            .msg = msg,
            .record = r,
            .recordnum = p.numread,
            .bytepos = p.rdr.pos,
            .ctx_len = p.ctx_len,
        };
        @memcpy(e.ctx[0..p.ctx_len], p.ctx[0..p.ctx_len]);
        assert(e.ctx_len <= err.ctx_depth_max);
        return p.diag.fail(.{ .parse = e });
    }

    fn uninit(p: *Parser, field: []const u8) Error {
        assert(field.len > 0);
        assert(field.len <= 8);
        return p.diag.fail(.{ .uninitialized = field });
    }

    /// A BGNLIB or BGNSTR record's dates, checked.
    fn dates(p: *Parser, r: Record) Error![12]i16 {
        assert(r.data.len == 24);
        var d: [12]i16 = undefined;
        for (&d, 0..) |*v, k| v.* = r.int16(k);
        if (date.check(d)) |bad| return p.fail(switch (bad) {
            .modified => "Invalid modified time",
            .accessed => "Invalid accessed time",
        });
        assert(date.check(d) == null);
        return d;
    }

    /// `HEADER BGNLIB {LIBNAME | UNITS | <structure>}* ENDLIB`.
    fn parseLib(p: *Parser) Error!void {
        assert(p.ctx_len == 0);
        p.push(.library);
        const h = try p.next();
        if (h.rtype != .header) return p.fail("Invalid library: missing GDS HEADER record");
        const b = try p.next();
        if (b.rtype != .bgn_lib) return p.fail("Invalid library: missing GDS BGNLIB record");
        const lib_dates = try p.dates(b);
        var name: ?[]const u8 = null;
        var units: ?[2]f64 = null;
        for (0..p.records_max) |_| {
            const r = try p.next();
            switch (r.rtype) {
                .end_lib => break,
                .lib_name => name = r.data,
                .units => units = .{ r.real(0), r.real(1) },
                .bgn_struct => try p.parseStruct(r),
                .lib_dir_size, .srf_name, .lib_secur, .ref_libs, .fonts, .attr_table => {
                    return p.diag.fail(.{ .unsupported = r });
                },
                .generations, .format => return p.diag.fail(.{ .unsupported = r }),
                else => return p.invalid(r),
            }
        } else unreachable;
        p.lib.version = h.int16(0);
        p.lib.dates = lib_dates;
        p.lib.name = try p.lib.addStr(p.gpa, name orelse return p.uninit("name"));
        p.lib.units = units orelse return p.uninit("units");
        assert(p.nxt.rtype == .end_lib);
        assert(p.lib.structs.len <= p.records_max);
    }

    /// `BGNSTR STRNAME {<element>}* ENDSTR`, BGNSTR already read.
    fn parseStruct(p: *Parser, bgn: Record) Error!void {
        assert(bgn.rtype == .bgn_struct);
        p.push(.@"struct");
        const d = try p.dates(bgn);
        const name = try p.next();
        if (name.rtype != .struct_name) return p.fail("Missing Gds StructName");
        try p.lib.addStruct(p.gpa, try p.lib.addStr(p.gpa, name.data), d);
        for (0..p.records_max) |_| {
            const r = try p.next();
            const kind: Kind = switch (r.rtype) {
                .end_struct => break,
                .boundary => .boundary,
                .text => .text,
                .path => .path,
                .box => .box,
                .struct_ref => .sref,
                .array_ref => .aref,
                .node => .node,
                else => return p.invalid(r),
            };
            try p.parseElem(kind);
        } else unreachable;
        p.pop();
        assert(p.lib.structs.len > 0);
    }

    /// One element's records up to ENDEL, its required fields checked in this order.
    fn parseElem(p: *Parser, kind: Kind) Error!void {
        const spec = &specs[@backingInt(kind)];
        assert(spec.allowed & bit(.end_element) == 0);
        if (spec.ctx) |c| p.push(c);
        var e: Pending = .{ .o = .{ .prop_start = @intCast(p.lib.props.items.len) } };
        for (0..p.records_max) |_| {
            const r = try p.next();
            if (r.rtype == .end_element) break;
            if (spec.allowed & bit(r.rtype) == 0) return p.invalid(r);
            try p.take(spec, &e, r);
        } else unreachable;
        for (spec.required) |f| {
            const have = switch (f.field) {
                .layer => e.layer != null,
                .dtype => e.dtype != null,
                .xy => e.xy != null,
                .name => e.name != null,
                .colrow => e.colrow != null,
            };
            if (!have) return p.uninit(f.label);
        }
        p.pop();
        try p.finish(kind, &e);
        assert(p.lib.elems.items(.kind)[p.lib.elems.len - 1] == kind);
    }

    /// Takes one of an element's records into `e`.
    fn take(p: *Parser, spec: *const Spec, e: *Pending, r: Record) Error!void {
        assert(r.rtype != .end_element);
        assert(spec.allowed & bit(r.rtype) != 0);
        switch (r.rtype) {
            .layer => e.layer = r.int16(0),
            .data_type, .text_type, .nodetype, .box_type => e.dtype = r.int16(0),
            .xy => e.xy = try p.xyOf(spec.xy, r),
            .string, .struct_ref_name => e.name = r.data,
            .col_row => e.colrow = .{ r.int16(0), r.int16(1) },
            .width => e.o.width = r.int32(0),
            .path_type => e.o.path_type = r.int16(0),
            .begin_extn => e.o.begin_extn = r.int32(0),
            .end_extn => e.o.end_extn = r.int32(0),
            .plex => e.o.plex = r.int32(0),
            .elem_flags => e.o.elflags = r.data[0..2].*,
            .presentation => e.o.presentation = r.data[0..2].*,
            .strans => e.o.strans = try p.parseStrans(r),
            .prop_attr => return p.parseProperty(r.int16(0)),
            else => unreachable,
        }
        if (opt_records & bit(r.rtype) != 0) e.has_opts = true;
    }

    /// An XY's numbers checked for the kind; the raw bytes of whole numbers.
    fn xyOf(p: *Parser, rule: XyRule, r: Record) Error![]const u8 {
        assert(r.rtype == .xy);
        const n = r.data.len / 4;
        if (rule == .one and n != 2) return p.diag.fail(.{ .str = odd_xy });
        if (n % 2 != 0) return p.diag.fail(.{ .str = odd_xy });
        if (rule == .five and n != 10) return p.fail("Invalid XY for GdsBox");
        if (rule == .three and n != 6) return p.fail("Invalid XY for GdsArrayRef");
        assert(n * 4 <= r.data.len);
        return r.data[0 .. n * 4];
    }

    /// STRANS's kept bits, then any MAG and ANGLE records that follow.
    fn parseStrans(p: *Parser, r: Record) Error!tree.Strans {
        assert(r.data.len == 2);
        assert(r.rtype == .strans);
        var s: tree.Strans = .{ .bits = .{ r.data[0] & 0x80, r.data[1] & 0x06 } };
        for (0..p.records_max) |_| {
            switch (p.nxt.rtype) {
                .mag => s.mag = p.nxt.real(0),
                .angle => s.angle = p.nxt.real(0),
                else => return s,
            }
            _ = try p.next();
        }
        unreachable;
    }

    /// `PROPATTR PROPVALUE`, PROPATTR already read.
    fn parseProperty(p: *Parser, attr: i16) Error!void {
        assert(p.lib.props.items.len < std.math.maxInt(u32));
        p.push(.property);
        const r = try p.next();
        if (r.rtype != .prop_value) return p.fail("Gds Property without PropValue");
        p.pop();
        const value = try p.lib.addStr(p.gpa, r.data);
        try p.lib.props.append(p.gpa, .{ .attr = attr, .value = value });
        assert(p.lib.props.items.len > 0);
    }

    /// Appends the element's row, its points, name and optional fields.
    fn finish(p: *Parser, kind: Kind, e: *Pending) Error!void {
        const lib = p.lib;
        const raw = e.xy.?;
        assert(raw.len % 8 == 0);
        const n = raw.len / 8;
        try lib.points.ensureUnusedCapacity(p.gpa, n);
        var row: tree.Elem = .{ .kind = kind, .xy_start = @intCast(lib.points.items.len) };
        row.xy_len = @intCast(n);
        for (0..n) |k| lib.points.appendAssumeCapacity(.{
            .x = std.mem.readInt(i32, raw[8 * k ..][0..4], .big),
            .y = std.mem.readInt(i32, raw[8 * k + 4 ..][0..4], .big),
        });
        row.layer = e.layer orelse 0;
        row.dtype = e.dtype orelse 0;
        if (e.name) |s| row.name = try lib.addStr(p.gpa, s);
        e.o.prop_len = @intCast(lib.props.items.len - e.o.prop_start);
        if (e.colrow) |c| {
            e.o.cols = c[0];
            e.o.rows = c[1];
        }
        if (e.has_opts or e.o.prop_len > 0) row.opt = try lib.addOpts(p.gpa, e.o);
        try lib.addElem(p.gpa, row);
        assert(lib.xy(row).len == n);
    }
};

/// An element being read: required fields until checked, then the row.
const Pending = struct {
    layer: ?i16 = null,
    dtype: ?i16 = null,
    xy: ?[]const u8 = null,
    name: ?[]const u8 = null,
    colrow: ?[2]i16 = null,
    o: tree.Opts,
    has_opts: bool = false,
};

const XyRule = enum { many, one, three, five };
const Field = enum { layer, dtype, xy, name, colrow };
const Required = struct { field: Field, label: []const u8 };

/// What one kind takes: its context, records, XY rule and required fields.
const Spec = struct {
    ctx: ?Context,
    allowed: u64,
    xy: XyRule,
    required: []const Required,
};

fn bit(t: RecordType) u64 {
    assert(@backingInt(t) < 64);
    return @as(u64, 1) << @intCast(@backingInt(t));
}

fn mask(comptime ts: []const RecordType) u64 {
    var m: u64 = bit(.plex) | bit(.elem_flags) | bit(.prop_attr) | bit(.xy);
    for (ts) |t| m |= bit(t);
    assert(m & bit(.end_element) == 0);
    return m;
}

fn req(comptime f: Field, comptime label: []const u8) Required {
    assert(label.len > 0);
    return .{ .field = f, .label = label };
}

/// Records kept in `Opts`: an element with any of them gets an `Opts` row.
const opt_records = mask(&.{
    .width, .path_type, .begin_extn, .end_extn, .presentation, .strans, .col_row,
}) & ~bit(.xy) & ~bit(.prop_attr);

const lay = req(.layer, "layer");
const xy_req = req(.xy, "xy");
const path_records = &.{ .layer, .data_type, .width, .path_type, .begin_extn, .end_extn };
const sref_records = &.{ .struct_ref_name, .strans };
const aref_records = &.{ .struct_ref_name, .strans, .col_row };
const text_records = &.{ .layer, .text_type, .string, .presentation, .path_type, .width, .strans };

/// Indexed by `Kind`.
const specs = [_]Spec{
    .{ .ctx = null, .allowed = mask(&.{ .layer, .data_type }), .xy = .many, .required = &.{
        lay, req(.dtype, "datatype"), xy_req,
    } },
    .{ .ctx = .path, .allowed = mask(path_records), .xy = .many, .required = &.{
        lay, req(.dtype, "datatype"), xy_req,
    } },
    .{ .ctx = .struct_ref, .allowed = mask(sref_records), .xy = .one, .required = &.{
        req(.name, "name"), xy_req,
    } },
    .{ .ctx = .array_ref, .allowed = mask(aref_records), .xy = .three, .required = &.{
        req(.name, "name"), xy_req, req(.colrow, "cols"), req(.colrow, "rows"),
    } },
    .{ .ctx = .text, .allowed = mask(text_records), .xy = .one, .required = &.{
        req(.name, "string"), lay, req(.dtype, "texttype"), xy_req,
    } },
    .{ .ctx = .node, .allowed = mask(&.{ .layer, .nodetype }), .xy = .many, .required = &.{
        lay, req(.dtype, "nodetype"), xy_req,
    } },
    .{ .ctx = .box, .allowed = mask(&.{ .layer, .box_type }), .xy = .five, .required = &.{
        lay, req(.dtype, "boxtype"), xy_req,
    } },
};

comptime {
    assert(specs.len == @typeInfo(Kind).@"enum".field_names.len);
    assert(record.count <= 64);
}
