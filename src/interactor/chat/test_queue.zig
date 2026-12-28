//! The chat's queue and picks over the real app (L1, L2): what the person sends while a turn runs
//! waits as chips they edit, hurry and drop; the model and effort go with the chat's file. No agent
//! program answers.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const editor = @import("../commands/editor.zig");
const Thread = @import("../agent/thread.zig").Thread;

const World = @import("test_staged.zig").World;

/// The click `cmd.arg`, with the turn kept running.
fn click(w: *World, cmd: editor.Cmd, arg: []const u8) !void {
    const v = &w.chat().conv;
    v.busy = true;
    try w.click(cmd, arg);
    try t.expect(v.busy);
}

test "L1: what is sent while a turn runs waits; a chip edits, hurries or drops it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const q = &c.conv.queue;
    for ([_][]const u8{ "one", "two", "three", "four" }) |x| try click(&w, .agent_send, x);
    try t.expectEqual(@as(usize, 4), q.items.items.len);
    try t.expect(!q.items.items[2].now);
    try click(&w, .agent_drop, "q1");
    // Hurried, it goes into the turn that runs.
    try click(&w, .agent_edit, "n2");
    try t.expectEqual(@as(usize, 2), q.items.items.len);
    try t.expectEqualStrings("two", c.conv.rows.textOf(0));
    try c.pane.setDraft(t.allocator, "draft");
    try click(&w, .agent_edit, "q4");
    try t.expectEqualStrings("four\ndraft", c.pane.draft.items);
    // Ctrl+Enter sends the draft into it too, as the Send button does.
    try click(&w, .agent_send, "\x01");
    try t.expectEqualStrings("four\ndraft", c.conv.rows.textOf(1));
    try t.expectEqualStrings("", c.pane.draft.items);
    // Words that name no message that waits change nothing.
    for ([_][]const u8{ "", "q", "q9", "n9", "x2", "q4", "-1" }) |x| {
        try click(&w, .agent_edit, x);
        try click(&w, .agent_drop, x);
    }
    try t.expectEqual(@as(usize, 1), q.items.items.len);
    try click(&w, .agent_send, "five");
    try click(&w, .agent_edit, "unqueue");
    try t.expectEqual(@as(usize, 1), q.items.items.len);
    // A full queue leaves the words in the field.
    while (!q.full()) try click(&w, .agent_send, "more");
    try c.pane.setDraft(t.allocator, "kept");
    try click(&w, .agent_send, "");
    try t.expectEqualStrings("kept", c.pane.draft.items);
    // Stop gives every one of them back.
    try t.expect(try w.ed().chat.pushClick(t.allocator, .agent_cancel, ""));
    try w.frame();
    try t.expect(std.mem.startsWith(u8, c.pane.draft.items, "three\n\nmore\n\nmore"));
    try t.expect(std.mem.endsWith(u8, c.pane.draft.items, "\nkept"));
}

test "a message and its answer get the times the log counts from, one that waited too" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    const gpa = t.allocator;
    const starts = struct {
        fn f(x: *Thread, i: u32) i64 {
            return x.rows.rows.items(.start_ms)[i];
        }
    }.f;
    // An answer of before this session keeps saying nothing.
    _ = try v.rows.push(gpa, .user, .ok, "old", "");
    _ = try v.rows.push(gpa, .text, .ok, "Old.", "");
    v.rows.rows.items(.start_ms)[0] = 7; // as a file of before the answers had times has it
    w.chat().pane.past = 2;
    try w.frame();
    try t.expect(starts(v, 0) == 7 and starts(v, 1) == 0);
    v.busy = true;
    _ = try v.rows.push(gpa, .user, .ok, "one", "");
    _ = try v.rows.push(gpa, .step, .ok, "check", "args: {}");
    try w.frame();
    const one = starts(v, 2);
    try t.expect(one > 7 and starts(v, 0) == 7 and starts(v, 1) == 0);
    // The queue's message begins a turn with no idle frame between: the answer before has a time.
    _ = try v.rows.push(gpa, .text, .ok, "One.", "");
    _ = try v.rows.push(gpa, .user, .ok, "two", "");
    _ = try v.rows.push(gpa, .text, .ok, "Two.", "");
    try w.frame();
    try t.expect(starts(v, 4) >= one and starts(v, 5) > 0 and starts(v, 6) == 0);
    try t.expectEqual(one, starts(v, 2));
    const before = v.rows.epoch;
    v.busy = false;
    try w.frame();
    try t.expect(starts(v, 6) > 0 and v.rows.epoch > before); // it is kept in the file too
    const after = v.rows.epoch;
    try w.frame();
    try t.expectEqual(after, v.rows.epoch);
}

test "L2: the program, the model and the effort go with the chat's file, and the session" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const v = &c.conv;
    _ = try v.rows.push(t.allocator, .user, .ok, "size the tail", "");
    try v.line("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"8c9b-1\"}");
    c.pane.pick("big");
    try w.click(.agent_model, "e3");
    const ms = c.file_ms;
    try w.click(.agent_new, "");
    try t.expectEqual(0, v.id.items.len);
    try w.click(.agent_model, "0");
    try c.listPast();
    try c.openPast(w.ed(), 0);
    try t.expectEqual(ms, c.file_ms);
    try t.expectEqualStrings("big", v.cfg.model);
    try t.expectEqual(3, v.cfg.effort);
    try t.expectEqualStrings("size the tail", v.rows.textOf(0));
    // The program goes on with its own conversation: no recap.
    try t.expectEqualStrings("8c9b-1", v.id.items);
    try t.expectEqual(0, v.prelude.items.len);
}
