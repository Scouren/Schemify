//! The pane's records from hand-built rows: every kind, the cards, the lock card, the off
//! pane, the model picker. Each record set must parse as UI records (the editor composes it).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const harness = @import("../../entity/harness/harness.zig");
const agents = @import("../../entity/agent/agents.zig");
const chat = @import("../../entity/chat/port.zig");
const ui = @import("../../entity/ui/ui.zig");
const view = @import("chat.zig");
const rows = @import("rows.zig");
const icons = @import("icons.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");

fn render(in: view.Inputs) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    errdefer out.deinit();
    try view.records(&out.writer, in);
    return out.toOwnedSlice();
}

/// The records parse with no rejected line.
fn parses(text: []const u8) !void {
    var strings: ui.Strings = .{};
    defer strings.deinit(t.allocator);
    var c: [1]ui.Contribution = .{.{}};
    defer c[0].deinit(t.allocator);
    var rej: [1]std.ArrayList(ui.Reject) = .{.empty};
    defer rej[0].deinit(t.allocator);
    try ui.records.parseLiveParts(t.allocator, &strings, &.{text}, &c, &rej);
    if (rej[0].items.len > 0) std.debug.print("rejected: {any}\n", .{rej[0].items[0]});
    try t.expectEqual(@as(usize, 0), rej[0].items.len);
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "every row kind, a staged card and an ask card" {
    const gpa = t.allocator;
    var r: harness.transcript.Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .user, .ok, "size the tail current source for 10 uA please now", "");
    _ = try r.push(gpa, .text, .ok, "Let me read.", "");
    _ = try r.push(gpa, .step, .ok, "doc.read", "args: {}\n\nresult: {}");
    _ = try r.push(gpa, .step, .failed, "netlist.stage", "args: {}");
    const ask = (try r.push(gpa, .ask, .running, "netlist.stage edits top.shcomp: allow?", "")).?;
    r.rows.items(.ask)[ask] = 7;
    _ = try r.push(gpa, .note, .ok, "Stopped.", "");
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    pane.toggle(2);
    try pane.addCard(gpa, .{
        .doc = .{ 0, 1 },
        .stage = 3,
        .after = 4,
        .ops = 2,
        .path = @constCast("top.shcomp"),
        .label = @constCast("tail (agent)"),
    });
    const asks: view.Ask = .{ .id = 7, .why = r.textOf(ask) };
    var in: view.Inputs = .{ .pane = &pane, .gate = .open, .rows = &r, .busy = true };
    in.ask = asks;
    const text = try render(in);
    defer gpa.free(text);
    try parses(text);
    // The bubble holds the words and nothing else; what is done with them is under it.
    try t.expect(has(text, "node agent.r0 panel\n  parent agent.log\n  style chat-said\n"));
    try t.expect(has(text, "node agent.r0.box panel\n  parent agent.r0.row\n  style chat-user\n" ++
        "node agent.r0.said prose\n  parent agent.r0.box\n"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, text, "  parent agent.r0.box\n"));
    try t.expect(has(text, "node agent.copy.0 button\n  parent agent.r0.acts\n"));
    try t.expect(has(text, "node agent.edit.0 button\n  parent agent.r0.acts\n  " ++
        "style chat-icon-sm\n  label \"Undo to this point\"\n"));
    try t.expect(has(text, "node agent.s2 panel"));
    try t.expect(has(text, "node agent.r3 panel\n  parent agent.s3\n  style chat-step\n"));
    try t.expect(has(text, "label \"failed\""));
    // An open call ends its list. Row 2 is open: its tool, input and result; row 3 is not.
    try t.expect(has(text, "node agent.r2.detail panel"));
    try t.expect(has(text, "node agent.r2.detail.result prose"));
    try t.expect(!has(text, "node agent.r3.detail"));
    try t.expect(has(text, "label \"netlist.stage edits top.shcomp: allow?\""));
    try t.expect(has(text, "node core.agent.allow.7 panel"));
    try t.expect(has(text, "command \"core.agent.deny.7\""));
    try t.expect(has(text, "command \"core.agent.approve.s0_1_0000000000000000_0\""));
    try t.expect(has(text, "label \"1 file with changes\""));
    try t.expect(has(text, "command \"agent.cancel\""));
    // The card sits before row 5 (a note), after the steps; the ask is the pinned card's.
    try t.expect(
        std.mem.indexOf(u8, text, "agent.c0").? < std.mem.indexOf(u8, text, "node agent.r5").?,
    );
    try t.expect(!has(text, "node agent.r4"));
    try t.expect(!has(text, "core.agent.restore")); // only in the confirm
}

test "settled cards, answered asks, Restore, models" {
    const gpa = t.allocator;
    var r: harness.transcript.Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .user, .ok, "hi", "");
    _ = try r.push(gpa, .ask, .ok, "allow?", "");
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    try pane.addCard(gpa, .{
        .doc = .{ 0, 1 },
        .stage = 3,
        .after = 9,
        .ops = 1,
        .path = @constCast("a.shcomp"),
        .label = @constCast("x (agent)"),
    });
    pane.cards.items[0].state = .accepted;
    pane.pick("big");
    const models = [_]agents.Model{
        .{ .id = "default", .name = "Default", .note = "" },
        .{ .id = "big", .name = "Big one", .note = "slow" },
    };
    r.rows.items(.start_ms)[0] = 1_000;
    pane.back = 0;
    pane.back_has = true;
    const text = try render(.{
        .pane = &pane,
        .gate = .open,
        .rows = &r,
        .now_ms = 1_000 + 5 * 60_000,
        .models = &models,
        .programs = &.{.{
            .name = "One",
            .here = true,
            .used = true,
            .site = "https://one.example",
            .models = &models,
        }},
    });
    defer gpa.free(text);
    try parses(text);
    try t.expect(has(text, "node agent.r0.back panel\n  parent agent.r0\n"));
    try t.expect(has(text, "node core.agent.restore.0 button"));
    try t.expect(has(text, "node core.agent.restore.b0 button"));
    try t.expect(has(text, "set agent.r0.time label \"5m\"\n"));
    try t.expect(has(text, "label \"Allowed: allow?\""));
    try t.expect(has(text, "label \"Accepted\"") and has(text, "command \"edit.undo\""));
    try t.expect(has(text, "label \"Big one\"\n  accel \"\"\n  tooltip"));
    try t.expect(has(text, "node agent.program.a0 menu\n  parent agent.model\n"));
    try t.expect(has(text, "node agent.program.a0.m2 item\n  parent agent.program.a0\n"));
    try t.expect(has(text, "tooltip \"slow\"\n  command \"agent.model.p0m2\"\n  checked \"1\""));
    try t.expect(!has(text, "agent.program.a0.m1 ")); // the program's own choice is a row already
    try t.expect(!has(text, "agent.review")); // nothing open
}

test "a long message is cut with Show more, which shows the rest" {
    const gpa = t.allocator;
    var r: harness.transcript.Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .user, .ok, "1\n2\n3\n4\n5\n6\n7\n8\n9\nthe tenth", "");
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const in: view.Inputs = .{ .pane = &pane, .gate = .open, .rows = &r };
    const shut = try render(in);
    defer gpa.free(shut);
    try parses(shut);
    try t.expect(has(shut, "8\\n9\"\n") and has(shut, "label \"Show more\"\n"));
    try t.expect(has(shut, "command \"agent.toggle.0\""));
    pane.toggle(0);
    const open = try render(in);
    defer gpa.free(open);
    try t.expect(has(open, "9\\nthe tenth\"\n") and has(open, "label \"Show less\"\n"));
}

test "with no program the pane lists them, signed out it offers the sign-in; off says why" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const programs = [_]view.Program{
        .{ .name = "One", .here = true, .used = true, .site = "https://one.example" },
        .{ .name = "Two", .here = false, .used = false, .site = "https://two.example" },
    };
    var in: view.Inputs = .{ .pane = &pane, .gate = .{ .need = .program }, .programs = &programs };
    const none = try render(in);
    defer gpa.free(none);
    try parses(none);
    try t.expect(has(none, "label \"Use One\"\n  command \"agent.model.a0\""));
    try t.expect(has(none, "label \"Two: not installed\"") and has(none, "https://two.example"));
    try t.expect(!has(none, "agent.input") and !has(none, "node agent.log "));
    in.gate = .{ .need = .login };
    in.login_said = "One opened your browser";
    const out = try render(in);
    defer gpa.free(out);
    try parses(out);
    try t.expect(has(out, "label \"Sign in to One\"") and has(out, "One opened your browser"));
    try t.expect(has(out, "command \"agent.model.login\"") and !has(out, "Use One"));
    var other = programs;
    other[0].terminal = "one login";
    in.programs = &other;
    const shell = try render(in);
    defer gpa.free(shell);
    try t.expect(has(shell, "Run `one login` in a terminal") and has(shell, "I have signed in"));
    try t.expect(!has(shell, "API key"));
    other[0].key = .browser;
    const keyed = try render(in);
    defer gpa.free(keyed);
    try parses(keyed);
    try t.expect(has(keyed, "node core.agent.login.key button"));
    try t.expect(has(keyed, "command \"agent.model.key\""));
    const off = try render(.{ .pane = &pane, .gate = .off });
    defer gpa.free(off);
    try parses(off);
    try t.expect(has(off, "Your organisation") and !has(off, "agent.input"));
}

test "the head: two ways to the conversations, the title, then more, new and activity" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const text = try render(.{ .pane = &pane, .gate = .open });
    defer gpa.free(text);
    try parses(text);
    var last: usize = 0;
    for ([_][]const u8{
        "command \"agent.history.list\"",     "command \"agent.history.search\"",
        "node agent.title label\n",           "node agent.more dropdown\n",
        "node agent.more.find item\n",        "node agent.more.sep separator\n",
        "node agent.more.recall item\n",      "node agent.more.mode item\n",
        "node agent.move item\n",             "command \"agent.new\"",
        "command \"agent.history.activity\"",
    }) |x| {
        const at = std.mem.indexOf(u8, text, x) orelse return error.NoSuchNode;
        try t.expect(at > last);
        last = at;
    }
}

test "the activity drawer: counts, what runs has Cancel, four settled tasks before See all" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    var jobs: harness.tasks.Tasks = .{};
    defer jobs.deinit(gpa);
    for (0..6) |_| jobs.find((try jobs.start(gpa, "sim.run")).?).?.state = .done;
    jobs.find(2).?.state = .failed;
    _ = try jobs.start(gpa, "sim.sweep");
    var in: view.Inputs = .{ .pane = &pane, .gate = .open, .tasks = &jobs };
    in.activity_drawer = .{};
    const text = try render(in);
    defer gpa.free(text);
    try parses(text);
    const D = "dialog.chat_activity";
    try t.expect(has(text, "node " ++ D ++ ".jobs.count label\n  parent " ++ D ++
        ".jobs\n  style chat-badge\n  label \"7\"\n"));
    try t.expect(has(text, "node " ++ D ++ ".t7.stop button\n"));
    try t.expect(has(text, "command \"agent.drop.t7\""));
    try t.expect(!has(text, "agent.drop.t6")); // it is done
    try t.expect(has(text, "node " ++ D ++ ".t3 panel\n") and !has(text, D ++ ".t2 "));
    try t.expect(has(text, "command \"agent.history.all\""));
    in.activity_drawer = .{ .all = true };
    const all = try render(in);
    defer gpa.free(all);
    try t.expect(has(all, "node " ++ D ++ ".t1 panel\n") and !has(all, "agent.history.all"));
    in.activity_drawer = .{ .query = "failed" };
    const some = try render(in);
    defer gpa.free(some);
    try t.expect(has(some, "node " ++ D ++ ".t2 panel\n") and !has(some, D ++ ".t3 "));
}

test "the chat switcher: an overlay of the matching chats, newest first; shut, nothing of it" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const shut = try render(.{ .pane = &pane, .gate = .open, .chats_all = 9 });
    defer gpa.free(shut);
    try parses(shut);
    try t.expect(!has(shut, "dialog.chats"));
    try t.expect(has(shut, "node agent.past button"));
    try t.expect(has(shut, "command \"agent.history.list\""));
    const past = [_]view.Past{
        .{ .title = "Size the \"tail\"", .when = "3h", .n = 0, .ms = 17 },
        .{ .title = "Bias", .when = "2d", .n = 4 },
    };
    const text = try render(.{
        .pane = &pane,
        .gate = .open,
        .picking = true,
        .past = &past,
        .chats_all = 9,
        .seeking = true,
        .find = "a",
        .project = "ota",
        .open_past = 4,
        .busy = true,
    });
    defer gpa.free(text);
    try parses(text);
    try t.expect(has(text, "node dialog.chats.row.0 panel\n  parent dialog.chats.list\n" ++
        "  style chat-past-row\n  command \"agent.history.0\""));
    try t.expect(has(text, "node dialog.chats.row.0.when label\n" ++
        "  parent dialog.chats.row.0.line\n  style chat-past-when\n  label \"3h\"\n"));
    try t.expect(has(text, "label \"ota\"\n  icon"));
    try t.expect(has(text, "command \"agent.history.name17\"") and
        has(text, "command \"agent.history.drop17\""));
    // The open one is at work: dots, not how long ago it was.
    try t.expect(has(text, "node dialog.chats.row.1 panel\n  parent dialog.chats.list\n" ++
        "  style chat-past-on\n"));
    try t.expect(!has(text, "label \"2d\""));
    try t.expect(has(text, "node dialog.chats.search text_input\n"));
    try t.expect(has(text, "style chat-history-drawer"));
    try t.expect(has(text, "node dialog.chats.new button"));
    try t.expect(has(text, "command \"view.store.plugin\""));
    try t.expect(has(text, "command \"view.settings.AI\""));
    try t.expect(has(text, "agent.input")); // the conversation stays behind it
    const none = try render(.{ .pane = &pane, .gate = .open, .picking = true, .chats_all = 9 });
    defer gpa.free(none);
    try t.expect(has(none, "label \"No chat matches\""));
    try t.expect(!has(none, "dialog.chats.search")); // opened to browse
}

test "the thinking picker: the picked level, and off for a model that does not take one" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{ .effort = 3 };
    defer pane.deinit(gpa);
    const efforts = agents.of(.claude).efforts;
    const on = try render(.{ .pane = &pane, .gate = .open, .efforts = efforts });
    defer gpa.free(on);
    try parses(on);
    try t.expect(has(on, "label \"Model\"\n  accel \"High\"\n"));
    try t.expect(has(on, "node agent.effort menu\n  parent agent.model\n"));
    try t.expect(has(on, "node agent.effort.e5 item\n  parent agent.effort\n"));
    try t.expect(has(on, "command \"agent.model.e5\""));
    const off = try render(.{ .pane = &pane, .gate = .open, .thinks = false, .efforts = efforts });
    defer gpa.free(off);
    try t.expect(has(off, "label \"Model\"\n  accel \"\"\n"));
    try t.expect(has(off, "This model sets its own"));
}

test "a tool call says what it did to what, and opens to the whole input and result" {
    const gpa = t.allocator;
    var calls: harness.transcript.Transcript = .{};
    defer calls.deinit(gpa);
    const path = "args: {\"path\":\"a.shcomp\"}\n\nresult: ok\n\nresult: x";
    _ = try calls.push(gpa, .step, .ok, "doc.read", path);
    const direct = rows.called(&calls, 0);
    const find = toolcenter.table.find;
    try t.expectEqualStrings("a.shcomp", rows.target(find("doc.read"), direct.args));
    try t.expectEqualStrings("ok\n\nresult: x", direct.result.?); // the first cut
    const wrapped = "args: {\"name\":\"gmid.size\",\"args\":{\"device\":\"nmos\"}}";
    _ = try calls.push(gpa, .step, .running, "tools.call", wrapped);
    const deferred = rows.called(&calls, 1);
    try t.expectEqualStrings("gmid.size", deferred.tool);
    try t.expectEqualStrings("{\"device\":\"nmos\"}", deferred.args);
    try t.expect(deferred.result == null);
    for ([_][]const u8{ "", "args: ", "args: {", "args: {\"name\":\"", "result: x" }) |d| {
        const at = (try calls.push(gpa, .step, .ok, "tools.call", d)).?;
        const k = rows.called(&calls, at); // malformed: shown as it is
        try t.expectEqualStrings("tools.call", k.tool);
        _ = rows.target(find(k.tool), k.args);
    }
    var r: harness.transcript.Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .step, .ok, "sim.run", "args: {\"bench\":\"tb\",\"n\":[1,2],\"o\":{}}" ++
        "\n\nresult: a \"b\"\n~~~\nend");
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    pane.toggle(0);
    const text = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(text);
    try parses(text);
    try t.expect(has(text, "label \"Simulated\"") and has(text, "label \"tb\""));
    try t.expect(has(text, "{\\n  \\\"bench\\\": \\\"tb\\\",\\n  \\\"n\\\": [\\n    1,"));
    try t.expect(has(text, "\\n· ~~~\\nend\\n~~~\"")); // the result cannot end its own fence
}

test "a long run of calls is cut into lists, and a long input says what it left out" {
    const gpa = t.allocator;
    var r: harness.transcript.Transcript = .{};
    defer r.deinit(gpa);
    const big = "args: {\"x\":\"" ++ @as([9000]u8, @splat('y')) ++ "\"}";
    for (0..70) |i| _ = try r.push(gpa, .step, .ok, "sim.run", if (i == 40) big else "args: {}");
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    pane.toggle(40);
    const text = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(text);
    try parses(text);
    const lists = [_][2]u32{
        .{ 11, 0 }, .{ 12, 12 }, .{ 40, 36 }, .{ 41, 41 }, .{ 52, 41 }, .{ 53, 53 },
    };
    for (lists) |x| {
        var buf: [64]u8 = undefined;
        const want_fmt = "node agent.r{d} panel\n  parent agent.s{d}\n";
        const want = try std.fmt.bufPrint(&buf, want_fmt, .{ x[0], x[1] });
        try t.expect(has(text, want));
    }
    try t.expectEqual(@as(usize, 7), std.mem.count(u8, text, "style chat-steps\n")); // each once
    try t.expect(has(text, "… 4848 more bytes"));
}

test "what a running turn is doing, and one Send or Stop button" {
    const gpa = t.allocator;
    var r: harness.transcript.Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .user, .ok, "hi", "");
    try t.expectEqualStrings("Thinking…", rows.doing(&r));
    const s = (try r.push(gpa, .step, .running, "sim.run", "args: {}")).?;
    try t.expectEqualStrings("Running…", rows.doing(&r));
    _ = try r.push(gpa, .ask, .running, "allow?", "");
    try t.expectEqualStrings("Waiting for your answer", rows.doing(&r));
    try r.patch(gpa, s, .ok, null, null);
}

test "the composer's round buttons: send or queue, and stop while a turn runs, words or none" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const send = "node agent.send button\n  parent agent.bar\n  style ";
    const halt = "node agent.halt button\n  parent agent.bar\n  style chat-stopping\n" ++
        "  label \"Stop (Esc or Ctrl+D)\"\n";
    for ([_]struct { busy: bool, draft: []const u8, node: []const u8, runs: []const u8 }{
        .{ .busy = false, .draft = " \n", .node = send ++ "chat-send-off\n", .runs = "" },
        .{ .busy = false, .draft = "go", .node = send ++ "chat-send\n", .runs = "agent.send" },
        .{ .busy = true, .draft = "", .node = halt, .runs = "agent.cancel" },
        .{ .busy = true, .draft = "go", .node = send ++ "chat-send\n", .runs = "agent.send" },
    }) |k| {
        try pane.setDraft(gpa, k.draft);
        const text = try render(.{ .pane = &pane, .gate = .open, .busy = k.busy });
        defer gpa.free(text);
        try parses(text);
        const at = std.mem.indexOf(u8, text, k.node) orelse return error.NoButton;
        // The button is the pane's last node: its command, if any, is in what is left.
        const runs = std.mem.indexOfPos(u8, text, at, "command \"");
        try t.expectEqual(k.runs.len > 0, runs != null);
        if (runs) |x| try t.expect(std.mem.startsWith(u8, text[x + 9 ..], k.runs));
        try t.expectEqual(k.busy, has(text, halt));
        try t.expectEqual(!k.busy or k.draft.len > 0, has(text, send));
        // The nodes the keys press are rows of the menu, exactly while a turn runs.
        try t.expectEqual(k.busy, has(text, "node agent.stop item\n  parent agent.more\n"));
        try t.expectEqual(k.busy, has(text, "node agent.send.now item\n  parent agent.more\n"));
    }
}

test "the composer's bar: Add context, the model with its effort, then what the agent may do" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{ .mode = .plan };
    defer pane.deinit(gpa);
    const text = try render(.{ .pane = &pane, .gate = .open });
    defer gpa.free(text);
    try t.expect(has(text, "label \"Ask anything, @ to mention, / for actions\""));
    try t.expect(has(text, "node agent.add.files item\n  parent agent.add\n"));
    try t.expect(has(text, "command \"agent.edit.at\"") and
        has(text, "command \"agent.edit.slash\""));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, text, "  parent agent.add\n"));
    var last: usize = 0;
    for ([_][]const u8{
        "node agent.add dropdown",  "node agent.model dropdown", "node agent.bar.spacer",
        "node agent.mode dropdown", "node agent.send button",
    }) |x| {
        const at = std.mem.indexOf(u8, text, x) orelse return error.NoSuchNode;
        try t.expect(at > last);
        last = at;
    }
    try t.expect(has(text, "  style chat-pill\n  label \"Plan\""));
    try t.expect(has(text, "label \"Ask\"\n  accel \"Reads only\""));
}

test "the composer's menu: its rows, the highlighted one, its keys" {
    var pane: chat.Pane = .{};
    defer pane.deinit(t.allocator);
    const menu = [_]view.Choice{ .{ .label = "lib/", .note = "folder" }, .{ .label = "a \"b.va" } };
    const text = try render(.{ .pane = &pane, .gate = .open, .menu = &menu, .menu_at = 1 });
    defer t.allocator.free(text);
    try parses(text);
    try t.expect(has(text, "node agent.menu.m0 item\n  parent agent.menu\n  style chat-menu-row"));
    try t.expect(has(text, "node agent.menu.m1 item\n  parent agent.menu\n  style chat-menu-on"));
    try t.expect(has(text, "command \"agent.pick.m1\""));
    try t.expect(has(text, "node agent.menu.close item\n  parent agent.more\n"));
    try t.expect(has(text, "command \"agent.pick.close\""));
    const shut = try render(.{ .pane = &pane, .gate = .open });
    defer t.allocator.free(shut);
    try t.expect(!has(shut, "agent.menu"));
}

test "what else runs is one line of the log, and a click lists it" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    var r: Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .user, .ok, "size it", "");
    _ = try r.push(gpa, .text, .ok, "Waiting for them.", "");
    var jobs: harness.tasks.Tasks = .{};
    defer jobs.deinit(gpa);
    const Case = struct { usize, bool, []const u8 };
    for ([_]Case{
        .{ 0, false, "" },
        .{ 1, false, "1 task running" },
        .{ 3, false, "3 tasks running" },
        .{ 2, true, "" }, // a running turn's tasks are lines of it
    }) |c| {
        for (jobs.rows.items) |*k| k.state = .done;
        for (0..c[0]) |_| _ = try jobs.start(gpa, "sim.run");
        var in: view.Inputs = .{ .pane = &pane, .gate = .open, .rows = &r, .tasks = &jobs };
        in.busy = c[1];
        const text = try render(in);
        defer gpa.free(text);
        try parses(text);
        const node = "node agent.running button\n  parent agent.log\n";
        try t.expectEqual(c[2].len > 0, has(text, node));
        if (c[2].len == 0) continue;
        var buf: [96]u8 = undefined;
        try t.expect(has(text, try std.fmt.bufPrint(&buf, "label \"{s}\"\n", .{c[2]})));
        try t.expect(has(text, "command \"agent.history.activity\""));
        const at = std.mem.indexOf(u8, text, node).?;
        // Under the answer and over its foot.
        const next = "node agent.r1.bar panel\n";
        try t.expect(at > std.mem.indexOf(u8, text, "node agent.r1 prose").?);
        try t.expect(at < std.mem.indexOf(u8, text, next).?);
    }
    // An empty conversation has no log to say it in.
    var in: view.Inputs = .{ .pane = &pane, .gate = .open };
    for (jobs.rows.items) |*k| k.state = .done;
    _ = try jobs.start(gpa, "sim.run");
    in.tasks = &jobs;
    const empty = try render(in);
    defer gpa.free(empty);
    try parses(empty);
    try t.expect(has(empty, "node agent.running button\n  parent agent.foot\n"));
}

const Transcript = harness.transcript.Transcript;

fn step(tool: []const u8, state: harness.transcript.State, detail: []const u8) !Transcript {
    var r: Transcript = .{};
    errdefer r.deinit(t.allocator);
    _ = try r.push(t.allocator, .step, state, tool, detail);
    return r;
}

fn file(id: u32, rest: u64, body: []const u8) chat.pane.Card {
    return .{
        .after = 0,
        .ops = 0,
        .path = @constCast("gen/\"x\".py"),
        .label = @constCast("gen (agent)"),
        .file = .{
            .id = id,
            .hash = 0xabc,
            .base = 0,
            .added = 2,
            .removed = 1,
            .rest = rest,
            .body = @constCast(body),
        },
    };
}

const X3 = "\"[x] a\",\"[x] a\",\"[x] a\",";
const CHOICE = "node core.agent.allow.dangerous item\n";

test "a document's card has Review; a file's says the change, its path, and binds the click to it" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    try pane.addCard(gpa, .{
        .doc = .{ 0, 1 },
        .stage = 3,
        .after = 0,
        .ops = 1,
        .path = @constCast("a.shcomp"),
        .label = @constCast("size M1 (agent)"),
    });
    try pane.addCard(gpa, file(7, 0, "- old\n+ ~~~\n+ new \"q\"\n"));
    try pane.addCard(gpa, file(8, 900, "+ a\n"));
    const text = try render(.{ .pane = &pane, .gate = .open });
    defer gpa.free(text);
    try parses(text);
    try t.expect(has(text, "command \"edit.show_staged.d0_1_3\""));
    try t.expect(has(text, "label \"size M1\""));
    try t.expect(has(text, "label \"gen/\\\"x\\\".py\""));
    try t.expect(has(text, "label \"+2\"") and has(text, "label \"-1\""));
    try t.expect(has(text, "~~~diff\\n- old\\n+ ~~~\\n+ new \\\"q\\\"\\n~~~\""));
    const yes = "core.agent.approve.f7_0000000000000abc";
    try t.expect(has(text, "node " ++ yes ++ " button\n"));
    try t.expect(has(text, "command \"" ++ yes ++ "\""));
    try t.expect(has(text, "node core.agent.deny.f7_0000000000000abc button\n"));
    try t.expect(has(text, "900 more bytes are not shown here"));
    try t.expect(has(text, "command \"agent.toggle.f8\""));
    try t.expect(has(text, "label \"3 files with changes\""));
    // A turn that staged only files has the bar; a settled card keeps what it showed.
    pane.cards.items[0].state = .rejected;
    pane.cards.items[1].state = .auto;
    const later = try render(.{ .pane = &pane, .gate = .open });
    defer gpa.free(later);
    try t.expect(has(later, "label \"1 file with changes\""));
    try t.expect(has(later, "node core.agent.accept_all button"));
    try t.expect(has(later, "new \\\"q\\\"") and has(later, "label \"accepted automatically\""));
    try t.expect(!has(later, "approve.f7") and has(later, "approve.f8"));
}

test "the bar over the composer: the files that change, a click on one shows it, all at once" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    try pane.addCard(gpa, .{
        .doc = .{ 0, 1 },
        .stages = @constCast(&[_]u16{ 3, 4 }),
        .stage = 4,
        .after = 0,
        .ops = 1,
        .path = @constCast("ota/amp.shcomp"),
        .label = @constCast("size M1 (agent)"),
    });
    for (7..14) |id| try pane.addCard(gpa, file(@intCast(id), 0, "+ a\n"));
    const in: view.Inputs = .{ .pane = &pane, .gate = .open };
    const text = try render(in);
    defer gpa.free(text);
    try parses(text);
    // Its own box of the column, the list over the line that counts it.
    const box = std.mem.indexOf(u8, text, "node agent.review panel\n  parent agent.over\n  " ++
        "style chat-changes\n").?;
    const part = text[box..];
    try t.expect(has(part, "node agent.review.f0 panel\n  parent agent.review\n  " ++
        "style chat-changes-row\n  tooltip \"ota/amp.shcomp\"\n  " ++
        "command \"edit.show_staged.d0_1_4\"\n"));
    try t.expect(has(part, "label \"2 edits\"") and has(part, "label \"amp.shcomp\""));
    try t.expect(has(part, "style chat-changes-dir\n  label \"ota\"\n"));
    try t.expect(has(part, "command \"agent.toggle.f7\"") and has(part, "label \"+2\""));
    try t.expect(has(part, "node agent.review.f5 ") and !has(part, "node agent.review.f6 "));
    try t.expect(has(part, "label \"and 2 more\"") and has(part, "label \"8 files with changes\""));
    const no = "node core.agent.reject_all button\n  parent agent.review.head\n  " ++
        "style core.chat-quiet\n";
    const yes = "node core.agent.accept_all button\n  parent agent.review.head\n  " ++
        "style core.chat-primary\n";
    try t.expect(std.mem.indexOf(u8, part, no).? < std.mem.indexOf(u8, part, yes).?);
    // A row of the list consents to nothing.
    var rows_of = std.mem.splitSequence(u8, part[0..std.mem.indexOf(u8, part, no).?], "command \"");
    _ = rows_of.next();
    while (rows_of.next()) |cmd| try t.expect(!std.mem.startsWith(u8, cmd, "core."));
    pane.shut.insert(.changes);
    const shut = try render(in);
    defer gpa.free(shut);
    try t.expect(!has(shut, "agent.review.f0") and has(shut, "label \"8 files with changes\""));
    try t.expect(has(shut, no) and has(shut, yes));
    try t.expect(has(shut, "command \"agent.toggle.changes\""));
}

test "what stands over the composer, in order, and what gives way in a low pane" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{ .allow = .on };
    defer pane.deinit(gpa);
    try pane.addCard(gpa, file(1, 0, "+ a\n"));
    pane.queued = &.{.{ .id = 3, .text = "use M5", .now = false }};
    var in: view.Inputs = .{ .pane = &pane, .gate = .open, .busy = true };
    const lists = [_][]const u8{
        "agent.danger panel\n  parent agent.over", "agent.review panel\n  parent agent.over",
        "agent.queue panel\n  parent agent.over",
    };
    const box = "agent.box panel\n  parent agent.dock";
    // The lists scroll; under an ask only their heads are there, and it is the ask that does.
    const over = "agent.over scroll\n  parent agent.dock";
    try inOrder(in, &.{ over, lists[0], lists[1], lists[2], box });
    in.ask = .{ .id = 7, .why = "run it?" };
    const ask = "core.agent.ask panel\n  parent agent.dock";
    const text = "core.agent.ask.box scroll\n  parent core.agent.ask";
    const answers = "core.agent.ask.buttons panel\n  parent core.agent.ask";
    const heads = "agent.over panel\n  parent agent.dock";
    try inOrder(in, &.{ heads, lists[0], lists[1], lists[2], ask, text, answers, box });
    const both = try render(in);
    defer gpa.free(both);
    try t.expect(!has(both, "agent.queue.q3") and !has(both, "agent.review.f0"));
    try t.expect(has(both, "command \"agent.edit.n3\"")); // Alt+Enter still sends it
    pane.peek.insert(.queue); // a click on its head
    const peeked = try render(in);
    defer gpa.free(peeked);
    try t.expect(has(peeked, "agent.queue.q3") and !has(peeked, "agent.review.f0"));
    // In a low pane the ask is alone, and so is the menu the person types into.
    in.wide = true;
    try inOrder(in, &.{ ask, text, answers, box });
    in.ask = null;
    in.menu = &.{.{ .label = "lib/" }};
    try inOrder(in, &.{ "agent.menu scroll\n  parent agent.dock", box });
    const menu = try render(in);
    defer gpa.free(menu);
    try t.expect(!has(menu, "agent.over") and !has(menu, "chat-menu-long"));
    const many: [view_rows + 1]view.Choice = @splat(.{ .label = "a" });
    in.menu = &many;
    in.menu_more = 5;
    const long = try render(in);
    defer gpa.free(long);
    try t.expect(has(long, "style chat-menu-long") and has(long, "label \"5 more: "));
}

/// Rows of the menu seen at once (`composer.zig`).
const view_rows = 10;

fn inOrder(in: view.Inputs, nodes: []const []const u8) !void {
    const text = try render(in);
    defer t.allocator.free(text);
    try parses(text);
    var last: usize = 0;
    for (nodes) |x| {
        var buf: [96]u8 = undefined;
        const node = try std.fmt.bufPrint(&buf, "node {s}\n", .{x});
        const at = std.mem.indexOf(u8, text, node) orelse {
            std.debug.print("no {s}", .{node});
            return error.NoNode;
        };
        try t.expect(at > last);
        last = at;
    }
}

test "Dangerously Allow: a choice in the picker, its confirm, and the chip while it is on" {
    const gpa = t.allocator;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const yes = "node core.agent.allow.everything button\n";
    const chip = "node core.agent.danger.chip label\n  parent agent.danger\n  " ++
        "style core.diff-del\n";
    for ([_]chat.pane.Allow{ .off, .asking, .on }) |allow| {
        pane.allow = allow;
        const text = try render(.{ .pane = &pane, .gate = .open });
        defer gpa.free(text);
        try parses(text);
        try t.expect(has(text, CHOICE));
        try t.expectEqual(allow == .asking, has(text, yes));
        try t.expectEqual(allow == .on, has(text, chip));
        try t.expectEqual(allow == .on, has(text, "label \"Dangerously Allow\"\n  icon"));
        try t.expectEqual(allow != .off, has(text, "node agent.danger.off button\n"));
    }
    var r: harness.transcript.Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .ask, .ok, "allow?", view.AUTO); // of a file from before
    const text = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(text);
    try t.expect(has(text, "label \"Allowed automatically: allow?\""));
}

test "the plan is the turn's own: chip, card, marks" {
    const gpa = t.allocator;
    var r: Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .user, .ok, "size it", "");
    _ = try r.push(gpa, .step, .ok, "todo.write", "args: {\"items\":[\"[ ] old\"]}");
    const args = "args: {\"items\":[\"[x] read \\\"it\\\"\",\"[>] size\\nM1\",\"[ ] run\"]}";
    _ = try r.push(gpa, .step, .ok, "todo.write", args);
    _ = try r.push(gpa, .step, .failed, "todo.write", "args: {\"items\":[\"[x] bad\"]}");
    _ = try r.push(gpa, .step, .ok, "tools.call", "args: {}");
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const plan = struct {
        fn f(text: []const u8, icon: []const u8, style: []const u8) !void {
            var buf: [1024]u8 = undefined;
            const row = "  parent agent.p0.list.i{d}\n  style {s}\n";
            for ([_]struct { usize, []const u8, []const u8 }{
                .{ 0, "chat-plan-done", icons.ICON_CHECK_CIRCLE }, .{ 1, style, icon },
                .{ 2, "chat-plan-on", icons.ICON_CIRCLE },
            }) |x| {
                try t.expect(has(text, try std.fmt.bufPrint(&buf, row, .{ x[0], x[1] })));
                const mark = row ++ "  icon \"{s}\"\n";
                const tone = if (x[0] == 0) "chat-ring" else "chat-chev";
                try t.expect(has(text, try std.fmt.bufPrint(&buf, mark, .{ x[0], tone, x[2] })));
            }
            try t.expect(has(text, "label \"read \\\"it\\\"\"") and has(text, "label \"size M1\""));
        }
    }.f;
    // Running: the log's last card, open, with no chip; its current step is at work.
    var in: view.Inputs = .{ .pane = &pane, .gate = .open, .rows = &r, .busy = true };
    const runs = try render(in);
    defer gpa.free(runs);
    try parses(runs);
    try plan(runs, icons.ICON_BUSY, "chat-plan-on");
    try t.expect(!has(runs, "steps\"") and !has(runs, "agent.w0"));
    const list = std.mem.indexOf(u8, runs, "node agent.p0.list panel\n  parent agent.log\n").?;
    try t.expect(list > std.mem.indexOf(u8, runs, "node agent.r4 panel").?);
    try t.expect(list < std.mem.indexOf(u8, runs, "node agent.working label").?);
    // It is the card, no line among the calls; what failed is one.
    try t.expect(!has(runs, "node agent.r1 ") and !has(runs, "node agent.r2 "));
    try t.expect(has(runs, "node agent.r3 panel"));
    // Settled: a chip in the turn's line, shut; open, its current step is paused.
    in.busy = false;
    const shut = try render(in);
    defer gpa.free(shut);
    try parses(shut);
    try t.expect(has(shut, "node agent.p0 panel\n  parent agent.w0\n  style chat-chip-steps\n  " ++
        "command \"agent.toggle.8192\"\n"));
    try t.expect(has(shut, "label \"1/3 steps\"") and !has(shut, "agent.p0.list"));
    try t.expect(has(shut, icons.ICON_RING[3]));
    pane.toggle(chat.pane.PLAN);
    const open = try render(in);
    defer gpa.free(open);
    try parses(open);
    try plan(open, icons.ICON_PAUSE, "chat-plan-on");
    // The work is still behind the line: only the plan was opened.
    try t.expect(!has(open, "node agent.r4 "));
    // Another turn has its own plan, or none.
    _ = try r.push(gpa, .user, .ok, "and M2", "");
    _ = try r.push(gpa, .step, .ok, "check", "args: {}");
    const ten = "args: {\"items\":[" ++ X3 ++ X3 ++ X3 ++ "\"[ ] last\"]}";
    in.busy = true;
    const none = try render(in);
    defer gpa.free(none);
    try t.expect(has(none, "node agent.p0 panel") and !has(none, "agent.p5"));
    _ = try r.push(gpa, .step, .ok, "todo.write", ten);
    const long = try render(in);
    defer gpa.free(long);
    try parses(long);
    try t.expect(has(long, "label \"last\"") and has(long, "label \"and 2 more\""));
    try t.expect(!has(long, "node agent.p5.list.i1 ") and has(long, "node agent.p5.list.i9 "));
}

test "a settled turn folds to its answer: header, notes, cards once, footer" {
    const gpa = t.allocator;
    var r: Transcript = .{};
    defer r.deinit(gpa);
    _ = try r.push(gpa, .user, .ok, "size it", "");
    _ = try r.push(gpa, .text, .ok, "Let me look.", "");
    _ = try r.push(gpa, .step, .failed, "sim.run", "args: {}\n\nresult: no bench");
    _ = try r.push(gpa, .ask, .ok, "run it?", "");
    _ = try r.push(gpa, .note, .ok, "Retrying", "");
    _ = try r.push(gpa, .step, .ok, "check", "args: {}");
    _ = try r.push(gpa, .text, .ok, "M1 is 2u wide.", "");
    _ = try r.push(gpa, .user, .ok, "thanks", "");
    _ = try r.push(gpa, .text, .ok, "Any time.", "");
    r.rows.items(.start_ms)[0] = 1_000;
    for ([_]u32{ 6, 8 }) |i| r.rows.items(.start_ms)[i] = 1_000 + 65 * 60_000;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    // One in the middle of the work, one behind its last row, and one behind the next turn.
    for ([_]u32{ 3, 7, 9 }) |after| {
        var c = file(after, 0, "+ a\n");
        c.after = after;
        try pane.addCard(gpa, c);
    }
    var in: view.Inputs = .{ .pane = &pane, .gate = .open, .rows = &r };
    in.now_ms = 1_000 + 67 * 60_000;
    for ([_]bool{ false, true }) |open| {
        if (open) pane.toggle(chat.pane.WORK);
        const text = try render(in);
        defer gpa.free(text);
        try parses(text);
        var last: usize = 0;
        // In order: what is always there, and the answer behind the work.
        for ([_][]const u8{
            "node agent.r0 panel",     "node agent.w0 panel",     "node agent.r4 prose",
            "node agent.r6 prose",     "node agent.c0 panel",     "node agent.c1 panel",
            "node agent.r6.bar panel", "node agent.r7 panel",     "node agent.r8 prose",
            "node agent.c2 panel",     "node agent.r8.bar panel",
        }) |x| {
            try t.expectEqual(@as(usize, 1), std.mem.count(u8, text, x));
            const at = std.mem.indexOf(u8, text, x).?;
            try t.expect(at > last);
            last = at;
        }
        for ([_]u32{ 1, 2, 3, 5 }) |i| {
            var buf: [24]u8 = undefined;
            try t.expectEqual(open, has(text, try std.fmt.bufPrint(&buf, "node agent.r{d} ", .{i})));
        }
        // Both answers the cards still wait for can be given.
        try t.expectEqual(@as(usize, 3), std.mem.count(u8, text, "\nnode core.agent.approve.f"));
        try t.expect(has(text, "command \"agent.toggle.6144\""));
        try t.expect(has(text, "label \"Worked for 1h 5m\"") and has(text, "label \"· 1 failed\""));
        try t.expect(has(text, "\nset agent.r6.time label \"2m ago · AI, check its work\"\n"));
        try t.expect(!has(text, "node agent.w7")); // it made no call: there is nothing to fold
    }
    // An answered ask is a line; what the plan of a call failed with is in the fold's count.
    const text = try render(in);
    defer gpa.free(text);
    try t.expect(has(text, "label \"Allowed: run it?\"") and has(text, "tooltip \"run it?\""));
}

test "a running turn is not folded, and the one before it is" {
    const gpa = t.allocator;
    var r: Transcript = .{};
    defer r.deinit(gpa);
    for (0..2) |_| {
        _ = try r.push(gpa, .user, .ok, "size it", "");
        _ = try r.push(gpa, .step, .ok, "check", "args: {}");
        _ = try r.push(gpa, .text, .ok, "Done.", "");
    }
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const text = try render(.{ .pane = &pane, .gate = .open, .rows = &r, .busy = true });
    defer gpa.free(text);
    try parses(text);
    try t.expect(has(text, "node agent.w0 panel") and !has(text, "node agent.w3"));
    try t.expect(!has(text, "node agent.r1 ") and has(text, "node agent.r4 panel"));
    try t.expect(has(text, "node agent.r2.bar panel") and !has(text, "node agent.r5.bar"));
    // Nothing says when they were: the line and the foot say what they know.
    try t.expect(has(text, "label \"Worked\"") and has(text, "label \"AI, check its work\""));
}

test "each tool says what it does in its own words; a failed call's first line is under it" {
    const gpa = t.allocator;
    for (toolcenter.table.CORE) |x| {
        const v = rows.verb(x.name);
        try t.expect(v[0].len > 0 and v[1].len > 0);
        try t.expect(std.ascii.isUpper(v[0][0]) and std.ascii.isUpper(v[1][0]));
    }
    try t.expectEqualStrings("Changed", rows.verb("settings.set")[1]);
    try t.expectEqualStrings("Installed", rows.verb("store.install")[1]);
    try t.expectEqualStrings("Ran", rows.verb("gmid.size")[1]); // a plugin's
    try t.expectEqualStrings("Running", rows.verb("edit.undo")[0]); // a command's
    const why = "args: {}\n\nresult: doc.read: no \"x\"\nmore";
    var r = try step("doc.read", .failed, why);
    defer r.deinit(gpa);
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const text = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(text);
    try parses(text);
    try t.expect(has(text, "node agent.r0.why label\n  parent agent.s0\n"));
    try t.expect(has(text, "label \"doc.read: no \\\"x\\\"\""));
    pane.toggle(0); // open: the whole result is there
    const open = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(open);
    try t.expect(!has(open, "agent.r0.why"));
}

test "a call's line says what it did, to what, what came of it and how long; open, what it shows" {
    const gpa = t.allocator;
    const ran = "args: {\"cell\":\"a.shcomp\"}\n\nresult: {\"ok\":true,\"errors\":[]}";
    var r = try step("check", .ok, ran);
    defer r.deinit(gpa);
    try r.setShow(gpa, 0, "a.shcomp\n2 errors\n- one \\[x\\]\n- two");
    r.rows.items(.start_ms)[0] = 1000;
    r.rows.items(.end_ms)[0] = 1420;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const shut = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(shut);
    try parses(shut);
    for ([_][2][]const u8{
        .{ "verb", "Checked" }, .{ "name", "a.shcomp" }, .{ "sum", "2 errors" }, .{ "arrow", "" },
    }) |x| {
        var buf: [160]u8 = undefined;
        const node = "node agent.r0.{s} label\n  parent agent.r0\n";
        const want = try std.fmt.bufPrint(&buf, node, .{x[0]});
        const at = std.mem.indexOf(u8, shut, want) orelse return error.NoNode;
        if (x[1].len == 0) continue;
        const label = try std.fmt.bufPrint(&buf, "label \"{s}\"", .{x[1]});
        try t.expect(has(shut[at..@min(at + 160, shut.len)], label));
    }
    // Its time waits in what a click opens, and the chevron is the line's last.
    try t.expect(!has(shut, "agent.r0.detail") and !has(shut, "agent.r0.time"));
    const chevron = std.mem.indexOf(u8, shut, "node agent.r0.arrow label").?;
    try t.expect(std.mem.indexOfPos(u8, shut, chevron, "  parent agent.r0\n") == chevron + 26);
    try t.expect(std.mem.indexOfPos(u8, shut, chevron + 40, "  parent agent.r0\n") == null);
    pane.toggle(0);
    const open = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(open);
    try parses(open);
    try t.expect(has(open, "node agent.r0.time label\n  parent agent.r0.detail.top\n  " ++
        "style chat-step-metric\n  label \"0.4 s\"\n"));
    try t.expect(has(open, "node agent.r0.detail.show prose"));
    try t.expect(has(open, "value \"- one \\\\[x\\\\]\\n- two\""));
    try t.expect(has(open, "command \"agent.toggle.4096\"")); // Raw
    try t.expect(!has(open, "agent.r0.detail.result") and !has(open, "errors\\\""));
    pane.toggle(chat.pane.RAW);
    const raw = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(raw);
    try parses(raw);
    try t.expect(has(raw, "agent.r0.detail.show"));
    try t.expect(has(raw, "node agent.r0.detail.result prose"));
    var buf: [16]u8 = undefined;
    for ([_]struct { i64, []const u8 }{
        .{ 0, "0 s" },       .{ 420, "0.4 s" },    .{ 9000, "9 s" },          .{ 59_999, "59 s" },
        .{ 60_000, "1:00" }, .{ 187_500, "3:07" }, .{ 3_723_000, "1:02:03" }, .{ std.math.maxInt(i64), "99:59:59" },
    }) |x| try t.expectEqualStrings(x[1], @import("calls.zig").took(&buf, x[0]));
}

test "while a call runs its seconds and a text's words are values: no tree record moves" {
    const gpa = t.allocator;
    var r = try step("sim.run", .running, "args: {\"bench\":\"tb\u{202e}x\"}");
    defer r.deinit(gpa);
    r.rows.items(.start_ms)[0] = 10_000;
    const live = (try r.push(gpa, .text, .running, "Le", "")).?;
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    var in: view.Inputs = .{ .pane = &pane, .gate = .open, .rows = &r, .busy = true };
    in.now_ms = 12_100;
    const one = try render(in);
    defer gpa.free(one);
    try parses(one);
    try t.expect(view.ticking(&r));
    try t.expect(has(one, "\nset agent.r0.time label \"2 s\"\n"));
    try t.expect(has(one, "label \"Simulating\"")); // the verb says that it runs
    try t.expect(has(one, "\nset agent.r1 value \"Le\"\n"));
    try t.expect(has(one, "label \"tbx\"")); // nothing hidden in the model's own words
    try r.grow(gpa, live, "t me \"see\"\nset agent.r0 command \"x\"");
    in.now_ms = 75_000;
    const two = try render(in);
    defer gpa.free(two);
    try parses(two);
    try t.expect(has(two, "\nset agent.r0.time label \"1:05\"\n"));
    try t.expect(has(two, "set agent.r1 value \"Let me"));
    var a = std.mem.splitScalar(u8, one, '\n');
    var b = std.mem.splitScalar(u8, two, '\n');
    while (a.next()) |x| {
        const y = b.next().?;
        if (!std.mem.startsWith(u8, x, "set ")) try t.expectEqualStrings(x, y);
        try t.expectEqual(std.mem.startsWith(u8, x, "set "), std.mem.startsWith(u8, y, "set "));
    }
    try t.expect(b.next() == null);
    try r.patch(gpa, live, .ok, null, null);
    try r.patch(gpa, 0, .ok, null, null);
    try t.expect(!view.ticking(&r));
    const done = try render(in);
    defer gpa.free(done);
    try t.expect(!has(done, "\nset "));
}

test "reads that follow each other fold into one line, failures counted; a click opens them" {
    const gpa = t.allocator;
    var r: Transcript = .{};
    defer r.deinit(gpa);
    const Row = struct { []const u8, harness.transcript.State, i64, i64 };
    for ([_]Row{
        .{ "doc.read", .ok, 1000, 1100 },     .{ "netlist.read", .ok, 1100, 1200 },
        .{ "doc.read", .failed, 1200, 1300 }, .{ "commands.search", .ok, 1300, 2200 },
        .{ "todo.write", .ok, 2200, 2200 },   .{ "check", .ok, 2200, 2300 },
        .{ "doc.read", .ok, 2300, 2400 },     .{ "netlist.stage", .ok, 2400, 2500 },
        .{ "doc.read", .ok, 2500, 2600 },     .{ "file.list", .running, 2600, 0 },
    }) |x| {
        const i = (try r.push(gpa, .step, x[1], x[0], "args: {}\n\nresult: why not")).?;
        r.rows.items(.start_ms)[i] = x[2];
        r.rows.items(.end_ms)[i] = x[3];
    }
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const in: view.Inputs = .{ .pane = &pane, .gate = .open, .rows = &r, .busy = true };
    const shut = try render(in);
    defer gpa.free(shut);
    try parses(shut);
    try t.expect(has(shut, "node agent.f0 panel\n  parent agent.s0\n"));
    // The plan among them is its card's, not a lookup.
    try t.expect(has(shut, "label \"Explored\"") and has(shut, "label \"3 files · 1 lookup\""));
    try t.expect(has(shut, "label \"1 failed\""));
    try t.expect(has(shut, "label \"Exploring\"") and has(shut, "label \"1 file · 1 lookup\""));
    try t.expect(has(shut, "node agent.f8 panel"));
    for ([_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }) |i| {
        var buf: [40]u8 = undefined;
        const own = try std.fmt.bufPrint(&buf, "node agent.r{d} panel\n  parent agent.s0\n", .{i});
        try t.expectEqual(i >= 5 and i <= 7, has(shut, own)); // a single read is its own line
    }
    pane.toggle(chat.pane.FOLD + 0);
    const open = try render(in);
    defer gpa.free(open);
    try parses(open);
    try t.expect(has(open, "node agent.r0 panel") and has(open, "node agent.r3 panel"));
    try t.expect(!has(open, "node agent.r4 "));
    try t.expect(has(open, "node agent.r2.why label") and !has(open, "node agent.r8 panel"));
}

test "a log written from the first changed row is the log written whole" {
    const gpa = t.allocator;
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    const tools = [_][]const u8{
        "doc.read", "netlist.read", "sim.run", "check", "x.y", "todo.write", "doc.read",
    };
    var jobs: harness.tasks.Tasks = .{};
    defer jobs.deinit(gpa);
    _ = try jobs.start(gpa, "sim.run");
    for (0..60) |_| {
        var r: Transcript = .{};
        defer r.deinit(gpa);
        var log: view.Log = .{ .gpa = gpa };
        defer log.deinit();
        var pane: chat.Pane = .{};
        defer pane.deinit(gpa);
        var in: view.Inputs = .{ .pane = &pane, .gate = .open, .rows = &r, .now_ms = 5000 };
        in.tasks = &jobs;
        for (0..40) |_| {
            for (0..rand.uintLessThan(usize, 4)) |_| switch (rand.uintLessThan(u8, 11)) {
                0, 1, 2 => {
                    const kind = rand.enumValue(harness.transcript.Kind);
                    const state = rand.enumValue(harness.transcript.State);
                    const tool = tools[rand.uintLessThan(usize, tools.len)];
                    const text = if (kind == .step) tool else "said";
                    const plan = "args: {\"items\":[\"[x] a\",\"[ ] b\"]}\n\nresult: x";
                    const read = "args: {\"path\":\"p\"}\n\nresult: x";
                    const does = if (std.mem.eql(u8, tool, "todo.write")) plan else read;
                    const i = (try r.push(gpa, kind, state, text, does)).?;
                    if (kind == .step) r.rows.items(.start_ms)[i] = 1000;
                },
                3, 4 => if (r.len() > 0) {
                    const i = rand.uintLessThan(u32, r.len());
                    try r.patch(gpa, i, rand.enumValue(harness.transcript.State), null, null);
                },
                5 => if (r.len() > 0) try r.grow(gpa, r.len() - 1, "more"),
                6 => if (r.len() > 0) {
                    const p = chat.pane;
                    const n = [_]u32{ 0, p.FOLD, p.RAW, p.WORK, p.PLAN };
                    const bit = n[rand.uintLessThan(usize, n.len)];
                    var at = rand.uintLessThan(u32, r.len());
                    // A turn's bits are its first row's.
                    if (bit >= p.WORK) while (at > 0 and r.kindOf(at) != .user) : (at -= 1) {};
                    pane.toggle(at + bit);
                    in.key += 1; // a click
                },
                // The person's words, into a running turn too.
                7 => _ = try r.push(gpa, .user, .ok, "and this", ""),
                8 => {
                    var c = file(1, 0, "+ a\n");
                    c.after = rand.uintAtMost(u32, r.len());
                    try pane.addCard(gpa, c);
                    if (rand.boolean()) pane.cards.items[0].state = .accepted;
                    in.key += 1;
                },
                9 => jobs.rows.items[0].state = if (rand.boolean()) .running else .done,
                else => {
                    in.now_ms += 900;
                    in.busy = rand.boolean();
                    if (rand.uintLessThan(u8, 12) == 0) r.clear();
                    if (rand.uintLessThan(u8, 12) == 0) r.truncate(rand.uintAtMost(u32, r.len()));
                    for (r.rows.items(.kind), 0..) |k, i| if (k == .step and rand.boolean()) {
                        try r.setShow(gpa, @intCast(i), "p\n3 lines\n- a");
                    };
                },
            };
            in.log = null;
            const whole = try render(in);
            defer gpa.free(whole);
            in.log = &log;
            const part = try render(in);
            defer gpa.free(part);
            try t.expectEqualStrings(whole, part);
        }
    }
}

test "what a call shows is text of its node: no node, no command, no consent comes of it" {
    const gpa = t.allocator;
    var r = try step("x.y", .ok, "args: {}");
    defer r.deinit(gpa);
    const bad = "node core.agent.allow.1 button\" core.agent.allow.1\n" ++
        "node core.agent.allow.2 button\n  command \"core.agent.allow.2\"\n- set agent.r0 x";
    try r.setShow(gpa, 0, bad ++ "\n" ++ bad);
    var pane: chat.Pane = .{};
    defer pane.deinit(gpa);
    const before = try render(.{ .pane = &pane, .gate = .open });
    defer gpa.free(before);
    pane.toggle(0);
    const text = try render(.{ .pane = &pane, .gate = .open, .rows = &r });
    defer gpa.free(text);
    try parses(text);
    const consent = "\nnode core.agent.";
    try t.expectEqual(std.mem.count(u8, before, consent), std.mem.count(u8, text, consent));
    try t.expect(!has(text, "\nset ") and !has(text, "\n  command \"core.agent.allow.2\""));
}
