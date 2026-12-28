//! The netlist engine: SPRack (`deps/sprack`), the library that writes every netlist and that a
//! project's Python scripts import, in one warm Python child the app starts itself
//! (`engine/engine.py`). A part of the app, not a package: no manifest, nothing a person lists or
//! turns off. The window's child stands beside the plugins' in the bridge (`load.Sources.engine`);
//! the CLI's and the tests' is `deck.Headless`. Its tool rows (`engine/tools.records`) are found
//! by capability, as a package's are.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const process = @import("../plugin/process/process.zig");

/// The child's name, and the prefix of its tools.
pub const NAME = "sprack";
/// Its tool rows.
pub const TOOLS = @embedFile("engine/tools.records");
/// What the agent's prompt says of project scripts.
pub const SKILL = @embedFile("engine/skill.md");
/// The tool that provides `netlist.emit`.
pub const NETLIST = "sprack.netlist";
/// The tool that provides `script.run`.
pub const SCRIPT = "sprack.script";

/// Its folder in the app's Python directory (`build.zig`), and its file.
const FOLDER = "schemify_engine";
const FILE = "engine.py";
/// What its sandbox allows, and the variables that name a simulator's program for a script.
const GRANTS = [_][]const u8{
    "spawn:python3",      "read_project",       "write_project",
    "read:PDK_ROOT",      "spawn:ngspice",      "read:SPRACK_NGSPICE",
    "read:SPRACK_XYCE",   "read:SPRACK_VACASK", "read:SPRACK_SPECTRE",
    "read:SPRACK_HSPICE",
};

/// The engine's start from the first of the Python directories `pydirs` that has it, its sandbox
/// also reading `ro`; null when none has it. Texts in `a`.
pub fn child(
    ctx: *const platform.Context,
    a: Allocator,
    pydirs: []const []const u8,
    ro: []const []const u8,
) Allocator.Error!?process.Add {
    assert(std.mem.startsWith(u8, NETLIST, NAME ++ "."));
    for (pydirs) |py| {
        const dir = try std.fs.path.join(a, &.{ py, FOLDER });
        if (!platform.fs.exists(ctx.io, try std.fs.path.join(a, &.{ dir, FILE }))) continue;
        return .{
            .name = NAME,
            .prefix = NAME,
            .argv = &.{ "python3", FILE },
            .dir = dir,
            .pydir = py,
            .grants = &GRANTS,
            .tools = TOOLS,
            .ro = ro,
            .consented = true,
        };
    }
    return null;
}
