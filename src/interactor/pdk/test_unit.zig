//! The recipes, the store's paths and the small rules of the PDK store; the manifest, remote kits
//! and installs have files of their own (`test_manifest.zig`, `test_remote.zig`,
//! `test_install.zig`).

const std = @import("std");
const testing = std.testing;
const format = @import("../../entity/format/format.zig");
const pdk = @import("pdk.zig");
const recipe = pdk.recipe;
const store = pdk.store;
const manifest = pdk.manifest;
const remote = pdk.remote;
const Fv = pdk.Fv;

fn arena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

fn join(a: std.mem.Allocator, words: []const []const u8) ![]const u8 {
    return std.mem.join(a, " ", words);
}

fn fv(f: []const u8, v: []const u8) Fv {
    return .{ .family = f, .version = v };
}

test "pdk: bad arguments are refused before anything runs" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const bad = [_][2][]const u8{
        .{ "pdk.install", "sky130 latest" },
        .{ "pdk.install", "sky130 ../../x" },
        .{ "pdk.install", "asap7 v1" },
        .{ "pdk.install", "sky130" },
        .{ "pdk.install", "asap7 mine /opt/asap7" },
        .{ "pdk.install", "freepdk45 x .schemify/pdks/freepdk45/x/root" },
        .{ "pdk.install", "freepdk45 x kits/fp45 extra" },
        .{ "pdk.install", "nope v1" },
        .{ "pdk.remove", "sky130 .." },
        .{ "pdk.use", "sky130" },
        .{ "pdk.export", "freepdk45 ncsu eldo" },
        .{ "pdk.export", "freepdk45 ncsu" },
        .{ "pdk.remote.add", "sky130 h:/p models/top.lib spice" },
        .{ "pdk.remote.add", "tsmc28 -oProxyCommand=x:/k models/top.lib spice" },
        .{ "pdk.remote.add", "tsmc28 h:/k ../top.lib spice" },
        .{ "pdk.remote.add", "tsmc28 h:/k models/top.lib eldo" },
        .{ "pdk.remote.add", "tsmc28 \"h:/k;id\" models/top.lib spice" },
        .{ "pdk.remote.trust", "Bad" },
        .{ "pdk.prune", "now" },
        .{ "pdk.nope", "" },
    };
    for (bad) |c| {
        const r = try pdk.parse(a, c[0], c[1]);
        if (r != .err) std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        try testing.expect(r == .err);
        try testing.expect(std.mem.startsWith(u8, r.err, c[0]));
    }
    try testing.expectEqual(
        @as(usize, 0),
        (try pdk.parse(a, "pdk.prune.confirm", "")).ok.prune.?.len,
    );
    try testing.expectEqual(
        @as(usize, 0),
        (try pdk.parse(a, "pdk.prune", "confirm")).ok.prune.?.len,
    );
    try testing.expect((try pdk.parse(a, "pdk.prune", "")).ok.prune == null);
    const e = (try pdk.parse(a, "pdk.export", "nope v xschem")).ok.@"export";
    try testing.expectEqualStrings("nope", e.fv.family);
    try testing.expectEqualStrings("xschem", e.to);
    const local = (try pdk.parse(
        a,
        "pdk.install",
        "freepdk45 ncsu \"/opt/FreePDK 45\"",
    )).ok.install;
    try testing.expectEqualStrings("/opt/FreePDK 45", local.local.?);
    try testing.expectEqualStrings("ncsu", local.fv.version);
    // Exact refusal texts.
    try testing.expectEqualStrings(
        "pdk.list_remote: unknown family `x` (sky130, gf180mcu, ihp-sg13g2, freepdk45, asap7)",
        (try pdk.parse(a, "pdk.list_remote", "x")).err,
    );
    try testing.expectEqualStrings(
        "pdk.install: asap7 installs version 58d72c9d291e186a77468586ab0c43d8a21eda6a " ++
            "(or a kit on disk: pdk.install asap7 <name> <path>)",
        (try pdk.parse(a, "pdk.install", "asap7 v1")).err,
    );
    try testing.expectEqualStrings(
        "pdk.nope: not a PDK command",
        (try pdk.parse(a, "pdk.nope", "")).err,
    );
    try testing.expectEqualStrings("pdk.use: bad value", (try pdk.parse(a, "pdk.use", "\"x")).err);
    try testing.expectEqualStrings("PDK_ROOT_IHP_SG13G2", try pdk.pdkRootVar(a, "ihp-sg13g2"));
}

test "recipe: argv is exactly the spec" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const dir = ".schemify/pdks/sky130/abc123";
    const r = recipe.recipe("sky130").?;
    try testing.expectEqualStrings(
        "{\"action\":\"enable\",\"family\":\"sky130\",\"root\":" ++
            "\".schemify/pdks/sky130/abc123/root\",\"libs\":[\"sky130_fd_pr\"]," ++
            "\"version\":\"abc123\"}",
        try recipe.fetchArgs(a, r, dir, "abc123"),
    );
    try testing.expectEqualStrings(
        "{\"libs\":[\".schemify/pdks/sky130/abc123/root/sky130A/libs.tech/xschem\"]," ++
            "\"out\":\".schemify/pdks/sky130/abc123/lib\",\"xschemrc\":[" ++
            "\".schemify/pdks/sky130/abc123/root/sky130A/libs.tech/xschem/xschemrc\"]}",
        try recipe.importArgs(a, r, dir, ".schemify/pdks/sky130/abc123/root"),
    );
    const ihp = recipe.recipe("ihp-sg13g2").?;
    try testing.expectEqualStrings(
        "{\"action\":\"enable\",\"family\":\"ihp-sg13\",\"root\":" ++
            "\".schemify/pdks/ihp-sg13g2/v1/root\",\"libs\":[],\"version\":\"v1\"}",
        try recipe.fetchArgs(a, ihp, ".schemify/pdks/ihp-sg13g2/v1", "v1"),
    );
    try testing.expectEqualStrings(
        "{\"action\":\"ls-remote\",\"family\":\"ihp-sg13\"}",
        try recipe.lsRemoteArgs(a, ihp),
    );
    try testing.expect(recipe.recipe("asap7") != null and recipe.recipe("nope") == null);
}

test "recipe: versions are checked and listed" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "0fe599b2afb6708d281543108caf8310912f54af", "v1.2", "2024_01-x" }) |ok|
        try testing.expect(recipe.validVersion(ok));
    const long = &@as([65]u8, @splat('x'));
    for ([_][]const u8{ "", "latest", "..", "../x", "a/b", ".hidden", "-l", "a b", long }) |bad|
        try testing.expect(!recipe.validVersion(bad));
    const out = "Pre-built sky130 PDK versions\n├── 0FE599B2AFB6708D281543108CAF8310912F54AF (2" ++
        "023.10.05)\n" ++
        "└── 12df12e2e74145e31c5a13de02f9a1e176b56e67 (2023.09.20)\n" ++
        "0fe599b2afb6708d281543108caf8310912f54af again\nshort 1234abc\n";
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "0fe599b2afb6708d281543108caf8310912f54af",
        "12df12e2e74145e31c5a13de02f9a1e176b56e67",
    }), try recipe.parseVersions(a, out, 24));
    try testing.expectEqual(@as(usize, 1), (try recipe.parseVersions(a, out, 1)).len);
}

test "recipe: shipped maps are tech maps" {
    for (recipe.RECIPES) |r| {
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(testing.allocator);
        var d = try format.parse(testing.allocator, r.map, &diags);
        defer d.deinit(testing.allocator);
        try testing.expectEqual(format.FileKind.techmap, d.kind);
    }
}

test "recipe: recipes are coherent rows" {
    for (&recipe.RECIPES) |*r| {
        const ciel = r.source == .ciel;
        try testing.expectEqual(ciel, r.devices == .import);
        try testing.expectEqual(ciel, r.models == .sections);
        try testing.expectEqual(ciel, recipe.pinnedVersion(r) == null);
        if (r.source == .url) {
            const sha = r.source.url.sha256;
            try testing.expectEqual(@as(usize, 64), sha.len);
            for (
                sha,
            ) |b| try testing.expect(std.mem.indexOfScalar(u8, "0123456789abcdef", b) != null);
        }
        const cells = r.devices.cells() orelse continue;
        var it = std.mem.splitScalar(u8, r.map, '\n');
        while (it.next()) |l| {
            const t = std.mem.trim(u8, l, " \t");
            if (!std.mem.startsWith(u8, t, "cell ")) continue;
            const ref = t[5..];
            const colon = std.mem.indexOfScalar(u8, ref, ':').?;
            try testing.expectEqualStrings(r.family, ref[0..colon]);
            var found = false;
            for (cells) |d| found = found or std.mem.eql(u8, d.cell, ref[colon + 1 ..]);
            try testing.expect(found);
        }
    }
    try testing.expectEqualStrings(
        "5b93a0b1e12d",
        recipe.pinnedVersion(recipe.recipe("freepdk45").?).?,
    );
    try testing.expectEqualStrings(
        "58d72c9d291e186a77468586ab0c43d8a21eda6a",
        recipe.pinnedVersion(recipe.recipe("asap7").?).?,
    );
}

test "recipe: local paths never reach the store" {
    const fp = recipe.recipe("freepdk45").?;
    const asap7 = recipe.recipe("asap7").?;
    for (
        [_][]const u8{
            "/opt/FreePDK45",
            "kits/fp45",
            "C:\\kits\\FreePDK45",
            "../shared/kit",
        },
    ) |ok|
        try testing.expect(recipe.localRefusal(fp, ok) == null);
    const long = &@as([(recipe.LOCAL_PATH_MAX + 1)]u8, @splat('x'));
    for (
        [_][]const u8{
            "",
            ".schemify/pdks/freepdk45/v/root",
            "/home/u/p/.schemify/x",
            "a\nb",
            long,
        },
    ) |bad|
        try testing.expect(recipe.localRefusal(fp, bad) != null);
    try testing.expect(recipe.localRefusal(asap7, "kits/asap7") == null);
    for ([_][]const u8{ "/opt/asap7", "../asap7", "kits//asap7", "C:\\asap7", "./kits" }) |bad|
        try testing.expect(recipe.localRefusal(asap7, bad) != null);
}

test "recipe: exports read the kit itself and name the whole library" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const sky = recipe.recipe("sky130").?;
    try testing.expectEqualStrings(
        "{\"root\":\"/pdk\",\"entries\":[\"sky130A/libs.tech/combined/sky130.lib.spice\"]," ++
            "\"from\":\"spice\",\"to\":\"spectre\"," ++
            "\"out\":\".schemify/pdks/sky130/v/export/spectre\"}",
        try recipe.modelsExportArgs(a, sky, ".schemify/pdks/sky130/v", "/pdk", "spectre"),
    );
    const fp = recipe.recipe("freepdk45").?;
    const f = try recipe.modelEntries(a, fp);
    try testing.expectEqual(@as(usize, 24), f.len);
    for (f, 0..) |x, i| try testing.expect(!recipe.contains(f[0..i], x));
    try testing.expectEqualStrings(
        "{\"project\":\".schemify/pdks/freepdk45/ncsu/lib\",\"cells\":[\".\"]," ++
            "\"out\":\"../export/xschem\"}",
        try recipe.exportArgs(a, fp, ".schemify/pdks/freepdk45/ncsu", "xschem"),
    );
    try testing.expectEqualStrings("pdk.export_xschem", recipe.exportCapability("xschem"));
    const v = try recipe.exportArgs(a, recipe.recipe("asap7").?, "d", "virtuoso");
    try testing.expectEqualStrings(
        "{\"project\":\"d/lib\",\"bench\":\".\",\"out\":\"../export/asap7.sfyx\"}",
        v,
    );
}

const MANIFEST = "schemify 1 project\n\nlib mine path lib\n" ++
    "lib sky130_fd_pr path .schemify/pdks/sky130/old/lib/sky130_fd_pr\n";

test "store: index and store paths" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualDeep(
        fv("sky130", "v1"),
        store.storeVersion("/home/u/p/.schemify/pdks/sky130/v1/lib/sky130_fd_pr").?,
    );
    try testing.expect(store.storeVersion(".schemify/pdks/nope/v1") == null);
    try testing.expect(store.storeVersion("lib/x") == null);
    const idx = try store.parseIndex(
        a,
        "sky130 b\nsky130 a\nbogus x\nsky130 ../x\ngf180mcu c extra\nsky130 a\n",
    );
    try testing.expectEqualDeep(@as([]const Fv, &.{ fv("sky130", "b"), fv("sky130", "a") }), idx);
    try testing.expectEqualStrings("sky130 a\nsky130 b\n", try store.writeIndex(a, idx));
}

test "store: references and prune plan" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    const lock = "schemify 1 lock\nlocked lib sky130_fd_pr path /p/.schemify/pdks/sky130/locked" ++
        "/lib/sky130_fd_pr 00\n" ++
        "locked lib mine path /p/lib 11\n";
    const refs = (try store.references(a, MANIFEST, lock)).ok;
    try testing.expectEqualDeep(@as([]const Fv, &.{fv("sky130", "old")}), refs.active);
    try testing.expectEqualDeep(@as([]const Fv, &.{fv("sky130", "locked")}), refs.locked);
    const installs = [_]Fv{
        fv("sky130", "old"),
        fv("sky130", "locked"),
        fv("sky130", "spare"),
        fv("gf180mcu", "broken"),
    };
    try testing.expectEqualSlices(
        u32,
        &.{ 2, 3 },
        try store.prunePlan(a, &installs, refs.active, refs.locked),
    );
    try testing.expect(
        std.mem.indexOf(
            u8,
            store.removeRefusal(installs[0], refs.active, refs.locked).?,
            "active",
        ) != null,
    );
    try testing.expect(
        std.mem.indexOf(
            u8,
            store.removeRefusal(installs[1], refs.active, refs.locked).?,
            "schemify.lock",
        ) != null,
    );
    try testing.expect(store.removeRefusal(installs[2], refs.active, refs.locked) == null);
    try testing.expect(try store.references(a, "not a manifest", null) == .err);
}

test "store: tails keep the last lines" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (0..20) |i| try out.print(a, "line {d}\n\n", .{i});
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "line 14", "line 15", "line 16", "line 17", "line 18", "line 19",
    }), try store.tail(a, out.items));
    try testing.expectEqual(@as(usize, 0), (try store.tail(a, "")).len);
}

test "facts: rows are in key order, once per family, of recipe families" {
    var ar = arena();
    defer ar.deinit();
    const a = ar.allocator();
    for (pdk.facts.FACTS, 0..) |row, i| {
        try testing.expect(recipe.recipe(row[0]) != null);
        try testing.expect(row[2].len > 0 and row[2].len <= 512);
        const rank = rankOf(row[1]).?;
        var j = i;
        while (j > 0) : (j -= 1) if (std.mem.eql(u8, pdk.facts.FACTS[j - 1][0], row[0])) {
            try testing.expect(rankOf(pdk.facts.FACTS[j - 1][1]).? < rank);
            break;
        };
    }
    const sky = try pdk.facts.facts(a, "sky130");
    try testing.expectEqualStrings("grid", sky[1].key);
    try testing.expectEqualStrings("0.005 um", sky[1].value);
    try testing.expectEqual(@as(usize, 0), (try pdk.facts.facts(a, "freepdk45")).len);
}

fn rankOf(k: []const u8) ?usize {
    for (pdk.facts.FACT_KEYS, 0..) |x, i| if (std.mem.eql(u8, x, k)) return i;
    return null;
}
