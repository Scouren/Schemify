//! The language templates in deps/plugin-sdk/examples/plugins/ (the SDK's languages page): every
//! committed `hello.wasm` loads in the real host and counts nets like the Rust one. Each case also
//! compares its transcript with the golden.
const std = @import("std");
const testing = std.testing;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const world = @import("world.zig");
const World = world.World;

const TEMPLATES = "deps/plugin-sdk/examples/plugins";

/// Why `wasm` misbehaved (`null` when it did not); the transcript goes to `name`'s golden.
fn misbehaves(gpa: std.mem.Allocator, wasm: []const u8, name: []const u8) !?[]const u8 {
    var snap = try abi.Snapshots.init(gpa);
    errdefer snap.deinit(gpa);
    try snap.fillStrings(gpa, .nets, abi.col.nets.name, &.{ "a", "b", "c", "d" });
    try snap.fill(gpa, .nets, abi.col.nets.width, u16, &.{ 1, 1, 1, 1 });
    try snap.fill(gpa, .nets, abi.col.nets.global, u8, &.{ 0, 0, 0, 0 });
    try snap.fill(gpa, .nets, abi.col.nets.pin_count, u32, &.{ 5, 4, 1, 1 });
    var w: World = .initWith(gpa, snap);
    defer w.deinit();
    var buf: [96]u8 = undefined;
    const golden = try std.fmt.bufPrint(&buf, "templates__{s}", .{name});
    const id = (try w.tryLoad("hello", wasm, &.{}, abi.fuel_default)) orelse {
        try w.expectTranscript(golden);
        return "load";
    };
    try w.frame();
    const composed = w.plugins.composed();
    if (composed.find(.ui, "node tools.hello") == null or
        composed.find(.commands, "command hello.count") == null)
    {
        try w.expectTranscript(golden);
        return "contributions";
    }
    try w.send(id, .{ .command = .{ .name = "hello.count", .args = "" } });
    try w.expectTranscript(golden);
    const logs = w.queues.logs.items;
    if (logs.len != 1 or !std.mem.eql(
        u8,
        logs[0].text,
        "2 single-connection nets: c, d",
    )) return "logs";
    if ((try w.faults()).len != 0) return "faults";
    return null;
}

test "every template loads and counts nets" {
    const gpa = testing.allocator;
    const dir_path = try std.fs.path.join(gpa, &.{ ".", TEMPLATES });
    defer gpa.free(dir_path);
    var dir = try std.Io.Dir.cwd().openDir(testing.io, dir_path, .{ .iterate = true });
    defer dir.close(testing.io);
    var langs: std.ArrayList([]u8) = .empty;
    defer {
        for (langs.items) |l| gpa.free(l);
        langs.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| {
        if (e.kind == .directory) try langs.append(gpa, try gpa.dupe(u8, e.name));
    }
    try testing.expect(langs.items.len >= 7);
    for (langs.items) |lang| {
        const rel = try std.fmt.allocPrint(gpa, TEMPLATES ++ "/{s}/hello.wasm", .{lang});
        defer gpa.free(rel);
        const wasm = try world.fixture(gpa, rel);
        defer gpa.free(wasm);
        try testing.expect(wasm.len < 200 * 1024);
        try testing.expectEqual(@as(?[]const u8, null), try misbehaves(gpa, wasm, lang));
    }
}

test "a misbehaving module is caught" {
    const gpa = testing.allocator;
    const empty = try world.fixture(gpa, "tests/fixtures/plugin/wat/template_empty.wasm");
    defer gpa.free(empty);
    try testing.expectEqualStrings(
        "contributions",
        (try misbehaves(gpa, empty, "template_empty")).?,
    );
    try testing.expectEqualStrings("load", (try misbehaves(gpa, "not wasm", "not_wasm")).?);
}
