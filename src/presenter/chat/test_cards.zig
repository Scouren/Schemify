//! The live call, the ask card, the document's card, the failed call, the notes and find, as
//! records. Each record set must parse as UI records.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const harness = @import("../../entity/harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const ui = @import("../../entity/ui/ui.zig");
const view = @import("chat.zig");
const find = @import("find.zig");
const calls = @import("calls.zig");
const icons = @import("icons.zig");

const Transcript = harness.transcript.Transcript;
const gpa = t.allocator;

/// One conversation's pane, and its records.
const Fx = struct {
    r: Transcript = .{},
    pane: chat.Pane = .{},
    tasks: harness.tasks.Tasks = .{},
    text: []u8 = &.{},

    fn deinit(f: *Fx) void {
        gpa.free(f.text);
        f.r.deinit(gpa);
        f.pane.deinit(gpa);
        f.tasks.deinit(gpa);
    }

    /// The records of `in` over this conversation; they parse.
    fn draw(f: *Fx, given: view.Inputs) !void {
        var in = given;
        in.pane = &f.pane;
        in.rows = &f.r;
        in.tasks = &f.tasks;
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try view.records(&out.writer, in);
        gpa.free(f.text);
        f.text = try out.toOwnedSlice();
        var strings: ui.Strings = .{};
        defer strings.deinit(gpa);
        var c: [1]ui.Contribution = .{.{}};
        defer c[0].deinit(gpa);
        var rej: [1]std.ArrayList(ui.Reject) = .{.empty};
        defer rej[0].deinit(gpa);
        try ui.records.parseLiveParts(gpa, &strings, &.{f.text}, &c, &rej);
        try t.expectEqual(@as(usize, 0), rej[0].items.len);
    }

    fn has(f: *const Fx, part: []const u8) bool {
        return std.mem.indexOf(u8, f.text, part) != null;
    }

    fn step(f: *Fx, tool: []const u8, state: harness.transcript.State, result: []const u8) !u32 {
        var buf: [256]u8 = undefined;
        const form = "args: {{\"bench\":\"tb\"}}\n\nresult: {s}";
        const detail = try std.fmt.bufPrint(&buf, form, .{result});
        return (try f.r.push(gpa, .step, state, tool, detail)).?;
    }
};

const IN: view.Inputs = .{ .pane = undefined, .gate = .open, .busy = true };

test "a running job says how far it is and has a Stop; its numbers are values of its nodes" {
    var f: Fx = .{};
    defer f.deinit();
    const i = try f.step("sim.run", .running, "{\"task\":\"t1\"}");
    const task = (try f.tasks.start(gpa, "sim.run")).?;
    f.r.rows.items(.task)[i] = task;
    f.r.rows.items(.start_ms)[i] = 1000;
    f.pane.toggle(i);
    var in = IN;
    in.now_ms = 43_000;
    try f.draw(in);
    try t.expect(f.has("\nset agent.r0.metric label \"running\"\n"));
    f.tasks.find(task).?.say("12/27 jobs · 1 failed");
    try f.draw(in);
    const one = try gpa.dupe(u8, f.text);
    defer gpa.free(one);
    try t.expect(f.has("\nset agent.r0.metric label \"12/27 jobs · 1 failed\"\n"));
    try t.expect(f.has("\nset agent.r0.time label \"42 s\"\n"));
    try t.expect(f.has("\nset agent.r0.detail.far label \"[##########----"));
    try t.expect(f.has("node agent.stop.t1 button\n") and f.has("command \"agent.drop.t1\""));
    f.tasks.find(task).?.say("13/27 jobs · 1 failed");
    try f.draw(in);
    var a = std.mem.splitScalar(u8, one, '\n');
    var b = std.mem.splitScalar(u8, f.text, '\n');
    while (a.next()) |x| {
        const y = b.next().?;
        if (!std.mem.startsWith(u8, x, "set ")) try t.expectEqualStrings(x, y);
    }
    // It settles into what it found: no Stop, its verdict in colour.
    try f.r.patch(gpa, i, .ok, null, null);
    try f.r.setShow(gpa, i, "tb\n1 fail · 2 pass\n| a |");
    try f.draw(in);
    try t.expect(!f.has("agent.stop.t1") and !f.has("detail.far"));
    try t.expect(f.has("node agent.r0.sum label\n  parent agent.r0\n  style chat-step-bad\n"));
    try f.r.setShow(gpa, i, "tb\n3 pass · 3/3 jobs\n");
    try f.draw(in);
    try t.expect(f.has("node agent.r0.sum label\n  parent agent.r0\n  style chat-step-ok\n"));
    // No text of a job makes a bar or a node of its own.
    const bads = [_][]const u8{ "x/y", "9/3 jobs", "1/0", "/", "\" node core.agent.allow.1 x" };
    for (bads) |bad| {
        f.tasks.find(task).?.say(bad);
        try f.r.patch(gpa, i, .running, null, null);
        try f.draw(in);
        try t.expect(!f.has("[#") and !f.has("[-") and !f.has("\nnode core.agent.allow.1"));
    }
}

test "the ask that waits is pinned over the composer, with all it would run" {
    var f: Fx = .{};
    defer f.deinit();
    const ask = (try f.r.push(gpa, .ask, .running, "run python.run?", "")).?;
    f.r.rows.items(.ask)[ask] = 7;
    const long: [5000]u8 = @splat('z');
    const args = "{\"code\":\"" ++ long ++ "THE_END\"}";
    var in = IN;
    in.ask = .{ .id = 7, .why = "run it?", .tool = "python.run", .args = args, .waiting = 3 };
    try f.draw(in);
    const card = std.mem.indexOf(u8, f.text, "node core.agent.ask panel\n  parent agent.dock").?;
    try t.expect(card < std.mem.indexOf(u8, f.text, "node agent.box panel").?);
    try t.expect(f.has("THE_END")); // nothing of it is cut
    // No node or look of the card is one a plugin or a theme reaches.
    var it = std.mem.splitScalar(u8, f.text[card..], '\n');
    var listed: usize = 0;
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "node ")) {
        if (std.mem.startsWith(u8, l, "node agent.")) break; // the next card
        try t.expect(std.mem.startsWith(u8, l, "node core.agent."));
        listed += 1;
    };
    try t.expect(listed > 12);
    try t.expect(f.has("node core.agent.ask.box scroll") and f.has("label \"1 of 3\""));
    const once = [_][2][]const u8{
        .{ "allow.7", "Yes, allow this time" },       .{ "deny.7", "Deny" },
        .{ "deny.7w", "Deny, and say what I typed" },
    };
    try answersAre(&f, &once);
    try t.expect(!f.has("lways allow")); // only this once
    in.ask.?.always = .{ .words = "python.run in\ngen/", .hash = 0xab };
    try f.draw(in);
    try answersAre(&f, &.{
        once[0],
        .{ "allow.7a00000000000000ab", "Yes, always allow in this chat" },
        once[1],
        once[2],
    });
    // The whole of what that grants is in its own row.
    try t.expect(f.has("node core.agent.ask.always panel\n  parent core.agent.allow.7a0000"));
    try t.expect(f.has("node core.agent.ask.scope prose\n  parent core.agent.ask.always\n"));
    try t.expect(f.has("every call of\\n~~~\\npython.run in\\ngen/\\n~~~\""));
    try t.expect(!f.has("node agent.r0")); // the question is asked once
    // Nothing a tool or the model says makes a node, a command or a fence's end of the card.
    const bad = "x\nnode core.agent.allow.9 button\n  command \"core.agent.allow.9\"\n~~~\n";
    in.ask = .{ .id = 7, .why = bad, .tool = bad, .args = bad ++ "\"" };
    try f.draw(in);
    try t.expect(!f.has("\nnode core.agent.allow.9"));
    try t.expect(!f.has("\n  command \"core.agent.allow.9"));
    try t.expect(f.has("· ~~~"));
    in.ask = null;
    try f.r.patch(gpa, ask, .failed, null, null);
    try f.draw(in);
    try t.expect(!f.has("core.agent.ask") and f.has("label \"Denied: run python.run?\""));
    try t.expect(!f.has("core.agent.allow.7"));
}

/// The card's answers are `list` (a node's name and what it says), in order: each one node of its
/// name, in the one box a key looks in, of one look.
fn answersAre(f: *const Fx, list: []const [2][]const u8) !void {
    var last: usize = 0;
    for (list, 1..) |x, k| {
        var buf: [256]u8 = undefined;
        const node = try std.fmt.bufPrint(&buf, "node core.agent.{s} ", .{x[0]});
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, f.text, node));
        const form = "node core.agent.{s} panel\n  parent core.agent.ask.buttons\n  " ++
            "style core.chat-ask-{s}\n";
        const style = if (x[0].len > 20) "scope" else "row"; // only Always is taller: its scope
        const head = try std.fmt.bufPrint(&buf, form, .{ x[0], style });
        const at = std.mem.indexOf(u8, f.text, head) orelse return error.NoAnswer;
        try t.expect(at > last);
        last = at;
        const part = f.text[at..];
        const cmd = try std.fmt.bufPrint(&buf, "  command \"core.agent.{s}\"\n", .{x[0]});
        try t.expect(std.mem.indexOf(u8, part, cmd).? < 400);
        try t.expect(f.has(try std.fmt.bufPrint(&buf, "  label \"{s}\"\n", .{x[1]})));
        // The two a key answers say which, and no other does.
        const cap = "node core.agent.ask.o{d}.key label\n  parent core.agent.{s}\n";
        const keyed = f.has(try std.fmt.bufPrint(&buf, cap, .{ k, x[0] }));
        const plain = std.mem.eql(u8, x[0], "allow.7") or std.mem.eql(u8, x[0], "deny.7");
        try t.expectEqual(plain, keyed);
    }
    // Nothing else of the card has a command; the other is the mode picker's choice.
    try t.expectEqual(list.len + 1, std.mem.count(u8, f.text, "\n  command \"core.agent."));
}

test "a document's card lists what changes; a line shows it while the card is open" {
    var f: Fx = .{};
    defer f.deinit();
    try f.pane.addCard(gpa, .{
        .doc = .{ 0, 1 },
        .stage = 3,
        .after = 0,
        .ops = 4,
        .path = @constCast("amp.shcomp"),
        .label = @constCast("size (agent)"),
        .lines = @constCast("0 ~ M1  w 1u -> 2u\n2 + M7\n5 - R1 \"x\"\n"),
        .more = 9,
    });
    try f.draw(IN);
    try t.expect(f.has("node agent.c0.o0 button\n  parent agent.c0.lines\n  style chat-diff\n" ++
        "  label \"~ M1  w 1u -> 2u\""));
    try t.expect(f.has("command \"agent.toggle.o0_0\"") and f.has("command \"agent.toggle.o0_5\""));
    try t.expect(f.has("style chat-diff-add\n  label \"+ M7\""));
    try t.expect(f.has("style chat-diff-del\n  label \"- R1 \\\"x\\\"\""));
    try t.expect(f.has("label \"and 9 more: Review shows them\""));
    f.pane.cards.items[0].state = .accepted;
    try f.draw(IN);
    try t.expect(f.has("node agent.c0.o0 label\n") and !f.has("agent.toggle.o0_0"));
    // A stack: the newest label, how many, one decision for all; its steps when asked for.
    var stack = f.pane.cards.items[0];
    stack.state = .open;
    stack.stages = @constCast(&[_]u16{ 3, 4, 9 });
    stack.stage = 9;
    stack.hash = 0xabc;
    stack.after = 0;
    stack.steps = @constCast("S3 one\n0 ~ M1  w 1u -> 2u\nS4 two\n0 ~ M1  w 2u -> 3u\nS9 three\n");
    try f.pane.addCard(gpa, stack);
    f.pane.dropCard(gpa, 0);
    try f.draw(IN);
    try t.expect(f.has("label \"size\""));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, f.text, "label \"3 edits\"")); // and the bar
    try t.expect(f.has("label \"1 file with changes\"")); // the bar counts as the card does
    try t.expect(f.has("node core.agent.approve.s0_1_0000000000000abc_3 button\n"));
    try t.expect(f.has("node core.agent.deny.s0_1_0000000000000abc_3 button\n"));
    try t.expect(f.has("command \"edit.show_staged.d0_1_9\"")); // base to top
    try t.expect(f.has("command \"agent.toggle.x0\"") and !f.has("label \"two\""));
    f.pane.cards.items[0].wide = true;
    try f.draw(IN);
    try t.expect(f.has("label \"two\"") and f.has("label \"~ M1  w 2u -> 3u\""));
    try t.expect(f.has("command \"edit.show_staged.d0_1_4\""));
    // Alone, only the oldest is accepted and only the newest rejected.
    try t.expect(f.has("node core.agent.approve.s0_1_0000000000000abc_1 button\n"));
    try t.expect(f.has("node core.agent.deny.s0_1_0000000000000abc_1 button\n"));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, f.text, "\nnode core.agent.approve.s"));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, f.text, "\nnode core.agent.deny.s"));
    f.pane.cards.items[0].state = .accepted;
    try f.draw(IN);
    try t.expect(!f.has("core.agent.approve.s") and f.has("label \"Undo the last\""));
}

test "a failed call says what kind of error it was; Retry is for reads and runs only" {
    var f: Fx = .{};
    defer f.deinit();
    const Case = struct { []const u8, bool };
    const cases = [_]Case{
        .{ "check", true },           .{ "sim.run", true },        .{ "waves.op", true },
        .{ "netlist.stage", false },  .{ "file.stage", false },    .{ "sim.optimize", false },
        .{ "store.install", false },  .{ "python.run", false },    .{ "commands.run", false },
        .{ "layout.pex", false },     .{ "a.plugin_tool", false }, .{ "settings.set", false },
        .{ "subagent.spawn", false }, .{ "tools.call", false },
    };
    for (cases) |c| {
        const i = try f.step(c[0], .failed, "no bench \"x\"\nmore");
        try f.r.setShow(gpa, i, "tb\nnot found\n");
        try f.draw(IN);
        var buf: [96]u8 = undefined;
        const retry = try std.fmt.bufPrint(&buf, "command \"agent.pick.r{d}\"", .{i});
        const name = calls.retryable(&f.r, i);
        try t.expectEqual(c[1], f.has(retry));
        try t.expectEqual(c[1], name != null);
        if (name) |n| try t.expectEqualStrings(c[0], n);
    }
    try t.expect(f.has("label \"not found\"") and f.has("label \"no bench \\\"x\\\"\""));
    // A row of other text, a call that did not fail: none.
    const ok = try f.step("check", .ok, "x");
    try t.expect(calls.retryable(&f.r, ok) == null);
}

test "a folded run of reads shows why its first failed" {
    var f: Fx = .{};
    defer f.deinit();
    _ = try f.step("doc.read", .ok, "x");
    _ = try f.step("doc.read", .failed, "doc.read: no file");
    try f.draw(IN);
    try t.expect(f.has("node agent.f0.why label\n") and f.has("label \"doc.read: no file\""));
    try t.expectEqual(@as(?u32, 0), calls.foldOf(&f.r, 1));
    f.pane.toggle(chat.pane.FOLD);
    try f.draw(IN);
    try t.expect(!f.has("agent.f0.why") and f.has("node agent.r1.why label\n"));
    _ = try f.step("sim.run", .ok, "x");
    _ = try f.step("doc.read", .ok, "x");
    try t.expect(calls.foldOf(&f.r, 2) == null and calls.foldOf(&f.r, 3) == null);
}

test "a note is red when something failed, whatever its words are; a long one reads as an answer" {
    var f: Fx = .{};
    defer f.deinit();
    const Note = struct { harness.transcript.State, []const u8, []const u8 };
    for ([_]Note{
        .{ .ok, "Stopped.", "chat-note" },
        .{ .ok, "A plugin's tools reach the agent, no error", "chat-note" },
        .{ .ok, "What you can type\n- `/help`", "chat-text" },
        .{ .failed, "The agent could not finish: it was told to.", "chat-note-bad" },
    }) |x| {
        const i = (try f.r.push(gpa, .note, x[0], x[1], "")).?;
        try f.draw(IN);
        var buf: [96]u8 = undefined;
        const node = "node agent.r{d} prose\n  parent agent.log\n  style {s}\n";
        try t.expect(f.has(try std.fmt.bufPrint(&buf, node, .{ i, x[2] })));
    }
}

const LIST = "{\"group\":\"sim\"}";

test "an answered ask says what it was for, and opens to the whole call" {
    var f: Fx = .{};
    defer f.deinit();
    const Case = struct { []const u8, []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "\nBash\nnpm test \"a\"\nls", "Allowed", "Bash", "npm test \\\"a\\\"" },
        .{ view.AUTO ++ "\nBash\nls", "Allowed automatically", "Bash", "ls" },
        .{ view.KEPT ++ "\ntools.list\n" ++ LIST, "Allowed for this chat", "tools.list", "" },
    }) |x| {
        f.r.clear();
        _ = try f.r.push(gpa, .ask, .ok, "Claude Code wants to use its tool Bash.", x[0]);
        f.pane.opens = .empty;
        try f.draw(IN);
        var buf: [96]u8 = undefined;
        for ([_][2][]const u8{ .{ "verb", x[1] }, .{ "tool", x[2] }, .{ "name", x[3] } }) |y| {
            const node = "node agent.r0.{s} label\n  parent agent.r0\n  style chat-step-{s}\n";
            const style = if (std.mem.eql(u8, y[0], "name")) "name" else "verb";
            try t.expect(f.has(try std.fmt.bufPrint(&buf, node, .{ y[0], style })));
            try t.expect(f.has(try std.fmt.bufPrint(&buf, "  label \"{s}\"\n", .{y[1]})));
        }
        try t.expect(!f.has("agent.r0.whole") and f.has("command \"agent.toggle.0\""));
        f.pane.toggle(0);
        try f.draw(IN);
        try t.expect(f.has("node agent.r0.whole prose\n  parent agent.r0.detail\n"));
    }
    try t.expect(f.has("\\\"group\\\": \\\"sim\\\""));
}

test "a thought has a line when the gap before its call is known and long; silence is counted" {
    var f: Fx = .{};
    defer f.deinit();
    const u = (try f.r.push(gpa, .user, .ok, "size it", "")).?;
    f.r.rows.items(.start_ms)[u] = 1_000;
    const Row = struct { []const u8, i64, i64 };
    for ([_]Row{
        .{ "sim.run", 13_400, 14_000 }, .{ "check", 15_000, 16_000 }, .{ "sim.run", 99_000, 0 },
    }) |x| {
        const i = try f.step(x[0], .ok, "r");
        f.r.rows.items(.start_ms)[i] = x[1];
        f.r.rows.items(.end_ms)[i] = x[2];
    }
    var in = IN;
    try f.draw(in);
    try t.expect(f.has("node agent.t1 label\n") and f.has("label \"Thought for 12 s\""));
    try t.expect(!f.has("agent.t2 ") and f.has("label \"Thought for 1:23\""));
    try t.expect(f.has("label \"Thinking…\""));
    in.quiet_s = 9;
    try f.draw(in);
    try t.expect(f.has("\nset agent.working label \"Thinking… 9 s\"\n"));
    // The person's time at an ask is no thought.
    _ = try f.r.push(gpa, .ask, .ok, "allow?", "");
    const late = try f.step("sim.run", .ok, "r");
    f.r.rows.items(.start_ms)[late] = 900_000;
    try f.draw(in);
    try t.expect(!f.has("node agent.t5 "));
}

test "a plan written is no line: the find does not go to it" {
    var f: Fx = .{};
    defer f.deinit();
    _ = try f.step("todo.write", .ok, "x");
    _ = try f.step("todo.write", .failed, "x");
    try t.expectEqual(1, find.count(&f.r, "todo"));
    try t.expectEqual(find.Hit{ .row = 1, .nth = 0 }, find.at(&f.r, "todo", 0));
}

test "find: what holds the words, the bar, and the row the log goes to" {
    var f: Fx = .{};
    defer f.deinit();
    _ = try f.r.push(gpa, .user, .ok, "Size the TAIL source", "");
    const i = try f.step("netlist.stage", .ok, "x");
    try f.r.setShow(gpa, i, "ota.shcomp\ntail source\n");
    _ = try f.r.push(gpa, .text, .ok, "Done: the tail, and its Tail.", "");
    // Newest first: each of a message's, and a call's line once.
    const hits = [_]find.Hit{
        .{ .row = 2, .nth = 1 }, .{ .row = 2, .nth = 0 }, .{ .row = 1, .nth = 0 },
        .{ .row = 0, .nth = 0 },
    };
    try t.expectEqual(hits.len, find.count(&f.r, "tail"));
    for (hits, 0..) |x, k| try t.expectEqual(x, find.at(&f.r, "tail", @intCast(k)));
    try t.expectEqual(null, find.at(&f.r, "tail", hits.len));
    try t.expectEqual(1, find.count(&f.r, "netlist."));
    try t.expectEqual(0, find.count(&f.r, ""));
    try f.draw(IN);
    try t.expect(!f.has("agent.find.text") and f.has("command \"agent.toggle.find_on\""));
    var in = IN;
    in.look = .{ .words = "ta\"il", .at = 2, .all = 2, .node = "agent.r1", .nth = 1 };
    try f.draw(in);
    try t.expect(f.has("node agent.find.text text_input\n") and f.has("value \"ta\\\"il\""));
    try t.expect(f.has("label \"2 of 2\"") and f.has("style chat-find-bar\n  value \"1\"\n"));
    for ([_][3][]const u8{
        .{ "prev", "Previous (Enter)", icons.ICON_CARET_UP },
        .{ "next", "Next (Shift+Enter)", icons.ICON_CARET },
        .{ "close", "Close (Esc)", icons.ICON_BAD },
    }) |x| {
        var b: [256]u8 = undefined;
        const form = "node agent.find.{s} button\n  parent agent.find\n  style chat-icon-sm\n  " ++
            "label \"{s}\"\n  icon \"{s}\"\n  tooltip \"{s}\"\n";
        try t.expect(f.has(try std.fmt.bufPrint(&b, form, .{ x[0], x[1], x[2], x[1] })));
    }
    try t.expect(!f.has("chat-rule"));
    const log = std.mem.indexOf(u8, f.text, "node agent.log scroll\n").?;
    try t.expect(std.mem.startsWith(u8, f.text[log..], "node agent.log scroll\n" ++
        "  parent agent.pane\n  style chat-log\n  label \"0\"\n  value \"agent.r1\"\n"));
    in.look = .{ .words = "zz" };
    try f.draw(in);
    try t.expect(f.has("label \"none\""));
}

test "every button that is a picture says what it is" {
    var f: Fx = .{};
    defer f.deinit();
    for ([_]harness.transcript.Kind{ .user, .step, .text }) |k| {
        _ = try f.r.push(gpa, k, if (k == .step) .failed else .ok, "check", "args: {}");
    }
    _ = try f.r.push(gpa, .user, .ok, "more", "");
    _ = try f.r.push(gpa, .step, .ok, "todo.write", "args: {\"items\":[\"[ ] a\"]}");
    f.pane.queued = &.{.{ .id = 3, .text = "use M5", .now = false }};
    f.pane.back = 0;
    var in = IN;
    in.look = .{ .words = "x" };
    in.menu = &.{.{ .label = "lib/" }};
    in.ask = .{ .id = 7, .why = "run it?", .always = .{ .words = "x", .hash = 1 } };
    in.activity_drawer = .{};
    in.picking = true;
    in.past = &.{.{ .title = "Size", .when = "3h" }};
    in.chats_all = 1;
    try f.draw(in);
    var nodes = std.mem.splitSequence(u8, f.text, "\nnode ");
    var n: usize = 0;
    while (nodes.next()) |x| {
        const line = std.mem.sliceTo(x, '\n');
        const kind = line[(std.mem.indexOfScalar(u8, line, ' ') orelse continue) + 1 ..];
        const pressed = std.mem.eql(u8, kind, "button") or std.mem.eql(u8, kind, "dropdown");
        if (!pressed or std.mem.indexOf(u8, x, "\n  icon ") == null) continue;
        n += 1;
        const named = std.mem.indexOf(u8, x, "\n  label \"") != null and
            std.mem.indexOf(u8, x, "\n  label \"\"") == null;
        const says = std.mem.indexOf(u8, x, "\n  tooltip \"") != null or
            std.mem.startsWith(u8, line, "dialog."); // it has its words beside it
        if (named and says) continue;
        std.debug.print("no name or tooltip: {s}\n", .{x});
        return error.NoName;
    }
    try t.expect(n > 15);
}

test "the keys' rows: Shift+Tab's never is Dangerously Allow's" {
    var f: Fx = .{};
    defer f.deinit();
    for ([_]chat.pane.Mode{ .agent, .ask }) |m| for ([_]chat.pane.Allow{ .off, .asking, .on }) |x| {
        f.pane.mode = m;
        f.pane.allow = x;
        try f.draw(IN);
        const at = std.mem.indexOf(u8, f.text, "node agent.more.mode item\n").?;
        const from = std.mem.indexOfPos(u8, f.text, at, "command ").?;
        const line = std.mem.sliceTo(f.text[from..], '\n');
        const to = if (m == .ask) "agent.mode.agent" else "agent.mode.ask";
        var buf: [48]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "command \"{s}\"", .{to});
        try t.expectEqualStrings(want, line);
    };
}
