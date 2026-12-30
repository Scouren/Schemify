//! The conversation with a program that opens it before it takes words, over a real process
//! (`tests/fixtures/agent/opencode`): what is sent waits for the opening; a lost conversation is
//! begun again with a recap; the program's own asks; a plan; stopping; no login.
// tidy: allow-file(allocation-in-loop, missing-reserve) tests: small inputs

const std = @import("std");
const t = std.testing;
const platform = @import("../platform/platform.zig");
const harness = @import("../harness/harness.zig");
const Thread = @import("thread.zig").Thread;
const message = @import("message.zig");

const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    root: []const u8,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    h: harness.Harness,
    c: Thread,

    fn init(w: *World) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        try w.tmp.dir.createDirPath(t.io, "bin");
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const search = t.environ.getPosix("PATH").?;
        const python = platform.process.onPath(t.io, &buf, "python3", search);
        try w.tmp.dir.symLink(t.io, python, "bin/python3", .{});
        const fake = "tests/fixtures/agent/opencode";
        const at = try std.Io.Dir.cwd().realPathFileAlloc(t.io, fake, a);
        try w.tmp.dir.symLink(t.io, at, "bin/opencode", .{});
        w.env = .init(t.allocator);
        try w.env.put("PATH", try std.fs.path.join(a, &.{ w.root, "bin" }));
        try w.env.put("FAKE_SEEN", try std.fs.path.join(a, &.{ w.root, "seen" }));
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        w.h = .init(t.allocator, .{ .root = w.root, .ctx = &w.ctx }, .{});
        w.c = .init(&w.ctx, &w.h, .{ .which = .opencode, .exe = "/x/schemify", .root = w.root });
    }

    fn deinit(w: *World) void {
        w.c.deinit();
        w.h.deinit();
        w.env.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    /// Frames until the turn ended, or (`asks`) until the program asks.
    fn run(w: *World, until: enum { end, ask }) !void {
        for (0..4000) |_| {
            try w.c.tick();
            if (until == .end and !w.c.busy) return;
            if (until == .ask and w.c.asks.items.len > 0) return;
            try t.io.sleep(.fromMilliseconds(2), .awake);
        }
        return error.Timeout;
    }

    fn seen(w: *World) ![]const u8 {
        return w.tmp.dir.readFileAlloc(t.io, "seen", w.arena.allocator(), .limited(1 << 20));
    }

    fn last(w: *World) []const u8 {
        return w.c.rows.textOf(w.c.rows.len() - 1);
    }
};

test "words wait for the opening; the first carries the instructions; the picked model is set" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.c.cfg.model = "two";
    try w.c.send("hello");
    try t.expect(w.c.waits);
    try w.run(.end);
    try t.expectEqualStrings("ses_1", w.c.id.items);
    try t.expectEqual(2, w.c.models.len);
    try t.expect(std.mem.startsWith(u8, try w.seen(), "Schemify is the person's"));
    try w.c.send("more");
    try w.run(.end);
    try t.expect(std.mem.endsWith(u8, try w.seen(), "====\nmore\n====\n"));
}

test "the program's own command goes to it as it is typed, and what else there was to say after" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.c.lent = &.{ .{ .name = "pdf" }, .{ .name = "help" } };
    try w.c.prelude.appendSlice(t.allocator, "[Accepted: m1]\n");
    w.h.ports.ask_mode = true;
    try w.c.send("/pdf the bias page");
    try w.run(.end);
    try t.expectEqualStrings("/pdf the bias page\n====\n", try w.seen());
    try w.c.send("and /pdf again");
    try w.run(.end);
    const all = try w.seen();
    try t.expect(std.mem.indexOf(u8, all, "[Accepted: m1]\nand /pdf again") != null);
    // Some send files away: none in a private project.
    w.c.driver = .init(.claude);
    w.c.cfg.which = .claude;
    w.h.policy.private = true;
    w.c.commands = &.{.{ .name = "ultrareview" }};
    try t.expect(try message.isTheirs(&w.c, "/ultrareview"));
    try t.expect(!try message.isTheirs(&w.c, "/help"));
    try t.expect(!try message.isTheirs(&w.c, "say /ultrareview"));
}

test "a conversation the program lost is begun again with a recap, once" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    _ = try w.c.rows.push(t.allocator, .user, .ok, "size the tail", "");
    _ = try w.c.rows.push(t.allocator, .text, .ok, "It is 2u.", "");
    try t.expect(try w.c.resumeWith("ses_gone"));
    try w.c.send("and now?");
    try w.run(.end);
    const seen = try w.seen();
    try t.expect(std.mem.indexOf(u8, seen, "Assistant: It is 2u.") != null);
    try t.expect(std.mem.endsWith(u8, seen, "and now?\n====\n"));
    try t.expectEqual(1, std.mem.count(u8, seen, "===="));
    try t.expectEqualStrings("ses_1", w.c.id.items);
}

test "its own write asks the person; a design file is refused, and so is all in Ask mode" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    for ([_]bool{ true, false }) |yes| {
        try w.c.send("write");
        try w.run(.ask);
        try t.expectEqualStrings("Edit", w.c.asks.items[0].q.tool);
        try w.c.answer(w.c.asks.items[0].n, if (yes) .yes else .no);
        try w.run(.end);
        try t.expectEqualStrings(if (yes) "once" else "reject", w.last());
    }
    try w.c.send("design");
    try w.run(.end);
    try t.expectEqualStrings("reject", w.last());
    try t.expectEqual(0, w.c.asks.items.len);
    w.h.ports.ask_mode = true;
    try w.c.send("write");
    try w.run(.end);
    try t.expectEqualStrings("reject", w.last());
}

test "a plan is one row that changes; Stop ends the turn; what waited goes back" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.c.send("plan it");
    try w.run(.end);
    try t.expectEqual(2, w.c.rows.len());
    try t.expectEqualStrings("{\"items\":[\"[x] size\"]}", w.c.rows.argsOf(1));
    try w.c.send("wait");
    try w.c.steer("later"); // this program takes no words in a turn
    try t.expectEqual(1, w.c.queue.items.items.len);
    while (w.c.waits) try w.c.tick();
    try w.c.cancel();
    try w.run(.end);
    try t.expectEqualStrings("Stopped.", w.last());
    const back = w.c.takeReturned().?;
    defer t.allocator.free(back);
    try t.expectEqualStrings("later", back);
}

test "no login gives the words back; a private project, or one's own files, keep a program shut" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.env.put("FAKE_SIGNED_OUT", "1");
    try w.c.send("hello");
    try w.run(.end);
    try t.expectEqual(.login, w.c.lack);
    try t.expectEqual(0, w.c.rows.len());
    const back = w.c.takeReturned().?;
    defer t.allocator.free(back);
    try t.expectEqualStrings("hello", back);
    // The file `mcp --setup` writes runs nothing but Schemify; another is the project's.
    const ours = @import("../../entity/agent/agents.zig").SETUP[3];
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = ours[0], .data = ours[1] });
    w.c.end();
    w.c.lack = .none;
    try w.c.send("hello");
    try w.run(.end);
    try t.expectEqual(.login, w.c.lack);
    t.allocator.free(w.c.takeReturned().?);
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "opencode.json", .data = "{}" });
    w.c.end();
    w.c.lack = .none;
    try w.c.send("hello");
    try t.expect(std.mem.indexOf(u8, w.last(), "Trust the project") != null);
    try t.expect(w.c.cli == null);
    w.c.cfg.trusted = true;
    w.c.h.policy.all_private = true; // the option `privacy_mode`
    w.c.cfg.which = .codex;
    try w.c.send("hello");
    try t.expect(std.mem.indexOf(u8, w.last(), "private") != null);
}
