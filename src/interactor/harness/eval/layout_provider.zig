//! The layout checks as the examples run them: a provider of `layout.check` and `layout.view`
//! behind the plugin door, next to the drawing plugin's, over the block `ota`'s GDS (a fixture)
//! with `klayout` installed as an empty program. Its answers are one of each kind of finding, so
//! the rows an example teaches (where a rule breaks, both sides of a mismatch, what couples to
//! what) have something in them.
// tidy: allow-file(missing-assertion) tests: the callers' expect* calls are the checks

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const ports = @import("../tools/ports.zig");
const Draw = @import("../tools/test_draw_plugin.zig").Draw;

/// The package id of the provider's rows.
const PACKAGE = 9;
const ROWS = "schemify 1 tools\n" ++
    "tool fake.check\n  effect spawn\n  runs plugin\n  long\n  provides layout.check\n" ++
    "  doc \"d\"\n  example \"{}\"\n" ++
    "tool fake.view\n  effect spawn\n  runs plugin\n  provides layout.view\n" ++
    "  doc \"d\"\n  example \"{}\"\n";
const OPENED = "{\"opened\":\".schemify/tools/layout/ota/ota.gds\"}";
const PEX = ".schemify/tools/pex/ota/ota.spice";
const DRC = "{\"clean\":false,\"by_rule\":{\"m1.1\":1},\"markers\":" ++
    "[{\"rule\":\"m1.1\",\"layer\":\"m1\",\"box_nm\":[0,0,90,140]}]}";
const LVS = "{\"clean\":false,\"mismatches\":[\"Net: tail | (no matching net)\"],\"opens\":[]," ++
    "\"property_errors\":false}";
const EXTRACTED = "{\"clean\":null,\"netlist\":\"" ++ PEX ++ "\"," ++
    "\"caps\":{\"coupling\":1,\"ground\":1,\"coupling_f\":3e-15,\"ground_f\":1e-14}," ++
    "\"conly_caps\":{\"coupling\":0,\"ground\":1,\"coupling_f\":0,\"ground_f\":1.3e-14}}";

/// The door in front of `draw`'s.
pub const Layout = struct {
    draw: *Draw,
    answer: []const u8 = "",

    /// Adds the provider's rows and files; `env`'s PATH gains the program.
    pub fn init(
        l: *Layout,
        a: Allocator,
        draw: *Draw,
        root: []const u8,
        env: *std.process.Environ.Map,
    ) !void {
        l.* = .{ .draw = draw };
        try t.expect(try draw.dyn.add(draw.gpa, PACKAGE, ROWS, .read) == .ok);
        var d = try std.Io.Dir.cwd().openDir(t.io, root, .{});
        defer d.close(t.io);
        for ([_][]const u8{ ".schemify/tools/layout/ota", ".schemify/tools/pex/ota", ".bin" }) |dir|
            try d.createDirPath(t.io, dir);
        const gds = "tests/fixtures/layout/dp_synth.gds";
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, gds, a, .limited(1 << 20));
        const at = ".schemify/tools/layout/ota/ota.gds";
        try d.writeFile(t.io, .{ .sub_path = at, .data = bytes });
        const deck = "* extracted\n.subckt ota outp tail\nC1 outp tail 3f\nC2 outp 0 10f\n.ends\n";
        try d.writeFile(t.io, .{ .sub_path = PEX, .data = deck });
        const exe = try d.createFile(t.io, ".bin/klayout", .{ .permissions = .fromMode(0o755) });
        exe.close(t.io);
        const magic = try d.createFile(t.io, ".bin/magic", .{ .permissions = .fromMode(0o755) });
        magic.close(t.io);
        const path = env.get("PATH") orelse "";
        try env.put("PATH", try std.fmt.allocPrint(a, "{s}/.bin:{s}", .{ root, path }));
    }

    pub fn door(l: *Layout) ports.Plugin {
        return .{ .ctx = l, .call = call, .start = start, .poll = poll };
    }

    fn call(
        ctx: *anyopaque,
        a: Allocator,
        package: u32,
        row: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        const l: *Layout = @ptrCast(@alignCast(ctx));
        if (package == PACKAGE) return .{ .ok = OPENED };
        const door_ = l.draw.door();
        return door_.call(door_.ctx, a, package, row, name, args);
    }

    fn start(
        ctx: *anyopaque,
        _: Allocator,
        package: u32,
        _: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32) {
        const l: *Layout = @ptrCast(@alignCast(ctx));
        if (package != PACKAGE) return .{ .err = "the plugin door cannot start jobs" };
        const stage = struct {
            fn is(s: []const u8, comptime word: []const u8) bool {
                return std.mem.indexOf(u8, s, "\"stage\":\"" ++ word ++ "\"") != null;
            }
        };
        const pex = stage.is(args, "pex");
        l.answer = if (stage.is(args, "lvs")) LVS else if (pex) EXTRACTED else DRC;
        return .{ .ok = 1 };
    }

    fn poll(
        ctx: *anyopaque,
        _: Allocator,
        _: u32,
        _: u32,
    ) Allocator.Error!?platform.Res([]const u8) {
        const l: *Layout = @ptrCast(@alignCast(ctx));
        return .{ .ok = l.answer };
    }
};
