//! The open kits' GDS layer numbers, for the GDS summary and the preview's roles (`shapes.role`).
//! No layout is generated here.
//!
//! Source: each kit's published layer map (sky130, gf180mcu, SG13G2), never a file of an
//! installed kit.

const std = @import("std");
const assert = std.debug.assert;

/// A GDS layer and datatype.
pub const Layer = extern struct {
    l: i16,
    d: i16,

    /// Whether `a` and `b` are the same layer and datatype.
    pub fn eql(a: Layer, b: Layer) bool {
        return a.l == b.l and a.d == b.d;
    }
};

/// The local interconnect and its contact to metal 1 (sky130's li1 and mcon).
const Local = struct { li: Layer, mcon: Layer };

/// One technology: its layers.
const Tech = struct {
    name: []const u8,
    diff: Layer,
    tap: Layer,
    poly: Layer,
    cont: Layer,
    local: ?Local,
    m1: Layer,
    via1: Layer,
    m2: Layer,
    m1_label: Layer,
    m2_label: Layer,
    nwell: Layer,
};

fn ly(l: i16, d: i16) Layer {
    return .{ .l = l, .d = d };
}

/// The open kits, in this order (the preview's role lookup depends on it).
pub const TECHS = [3]Tech{
    .{
        .name = "sky130",
        .diff = ly(65, 20),
        .tap = ly(65, 44),
        .poly = ly(66, 20),
        .cont = ly(66, 44),
        .local = .{ .li = ly(67, 20), .mcon = ly(67, 44) },
        .m1 = ly(68, 20),
        .via1 = ly(68, 44),
        .m2 = ly(69, 20),
        .m1_label = ly(68, 5),
        .m2_label = ly(69, 5),
        .nwell = ly(64, 20),
    },
    .{
        .name = "gf180mcu",
        .diff = ly(22, 0),
        .tap = ly(22, 0),
        .poly = ly(30, 0),
        .cont = ly(33, 0),
        .local = null,
        .m1 = ly(34, 0),
        .via1 = ly(35, 0),
        .m2 = ly(36, 0),
        .m1_label = ly(34, 10),
        .m2_label = ly(36, 10),
        .nwell = ly(21, 0),
    },
    .{
        .name = "sg13g2",
        .diff = ly(1, 0),
        .tap = ly(1, 0),
        .poly = ly(5, 0),
        .cont = ly(6, 0),
        .local = null,
        .m1 = ly(8, 0),
        .via1 = ly(19, 0),
        .m2 = ly(10, 0),
        .m1_label = ly(8, 25),
        .m2_label = ly(10, 25),
        .nwell = ly(31, 0),
    },
};

comptime {
    assert(@sizeOf(Layer) == 4);
}
