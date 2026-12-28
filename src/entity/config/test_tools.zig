//! Tests of `tools.zig`.

const std = @import("std");
const tools = @import("tools.zig");
const table = @import("table.zig");

const Tools = tools.Tools;
const Table = table.Table;
const Home = tools.Home;
const SimKind = table.SimKind;
const expandHome = tools.expandHome;
const setRoot = tools.setRoot;
const apply = tools.apply;
const unapply = tools.unapply;

fn simRow(kind: SimKind, host: ?[]const u8, path: []const u8, args: []const []const u8) tools.Row {
    return .{ .sim = .{ .kind = kind, .host = host, .sim = .{ .path = path, .args = args } } };
}

test "a kit path under the home is stored absolute" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home: Home = .{ .home = "/home/me/" };
    try std.testing.expectEqualStrings(
        "/home/me/pdk/sky130",
        try expandHome(arena, "~/pdk/sky130", home),
    );
    try std.testing.expectEqualStrings("/home/me", try expandHome(arena, "~", home));
    for ([_][]const u8{ "~bob/pdk", "/opt/pdk", "kits/~/x", "pdk" }) |p| {
        try std.testing.expectEqualStrings(p, try expandHome(arena, p, home));
    }
    var t: Table = .{};
    try setRoot(arena, &t, "sky130", "~/pdk", home);
    try std.testing.expectEqual(1, t.pdk_roots.items.len);
    try std.testing.expectEqualStrings("/home/me/pdk", t.pdk_roots.items[0].path);
}

test "write then parse is the identity" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t: Tools = .{};
    try std.testing.expectEqual(
        null,
        try t.set(a, simRow(.ngspice, null, "/opt/ng spice/bin/ngspice", &.{})),
    );
    try std.testing.expectEqual(
        null,
        try t.set(
            a,
            simRow(
                .spectre,
                "me@cad1",
                "/cad/spectre",
                &.{ "-format", "nutbin", "-raw", "{raw}", "{netlist}", "a\"b\\c" },
            ),
        ),
    );
    try std.testing.expectEqual(null, try t.set(a, simRow(.xyce, "cad2", "", &.{})));
    try std.testing.expectEqual(
        null,
        try t.set(a, .{ .pdk_root = .{ .family = "ihp-sg13g2", .path = "C:\\pdk\\ihp" } }),
    );
    const ours: tools.Row = .{ .provider = .{ .cap = "layout.check", .package = "my checks" } };
    try std.testing.expectEqual(null, try t.set(a, ours));
    var out: std.ArrayList(u8) = .empty;
    try t.write(a, &out);
    var notes: std.ArrayList([]const u8) = .empty;
    const back = try Tools.parse(a, out.items, &notes);
    try std.testing.expectEqual(0, notes.items.len);
    try std.testing.expectEqualDeep(t.rows.items, back.rows.items);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            out.items,
            "schemify.sim(\"xyce\", { host = \"cad2\", path = \"\" })\n",
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            out.items,
            "schemify.pdk_root{ [\"ihp-sg13g2\"] = \"C:\\\\pdk\\\\ihp\" }\n",
        ) != null,
    );
    const twice = try std.mem.concat(
        a,
        u8,
        &.{ out.items, "schemify.sim(\"ngspice\", { path = \"/x\" })\n" },
    );
    const again = try Tools.parse(a, twice, &notes);
    try std.testing.expectEqual(t.rows.items.len, again.rows.items.len);
    try std.testing.expectEqualStrings("/x", again.rows.items[0].sim.sim.path);
}

test "bad lines are skipped alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const src = "schemify.sim(\"ngspice\", { path = \"/ok\" })\n" ++
        "os.execute(\"rm -rf /\")\n" ++
        "schemify.sim(\"nope\", { path = \"/x\" })\n" ++ // no program of Schemify's, and no grammar
        "schemify.sim(\"openvaf\", { host = \"h\", path = \"/x\" })\n" ++
        "schemify.sim(\"spectre\", { host = \"-oProxyCommand=x\", path = \"/x\" })\n" ++
        "schemify.sim(\"xyce\", { path = \"\" })\n" ++
        "schemify.sim(\"xyce\", { path = \"/a\", path = \"/b\" })\n" ++
        "schemify.sim(\"xyce\", { path = \"/a\", env = { \"A\" } })\n" ++
        "schemify.pdk_root{ [\"Sky130\"] = \"/p\" }\n" ++
        "schemify.pdk_root{ [\"sky130\"] = \"\" }\n" ++
        "schemify.pdk_root{ sky130 = \"/p\" }\n" ++
        "schemify.sim(\"ngspice\", { path = \"/ok\" }) x\n";
    var notes: std.ArrayList([]const u8) = .empty;
    const t = try Tools.parse(a, src, &notes);
    try std.testing.expectEqual(1, t.rows.items.len);
    try std.testing.expectEqualStrings("/ok", t.rows.items[0].sim.sim.path);
    const want = [_][]const u8{ "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12" };
    try std.testing.expectEqual(want.len, notes.items.len);
    for (want, notes.items) |w, n| {
        var it = std.mem.splitScalar(u8, n, ':');
        _ = it.next();
        try std.testing.expectEqualStrings(w, it.next().?);
    }
}

test "apply sets and unapply clears the table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var notes: std.ArrayList([]const u8) = .empty;
    const src = "schemify.sim(\"ngspice\", { path = \"/ng\", args = { \"-b\" } })\n" ++
        "schemify.sim(\"spectre\", { host = \"me@h\", path = \"/s\" })\n" ++
        "schemify.pdk_root{ [\"sky130\"] = \"/pdk\" }\n";
    const file = try Tools.parse(a, src, &notes);
    var t: Table = .{};
    try apply(a, &file, &t, .{});
    try std.testing.expectEqualStrings("-b", t.sim(.ngspice).?.args[0]);
    try std.testing.expectEqualStrings("/s", t.simOn(.spectre, "me@h").?.path);
    try std.testing.expectEqualStrings("/pdk", t.pdk_roots.items[0].path);
    for (file.rows.items) |*r| unapply(&t, r.key());
    try std.testing.expect(
        t.sims[0] == null and t.hosts.items.len == 0 and t.pdk_roots.items.len == 0,
    );
}

test "the HSPICE row of the owner's host round-trips with its env" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const path = "/CMC/tools/synopsys/hspice_vY-2026.03-SP2-1/hspice/Y-2026.03-SP2-1" ++
        "/hspice/bin/hspice";
    const lic = "/CMC/tools/licenses/synopsys.license";
    var row = simRow(.hspice, "lab1", path, &.{});
    row.sim.sim.env = &.{.{ .name = "SNPSLMD_LICENSE_FILE", .value = lic }};
    var t: Tools = .{};
    try std.testing.expectEqual(null, try t.set(a, row));
    var out: std.ArrayList(u8) = .empty;
    try t.write(a, &out);
    const line = "schemify.sim(\"hspice\", { host = \"lab1\", path = \"" ++ path ++
        "\", env = { SNPSLMD_LICENSE_FILE = \"" ++ lic ++ "\" } })\n";
    try std.testing.expect(std.mem.endsWith(u8, out.items, line));
    var notes: std.ArrayList([]const u8) = .empty;
    const back = try Tools.parse(a, out.items, &notes);
    try std.testing.expectEqual(0, notes.items.len);
    try std.testing.expectEqualDeep(t.rows.items, back.rows.items);
    var cfg: Table = .{};
    try apply(a, &back, &cfg, .{});
    const got = cfg.simOn(.hspice, "lab1").?;
    try std.testing.expectEqualStrings(lic, got.env[0].value);
    var bad = simRow(.hspice, "lab1", path, &.{});
    bad.sim.sim.env = &.{.{ .name = "A B", .value = "x" }};
    try std.testing.expect(try t.set(a, bad) != null);
}

test "a capability's provider is one row: replaced, applied, removed, refused when malformed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var notes: std.ArrayList([]const u8) = .empty;
    const file = try Tools.parse(a,
        \\schemify.provider("layout.check", { package = "one" })
        \\schemify.provider("layout.check", { package = "two" })
        \\schemify.provider("Layout Check", { package = "two" })
        \\schemify.provider("pdk.fetch", { package = "" })
        \\schemify.provider("pdk.fetch", { package = "x", path = "/y" })
        \\
    , &notes);
    try std.testing.expectEqual(3, notes.items.len);
    try std.testing.expectEqual(1, file.rows.items.len);
    var t: Table = .{};
    try apply(a, &file, &t, .{});
    try std.testing.expectEqualStrings("two", t.providers.items[0].package);
    unapply(&t, .{ .provider = "layout.check" });
    try std.testing.expectEqual(0, t.providers.items.len);
}
