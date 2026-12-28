//! The program table's rows: one `PROGRAMS` row per `SimKind`, in `SimKind.ALL` order, and the
//! licensed checkers' argument templates. Data only; what the fields mean is `programs.Program`'s.
//!
//! Invariant (comptime): `PROGRAMS[i].kind` is `SimKind` `i`. Failure: none at run time.

const std = @import("std");
const assert = std.debug.assert;

const table = @import("table.zig");
const programs = @import("programs.zig");

const Program = programs.Program;
const Roles = programs.Roles;
const Template = programs.Template;

/// One row per `SimKind`, in `SimKind.ALL` order (`programs.program` indexes it).
pub const PROGRAMS = [table.SimKind.COUNT]Program{
    .{
        .kind = .ngspice,
        .name = "ngspice",
        .binary = "ngspice",
        .group = .simulator,
        .roles = .of(&.{.simulate}),
        .version_flag = "--version",
        .no_ssh = null,
        .no_download = null,
    },
    .{
        .kind = .openvaf,
        .name = "OpenVAF-r",
        .binary = "openvaf",
        // OpenVAF-Reloaded's builds (the store's download, Nix) install `openvaf-r`.
        .also = &.{"openvaf-r"},
        .group = .compiler,
        .roles = .of(&.{.compile}),
        .version_flag = "--version",
        .no_ssh = HERE,
        .no_download = null,
    },
    .{
        .kind = .iverilog,
        .name = "Icarus Verilog",
        .binary = "iverilog",
        .group = .compiler,
        .roles = .of(&.{.compile}),
        .version_flag = "-V",
        .no_ssh = HERE,
        .no_download = null,
    },
    .{
        .kind = .espice,
        .name = "ESpice",
        .binary = "espice",
        .group = .simulator,
        .roles = .of(&.{.simulate}),
        .version_flag = "--version",
        .no_ssh = null,
        .no_download = null,
    },
    .{
        .kind = .xyce,
        .name = "Xyce",
        .binary = "Xyce",
        .group = .simulator,
        .roles = .of(&.{.simulate}),
        .version_flag = "-v",
        .no_ssh = null,
        .no_download = null,
    },
    .{
        .kind = .ltspice,
        .name = "LTspice",
        .binary = "ltspice",
        .group = .simulator,
        .roles = .of(&.{.simulate}),
        .version_flag = null,
        .no_ssh = null,
        .no_download = LICENSED,
    },
    .{
        .kind = .spectre,
        .name = "Spectre",
        .binary = "spectre",
        .group = .simulator,
        .roles = .of(&.{.simulate}),
        .version_flag = "-version",
        .no_ssh = null,
        .no_download = LICENSED,
    },
    .{
        .kind = .hspice,
        .name = "HSPICE",
        .binary = "hspice",
        .group = .simulator,
        .roles = .of(&.{.simulate}),
        .version_flag = "-v",
        .no_ssh = null,
        .no_download = LICENSED,
    },
    .{
        .kind = .klayout,
        .name = "KLayout",
        .binary = "klayout",
        .group = .layout,
        .roles = .of(&.{ .view, .drc, .lvs, .erc, .pex }),
        .version_flag = "-v",
        .no_ssh = null,
        .no_download = null,
    },
    .{
        .kind = .magic,
        .name = "Magic",
        .binary = "magic",
        .group = .layout,
        .roles = .of(&.{ .drc, .pex }),
        .version_flag = "--version",
        .no_ssh = null,
        .no_download = null,
    },
    .{
        .kind = .netgen,
        .name = "netgen",
        .binary = "netgen",
        .group = .layout,
        .roles = .of(&.{.lvs}),
        .version_flag = null,
        .no_ssh = null,
        .no_download = null,
    },
    .{
        .kind = .gpurify,
        .name = "GPurify",
        .binary = "gpurify",
        .group = .layout,
        .roles = .of(&.{ .drc, .lvs, .erc, .pex }),
        .version_flag = null,
        .no_ssh = null,
        .no_download = null,
    },
    .{
        .kind = .calibre,
        .name = "Calibre",
        .binary = "calibre",
        .group = .signoff,
        .roles = .of(&.{ .drc, .lvs, .erc, .pex }),
        .version_flag = "-version",
        .no_ssh = null,
        .no_download = LICENSED,
        .templates = CALIBRE,
    },
    .{
        .kind = .pegasus,
        .name = "Pegasus",
        .binary = "pegasus",
        .group = .signoff,
        .roles = .of(&.{ .drc, .lvs, .erc }),
        .version_flag = "-version",
        .no_ssh = null,
        .no_download = LICENSED,
        .templates = PEGASUS,
    },
    .{
        .kind = .assura,
        .name = "Assura",
        .binary = "assura",
        .group = .signoff,
        .roles = .of(&.{ .drc, .lvs }),
        .version_flag = null,
        .no_ssh = null,
        .no_download = LICENSED,
        .templates = ASSURA,
    },
    .{
        .kind = .icv,
        .name = "IC Validator",
        .binary = "icv",
        .group = .signoff,
        .roles = .of(&.{ .drc, .lvs }),
        .version_flag = "-version",
        .no_ssh = null,
        .no_download = LICENSED,
        .templates = ICV,
    },
    .{
        .kind = .git,
        .name = "git",
        .binary = "git",
        .group = .system,
        .roles = .of(&.{.vcs}),
        .version_flag = "--version",
        .no_ssh = "SSH not supported: runs on the project",
        .no_download = "a system program: install it with your OS",
    },
    .{
        .kind = .interop,
        .name = "ciel (schemify-interop)",
        .binary = "schemify-interop",
        .group = .system,
        .roles = .of(&.{.fetch}),
        .version_flag = null,
        .no_ssh = "SSH not supported: installs kits here " ++
            "(a remote kit is the PDKs tab's SSH card)",
        .no_download = null,
    },
};

/// Arguments of the licensed checkers' templates, written out once.
const CALIBRE: []const Template = &.{
    .{ .role = .drc, .args = "-drc -hier -turbo {deck}" },
    .{ .role = .lvs, .args = "-lvs -hier -spice {reports}/{cell}.layout.sp {deck}" },
    .{ .role = .erc, .args = "-perc -hier {deck}" },
    .{ .role = .pex, .args = "-xrc -pdb -rc {deck} && -xrc -fmt -all {deck}" },
};
const PEGASUS: []const Template = &.{
    .{ .role = .drc, .args = "-drc {deck}" },
    .{ .role = .lvs, .args = "-lvs {deck}" },
    .{ .role = .erc, .args = "-perc {deck}" },
};
const ASSURA: []const Template = &.{
    .{ .role = .drc, .args = "{deck}" },
    .{ .role = .lvs, .args = "{deck}" },
};
const ICV: []const Template = &.{
    .{ .role = .drc, .args = "-i {gds} -c {cell} {deck}" },
    .{ .role = .lvs, .args = "-i {gds} -c {cell} -s {netlist} -sf SPICE {deck}" },
};

const LICENSED: ?[]const u8 = "licensed: bring your own";
const HERE: ?[]const u8 = "runs on this machine only";

comptime {
    for (PROGRAMS, 0..) |p, i| {
        assert(@backingInt(p.kind) == i); // PROGRAMS is in SimKind.ALL order.
        assert(p.binary.len != 0);
    }
}
