//! Oracle: the format writer reproduces each result byte for byte (canonical, parses).

const std = @import("std");
const testing = std.testing;
const format = @import("../../entity/format/format.zig");
const pdk = @import("pdk.zig");
const recipe = pdk.recipe;
const store = pdk.store;
const manifest = pdk.manifest;
const Fv = pdk.Fv;

fn arena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

fn fv(f: []const u8, v: []const u8) Fv {
    return .{ .family = f, .version = v };
}

/// The independent oracle: the format writer reproduces the text (canonical, parses).
fn canonical(t: []const u8) !void {
    var ar = arena();
    defer ar.deinit();
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const d = try format.parse(ar.allocator(), t, &diags);
    try testing.expectEqualStrings(t, try format.write(ar.allocator(), &d));
}

const M2 = "schemify 1 project\n  init init.lua\n\n# my own library\nlib mine path lib\n" ++
    "lib sky130_fd_pr path .schemify/pdks/sky130/old/lib/sky130_fd_pr\n" ++
    "lib tech map .schemify/pdks/sky130/old/tech.map\n\nset PDK_ROOT .schemify/pdks/sky130/old/" ++
    "root\n" ++
    "set SKYWATER_MODELS ${PDK_ROOT}/${PDK}/libs.tech/combined\nset MINE 1\n";
const DIR2 = ".schemify/pdks/gf180mcu/v2";
const ROOT2 = ".schemify/pdks/gf180mcu/v2/root";
const IMPORT = "schemify 1 project\nlib gf180mcu_fd_pr path gf180mcu_fd_pr\n\n" ++
    "set GF_MODELS ${PDK_ROOT}/${PDK}/libs.tech/ngspice\n";

test "manifest: use rewrites only what it owns" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const r = recipe.recipe("gf180mcu").?;
    const t = (try manifest.useManifest(a, M2, IMPORT, r, DIR2, ROOT2)).ok;
    try testing.expectEqualStrings(
        "schemify 1 project\n  init init.lua\n\n# my own library\nlib mine path lib\n\nset MINE" ++
            " 1\n\n" ++
            "lib gf180mcu_fd_pr path .schemify/pdks/gf180mcu/v2/lib/gf180mcu_fd_pr\n" ++
            "lib tech map .schemify/pdks/gf180mcu/v2/tech.map\n\nset PDK_ROOT .schemify/pdks/gf" ++
            "180mcu/v2/root\n" ++
            "set PDK gf180mcuD\nset PDK_MODELS ${PDK_ROOT}/gf180mcuD/libs.tech/ngspice/sm141064" ++
            ".ngspice\n" ++
            "set GF_MODELS ${PDK_ROOT}/${PDK}/libs.tech/ngspice\n",
        t,
    );
    try canonical(t);
    try testing.expectEqualStrings(t, (try manifest.useManifest(a, t, IMPORT, r, DIR2, ROOT2)).ok);
    const refs = (try store.references(a, t, null)).ok;
    try testing.expectEqualDeep(@as([]const Fv, &.{fv("gf180mcu", "v2")}), refs.active);
    try testing.expect(
        try manifest.useManifest(a, "schemify 1 lock\n", IMPORT, r, DIR2, ROOT2) == .err,
    );
    try testing.expect(try manifest.useManifest(a, "not a file", IMPORT, r, DIR2, ROOT2) == .err);
}

test "manifest: use points generated kits at their corner library" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const r = recipe.recipe("freepdk45").?;
    const lib = "schemify 1 project\n\nlib freepdk45 path freepdk45\n";
    const t = (try manifest.useManifest(
        a,
        M2,
        lib,
        r,
        ".schemify/pdks/freepdk45/ncsu",
        "/opt/FreePDK 45",
    )).ok;
    try testing.expectEqualStrings(
        "schemify 1 project\n  init init.lua\n\n# my own library\nlib mine path lib\n\nset MINE" ++
            " 1\n\n" ++
            "lib freepdk45 path .schemify/pdks/freepdk45/ncsu/lib/freepdk45\n" ++
            "lib tech map .schemify/pdks/freepdk45/ncsu/tech.map\n\nset PDK_ROOT \"/opt/FreePDK" ++
            " 45\"\n" ++
            "set PDK_MODELS .schemify/pdks/freepdk45/ncsu/models/corners.lib\n",
        t,
    );
    try canonical(t);
    const sky = recipe.recipe("sky130").?;
    const back = (try manifest.useManifest(
        a,
        t,
        IMPORT,
        sky,
        ".schemify/pdks/sky130/v1",
        ".schemify/pdks/sky130/v1/root",
    )).ok;
    try testing.expect(std.mem.indexOf(u8, back, "freepdk45") == null);
    try testing.expect(std.mem.indexOf(u8, back, "FreePDK") == null);
}

test "manifest: remote refresh and forget rewrite only their rows" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const m = "schemify 1 project\n\nlib mine path lib\nlib tech map maps/mine.map\n" ++
        "lib sky130_fd_pr path .schemify/pdks/sky130/v1/lib/sky130_fd_pr\n\n" ++
        "set PDK_ROOT .schemify/pdks/sky130/v1/root\nset MINE 1\n";
    const t = (try manifest.remoteManifest(a, m, "tsmc28", "/proj/pdk/m.scs")).ok;
    try testing.expectEqualStrings(
        "schemify 1 project\n\nlib mine path lib\nlib tech map maps/mine.map\n\nset MINE 1\n\n" ++
            "lib tsmc28 path .schemify/pdk-manager/remote/tsmc28\n\nset PDK_MODELS /proj/pdk/m." ++
            "scs\n",
        t,
    );
    try canonical(t);
    try testing.expectEqualStrings(
        t,
        (try manifest.remoteManifest(a, t, "tsmc28", "/proj/pdk/m.scs")).ok,
    );
    const gone = (try manifest.forgetManifest(a, t, "tsmc28")).ok.?;
    try testing.expectEqualStrings(
        "schemify 1 project\n\nlib mine path lib\nlib tech map maps/mine.map\n\nset MINE 1\n",
        gone,
    );
    try testing.expect((try manifest.forgetManifest(a, gone, "tsmc28")).ok == null);
    try testing.expect((try manifest.forgetManifest(a, t, "other")).ok == null);
    try testing.expect(try manifest.remoteManifest(a, "schemify 1 lock\n", "x", "/m") == .err);
    const back = (try manifest.useManifest(
        a,
        t,
        IMPORT,
        recipe.recipe("gf180mcu").?,
        DIR2,
        ROOT2,
    )).ok;
    try testing.expect(std.mem.indexOf(u8, back, "tsmc28") == null);
    try testing.expect(std.mem.indexOf(u8, back, "/proj/pdk") == null);
}
