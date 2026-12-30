//! The chat's setup reads the config the command line's startup flag names, as the rest of
//! the editor does: `-u <file>` runs that file (not the user's `init.lua`), `--clean` runs
//! nothing, and no flag runs the user's `init.lua`.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const config = @import("../../entity/config/config.zig");
const platform = @import("../platform/platform.zig");
const setup = @import("setup.zig");

const USER = "schemify.opt.simulator = \"ngspice\"\n";
const MINE = "schemify.opt.simulator = \"xyce\"\n";

test "the chat's setup honours -u <file> and --clean, not only the user's init.lua" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "xdg/schemify");
    try tmp.dir.createDirPath(t.io, "state");
    try tmp.dir.createDirPath(t.io, "proj");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "xdg/schemify/init.lua", .data = USER });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "my.lua", .data = MINE });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    try env.put("HOME", base);
    try env.put("XDG_CONFIG_HOME", try std.fs.path.join(a, &.{ base, "xdg" }));
    try env.put("XDG_STATE_HOME", try std.fs.path.join(a, &.{ base, "state" }));
    try env.put("XDG_DATA_HOME", try std.fs.path.join(a, &.{ base, "data" }));
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const root = try std.fs.path.join(a, &.{ base, "proj" });

    const user = try setup.load(&ctx, a, root, .dev, .user);
    defer user.config.?.deinit();
    try t.expectEqualStrings("ngspice", user.config.?.table.opts.simulator);

    const mine = try std.fs.path.join(a, &.{ base, "my.lua" });
    const file = try setup.load(&ctx, a, root, .dev, .{ .file = mine });
    defer file.config.?.deinit();
    try t.expectEqualStrings("xyce", file.config.?.table.opts.simulator);

    const clean = try setup.load(&ctx, a, root, .dev, .clean);
    defer clean.config.?.deinit();
    const defaults = config.options.Options.defaults(.dev);
    try t.expectEqualStrings(defaults.simulator, clean.config.?.table.opts.simulator);
}

test "the packages lua/store.lua held are in the config at start; a policy drops and locks" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "xdg/schemify/lua");
    try tmp.dir.createDirPath(t.io, "proj");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "xdg/schemify/init.lua", .data = USER });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "xdg/schemify/lua/store.lua", .data =
        \\schemify.pack.add{ { name = "ours", src = "https://git.acme.example/ours", rev = "0123456789012345678901234567890123456789", grant = { "read_project", "network" } } }
        \\schemify.pack.add{ { index = "themes", version = "0.1.0", src = "https://x.example/t", rev = "0123456789012345678901234567890123456789" } }
        \\
    });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    try env.put("HOME", base);
    try env.put("XDG_CONFIG_HOME", try std.fs.path.join(a, &.{ base, "xdg" }));
    try env.put("XDG_STATE_HOME", try std.fs.path.join(a, &.{ base, "state" }));
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const s = try setup.load(&ctx, a, try std.fs.path.join(a, &.{ base, "proj" }), .dev, .user);
    const cfg = s.config.?;
    defer cfg.deinit();
    const names = cfg.table.packs.items;
    const at = for (names, 0..) |p, i| {
        if (std.mem.eql(u8, p.name, "ours")) break i;
    } else return error.NotThere;
    try t.expectEqual(2, names[at].grant.len);

    // A policy that allows git only, and no network: the index package goes, the grant goes.
    const path = try std.fs.path.join(a, &.{ base, "policy" });
    const text = "schemify-policy 1\nsource git\ngrant read_project\n" ++
        "force store_index \"https://store.acme.example/index\"\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "policy", .data = text });
    try setup.imposePolicy(&ctx, a, .dev, cfg, path);
    try t.expectEqual(1, cfg.table.packs.items.len);
    try t.expectEqual(1, cfg.table.packs.items[0].grant.len);
    try t.expectEqualStrings("https://store.acme.example/index", cfg.table.opts.store_index);
    try t.expectEqual(1, cfg.table.policy.sources.items.len); // kept for the store's checks
    // A file that does not parse stops the app; no file allows everything.
    const bad = "schemify-policy 1\nsourc git\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "policy", .data = bad });
    try t.expectError(error.BadPolicy, setup.imposePolicy(&ctx, a, .dev, cfg, path));
    try setup.imposePolicy(&ctx, a, .dev, cfg, try std.fs.path.join(a, &.{ base, "none" }));
}

test "a new config has a file for each plugin that ships; one taken out stays out" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    try env.put("HOME", base);
    try env.put("XDG_CONFIG_HOME", try std.fs.path.join(a, &.{ base, "xdg" }));
    try env.put("XDG_STATE_HOME", try std.fs.path.join(a, &.{ base, "state" }));
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const all = [_][]const u8{ "checks", "cktimg", "gmid", "interop", "secular", "simulators" };
    const s = try setup.load(&ctx, a, base, .dev, .user);
    try expectPacks(s.config.?, &all);
    try t.expectEqual(@as(u2, 1), s.config.?.table.opts.agent_python); // ask, never unsandboxed
    s.config.?.deinit();
    const plugins = "xdg/schemify/lua/plugins/";
    try tmp.dir.deleteFile(t.io, plugins ++ "cktimg.lua");
    try tmp.dir.writeFile(t.io, .{
        .sub_path = plugins ++ "secular.lua",
        .data = "return { builtin = \"secular\", enabled = false }\n",
    });
    const again = try setup.load(&ctx, a, base, .dev, .user);
    defer again.config.?.deinit();
    try t.expect(again.config.?.store.isOff("secular") and !again.config.?.store.names("cktimg"));
    // `--clean` has them and writes nothing.
    try tmp.dir.deleteTree(t.io, "xdg");
    const clean = try setup.load(&ctx, a, base, .dev, .clean);
    defer clean.config.?.deinit();
    try expectPacks(clean.config.?, &all);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "xdg", .{}));
    // A config from before the list was given two of them, and may have taken those out.
    try tmp.dir.createDirPath(t.io, plugins);
    const old = try setup.load(&ctx, a, base, .dev, .user);
    defer old.config.?.deinit();
    try expectPacks(old.config.?, &.{ "checks", "cktimg", "interop", "simulators" });
    // What its Marketplace granted gm/Id held it to nothing, so it goes; from now on one does.
    try tmp.dir.deleteTree(t.io, "xdg");
    try tmp.dir.createDirPath(t.io, "xdg/schemify/lua");
    const grant = "{ builtin = \"gmid\", grant = { \"read_project\" } }";
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "xdg/schemify/lua/store.lua",
        .data = "schemify.pack.add{ " ++ grant ++ " }\n",
    });
    for ([_]usize{ 0, 1 }) |want| {
        const up = try setup.load(&ctx, a, base, .dev, .user);
        defer up.config.?.deinit();
        for (up.config.?.table.packs.items) |p| {
            if (std.mem.eql(u8, p.name, "gmid")) try t.expectEqual(want, p.grant.len);
        }
        try expectPacks(up.config.?, &.{ "checks", "cktimg", "gmid", "interop", "simulators" });
        try tmp.dir.writeFile(t.io, .{
            .sub_path = plugins ++ "gmid.lua",
            .data = "return " ++ grant ++ "\n",
        });
    }
}

fn expectPacks(cfg: *const config.Config, want: []const []const u8) !void {
    const packs = cfg.table.packs.items;
    try t.expectEqual(want.len, packs.len);
    for (want) |name| {
        for (packs) |p| {
            if (std.mem.eql(u8, p.name, name)) break;
        } else return error.NotThere;
    }
}
