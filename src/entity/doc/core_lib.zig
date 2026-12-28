//! The bundled `core` library: the 23 device symbols compiled in, sorted by name. The files under
//! `devices/` are fixed (they are the netlist contract: pin names, order and coordinates never
//! move). Owns nothing at run time.

const std = @import("std");
const assert = std.debug.assert;

/// One bundled file: its name (`res.shprim`) and bytes.
const CoreFile = struct { name: []const u8, bytes: []const u8 };

const NAMES = [_][]const u8{
    "ammeter.shprim",
    "bsource.shprim",
    "cap.shprim",
    "cccs.shprim",
    "ccvs.shprim",
    "diode.shprim",
    "gnd.shprim",
    "ind.shprim",
    "isource.shprim",
    "nmos4.shprim",
    "npn.shprim",
    "parax_cap.shprim",
    "pmos4.shprim",
    "pnp.shprim",
    "probe.shprim",
    "res.shprim",
    "switch.shprim",
    "tline.shprim",
    "vccs.shprim",
    "vcvs.shprim",
    "vdd.shprim",
    "vsource.shprim",
    "vswitch.shprim",
};

const FILES: [NAMES.len]CoreFile = blk: {
    var out: [NAMES.len]CoreFile = undefined;
    for (NAMES, 0..) |n, i| out[i] = .{ .name = n, .bytes = @embedFile("devices/" ++ n) };
    break :blk out;
};

/// Returns the bundled files, sorted by name.
pub fn coreLibrary() []const CoreFile {
    assert(FILES.len == 23);
    for (FILES[1..], 0..) |f, i| assert(std.mem.order(u8, FILES[i].name, f.name) == .lt);
    return &FILES;
}

/// Returns the bytes of the cell named by stem (`res`), linear scan.
pub fn coreFile(cell: []const u8) ?[]const u8 {
    assert(!std.mem.endsWith(u8, cell, ".shprim"));
    for (FILES) |f| {
        const stem = f.name[0 .. f.name.len - ".shprim".len];
        if (std.mem.eql(u8, stem, cell)) return f.bytes;
    }
    return null;
}

test "files are sorted and found by stem" {
    const lib = coreLibrary();
    try std.testing.expect(coreFile("res") != null);
    try std.testing.expect(coreFile("lab_pin") == null);
    for (lib) |f| {
        try std.testing.expect(std.mem.endsWith(u8, f.name, ".shprim"));
        try std.testing.expectEqual(f.bytes.ptr, coreFile(f.name[0 .. f.name.len - 7]).?.ptr);
    }
}
