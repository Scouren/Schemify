//! Replay tests of what the shell panes read from disk (`app/answers.zig`), over a small project:
//! words typed in Search find a cell no tab has open, and a file row of the Explorer opens.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const platform = @import("../../../interactor/platform/platform.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const app_mod = @import("../../../app.zig");

const FRAME = "frame\nviewport 800 600\nframe\npointer 401 300\nframe\n";

test "Search finds in a cell that is not open; a file of the Explorer opens; the app then sleeps" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "schemify 1 shcomp\n  doc x\n\nimpl sch schematic\n";
    const files = [_][2][]const u8{
        .{ "schemify.project", "schemify 1 project\n" },
        .{ "top.shcomp", head },
        .{ "bias.shcomp", head ++ "\nlabel 0n0001 40 0 R0 VREFINT\n" },
        .{ "notes.md", "# Notes\n\nsized by hand\n" },
    };
    for (files) |f| try tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const top = try std.fs.path.join(a, &.{ root, "top.shcomp" });
    var app: app_mod.App = .{ .ed = try app_mod.Screen.create(&ctx, a, top) };
    defer app.deinit();
    const e = &app.ed.?.ed;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);

    _ = try editor.dispatch.dispatch(e, &reqs, "search.query", "vref", "search.query", .user);
    _ = try replay.run(&app, FRAME);
    try t.expectEqual(1, e.find.hits.items.len);
    try t.expectEqualStrings("VREFINT", e.find.hits.items[0].name);
    try e.say(""); // that the cell opened, which one more frame would empty
    try t.expectEqual(null, editor.frame.wakeMs(e, .{}));

    try t.expectEqual(1, e.session.tabs.tabs.items.len);
    try e.out.pane_reads.append(t.allocator, .{ .file = try t.allocator.dupe(u8, "notes.md") });
    _ = try replay.run(&app, FRAME);
    try t.expectEqual(2, e.session.tabs.tabs.items.len);
    try t.expectEqual(0, e.out.pane_reads.items.len);
}
