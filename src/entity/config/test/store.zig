//! The store file written and read back through Lua; the tests that only parse are in `store.zig`.

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;
const store = config.store;
const PackSpec = config.table.PackSpec;

fn byName(_: void, a: PackSpec, b: PackSpec) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

test "written specs read back and run to the same specs" {
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "schemify.pack.add{ { index = \"paper\", version = \"1.2.0\", src = " ++
        "\"https://example.org/paper\", rev = \"" ++
        "0123456789abcdef0123456789abcdef01234567\" } }\n" ++
        "schemify.pack.add{ { index = \"gmid2\", version = \"0.5.0\", url = " ++
        "\"file:///x/gmid.wasm\", sha256 = \"" ++
        "ab01ab01ab01ab01ab01ab01ab01ab01ab01ab01ab01ab01ab01ab01ab01ab01\", grant = " ++
        "{ \"read:project\", \"write:project\" } } }\n" ++
        "schemify.pack.add{ { builtin = \"interop\", grant = { \"read_project\" } } }\n" ++
        "schemify.pack.add{ { builtin = \"gmid\", enabled = false } }\n";
    var w: std.ArrayList([]const u8) = .empty;
    const file = try store.parse(a, text, &w);
    try t.expectEqual(0, w.items.len);
    try t.expectEqual(3, file.specs.items.len);
    try h.expectTexts(&.{"gmid"}, file.off.items);
    var again: std.ArrayList(u8) = .empty;
    try store.write(a, &file, &again);
    const sorted = try a.dupe(PackSpec, file.specs.items);
    std.mem.sort(PackSpec, sorted, {}, byName);
    const back = try store.parse(a, again.items, &w);
    try t.expectEqual(3, back.specs.items.len);
    try h.expectTexts(file.off.items, back.off.items);
    const back_sorted = try a.dupe(PackSpec, back.specs.items);
    std.mem.sort(PackSpec, back_sorted, {}, byName);
    try t.expectEqualDeep(sorted, back_sorted);
    const at = struct {
        fn f(s: []const u8, n: []const u8) usize {
            return std.mem.indexOf(u8, s, n).?;
        }
    }.f;
    try t.expect(at(again.items, "\"gmid\"") < at(again.items, "\"gmid2\""));
    try t.expect(at(again.items, "\"gmid2\"") < at(again.items, "\"interop\""));
    try t.expect(at(again.items, "\"interop\"") < at(again.items, "\"paper\""));
    var ran = try h.run(again.items);
    defer ran.deinit();
    try h.expectNoRequests(ran.out.items);
    try t.expectEqualDeep(sorted, ran.cfg.table.packs.items);
    try h.expectTexts(&.{"gmid"}, ran.cfg.table.builtins_off.items);
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next();
    const one = try store.parse(a, lines.next().?, &w);
    try h.expectTexts(&.{ "read:project", "write:project" }, one.specs.items[0].grant);
}

test "private specs and bundles read back and run to the same specs" {
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const sha64: [64]u8 = comptime blk: {
        var s: [64]u8 = undefined;
        for (0..32) |i| {
            s[2 * i] = 'a';
            s[2 * i + 1] = 'b';
        }
        break :blk s;
    };
    const commit = "0123456789abcdef0123456789abcdef01234567";
    var file: store.StoreFile = .{};
    try file.specs.append(
        a,
        .{
            .name = "opamp",
            .source = .{
                .file = .{ .path = "/srv/share/opamp-1.2.0.schemify-plugin", .sha256 = &sha64 },
            },
            .grant = &.{"read_project"},
        },
    );
    try file.specs.append(
        a,
        .{
            .name = "drc",
            .source = .{
                .git = .{ .url = "ssh://git@git.acme.internal/cad/drc.git", .rev = commit },
            },
            .bundle = "acme-analog",
        },
    );
    try file.bundles.append(
        a,
        .{
            .name = "acme-analog",
            .version = "1.2.0",
            .from = "https://git.acme.internal/cad/bundle.git#v1.2.0",
        },
    );
    var text: std.ArrayList(u8) = .empty;
    try store.write(a, &file, &text);
    try t.expect(std.mem.indexOf(u8, text.items, "-- bundle acme-analog 1.2.0 https://") != null);
    var w: std.ArrayList([]const u8) = .empty;
    const back = try store.parse(a, text.items, &w);
    try t.expectEqual(0, w.items.len);
    const want = try a.dupe(PackSpec, file.specs.items);
    std.mem.sort(PackSpec, want, {}, byName);
    try t.expectEqualDeep(want, back.specs.items);
    try t.expectEqualDeep(file.bundles.items, back.bundles.items);
    try t.expectEqual(0, back.off.items.len);
    var ran = try h.run(text.items);
    defer ran.deinit();
    try h.expectNoRequests(ran.out.items);
    try t.expectEqualDeep(want, ran.cfg.table.packs.items);
}
