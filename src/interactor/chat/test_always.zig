//! Always in this chat (L9) over the real app: the pinned card's button grants what the card said,
//! in the conversation it was drawn in, to the person's click and nothing else; the ⋮ menu takes
//! it back. Never `web.fetch` run: granted, it would leave the machine (its words are tested in
//! `tools/consent.zig`). No agent program answers.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const Thread = @import("../agent/thread.zig").Thread;
const answers = @import("answers.zig");
const projects = @import("../../app/projects.zig");
const World = @import("test_staged.zig").World;

const LIST = "{\"group\":null,\"source\":null}";
const RULE = "ask tools.list\n";

/// Asks `tools.list` in the conversation `v`; its ask's id, with a frame drawn.
fn ask(w: *World, v: *Thread) !u32 {
    v.h.policy.user = RULE;
    const id = try w.asking(v, "tools.list", LIST);
    try w.frame();
    return id;
}

/// The argument of the Always button of ask `id` of `v`, as the card writes it.
fn mark(w: *World, v: *Thread, id: u32) ![]const u8 {
    const a = w.arena.allocator();
    const o = (try v.h.mayAlways(a, id)).?;
    return std.fmt.allocPrint(a, "{d}a{x:0>16}", .{ id, o.hash });
}

/// Whether the pane holds the button of `arg`.
fn button(w: *World, arg: []const u8) !bool {
    const form = "node core.agent.allow.{s} panel\n";
    return w.drawn(try std.fmt.allocPrint(w.arena.allocator(), form, .{arg}));
}

/// Whether the door of `v` asks about the call now (an ask made here is taken back).
fn asks(w: *World, v: *Thread) !bool {
    const r = try v.h.call(w.arena.allocator(), "tools.list", LIST);
    if (r != .ask) return false;
    v.h.dropAsk(r.ask.id);
    return true;
}

fn end(v: *Thread) void {
    v.busy = false;
}

test "Always: the card says what it grants; the click grants that and answers the ask" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    const id = try ask(&w, v);
    const arg = try mark(&w, v, id);
    try t.expect(try button(&w, arg));
    try t.expect(w.drawn("node core.agent.ask.scope prose\n"));
    try t.expect(w.drawn("~~~\\ntools.list\\n~~~")); // the words, whole, as text
    try w.click(.agent_allow, arg);
    try t.expectEqual(.ok, World.ask(v, id)[0]);
    try t.expectEqual(@as(usize, 1), v.h.grants.list().len);
    try t.expectEqualStrings("tools.list", v.h.grants.list()[0].words);
    try t.expect(!try asks(&w, v));
    try t.expect(!try button(&w, arg));
    // Again: the ask is gone, and so is the button.
    try w.click(.agent_allow, arg);
    try t.expectEqual(@as(usize, 1), v.h.grants.list().len);
    end(v);
}

test "Always is bound to what was drawn: no other hash, id, spelling or verb grants or answers" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const v = &w.chat().conv;
    const id = try ask(&w, v);
    const arg = try mark(&w, v, id);
    const hex = arg[std.mem.indexOfScalar(u8, arg, 'a').? + 1 ..];
    const bad = [_][]const u8{
        try std.fmt.allocPrint(a, "{d}a{x:0>16}", .{ id, try std.fmt.parseInt(u64, hex, 16) ^ 1 }),
        try std.fmt.allocPrint(a, "{d}a{s}", .{ id + 1, hex }),
        try std.fmt.allocPrint(a, "{d}a{s}", .{ id, hex[0..15] }),
        try std.fmt.allocPrint(a, "{d}a0{s}", .{ id, hex }),
        try std.fmt.allocPrint(a, "{d}a", .{id}),
        try std.fmt.allocPrint(a, "{d}aw", .{id}),
        try std.fmt.allocPrint(a, "{s}w", .{arg}),
        try std.fmt.allocPrint(a, "{d}wa{s}", .{ id, hex }),
        try std.fmt.allocPrint(a, "+{s}", .{arg}),
        try std.fmt.allocPrint(a, "0{s}", .{arg}),
        try std.fmt.allocPrint(a, "{d}a+{s}", .{ id, hex[1..] }),
        try std.fmt.allocPrint(a, "{d}a{s}_{s}", .{ id, hex[0..7], hex[7..15] }),
        try std.ascii.allocUpperString(a, arg),
        "a",
        "a0123456789abcdef",
        "",
    };
    for (bad) |x| {
        if (std.mem.eql(u8, x, arg)) continue;
        try w.click(.agent_allow, x); // not drawn
        _ = try answers.always(w.ed(), v, x); // and not taken without that guard
        try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
        try t.expectEqual(.running, World.ask(v, id)[0]);
    }
    // Deny's forms of it answer nothing, and Allow has no `w`.
    try w.click(.agent_deny, arg);
    try w.click(.agent_approve, arg);
    try w.click(.agent_draft, "words");
    try w.click(.agent_allow, try std.fmt.allocPrint(a, "{d}w", .{id}));
    try t.expectEqual(.running, World.ask(v, id)[0]);
    try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
    try t.expectEqual(@as(usize, 0), v.queue.items.items.len);
    end(v);
}

test "each verb takes only its own forms, whatever button was drawn" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const a = w.arena.allocator();
    const v = &c.conv;
    // A grant to take back, and an ask that waits.
    const first = try ask(&w, v);
    try w.click(.agent_allow, try mark(&w, v, first));
    try t.expectEqual(@as(usize, 1), v.h.grants.list().len);
    v.h.policy.user = "ask commands.search\n";
    const id = try w.asking(v, "commands.search", "{\"query\":\"x\",\"limit\":null}");
    try w.frame();
    const arg = try mark(&w, v, id);
    try w.click(.agent_draft, "use the saved run");
    // Past the check of what was drawn: the verbs themselves.
    const g = try std.fmt.allocPrint(a, "g{d}", .{v.h.grants.list()[0].id});
    const words = try std.fmt.allocPrint(a, "{d}w", .{id});
    try answers.decide(c, w.ed(), arg, false); // Deny's: no Always
    try answers.decide(c, w.ed(), g, true); // Allow's: no taking back
    try answers.decide(c, w.ed(), words, true); // Allow's: no words
    try t.expectEqual(@as(usize, 1), v.h.grants.list().len);
    try t.expectEqual(.running, World.ask(v, id)[0]);
    try t.expectEqual(@as(usize, 0), v.queue.items.items.len);
    try t.expectEqualStrings("use the saved run", c.pane.draft.items);
    end(v);
}

test "the hash names the ask: the same words asked again are another button" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    const one = try ask(&w, v);
    const two = try w.asking(v, "tools.list", LIST);
    const a = w.arena.allocator();
    const x = (try v.h.mayAlways(a, one)).?;
    const y = (try v.h.mayAlways(a, two)).?;
    try t.expectEqualStrings(x.words, y.words);
    try t.expect(x.hash != y.hash);
    try t.expect(!try v.h.always(a, two, x.hash));
    try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
    end(v);
}

test "Always is judged again at the click: the ask may not be granted any more, nothing is" {
    for ([_]enum { org, denied, mode }{ .org, .denied, .mode }) |how| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        const v = &w.chat().conv;
        const id = try ask(&w, v);
        const arg = try mark(&w, v, id);
        try t.expect(try button(&w, arg));
        switch (how) {
            .org => v.h.policy.org = "agent " ++ RULE,
            .denied => v.h.policy.user = "deny tools.list\n",
            .mode => v.h.policy.user = "",
        }
        try w.click(.agent_allow, arg); // the button that was drawn
        try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
        try t.expectEqual(.running, World.ask(v, id)[0]); // it answers nothing
        try t.expect(!try button(&w, arg)); // and the card is drawn again, without it
        try t.expect(std.mem.indexOf(u8, w.ed().status(), "look at it again") != null);
        end(v);
    }
}

test "an old Always button grants nothing to a later ask of the same words" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    const one = try ask(&w, v);
    const old = try mark(&w, v, one);
    try v.cancel(); // Stop: that ask is over
    const two = try w.asking(v, "tools.list", LIST);
    try t.expect(two != one);
    // The worst case: the door still holds the old ask, which no call of the turn waits for.
    try t.expectEqual(@as(usize, 2), v.h.asks.items.len);
    try w.click(.agent_allow, old); // in the frame before the new card is drawn
    _ = try answers.always(w.ed(), v, old);
    try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
    try t.expectEqual(.running, World.ask(v, two)[0]);
    end(v);
}

test "the menu lists each Always and takes it back: the next call asks again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    try t.expect(!w.drawn("core.agent.deny.g"));
    const id = try ask(&w, v);
    try w.click(.agent_allow, try mark(&w, v, id));
    end(v);
    try w.frame();
    const g = v.h.grants.list()[0].id;
    const a = w.arena.allocator();
    const arg = try std.fmt.allocPrint(a, "g{d}", .{g});
    try t.expect(w.drawn(try std.fmt.allocPrint(a, "node core.agent.deny.{s} item\n" ++
        "  parent agent.more\n", .{arg})));
    try t.expect(w.drawn("label \"Always allowed: tools.list (take it back)\""));
    for ([_][]const u8{ "g", "g0", "g99", "gx", "g-1", "g 1", "1g", "g1w" }) |bad| {
        try w.click(.agent_deny, bad);
        try t.expect(!try answers.revoke(w.chat(), w.ed(), bad));
    }
    try w.click(.agent_allow, arg); // not a yes to anything
    try t.expectEqual(@as(usize, 1), v.h.grants.list().len);
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const node = try std.fmt.allocPrint(a, "core.agent.deny.{s}", .{arg});
    for ([_]editor.Caller{ .config, .stream, .{ .plugin = 1 }, .agent }) |who| {
        _ = try editor.dispatch.dispatch(w.ed(), &reqs, node, "", node, who);
    }
    _ = try editor.dispatch.dispatch(w.ed(), &reqs, node, "", "toolbar.x", .user);
    try w.frame();
    try t.expectEqual(@as(usize, 1), v.h.grants.list().len);
    try w.click(.agent_deny, arg);
    try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
    try t.expect(try asks(&w, v));
    try t.expect(!w.drawn("core.agent.deny.g"));
    try w.click(.agent_deny, arg); // a stale row
    try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
}

test "another project takes every Always with it (the app's own switch)" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const v = &c.conv;
    const id = try ask(&w, v);
    try w.click(.agent_allow, try mark(&w, v, id));
    end(v);
    // Another project of the person's, opened from the recent list.
    try w.tmp.dir.createDirPath(t.io, "other");
    const a = w.arena.allocator();
    for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
        const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
        const to = try std.fs.path.join(a, &.{ "other", name });
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = to, .data = bytes });
    }
    const e = w.ed();
    const file = try std.fs.path.join(a, &.{ w.root, "other", "amp.shcomp" });
    e.saves.pending.switch_to = try e.gpa.dupe(u8, file);
    try projects.pump(w.app.ed.?);
    try t.expect(e.saves.pending.switch_to == null);
    try t.expect(std.mem.endsWith(u8, e.session.root, "other"));
    try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
}

test "Dangerously Allow answers asks and grants none of them; a grant ends with the conversation" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const v = &c.conv;
    try w.allow();
    _ = try ask(&w, v);
    try w.frame();
    try t.expectEqual(@as(usize, 0), v.h.waiting());
    try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
    end(v);
    try w.click(.agent_mode, "agent");
    _ = try v.rows.push(t.allocator, .user, .ok, "hello", ""); // kept in the history
    try w.frame();
    const Way = struct { editor.Cmd, []const u8 };
    const ways = [_]Way{
        .{ .agent_new, "" }, .{ .agent_send, "/clear" }, .{ .agent_history, "0" },
        .{ .agent_new, "" }, // what the project switch and the sign-out call follows
    };
    for (ways, 0..) |x, k| {
        const id = try ask(&w, v);
        try w.click(.agent_allow, try mark(&w, v, id));
        try t.expectEqual(@as(usize, 1), v.h.grants.list().len);
        end(v);
        try w.frame();
        if (k == ways.len - 1) try c.dropStaged() else try w.click(x[0], x[1]);
        try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
        try t.expect(try asks(&w, v));
    }
}

test "a denial wins over an Always: the organisation's, the project's rule, Ask mode" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const v = &c.conv;
    const a = w.arena.allocator();
    const id = try ask(&w, v);
    try w.click(.agent_allow, try mark(&w, v, id));
    end(v);
    try t.expect(!try asks(&w, v));
    v.h.policy.user = "deny tools.list\n";
    try t.expect((try v.h.call(a, "tools.list", LIST)) == .err);
    v.h.policy.user = RULE;
    v.h.policy.org = "agent deny tools.list\n";
    try t.expect((try v.h.call(a, "tools.list", LIST)) == .err);
    v.h.policy.org = "agent " ++ RULE; // the organisation wants a person asked, every time
    try t.expect(try asks(&w, v));
    v.h.policy.org = "";
    try t.expect(!try asks(&w, v));
    // Ask mode: what is not a read is refused, a granted run too.
    v.h.policy.user = "ask sim.run\n";
    const bench = "{\"bench\":\"tb.shbench\"}";
    const run = (try v.h.call(a, "sim.run", bench)).ask.id;
    const o = (try v.h.mayAlways(a, run)).?;
    try t.expectEqualStrings("sim.run", o.words);
    try t.expect(try v.h.always(a, run, o.hash));
    v.h.dropAsk(run);
    try w.click(.agent_mode, "ask");
    try t.expect(v.h.ports.ask_mode);
    const r = try v.h.call(a, "sim.run", bench);
    try t.expect(r == .err and std.mem.indexOf(u8, r.err, "Ask mode") != null);
}

test "an ask that takes no Always has no such button" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    v.h.policy.user = "ask file.stage\n";
    const args = "{\"path\":\"gen.py\",\"text\":\"1\",\"label\":\"x\"}";
    _ = try w.asking(v, "file.stage", args);
    try w.frame();
    try t.expect(w.drawn("node core.agent.ask.buttons panel\n"));
    try t.expect(!w.drawn("core.agent.ask.always") and !w.drawn("core.agent.ask.scope"));
    end(v);
}
