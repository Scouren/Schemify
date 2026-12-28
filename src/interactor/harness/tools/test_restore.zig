//! Restore beyond stages: a setting the agent set goes back to its old literal, an accepted staged
//! file or init file goes back to its old bytes (or is removed when it was new), an edit the person
//! made since is kept, and an install leaves a note naming the tool that reverses it. The journal
//! is the door's (`undo.zig`).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const config = @import("../../../entity/config/config.zig");
const call = @import("call.zig");
const undo = @import("undo.zig");
const fakes = @import("../eval/fakes.zig");
const session = @import("../eval/session.zig");

const SET = "{\"key\":\"snap\",\"value\":\"5\",\"scope\":\"project\"}";
const VA = "{\"path\":\"va/gain.va\",\"text\":\"module gain; endmodule\\n\",\"label\":\"model\"}";

fn stage(a: std.mem.Allocator, path: []const u8, text: []const u8) []const u8 {
    const f = "{{\"path\":\"{s}\",\"text\":\"{s}\\n\",\"label\":\"x\"}}";
    return std.fmt.allocPrint(a, f, .{ path, text }) catch unreachable;
}

const Fx = struct {
    w: session.World,
    cfg: config.Config,
    store: fakes.Store = .{},
    h: call.Harness,

    fn init(fx: *Fx) !void {
        try fx.w.init();
        const a = fx.w.arena.allocator();
        try fx.w.write("proj/init.lua", "schemify.opt.grid = 5\n");
        var reqs: std.ArrayList(config.Request) = .empty;
        fx.cfg = try config.Config.load(t.allocator, .clean, &.{}, .{}, a, &reqs);
        fx.store = .{};
        fx.h = fx.w.harness(.{
            .root = "",
            .unattended = .yes,
            .config = &fx.cfg,
            .config_dirs = .{
                try std.fs.path.join(a, &.{ fx.w.root, "user" }),
                try std.fs.path.join(a, &.{ fx.w.root, "proj" }),
            },
            .store = fx.store.port(),
        });
    }

    fn deinit(fx: *Fx) void {
        fx.h.deinit();
        fx.cfg.deinit();
        fx.w.deinit();
    }

    fn go(fx: *Fx, tool: []const u8, args: []const u8) !call.Reply {
        return fx.h.call(fx.w.arena.allocator(), tool, args);
    }

    /// Restore to journal length `at`; the lines it said.
    fn restore(fx: *Fx, at: usize) ![]const u8 {
        const a = fx.w.arena.allocator();
        var said: std.ArrayList(u8) = .empty;
        try undo.restoreTo(&fx.h, a, at, &said);
        return said.items;
    }
};

test "restore: a setting the agent set goes back; one the person changed since stays" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const start = undo.mark(&fx.h);
    try t.expect((try fx.go("settings.set", SET)) == .done);
    try t.expect(session.has(fx.w.read("proj/lua/settings.lua").?, "schemify.opt.snap = 5\n"));
    const said = try fx.restore(start);
    try t.expect(session.has(said, "snap: restored to (unset)"));
    try t.expect(!session.has(fx.w.read("proj/lua/settings.lua").?, "snap"));
    try t.expectEqual(start, undo.mark(&fx.h));
    // The agent sets 5, the person then sets 7 by hand: Restore keeps 7.
    _ = try fx.go("settings.set", SET);
    const a = fx.w.arena.allocator();
    try t.expect((try fx.cfg.setSetting(.project, "snap", "7", a)) == null);
    try t.expect(session.has(try fx.restore(start), "snap: kept (changed since"));
    const project = @backingInt(config.settings.Scope.project);
    try t.expectEqualStrings("7", fx.cfg.settings[project].get("snap").?);
}

test "restore: accepted staged files and init files go back; the person's edits stay" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.w.arena.allocator();
    try fx.w.write("va/old.va", "module old; endmodule\n");
    const start = undo.mark(&fx.h);
    _ = try fx.go("file.stage", VA);
    _ = try fx.go("file.stage", stage(a, "va/old.va", "module new;"));
    _ = try fx.go("file.stage", stage(a, "va/mine.va", "module agent;"));
    var said: std.ArrayList(u8) = .empty;
    try @import("test_call.zig").acceptShown(&fx.h, a, &said);
    const grid = "{\"scope\":\"project\",\"text\":\"schemify.opt.grid = 10\\n\",\"label\":\"g\"}";
    _ = try fx.go("config.stage", grid);
    try t.expectEqual(@as(u32, 1), fx.h.config_writes);
    // The person edits one of the agent's files by hand.
    try fx.w.write("va/mine.va", "module person;\n");
    const out = try fx.restore(start);
    try t.expect(session.has(out, "init.lua: put back"));
    try t.expect(session.has(out, "va/old.va: put back"));
    try t.expect(session.has(out, "va/gain.va: removed"));
    try t.expect(session.has(out, "va/mine.va: kept (changed since"));
    try t.expectEqualStrings("schemify.opt.grid = 5\n", fx.w.read("proj/init.lua").?);
    try t.expectEqualStrings("module old; endmodule\n", fx.w.read("va/old.va").?);
    try t.expect(fx.w.read("va/gain.va") == null);
    try t.expectEqualStrings("module person;\n", fx.w.read("va/mine.va").?);
    try t.expectEqual(@as(u32, 2), fx.h.config_writes);
}

test "restore: an install is not undone, and the note names what reverses it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const start = undo.mark(&fx.h);
    const args = "{\"kind\":\"plugin\",\"name\":\"netlist-import\",\"version\":null}";
    try t.expect((try fx.go("store.install", args)) == .done);
    const out = try fx.restore(start);
    try t.expect(session.has(out, "store.install netlist-import: not undone; store.remove"));
}
