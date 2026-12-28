//! An `init.lua` in the running editor: its key function, its command and its hooks run, read the
//! open document, and what they ask is done in the frames after.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const config = @import("../../../entity/config/config.zig");
const editor = @import("../../commands/editor.zig");
const World = @import("test_host.zig").World;

const INIT =
    \\schemify.keymap.set("F5", function()
    \\  schemify.opt.grid = 40
    \\  schemify.cmd("view.set_snap", "5")
    \\end, { desc = "Coarse grid" })
    \\schemify.api.create_user_command("Where", function(o)
    \\  local d = schemify.api.doc_get_info(schemify.api.get_current_doc())
    \\  schemify.notify(o.args .. " " .. d.path)
    \\end, { nargs = "?" })
    \\schemify.on("load", function() schemify.cmd("Where", "at") end)
    \\schemify.on("saved", function(ev) schemify.notify("saved " .. ev.event) end)
    \\
;

test "init.lua runs in the window: a load hook, a command, a key, a saved hook" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(t.allocator, INIT, null, &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    for (reqs.items) |r| if (r == .notify) std.debug.print("{s}\n", .{r.notify.text});
    try t.expectEqual(0, reqs.items.len);
    var w: World = undefined;
    try w.initWith(.{ .load = false });
    defer w.deinit();
    const e = &w.e;
    editor.settings_cmd.attach(e, &cfg);
    for (0..3) |i| _ = try editor.frame.step(e, .{}, i);
    try t.expectEqualStrings("at a.shcomp", e.status()); // the hook, the command, the word
    // The palette lists both, under the words the person gave.
    try t.expectEqual(2, e.palette_extra.len);
    try t.expectEqualStrings("Coarse grid", e.palette_extra[1][1]);
    const key: editor.dispatch.Request = .{ .command = e.palette_extra[1][0] };
    _ = try editor.frame.step(e, .{ .routed = &.{key} }, 4);
    try t.expectEqual(40_000, e.opts.grid);
    _ = try editor.frame.step(e, .{}, 5);
    try t.expectEqual(5_000, e.opts.snap);
    try e.out.saved.append(e.gpa, w.h);
    _ = try editor.frame.step(e, .{}, 6);
    try t.expectEqualStrings("saved saved", e.status());
    try t.expectEqual(0, e.out.lua.items.len + e.out.saved.items.len);
}
