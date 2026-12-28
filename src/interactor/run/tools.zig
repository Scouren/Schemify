//! How a run reaches its simulator: the `SimDesc` run description (built-in rows here, installed
//! simulator wrappers read by `entity/run/simulator_records.zig`), the user's command override
//! (`schemify.sim` row) and the runner's configuration. Data only; no I/O.

const std = @import("std");
const assert = std.debug.assert;
const run_entity = @import("../../entity/run/run.zig");
const deck_mod = @import("deck.zig");

/// One simulator's run description.
pub const SimDesc = run_entity.simulator.SimDesc;

/// The built-in rows, in the detection order minus ESPice, then the SPRack simulators that are no
/// netlist dialect.
pub const builtins = [_]SimDesc{
    .{
        .name = "ngspice",
        .grammar = "ngspice",
        .program = "ngspice",
        .args = &.{ "-b", "-r", "{raw}", "{netlist}" },
        .raw = &.{"out.raw"},
        .op_vector = "@{dev}[{param}]",
        .seed = ".option seed={n}",
        .veriloga = .osdi,
        .verilog = .d_cosim,
        .flags = .{
            .control = true,
            .subckt_params = true,
            .xspice = true,
            .keeps_names = true,
            .remote = true,
        },
    },
    .{
        .name = "xyce",
        .grammar = "xyce",
        .program = "Xyce",
        .args = &.{ "-r", "{raw}", "{netlist}" },
        .raw = &.{"out.raw"},
        .flags = .{ .subckt_params = true, .remote = true },
    },
    .{
        .name = "ltspice",
        .grammar = "ltspice",
        .program = "ltspice",
        .args = &.{ "-b", "{netlist}" },
        .raw = &.{"netlist.raw"},
        .flags = .{ .subckt_params = true },
    },
    .{
        .name = "spectre",
        .grammar = "spectre",
        .program = "spectre",
        .args = &.{ "-format", "nutbin", "-raw", "{raw}", "{netlist}" },
        .raw = &.{"out.raw"},
        .flags = .{ .subckt_params = true, .remote = true },
    },
    .{
        .name = "hspice",
        .grammar = "hspice",
        .program = "hspice",
        .args = &.{ "-i", "{netlist}", "-o", "out" },
        // The `read_raw` order: ac0, sw0, tr0.
        .raw = &.{ "out.ac0", "out.sw0", "out.tr0" },
        .raw_format = .hspice_ascii,
        .post = &.{".option post=2"},
        .flags = .{ .subckt_params = true, .remote = true },
    },
    // A SPRack simulator (grammars/vacask.spgrammar) that is no netlist dialect of
    // Schemify's: selected by `schemify.opt.simulator = "vacask"` (`run.catalogue`). VACASK
    // compiles the `.va` itself and names each raw file after its analysis.
    // ponytail: SPRack's jobs.py plans this run too (`Circuit.job`); take program, args and
    // raw names from it once it exposes them as data (patch in TODO.md).
    .{
        .name = "vacask",
        .grammar = "vacask",
        .program = "vacask",
        .args = &.{"{netlist}"},
        .raw = &.{ "op1.raw", "dc1.raw", "ac1.raw", "tran1.raw", "noise1.raw", "tf1.raw" },
        .veriloga = .hdl,
    },
};

/// The built-in row named `name`.
pub fn builtin(name: []const u8) ?*const SimDesc {
    assert(builtins.len == 6);
    assert(name.len > 0);
    for (&builtins) |*d| if (std.mem.eql(u8, d.name, name)) return d;
    return null;
}

/// The user's `schemify.sim(name, {path, args, env})` row for the chosen simulator: a
/// field left null keeps the description's.
pub const Command = struct {
    path: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    env: []const [2][]const u8 = &.{},
};

/// What the runner needs.
pub const Config = struct {
    sim: *const SimDesc,
    command: Command = .{},
    /// The door to the plugin that provides `netlist.emit` (the app's bridge); null: the
    /// runner starts a plugin host of its own (`deck.Headless`: the CLI, the tests).
    deck: ?deck_mod.Door = null,
    /// Directories put first on the deck's `sys.path` (wrapper packages, then sprack); the
    /// headless host looks for the plugin under them.
    python_path: []const []const u8,
    /// The run directory (`<root>/.schemify/runs/<16 hex>`), absolute.
    dir: []const u8,
    workers: u16 = 1,
    timeout_ms: u64 = 3600 * 1000,
    /// The shared build cache of compiled sources (`<root>/.schemify/cache`), absolute.
    cache: []const u8 = "",
    /// Per project library row, its directory (a `file` source's base).
    lib_dirs: []const []const u8 = &.{},
    openvaf: []const u8 = "openvaf",
    /// The environment the compilers start with (its `PATH` finds them); null: this process's.
    env: ?*const std.process.Environ.Map = null,
    iverilog: []const u8 = "iverilog",
    ssh: []const u8 = "ssh",
    /// Run every job on this ssh destination; null: here.
    host: ?[]const u8 = null,
    /// Jobs on the host go on when this process ends (a keeper's: the next one follows them).
    stays: bool = false,
    /// Copy the netlist's absolute model files into the upload (a kit not on the host).
    send_models: bool = false,

    /// `c` for project `root` and design `digest`: `dir` = `<root>/.schemify/runs/<16 hex>`, and
    /// when unset `cache` = `<root>/.schemify/build` and `lib_dirs` = `{root}`; `root` and the
    /// result are in `a`.
    pub fn forRoot(
        c: Config,
        a: std.mem.Allocator,
        root: []const u8,
        digest: *const [32]u8,
    ) std.mem.Allocator.Error!Config {
        assert(root.len > 0);
        var out = c;
        const hex = std.fmt.bytesToHex(digest.*, .lower);
        out.dir = try std.fmt.allocPrint(a, "{s}/.schemify/runs/{s}", .{ root, hex[0..16] });
        if (out.cache.len == 0)
            out.cache = try std.fmt.allocPrint(a, "{s}/.schemify/build", .{root});
        if (out.lib_dirs.len == 0) out.lib_dirs = try a.dupe([]const u8, &.{root});
        assert(out.dir.len > root.len);
        return out;
    }

    /// The program to start.
    pub fn program(c: *const Config) []const u8 {
        assert(c.sim.program.len > 0);
        const p = c.command.path orelse c.sim.program;
        assert(p.len > 0);
        return p;
    }

    /// The argument template.
    pub fn args(c: *const Config) []const []const u8 {
        assert(c.sim.args.len > 0 or c.command.args != null);
        const a = c.command.args orelse c.sim.args;
        assert(a.len <= 64);
        return a;
    }
};

test "built-in rows hold the recorded command lines" {
    const ng = builtin("ngspice").?;
    try std.testing.expectEqualStrings("{raw}", ng.args[2]);
    try std.testing.expectEqual(@as(usize, 6), builtins.len);
    try std.testing.expect(builtin("espice") == null);
    try std.testing.expectEqualStrings(".option post=2", builtin("hspice").?.post[0]);
}
