//! The Marketplace's changes to `lua/plugins/*.lua`: a file for a new plugin, a person's own file
//! edited in place, turned off and on, taken away, refused where it cannot be read back, and the
//! store file of before moved into files.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const config = @import("../../entity/config/config.zig");
const platform = @import("../platform/platform.zig");
const plugin_files = @import("plugin_files.zig");

const PackSpec = config.table.PackSpec;
const StoreFile = config.store.StoreFile;

/// The text of every plugin file under config root `root`, by name (what other tests look into).
pub fn allText(ctx: *const platform.Context, a: std.mem.Allocator, root: []const u8) ![]const u8 {
    const dir = try std.fs.path.join(a, &.{ root, config.store.DIR });
    if (!platform.fs.isDir(ctx.io, dir)) return "";
    var out: std.ArrayList(u8) = .empty;
    for (try platform.fs.children(ctx.io, a, dir)) |name| {
        switch (try platform.fs.read(ctx.io, a, try std.fs.path.join(a, &.{ dir, name }))) {
            .ok => |text| try out.appendSlice(a, text),
            .err => {},
        }
    }
    return out.items;
}

const World = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,

    fn init(w: *World) !void {
        w.tmp = t.tmpDir(.{});
        w.arena = .init(t.allocator);
        w.env = .init(t.allocator);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", w.arena.allocator());
    }

    fn deinit(w: *World) void {
        w.env.deinit();
        w.arena.deinit();
        w.tmp.cleanup();
    }

    fn put(w: *World, path: []const u8, text: []const u8) !void {
        try w.tmp.dir.createDirPath(t.io, "lua/plugins");
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = text });
    }

    fn expect(w: *World, path: []const u8, text: []const u8) !void {
        const got = try w.tmp.dir.readFileAlloc(t.io, path, w.arena.allocator(), .limited(1 << 16));
        try t.expectEqualStrings(text, got);
    }

    fn there(w: *World, path: []const u8) bool {
        w.tmp.dir.access(t.io, path, .{}) catch return false;
        return true;
    }

    fn read(w: *World) !StoreFile {
        return plugin_files.read(&w.ctx, w.arena.allocator(), w.root);
    }

    fn save(w: *World, next: *const StoreFile) !?[]const u8 {
        return plugin_files.save(&w.ctx, w.arena.allocator(), w.root, next);
    }
};

const A = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const B = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const HEAD = "-- From the Marketplace, and yours to change: it edits only the lines it must.\n" ++
    "---@type schemify.Pack\nreturn {\n";

fn pinned(version: []const u8, rev: *const [40]u8) PackSpec {
    const Pin = struct {
        var fetch: [4]config.table.Source = undefined;
        var n: usize = 0;
    };
    Pin.n = (Pin.n + 1) % Pin.fetch.len;
    Pin.fetch[Pin.n] = .{ .git = .{ .url = "https://e.org/eye", .rev = rev } };
    return .{
        .name = "eye",
        .source = .{ .index = .{ .version = version, .fetch = &Pin.fetch[Pin.n] } },
        .grant = &.{"read_project"},
    };
}

test "a new plugin gets a file of its own, a long list of grants a line each" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var f: StoreFile = .{};
    try f.specs.append(a, pinned("1.2.0", A));
    try f.specs.append(a, .{ .name = "gmid", .source = .{ .builtin = "gmid" }, .grant = &.{
        "read_project", "write_project", "spawn:ngspice", "spawn:espice", "read:PDK_ROOT",
    } });
    try t.expectEqual(null, try w.save(&f));
    try w.expect("lua/plugins/eye.lua", HEAD ++
        "  index = \"eye\",\n  version = \"1.2.0\",\n  src = \"https://e.org/eye\",\n" ++
        "  rev = \"" ++ A ++ "\",\n  grant = { \"read_project\" },\n}\n");
    try w.expect("lua/plugins/gmid.lua", HEAD ++ "  builtin = \"gmid\",\n  grant = {\n" ++
        "    \"read_project\",\n    \"write_project\",\n    \"spawn:ngspice\",\n" ++
        "    \"spawn:espice\",\n    \"read:PDK_ROOT\",\n  },\n}\n");
    const got = try w.read();
    try t.expectEqual(2, got.specs.items.len);
    try t.expectEqualStrings("lua/plugins/eye.lua", got.fileOf("eye").?);
    // Nothing to change writes nothing.
    try w.put("lua/plugins/eye.lua", HEAD ++ "  index = 'eye', version = '1.2.0', src = " ++
        "'https://e.org/eye',\n  rev = ('a'):rep(40), grant = { 'read_project' } }\n");
    const mine = try w.tmp.dir.readFileAlloc(t.io, "lua/plugins/eye.lua", a, .limited(1 << 12));
    try t.expectEqual(null, try w.save(&f));
    try w.expect("lua/plugins/eye.lua", mine);
}

const MINE =
    \\-- my eye diagrams
    \\local wide = 120
    \\return {
    \\  index = "eye", -- from the Marketplace
    \\  version = "1.2.0",
    \\  src = "https://e.org/eye",
    \\  rev = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    \\  grant = { "read_project" },
    \\  keys = { { "Ctrl+E", "eye.open", desc = "eye diagram" } },
    \\  opts = { points = wide, colour = "blue" }, -- wide enough
    \\}
    \\
;

test "an update changes its own lines of a person's file, off and on are one line" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try w.put("lua/plugins/my-eye.lua", MINE);
    try w.put("lua/plugins/notes.txt", "mine");
    var f: StoreFile = .{};
    try f.specs.append(a, pinned("1.3.0", B));
    try t.expectEqual(null, try w.save(&f));
    var want = try std.mem.replaceOwned(u8, a, MINE, "1.2.0", "1.3.0");
    want = try std.mem.replaceOwned(u8, a, want, A, B);
    try w.expect("lua/plugins/my-eye.lua", want);
    try t.expect(!w.there("lua/plugins/eye.lua"));
    try f.off.append(a, "eye");
    try t.expectEqual(null, try w.save(&f));
    try w.expect("lua/plugins/my-eye.lua", try std.mem.replaceOwned(
        u8,
        a,
        want,
        "-- wide enough\n}",
        "-- wide enough\n  enabled = false,\n}",
    ));
    const got = try w.read();
    try t.expect(got.isOff("eye") and got.specs.items.len == 1); // off, and still installed
    f.off.clearRetainingCapacity();
    try t.expectEqual(null, try w.save(&f));
    try w.expect("lua/plugins/my-eye.lua", want);
    // Taken out, its file goes; the others stay.
    try t.expectEqual(null, try w.save(&.{}));
    try t.expect(!w.there("lua/plugins/my-eye.lua") and w.there("lua/plugins/notes.txt"));
}

test "a file it cannot change as asked is left alone and named" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const two = "return {\n  { builtin = \"gmid\" },\n  { path = \"./x\", name = \"x\" },\n}\n";
    const made = "local s = { builtin = \"secular\" }\nreturn s\n";
    try w.put("lua/plugins/two.lua", two);
    try w.put("lua/plugins/made.lua", made);
    const now = try w.read();
    try t.expectEqual(3, now.specs.items.len);
    var one = try now.dupe(a); // take out one of two
    _ = one.specs.orderedRemove(1);
    const why = (try w.save(&one)).?;
    try t.expect(std.mem.indexOf(u8, why, "edit ") != null);
    var off = try now.dupe(a); // turn off one that is no table written in its file
    try off.off.append(a, "secular");
    try t.expect(std.mem.indexOf(u8, (try w.save(&off)).?, "lua/plugins/made.lua") != null);
    try w.expect("lua/plugins/two.lua", two);
    try w.expect("lua/plugins/made.lua", made);
}

test "the store file of before is read, and moves into files at the first change" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try w.put("lua/store.lua", "-- bundle kit 1.0.0 https://e.org/kit.bundle\n" ++
        "schemify.pack.add{ { builtin = \"gmid\", grant = { \"read_project\" } } }\n" ++
        "schemify.pack.add{ { builtin = \"secular\", enabled = false } }\n");
    const old = try w.read();
    try t.expectEqualStrings("lua/store.lua", old.fileOf("gmid").?);
    try t.expect(old.isOff("secular") and old.bundles.items.len == 1);
    var next = try old.dupe(a);
    try next.specs.append(a, pinned("1.2.0", A));
    try t.expectEqual(null, try w.save(&next));
    try w.expect("lua/plugins/gmid.lua", HEAD ++
        "  builtin = \"gmid\",\n  grant = { \"read_project\" },\n}\n");
    try w.expect("lua/plugins/secular.lua", HEAD ++
        "  builtin = \"secular\",\n  enabled = false,\n}\n");
    const got = try w.read();
    try t.expect(got.isOff("secular") and got.bundles.items.len == 1);
    try t.expectEqual(2, got.specs.items.len);
    try w.expect("lua/store.lua", "-- The Marketplace's bundles; it writes this file whole. " ++
        "Your plugins are the files in\n-- plugins/.\n" ++
        "-- bundle kit 1.0.0 https://e.org/kit.bundle\n");
}

test "a stamp changes with a file, and with one that comes or goes" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const none = try plugin_files.stamp(&w.ctx, a, w.root);
    try w.put("lua/plugins/x.lua", "return { builtin = \"gmid\" }\n");
    const one = try plugin_files.stamp(&w.ctx, a, w.root);
    try w.put("lua/plugins/x.lua", "return { builtin = \"secular\" }\n");
    const two = try plugin_files.stamp(&w.ctx, a, w.root);
    try t.expect(none != one and one != two);
    try w.tmp.dir.deleteFile(t.io, "lua/plugins/x.lua");
    try t.expectEqual(none, try plugin_files.stamp(&w.ctx, a, w.root));
}
