//! Git, url and local kits, and a synced kit whose models stay on its host. Fakes as in
//! `test_world.zig`.

const std = @import("std");
const testing = std.testing;
const pdk = @import("pdk.zig");
const tw = @import("test_world.zig");
const World = tw.World;
const has = tw.has;

const ASAP7 = "58d72c9d291e186a77468586ab0c43d8a21eda6a";
const VA_REV = "6099b4e12e6f66ff530f59b8d01fb909094be85a";
const CELLS = "tests/fixtures/cli/pdk";

fn eqLog(w: *World, want: []const []const u8) !void {
    try testing.expectEqualDeep(want, try w.takeLog());
}

fn cell(a: std.mem.Allocator, rel: []const u8) ![]const u8 {
    const p = try std.fmt.allocPrint(a, CELLS ++ "/{s}", .{rel});
    return std.Io.Dir.cwd().readFileAlloc(testing.io, p, a, .unlimited);
}

fn kit(w: *World, name: []const u8, card: []const u8) !void {
    for ([_][]const u8{ "TT", "FF", "SS" }) |c|
        try w.write(
            try std.fmt.allocPrint(w.a(), "kits/{s}/models/hspice/7nm_{s}_160803.pm", .{ name, c }),
            card,
        );
}

test "kits: a git family installs both pinned revs and derives its cards" {
    var w: World = undefined;
    try w.init("git");
    defer w.deinit();
    const a = w.a();
    try w.set("FAIL_GIT", "none");
    try testing.expectEqualStrings(
        "asap7: the pinned git version",
        try w.cmd("pdk.list_remote", "asap7"),
    );
    try eqLog(&w, &.{});
    try testing.expectEqualDeep(@as([]const []const u8, &.{ASAP7}), w.last.versions.?.list);
    _ = try w.cmd("pdk.install", "asap7 " ++ ASAP7);
    const d = ".schemify/pdks/asap7/" ++ ASAP7;
    try eqLog(&w, &.{
        "git clone --quiet --no-checkout " ++
            "https://github.com/The-OpenROAD-Project/asap7_pdk_r1p7 " ++ d ++ "/root",
        "git -C " ++ d ++ "/root checkout --quiet " ++ ASAP7,
        "git clone --quiet --no-checkout https://github.com/dwarning/VA-Models " ++ d ++ "/va",
        "git -C " ++ d ++ "/va checkout --quiet " ++ VA_REV,
    });
    try testing.expectEqualStrings("ok\n", w.read(d ++ "/STATE").?);
    try testing.expectEqualStrings(
        "* derived by the Schemify PDK store for ngspice OSDI (bsimcmg_va); the kit's card foll" ++
            "ows\n" ++
            "* BSD 3-Clause\n.model nmos_rvt bsimcmg_va type=1\n+l = 2.1e-008\n" ++
            ".model pmos_rvt bsimcmg_va type=-1\n+l = 2.1e-008\n",
        w.read(d ++ "/models/7nm_SS_160803.pm").?,
    );
    try testing.expect(
        has(
            w.read(d ++ "/models/corners.lib").?,
            ".lib ss\n.include \"7nm_SS_160803.pm\"\n.endl ss\n",
        ),
    );
    try testing.expectEqualStrings(
        try cell(a, "asap7/asap7/nmos_rvt.shprim"),
        w.read(d ++ "/lib/asap7/nmos_rvt.shprim").?,
    );
    try testing.expectEqualStrings(
        "---@type schemify.Project\nreturn {\n  libs = {\n" ++
            "    { name = \"asap7\", path = \"asap7\" },\n  },\n}\n",
        w.read(d ++ "/lib/schemify.lua").?,
    );
    try testing.expectEqualStrings(pdk.recipe.recipe("asap7").?.map, w.read(d ++ "/tech.map").?);
    try testing.expect(w.read(d ++ "/ROOT") == null);
    _ = try w.cmd("pdk.use", "asap7 " ++ ASAP7);
    try testing.expectEqualStrings(
        "schemify 1 project\n\nlib mine path lib\nlib asap7 path " ++ d ++
            "/lib/asap7\nlib tech map " ++ d ++
            "/tech.map\n\nset PDK_ROOT " ++ d ++ "/root\nset PDK_MODELS " ++ d ++
            "/models/corners.lib\n",
        w.read("schemify.project").?,
    );
    // A project in Lua gets the same rows, and keeps what the person wrote.
    try w.write("schemify.lua", "-- The spring tape-out.\nreturn {\n  libs = {\n" ++
        "    { name = \"mine\", path = \"lib\" }, -- ours\n  },\n}\n");
    _ = try w.cmd("pdk.use", "asap7 " ++ ASAP7);
    const lua = "-- The spring tape-out.\nreturn {\n  libs = {\n" ++
        "    { name = \"mine\", path = \"lib\" }, -- ours\n" ++
        "    { name = \"asap7\", path = \"" ++ d ++ "/lib/asap7\" },\n" ++
        "    { name = \"tech\", map = \"" ++ d ++ "/tech.map\" },\n  },\n  set = {\n" ++
        "    PDK_ROOT = \"" ++ d ++ "/root\",\n" ++
        "    PDK_MODELS = \"" ++ d ++ "/models/corners.lib\",\n  },\n}\n";
    try testing.expectEqualStrings(lua, w.read("schemify.lua").?);
    // A failing checkout (of the model source) leaves no `STATE ok`.
    try w.set("FAIL_GIT", VA_REV);
    const out = try w.cmd("pdk.install", "asap7 " ++ ASAP7);
    try testing.expectEqual(@as(usize, 4), (try w.takeLog()).len);
    try testing.expect(w.read(d ++ "/STATE") == null);
    try testing.expect(has(out, "reference is not a tree"));
    try w.set("FAIL_GIT", "none");
    _ = try w.cmd("pdk.install", "asap7 " ++ ASAP7);
    try testing.expectEqualStrings("ok\n", w.read(d ++ "/STATE").?);
    _ = try w.takeLog();
    // Refused arguments spawn nothing.
    for ([_][]const u8{
        "asap7 v1",
        "asap7 mine /opt/asap7",
        "freepdk45 x .schemify/pdks/freepdk45/x/root",
        "freepdk45 x kits/fp45 extra",
    }) |args| {
        _ = try w.cmd("pdk.install", args);
        try eqLog(&w, &.{});
    }
    try testing.expect(
        !w.exists(".schemify/pdks/asap7/mine") and !w.exists(".schemify/pdks/freepdk45"),
    );
}

test "kits: local kits are read in place and never removed" {
    var w: World = undefined;
    try w.init("local");
    defer w.deinit();
    const a = w.a();
    try w.set("FAIL_GIT", "none");
    _ = try w.cmd("pdk.install", "asap7 " ++ ASAP7);
    const d = ".schemify/pdks/asap7/" ++ ASAP7;
    _ = try w.takeLog();
    // A local kit: only the model source is fetched; the kit is read where it is.
    try kit(&w, "asap7", "* local\n.model nmos_rvt nmos level=72\n");
    _ = try w.cmd("pdk.install", "asap7 mine kits/asap7");
    const m = ".schemify/pdks/asap7/mine";
    try eqLog(&w, &.{
        "git clone --quiet --no-checkout https://github.com/dwarning/VA-Models " ++ m ++ "/va",
        "git -C " ++ m ++ "/va checkout --quiet " ++ VA_REV,
    });
    try testing.expectEqualStrings("kits/asap7\n", w.read(m ++ "/ROOT").?);
    try testing.expectEqualStrings("ok\n", w.read(m ++ "/STATE").?);
    try testing.expect(!w.exists(m ++ "/root"));
    _ = try w.cmd("pdk.use", "asap7 mine");
    try testing.expect(has(w.read("schemify.project").?, "set PDK_ROOT kits/asap7\n"));
    _ = try w.cmd("pdk.use", "asap7 " ++ ASAP7);
    _ = try w.cmd("pdk.remove", "asap7 mine");
    try testing.expect(!w.exists(m));
    try testing.expect(w.exists("kits/asap7/models/hspice/7nm_TT_160803.pm"));
    // Cards of another level are refused, naming the line, never quoting it.
    try kit(&w, "bsim4", "* SECRET header\n.model nmos_SECRET nmos level = 54\n");
    const out = try w.cmd("pdk.install", "asap7 bad kits/bsim4");
    try testing.expect(w.read(".schemify/pdks/asap7/bad/STATE") == null);
    try testing.expect(has(out, "line 2: not a level-72 card") and !has(out, "SECRET"));
    _ = try w.takeLog();
    // A url download whose sha256 differs is refused before anything is unpacked.
    _ = try w.cmd("pdk.install", "freepdk45 5b93a0b1e12d");
    const f = ".schemify/pdks/freepdk45/5b93a0b1e12d";
    try eqLog(&w, &.{"curl -fsSL --create-dirs -o " ++ f ++ "/root/source.tar.gz " ++
        "https://codeload.github.com/baichen318/FreePDK45/tar.gz/a75cb116a3efd1d3ae05b695285452" ++
        "e6ffbc7ca5"});
    try testing.expect(w.read(f ++ "/STATE") == null and w.read(f ++ "/tech.map") == null);
    try testing.expect(has(w.last.message, "sha256 mismatch"));
    // A kit outside the project (absolute path): referenced in place, never removed.
    const ext = w.outside("ext");
    try w.write(try std.fmt.allocPrint(a, "{s}/FreePDK45/.keep", .{ext}), "");
    _ = try w.cmd("pdk.install", try std.fmt.allocPrint(a, "freepdk45 ncsu {s}", .{ext}));
    try eqLog(&w, &.{});
    const n = ".schemify/pdks/freepdk45/ncsu";
    try testing.expectEqualStrings("ok\n", w.read(n ++ "/STATE").?);
    try testing.expect(has(w.read(
        n ++ "/models/corners.lib",
    ).?, try std.fmt.allocPrint(a, ".include \"{s}/FreePDK45/" ++
        "ncsu_basekit/models/hspice/tran_models/models_nom/NMOS_VTL.inc\"\n", .{ext})));
    try testing.expectEqualStrings(
        try cell(a, "freepdk45/freepdk45/pmos_vtl.shprim"),
        w.read(n ++ "/lib/freepdk45/pmos_vtl.shprim").?,
    );
    _ = try w.cmd("pdk.use", "freepdk45 ncsu");
    try testing.expect(
        has(w.read("schemify.project").?, try std.fmt.allocPrint(a, "set PDK_ROOT {s}\n", .{ext})),
    );
    // The same kit kept where the user's `schemify.pdk_root` says: the variable, never the path.
    try w.set("PDK_ROOT_FREEPDK45", ext);
    _ = try w.cmd("pdk.use", "freepdk45 ncsu");
    const man = w.read("schemify.project").?;
    try testing.expect(has(man, "set PDK_ROOT ${PDK_ROOT_FREEPDK45}\n") and !has(man, ext));
    try w.set("PDK_ROOT_FREEPDK45", "");
    _ = try w.cmd("pdk.use", "asap7 " ++ ASAP7);
    _ = try w.cmd("pdk.prune", "");
    _ = try w.cmd("pdk.prune", "confirm");
    try testing.expect(!w.exists(n));
    try testing.expect(w.exists(try std.fmt.allocPrint(a, "{s}/FreePDK45", .{ext})));
    try testing.expect(w.exists(d));
}

test "kits: a synced kit copies symbols and leaves models on the host" {
    var w: World = undefined;
    try w.init("sync");
    defer w.deinit();
    const a = w.a();
    const k = try std.fmt.allocPrint(a, "{s}/pdk/sky130", .{w.outside("host")});
    try w.write(
        try std.fmt.allocPrint(a, "{s}/sky130A/libs.tech/xschem/xschemrc", .{k}),
        "set PDK_ROOT x\n",
    );
    try w.write(
        try std.fmt.allocPrint(a, "{s}/sky130A/libs.tech/combined/sky130.lib.spice", .{k}),
        "* SECRET models\n",
    );
    const out = try w.cmd(
        "pdk.remote.sync",
        try std.fmt.allocPrint(a, "sky130 shared me@server:{s}", .{k}),
    );
    try testing.expect(has(out, "installed sky130 shared"));
    const d = ".schemify/pdks/sky130/shared";
    const log = try w.takeLog();
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "rsync -a -R -e ssh -T -x -a -o Ba" ++
        "tchMode=yes " ++
        "-o ConnectTimeout=10 -o ClearAllForwardings=yes -- me@server:{s}/./sky130A/libs.tech/x" ++
        "schem " ++
        d ++ "/root/", .{k}), log[0]);
    try testing.expect(std.mem.startsWith(u8, log[1], "schemify-interop xschem-import "));
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "me@server:{s}\n", .{k}),
        w.read(d ++ "/HOST").?,
    );
    try testing.expectEqualStrings("ok\n", w.read(d ++ "/STATE").?);
    try testing.expect(w.exists(d ++ "/root/sky130A/libs.tech/xschem/xschemrc"));
    try testing.expect(!w.exists(d ++ "/root/sky130A/libs.tech/combined"));
    try testing.expect(!try tw.treeContains(a, w.dir, "SECRET"));
    try testing.expect(
        std.mem.startsWith(
            u8,
            w.read(d ++ "/tech.map").?,
            "schemify 1 techmap\n  pdk sky130\n  host me@server\n",
        ),
    );
    _ = try w.cmd("pdk.use", "sky130 shared");
    const m = w.read("schemify.project").?;
    try testing.expect(has(m, try std.fmt.allocPrint(a, "set PDK_ROOT {s}\n", .{k})));
    try testing.expect(
        has(m, "set PDK_MODELS ${PDK_ROOT}/sky130A/libs.tech/combined/sky130.lib.spice\n"),
    );
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "freepdk45 shared me@server:{s}", .{k}),
        "sky130 shared me@server:relative/path",
        "sky130 shared -oProxyCommand=x:/p",
        try std.fmt.allocPrint(a, "sky130 shared me@server:{s} extra", .{k}),
    }) |bad| {
        _ = try w.cmd("pdk.remote.sync", bad);
        try eqLog(&w, &.{});
    }
    const down = try w.cmd(
        "pdk.remote.sync",
        try std.fmt.allocPrint(a, "sky130 down down:{s}", .{k}),
    );
    try testing.expect(has(down, "fetch (rsync) failed"));
    try testing.expect(w.read(".schemify/pdks/sky130/down/STATE") == null);
}
