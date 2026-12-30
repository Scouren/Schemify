//! The editor's events reach a process plugin that asked for them, also those of the time it was
//! starting: a `sh` plugin lists `saved` and `doc_opened` in its hello and appends every line it is
//! sent to a file.
//! Skips without `/bin/sh`.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const t = std.testing;
const abi = @import("../../../abi/abi.zig");
const plugin = @import("../plugin.zig");
const process = @import("../process/process.zig");
const proc_events = @import("proc_events.zig");

const gpa = t.allocator;

const SCRIPT =
    \\read hello
    \\echo '{"abi":1,"prefix":"ev","functions":[],"tools":[],"events":["saved","doc_opened"]}'
    \\cat >> seen.log
    \\
;

test "a process plugin hears the events its hello listed, with the document's path" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "plugin.sh", .data = SCRIPT });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const host = try process.Host.create(gpa, t.io, root, &env);
    defer host.destroy();
    const refused = try host.add(.{
        .name = "ev",
        .prefix = "ev",
        .argv = &.{ "/bin/sh", "plugin.sh" },
        .dir = root,
        .consented = true,
        .lazy = true,
    });
    if (refused) |why| {
        std.debug.print("{s}\n", .{why});
        return error.Refused;
    }
    var snap = try abi.Snapshots.init(gpa);
    defer snap.deinit(gpa);
    try snap.fill(gpa, .docs, abi.col.docs.handle, u32, &.{ 4, 9 });
    try snap.fill(gpa, .docs, abi.col.docs.kind, u8, &.{ 0, 0 });
    try snap.fill(gpa, .docs, abi.col.docs.dirty, u8, &.{ 0, 0 });
    try snap.fillStrings(gpa, .docs, abi.col.docs.path, &.{ "a.shcomp", "lib/b.shcomp" });
    try snap.fillStrings(gpa, .docs, abi.col.docs.cell, &.{ "a", "b" });
    var events: plugin.PluginEvents = .{};
    defer events.deinit(gpa);
    try events.push(gpa, null, &.{ .saved = .{ .doc = 9 } });
    try events.push(gpa, null, &.{ .doc_closed = .{ .doc = 4 } }); // not asked for
    try events.push(gpa, null, &.{ .doc_opened = .{ .doc = 4 } });
    try proc_events.notify(host, a, &snap, &events); // it does not run: it misses them
    try t.expect(!host.starting());
    try t.expectEqual(null, host.start(0));
    try proc_events.notify(host, a, &snap, &events);
    var seen: []u8 = &.{};
    var tries: usize = 0;
    while (tries < 2000) : (tries += 1) { // the child writes after it read: a few ms
        host.tick();
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
        const path = try std.fs.path.join(a, &.{ root, ".schemify/plugins/ev/seen.log" });
        seen = std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 16)) catch continue;
        if (std.mem.count(u8, seen, "\n") >= 2) break;
    }
    const want = "{\"event\":\"saved\",\"doc\":9,\"path\":\"lib/b.shcomp\",\"cell\":\"b\"}\n" ++
        "{\"event\":\"doc_opened\",\"doc\":4,\"path\":\"a.shcomp\",\"cell\":\"a\"}\n";
    try t.expectEqualStrings(want, seen);
}
