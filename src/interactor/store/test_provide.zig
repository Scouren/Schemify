//! Choosing the package that answers for a capability, through the store's page: a click on
//! core's own button writes the `schemify.provider` row and the next call goes there; the same
//! command from any other node does nothing.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const overlay_test = @import("test_overlay.zig");

const t = std.testing;

fn rows(a: std.mem.Allocator, tool: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "schemify 1 tools\ntool {s}\n  effect read\n  runs plugin\n" ++
        "  provides layout.check\n  doc \"d\"\n  example \"{{}}\"\n", .{tool});
}

test "Use this plugin on a package page changes who answers, and is kept in the tools file" {
    var w: overlay_test.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var dyn: toolcenter.Dynamic = .empty;
    defer dyn.deinit(t.allocator);
    const ours: toolcenter.dynamic.Who = .{ .name = "checks", .shipped = true };
    _ = (try dyn.addOf(t.allocator, 0, ours, try rows(a, "checks.run"), .read)).ok;
    _ = (try dyn.addOf(t.allocator, 1, .{ .name = "gmid" }, try rows(a, "gmid.run"), .read)).ok;
    w.sc().ed.tools_dyn = &dyn;
    w.sc().store.?.setup.dyn = &dyn;
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    try w.cmd("store.pick", "gmid", "");
    s = try w.frame();
    const button = "core.store.provide.layout-check";
    // Not its own node: refused, whoever asks.
    try w.cmd(button, "", "dialog.store.d.name");
    _ = try w.frame();
    try t.expectEqualStrings("checks.run", dyn.provider("layout.check").?.name);
    _ = try w.click(&s, button);
    _ = try w.frame();
    try t.expectEqualStrings("gmid.run", dyn.provider("layout.check").?.name);
    const file = try w.tmp.dir.readFileAlloc(t.io, "user/lua/tools.lua", a, .limited(1 << 16));
    const line = "schemify.provider(\"layout.check\", { package = \"gmid\" })\n";
    try t.expect(std.mem.indexOf(u8, file, line) != null);
}
