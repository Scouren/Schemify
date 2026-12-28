//! Exact step lists (url, git, local, ciel), the corner library, generated cells canonical and
//! equal to the fixtures (`tests/fixtures/cli/pdk/**`, PROVENANCE part 4), and `deriveCmg`.

const std = @import("std");
const testing = std.testing;
const format = @import("../../entity/format/format.zig");
const core_lib = @import("../../entity/doc/doc.zig").core_lib;
const pdk = @import("pdk.zig");
const install = pdk.install;
const recipe = pdk.recipe;
const Step = install.Step;

const FP45 = "5b93a0b1e12d";
const ASAP7 = "58d72c9d291e186a77468586ab0c43d8a21eda6a";
const FIXTURES = "tests/fixtures/cli/pdk";

/// One line per step: what it does, without generated bodies.
fn render(a: std.mem.Allocator, steps: []const Step) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    for (steps) |s| switch (s) {
        .remove => |p| try t.print(a, "remove {s}\n", .{p}),
        .index => try t.appendSlice(a, "index\n"),
        .spawn => |x| try t.print(a, "{s}: {s}\n", .{ x.label, try std.mem.join(a, " ", x.argv) }),
        .job => |x| try t.print(a, "{s}: {s} {s}\n", .{ x.label, x.tool, x.args }),
        .verify => |x| try t.print(a, "verify {s} {s}\n", .{ x.path, x.sha[0..8] }),
        .derive => |x| try t.print(a, "derive {s} -> {s}\n", .{ x.from, x.to }),
        .write => |x| try t.print(a, "{s}: write {s}\n", .{ x.label, x.path }),
    };
    return t.items;
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "install: url install downloads, verifies, unpacks, then generates" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = ".schemify/pdks/freepdk45/" ++ FP45;
    const want = "remove " ++ d ++ "/STATE\nindex\nremove " ++ d ++ "/ROOT\nremove " ++ d ++
        "/root\n" ++
        "download (curl): curl -fsSL --create-dirs -o " ++ d ++ "/root/source.tar.gz " ++
        "https://codeload.github.com/baichen318/FreePDK45/tar.gz/a75cb116a3efd1d3ae05b695285452" ++
        "e6ffbc7ca5\n" ++
        "verify " ++ d ++ "/root/source.tar.gz 5b93a0b1\n" ++
        "unpack (tar): tar -xzf " ++ d ++ "/root/source.tar.gz -C " ++ d ++
        "/root --strip-components=1\n" ++
        "remove " ++ d ++ "/root/source.tar.gz\nremove " ++ d ++ "/lib\nremove " ++ d ++
        "/models\n" ++
        "models: write " ++ d ++ "/models/corners.lib\n";
    const got = try render(
        a,
        try install.installSteps(a, recipe.recipe("freepdk45").?, FP45, null),
    );
    try testing.expect(std.mem.startsWith(u8, got, want));
    try testing.expectEqual(@as(usize, 9), std.mem.count(u8, got, "devices: write"));
    try testing.expect(std.mem.endsWith(u8, got, "devices: write " ++ d ++
        "/lib/schemify.lua\n" ++
        "tech.map: write " ++ d ++ "/tech.map\nstate: write " ++ d ++ "/STATE\n"));
}

test "install: git install checks out both pinned revs and derives the cards" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = ".schemify/pdks/asap7/" ++ ASAP7;
    const got = try render(a, try install.installSteps(a, recipe.recipe("asap7").?, ASAP7, null));
    const want = "remove " ++ d ++ "/STATE\nindex\nremove " ++ d ++ "/ROOT\nremove " ++ d ++
        "/root\n" ++
        "fetch (git): git clone --quiet --no-checkout https://github.com/The-OpenROAD-Project/a" ++
        "sap7_pdk_r1p7 " ++
        d ++ "/root\ncheckout (git): git -C " ++ d ++ "/root checkout --quiet " ++ ASAP7 ++ "\n" ++
        "remove " ++ d ++ "/lib\nremove " ++ d ++ "/models\nremove " ++ d ++ "/va\n" ++
        "fetch (git): git clone --quiet --no-checkout https://github.com/dwarning/VA-Models " ++
        d ++ "/va\n" ++
        "checkout (git): git -C " ++ d ++
        "/va checkout --quiet 6099b4e12e6f66ff530f59b8d01fb909094be85a\n" ++
        "derive " ++ d ++ "/root/models/hspice/7nm_TT_160803.pm -> " ++ d ++
        "/models/7nm_TT_160803.pm\n" ++
        "derive " ++ d ++ "/root/models/hspice/7nm_FF_160803.pm -> " ++ d ++
        "/models/7nm_FF_160803.pm\n" ++
        "derive " ++ d ++ "/root/models/hspice/7nm_SS_160803.pm -> " ++ d ++
        "/models/7nm_SS_160803.pm\n" ++
        "models: write " ++ d ++ "/models/corners.lib\n";
    try testing.expect(std.mem.startsWith(u8, got, want));
    try testing.expect(std.mem.endsWith(u8, got, "state: write " ++ d ++ "/STATE\n"));
}

test "install: a local install fetches nothing and records the path" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = ".schemify/pdks/freepdk45/ncsu";
    const steps = try install.installSteps(
        a,
        recipe.recipe("freepdk45").?,
        "ncsu",
        "/opt/FreePDK 45",
    );
    const got = try render(a, steps);
    try testing.expect(std.mem.startsWith(u8, got, "remove " ++ d ++ "/STATE\nindex\nremove " ++
        d ++
        "/root\nprepare: write " ++ d ++ "/ROOT\nremove " ++ d ++ "/lib\n"));
    try testing.expect(!has(got, "curl") and !has(got, "tar ") and !has(got, "git "));
    var root_text: ?[]const u8 = null;
    var lib: ?[]const u8 = null;
    for (steps) |s| switch (s) {
        .remove => |p| try testing.expect(std.mem.startsWith(u8, p, d ++ "/")),
        .write => |x| {
            if (std.mem.eql(u8, x.path, d ++ "/ROOT")) root_text = x.bytes;
            if (std.mem.endsWith(u8, x.path, "corners.lib")) lib = x.bytes;
        },
        else => {},
    };
    try testing.expectEqualStrings("/opt/FreePDK 45\n", root_text.?);
    try testing.expect(has(lib.?, ".include \"/opt/FreePDK 45/FreePDK45/ncsu_basekit/models/hsp" ++
        "ice/" ++
        "tran_models/models_ss/PMOS_THKOX.inc\"\n"));
    const as7 = try render(
        a,
        try install.installSteps(a, recipe.recipe("asap7").?, "mine", "kits/asap7"),
    );
    try testing.expect(has(as7, "derive kits/asap7/models/hspice/7nm_TT_160803.pm -> " ++
        ".schemify/pdks/asap7/mine/models/7nm_TT_160803.pm\n"));
    try testing.expect(!has(as7, "asap7_pdk_r1p7"));
    const c = try render(a, try install.installSteps(a, recipe.recipe("sky130").?, "mine", "/pdk"));
    try testing.expect(has(c, "import (interop): pdk.import_kit {\"libs\":[\"/pdk/sky130A/libs." ++
        "tech/xschem\"],\"out\":\".schemify/pdks/sky130/mine/lib\""));
    try testing.expect(!has(c, "ciel"));
}

test "install: the ciel install is the mvp chain" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = ".schemify/pdks/sky130/v1";
    try testing.expectEqualStrings(
        "remove " ++ d ++ "/STATE\nindex\nremove " ++ d ++ "/ROOT\n" ++
            "fetch (ciel): pdk.fetch {\"action\":\"enable\",\"family\":\"sky130\",\"root\":\"" ++
            d ++ "/root\",\"libs\":[\"sky130_fd_pr\"],\"version\":\"v1\"}\n" ++
            "import (interop): pdk.import_kit {\"libs\":[\"" ++ d ++
            "/root/sky130A/libs.tech/xschem\"],\"out\":\"" ++ d ++ "/lib\",\"xschemrc\":[\"" ++ d ++
            "/root/sky130A/libs.tech/xschem/xschemrc\"]}\ntech.map: write " ++ d ++
            "/tech.map\nstate: write " ++
            d ++ "/STATE\n",
        try render(a, try install.installSteps(a, recipe.recipe("sky130").?, "v1", null)),
    );
}

test "install: corner library sections by root" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const t = try install.cornersLib(a, recipe.recipe("freepdk45").?, "../../../../../kits/fp45");
    try testing.expect(std.mem.startsWith(u8, t, "* freepdk45: model corners as .lib sections (" ++
        "pdk spec §7)\n\n" ++
        ".lib tt\n.include \"../../../../../kits/fp45/FreePDK45/ncsu_basekit/models/hspice/tran" ++
        "_models/" ++
        "models_nom/NMOS_VTL.inc\"\n"));
    try testing.expectEqual(@as(usize, 24), std.mem.count(u8, t, ".include "));
    try testing.expect(std.mem.endsWith(u8, t, "models_ss/PMOS_THKOX.inc\"\n.endl ss\n"));
    try testing.expectEqualStrings("../root", try install.modelsToRoot(a, null));
    try testing.expectEqualStrings(
        "../../../../../kits/fp45",
        try install.modelsToRoot(a, "kits/fp45/"),
    );
    try testing.expectEqualStrings("C:\\kits", try install.modelsToRoot(a, "C:\\kits"));
    try testing.expectEqualStrings(
        "* asap7: model corners as .lib sections (pdk spec §7)\n\n.lib tt\n.include \"7nm_TT_16" ++
            "0803.pm\"\n" ++
            ".endl tt\n\n.lib ff\n.include \"7nm_FF_160803.pm\"\n.endl ff\n\n.lib ss\n" ++
            ".include \"7nm_SS_160803.pm\"\n.endl ss\n",
        try install.cornersLib(a, recipe.recipe("asap7").?, "unused"),
    );
}

fn pins(a: std.mem.Allocator, x: []const u8) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, x, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "pin ")) try t.print(a, "{s}\n", .{l});
    return t.items;
}

fn drawing(a: std.mem.Allocator, x: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, x, "\nline ").?;
    return std.mem.replaceOwned(u8, a, x[at..], "nfin={nfin}", "{eng(w)}/{eng(l)}");
}

test "install: generated cells are canonical core-style symbols" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "freepdk45", "asap7" }) |family| {
        const r = recipe.recipe(family).?;
        for (r.devices.cells().?, 0..) |*d, i| {
            const t = try install.deviceShprim(a, r, d);
            var diags: std.ArrayList(format.Diagnostic) = .empty;
            const doc = try format.parse(a, t, &diags);
            try testing.expectEqualStrings(t, try format.write(a, &doc));
            const core = core_lib.coreFile(if (d.pmos) "pmos4" else "nmos4").?;
            try testing.expectEqualStrings(try pins(a, core), try pins(a, t));
            try testing.expectEqualStrings(try drawing(a, core), try drawing(a, t));
            try testing.expect(has(t, try std.fmt.allocPrint(a, "param model {s}\n", .{d.model})));
            if (i >= 2) continue; // the fixtures: the first two cells
            const path = try std.fmt.allocPrint(
                a,
                FIXTURES ++ "/{0s}/{0s}/{1s}.shprim",
                .{ family, d.cell },
            );
            const want = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .unlimited);
            try testing.expectEqualStrings(want, t);
        }
    }
    const x = recipe.Device{ .cell = "x", .model = "nmos_rvt", .pmos = false };
    const as7 = try install.deviceShprim(a, recipe.recipe("asap7").?, &x);
    try testing.expect(has(as7, "impl osdi veriloga\n  format spice \"N{name} {d} {g} {s} {b} {" ++
        "model} " ++
        "nfin={nfin} nf={nf} m={m}\"\n  format espice \"N{name} {d} {g} {s} {b} 0 {model} nfin=" ++
        "{nfin} " ++
        "nf={nf} mfactor={m}\"\n  file ../../va/code/bsimcmg/vacode/bsimcmg.va\n"));
    try testing.expect(
        !has(as7, "param w ") and !has(as7, "param l ") and !has(as7, "format spectre"),
    );
    const y = recipe.Device{ .cell = "x", .model = "NMOS_VTL", .pmos = false };
    try testing.expect(has(try install.deviceShprim(
        a,
        recipe.recipe("freepdk45").?,
        &y,
    ), "\n  format spectre " ++
        "\"{name} ({d} {g} {s} {b}) {model} w={w} l={l} nf={nf} m={m}\"\n"));
}

test "install: level-72 cards become OSDI models" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const card = "* BSD 3-Clause License\n.model nmos_rvt nmos level = 72\n+version = 107 l = 2" ++
        ".1e-008\n" ++
        ".MODEL pmos_rvt PMOS level=72\n+tfin = 6.5e-009\n";
    try testing.expectEqualStrings(
        "* derived by the Schemify PDK store for ngspice OSDI (bsimcmg_va); the kit's card foll" ++
            "ows\n" ++
            "* BSD 3-Clause License\n.model nmos_rvt bsimcmg_va type=1\n+version = 107 l = 2.1e" ++
            "-008\n" ++
            ".model pmos_rvt bsimcmg_va type=-1\n+tfin = 6.5e-009\n",
        (try install.deriveCmg(a, card)).ok,
    );
    try testing.expectEqualStrings(
        "line 2: not a level-72 card",
        (try install.deriveCmg(a, "* x\n.model NMOS_VTL nmos level = 54\n")).err,
    );
    try testing.expect(try install.deriveCmg(a, "* nothing\n.model r1 r r=1\n") == .err);
}

test "install: examples/asap7/kit is the store's asap7 install, byte for byte" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const r = recipe.recipe("asap7").?;
    const kit = "examples/asap7/kit/";
    const read = struct {
        fn f(al: std.mem.Allocator, path: []const u8) ![]const u8 {
            return std.Io.Dir.cwd().readFileAlloc(testing.io, path, al, .unlimited);
        }
    }.f;
    for (r.devices.cells().?) |*d| {
        const path = try std.fmt.allocPrint(a, kit ++ "lib/asap7/{s}.shprim", .{d.cell});
        try testing.expectEqualStrings(try install.deviceShprim(a, r, d), try read(a, path));
    }
    try testing.expectEqualStrings(r.map, try read(a, kit ++ "tech.map"));
    try testing.expectEqualStrings(
        try install.cornersLib(a, r, "unused"),
        try read(a, kit ++ "models/corners.lib"),
    );
    try testing.expectEqualStrings(
        "---@type schemify.Project\nreturn {\n  libs = {\n" ++
            "    { name = \"asap7\", path = \"asap7\" },\n  },\n}\n",
        try read(a, kit ++ "lib/schemify.lua"),
    );
}
