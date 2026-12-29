//! What the person does with chats besides talking in one, over the real app: names, deleting,
//! drafts that stay, what a click has to say, and what the agent program was allowed. No agent
//! program answers.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const agents = @import("../../entity/agent/agents.zig");
const asks = @import("../commands/asks.zig");
const World = @import("test_staged.zig").World;

/// A chat of one message, `text`, kept in its file; its number.
fn made(w: *World, text: []const u8) !u64 {
    const c = w.chat();
    try w.click(.agent_new, "");
    _ = try c.conv.rows.push(t.allocator, .user, .ok, text, "");
    try w.frame();
    try t.expect(c.file_ms > 0);
    return c.file_ms;
}

fn arg(w: *World, comptime what: []const u8, ms: u64) ![]const u8 {
    return std.fmt.allocPrint(w.arena.allocator(), what ++ "{d}", .{ms});
}

test "a chat is renamed in the drawer, the shown one and another, and keeps its name" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const one = try made(&w, "/nonsense");
    const two = try made(&w, "size the tail");
    for ([_]u64{ one, two }) |ms| {
        try w.click(.agent_history, try arg(&w, "name", ms));
        try t.expect(w.ed().dialogs.open == .chats);
        try t.expect(w.drawn("node dialog.chats.name text_input"));
        try w.click(.agent_history, if (ms == one)
            "named The \"tail\""
        else
            "named   Bias point\nand more");
        try t.expect(!w.drawn("node dialog.chats.name"));
    }
    try t.expectEqualStrings("Bias point", c.past[0].title);
    try t.expectEqualStrings("The \"tail\"", c.past[1].title);
    try t.expect(w.drawn("style chat-thread-title\n  label \"Bias point\"\n"));
    // An empty name leaves the one it has, and a later message does too.
    try w.click(.agent_history, "name");
    try w.click(.agent_history, "named  ");
    _ = try c.conv.rows.push(t.allocator, .user, .ok, "more", "");
    try w.frame();
    try c.openPast(w.ed(), 1);
    try t.expectEqualStrings("The \"tail\"", c.name.items);
    try c.listPast();
    try t.expectEqualStrings("Bias point", c.past[0].title);
}

test "the chat used last is on top, with the time of what was last said in it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const one = try made(&w, "one");
    const two = try made(&w, "two");
    try c.listPast();
    try t.expectEqual(two, c.past[0].ms);
    try c.openPast(w.ed(), 1);
    // The words of a row look like its times: they are not.
    const more = (try c.conv.rows.push(t.allocator, .user, .ok, "x,\"t\":[9,9]", "")).?;
    c.conv.rows.rows.items(.start_ms)[more] = @intCast(two + 60_000);
    try w.frame();
    try c.listPast();
    try t.expectEqual(one, c.past[0].ms);
    try t.expectEqual(two + 60_000, c.past[0].used);
}

test "a chat is deleted once the person says yes, and the shown one leaves a new chat" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const one = try made(&w, "one");
    const two = try made(&w, "two");
    try w.click(.agent_history, "drop");
    try t.expect(w.ed().dialogs.open == .ask);
    try t.expectEqualStrings("Delete the chat \"two\"?", w.ed().dialogs.open.ask.title);
    w.ed().closeDialog(); // Cancel
    try w.frame();
    try t.expectEqual(2, c.past.len);
    // While its agent works it stays, and the pane says why.
    c.conv.busy = true;
    try w.click(.agent_history, "drop");
    try t.expect(w.ed().dialogs.open != .ask and w.drawn("node agent.notice prose"));
    c.conv.busy = false;
    for ([_]u64{ two, one }) |ms| {
        try w.click(.agent_history, try arg(&w, "drop", ms));
        try t.expect(try asks.answer(w.ed(), true));
        try w.frame();
    }
    try t.expectEqual(0, c.past.len);
    try t.expect(c.file_ms == 0 and c.conv.rows.len() == 0);
    try w.click(.agent_history, "drop7"); // no such chat
    try t.expect(w.ed().dialogs.open != .ask);
}

test "a draft stays with its chat, over a restart too, and what waited in the queue with it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    _ = try made(&w, "one");
    try w.click(.agent_draft, "for one");
    try w.click(.agent_new, "");
    try t.expectEqualStrings("", c.pane.draft.items);
    try w.click(.agent_draft, "for a new one");
    try c.openPast(w.ed(), 0);
    try t.expectEqualStrings("for one", c.pane.draft.items);
    // The window closes while the agent works and a message waits.
    c.conv.busy = true;
    try c.conv.queue.add(t.allocator, "queued", false);
    c.destroy();
    const sc = w.app.ed.?;
    sc.chat = try .create(t.allocator, &w.ctx, &sc.ed, .{ .root = w.root });
    const again = w.chat();
    try t.expectEqualStrings("for a new one", again.pane.draft.items);
    try again.openPast(w.ed(), 0);
    try t.expectEqualStrings("queued\nfor one", again.pane.draft.items);
    const n = again.conv.rows.len();
    try t.expectEqualStrings("Stopped.", again.conv.rows.textOf(n - 1));
    // Sent, the new chat's words are a chat of their own.
    try w.click(.agent_new, "");
    try w.click(.agent_draft, "");
    _ = try made(&w, "for a new one");
    try w.click(.agent_new, "");
    try t.expectEqualStrings("", again.pane.draft.items);
}

test "what a click has to say is in the pane until the next, and the status bar keeps its own" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    try w.ed().say("3 object(s) copied");
    _ = try made(&w, "one");
    c.conv.busy = true;
    try w.click(.agent_new, "");
    try t.expect(w.drawn("node agent.notice prose\n  parent agent.dock\n"));
    try t.expectEqualStrings("3 object(s) copied", w.ed().status());
    c.conv.busy = false; // the turn ends: that is no reason any more
    try w.frame();
    try t.expect(!w.drawn("agent.notice"));
    // A link of an answer opens a page of the web and nothing else.
    try w.click(.agent_pick, "url?file:///tmp/x.desktop");
    try t.expectEqual(0, w.ed().out.urls.items.len);
    try w.click(.agent_pick, "url?https://example.com");
    try t.expectEqualStrings("https://example.com", w.ed().out.urls.items[0]);
    // A copy goes to the clipboard through the window: no program is asked for.
    try w.click(.agent_copy, "0");
    try t.expectEqualStrings("one", w.ed().out.clipboard.items);
}

test "a message edited in the queue keeps its place; given up, the next one is the last" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    c.conv.busy = true;
    for ([_][]const u8{ "one", "two", "three" }) |x| try w.click(.agent_send, x);
    try w.click(.agent_edit, "q2");
    try w.click(.agent_draft, "two, edited");
    try w.click(.agent_send, "");
    const q = &c.conv.queue;
    for ([_][]const u8{ "one", "two, edited", "three" }, q.items.items) |x, i| {
        try t.expectEqualStrings(x, i.text);
    }
    try w.click(.agent_edit, "q1");
    try w.click(.agent_draft, "");
    try w.click(.agent_send, "four");
    try t.expectEqualStrings("four", q.items.items[2].text);
    c.conv.busy = false;
}

test "a model that takes no effort is started with none, and the pick stays for one that does" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const models = [_]agents.Model{
        .{ .id = "big", .name = "Big", .thinks = true }, .{ .id = "small", .name = "Small" },
    };
    c.conv.models = &models;
    defer c.conv.models = &.{};
    try w.click(.agent_model, "1");
    try w.click(.agent_model, "e3");
    try t.expectEqual(3, c.conv.cfg.effort);
    try w.click(.agent_model, "2");
    try t.expectEqual(0, c.conv.cfg.effort);
    try w.click(.agent_model, "1");
    try t.expectEqual(3, c.conv.cfg.effort);
}

test "what the agent program was always allowed is in the menu, and taken back there" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    try t.expect(!w.drawn("core.agent.deny.gp"));
    try v.grants.appendSlice(t.allocator, "Bash(npm *)\nRead");
    try w.click(.agent_copy, "9");
    try t.expect(w.drawn("label \"Always allowed: Bash(npm *), Read (take it back)\""));
    v.started = 7;
    try w.click(.agent_deny, "gp");
    try t.expectEqual(0, v.grants.items.len);
    try t.expectEqual(0, v.started); // the program begins anew, and asks again
    try t.expect(!w.drawn("core.agent.deny.gp"));
}
