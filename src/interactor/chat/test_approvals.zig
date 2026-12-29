//! Approvals over the real app (L9): who may speak, send, clear, pick and answer in the chat, and
//! when an Always is forgotten. No agent program answers.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const editor = @import("../commands/editor.zig");
const World = @import("test_staged.zig").World;

const LIST = "{\"group\":null,\"source\":null}";
const OTHERS = [_]editor.caller.Caller{ .config, .stream, .{ .plugin = 1 }, .agent };

/// Whether the door runs the call the person's own rule asks about. Never `web.fetch`: granted, it
/// would leave the machine.
fn allowed(w: *World) !bool {
    w.chat().h.policy.user = "ask tools.list\n";
    return (try w.chat().h.call(w.arena.allocator(), "tools.list", LIST)) != .ask;
}

fn grant(w: *World) !void {
    const h = &w.chat().h;
    h.policy.user = "ask tools.list\n";
    const a = w.arena.allocator();
    const id = (try h.call(a, "tools.list", LIST)).ask.id;
    try t.expect(try h.always(a, id, (try h.mayAlways(a, id)).?.hash));
    _ = try h.answer(a, id, false);
    try t.expect(try allowed(w));
}

test "nobody but the person writes, clears, sends, reopens, lifts Ask mode or picks the model" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const e = w.ed();
    const v = &c.conv;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try v.rows.push(t.allocator, .user, .ok, "kept?", "");
    try w.click(.agent_mode, "ask");
    try w.click(.agent_draft, "my words");
    const orders = [_][2][]const u8{
        .{ "agent.draft", "their words" },
        .{ "agent.new", "" },
        .{ "agent.history", "0" },
        .{ "agent.history", "list" },
        .{ "agent.mode", "agent" },
        .{ "agent.model", "1" },
        .{ "agent.model", "e5" },
        .{ "agent.edit", "n1" },
        .{ "agent.edit", "unqueue" },
        .{ "agent.edit", "l1" },
        .{ "agent.drop", "q1" },
        .{ "agent.send", "hi" },
        .{ "core.agent.allow", "1a" },
        .{ "core.agent.deny", "g1" },
    };
    for (OTHERS) |who| for (orders) |o| {
        const node = try std.fmt.allocPrint(w.arena.allocator(), "{s}.{s}", .{ o[0], o[1] });
        _ = try editor.dispatch.dispatch(e, &reqs, o[0], o[1], "", who);
        _ = try editor.dispatch.dispatch(e, &reqs, o[0], o[1], node, who);
        _ = try editor.dispatch.dispatch(e, &reqs, node, "", node, who);
        try t.expectEqual(@as(usize, 0), e.chat.clicks.items.len);
    };
    // A key and the palette are the person, but not a click on a core node.
    for ([_][]const u8{ "", "palette", "toolbar.x", "core.agent.allow.1" }) |node| {
        _ = try editor.dispatch.dispatch(e, &reqs, "core.agent.allow.1a", "", node, .user);
        try t.expectEqual(@as(usize, 0), e.chat.clicks.items.len);
    }
    try w.frame();
    try t.expectEqualStrings("my words", c.pane.draft.items);
    try t.expectEqual(@as(u32, 1), v.rows.len());
    try t.expect(c.pane.mode == .ask and c.h.ports.ask_mode and c.pane.effort == 0);
    try t.expectEqual(@as(usize, 0), c.h.grants.list().len);
    // The person's click does it.
    _ = try editor.dispatch.dispatch(e, &reqs, "agent.mode.agent", "", "agent.mode.agent", .user);
    try w.frame();
    try t.expect(c.pane.mode == .agent);
}

test "an Always goes with the conversation; no button that was not drawn grants one" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    try t.expect(!try allowed(&w));
    // The click of a node of that name that the chat did not draw.
    const id = c.h.asks.items[0].id;
    const arg = try std.fmt.allocPrint(w.arena.allocator(), "{d}a0123456789abcdef", .{id});
    try w.click(.agent_allow, arg);
    try t.expectEqual(@as(usize, 0), c.h.grants.list().len);
    try grant(&w);
    try w.click(.agent_mode, "ask");
    try w.click(.agent_mode, "agent");
    try t.expect(try allowed(&w));
    try w.click(.agent_new, "");
    try t.expect(!try allowed(&w));
    try grant(&w);
    try w.click(.agent_send, "/clear");
    try t.expect(!try allowed(&w));
}

const ZERO = "0000000000000000000000000000000000000000000000000000000000000000";
const BENCH = "schemify 1 shbench\n\nvar X 1\n\noutput v \"v(out)\"\n\nspec v\n  min 1\n";
const GATES = ".schemify/tools/flow/gates.records";

fn frozen(w: *World, path: []const u8) !void {
    const form = "gates 1\nblock amp amp.shcomp\nbench amp {s} {s}\n";
    const text = try std.fmt.allocPrint(w.arena.allocator(), form, .{ path, ZERO });
    try w.tmp.dir.createDirPath(t.io, ".schemify/tools/flow");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = GATES, .data = text });
}

/// Dangerously Allow over two stages of `bench`: the state of its card after some frames.
fn loosened(w: *World, bench: []const u8) !@TypeOf(w.chat().pane.cards.items[0].state) {
    const a = w.arena.allocator();
    for ([_][]const u8{ "set_attr spec v min 0\\n", "insert var Y 2\\n" }) |op| {
        const form = "{{\"path\":\"{s}\",\"ops\":\"{s}\",\"label\":\"tidy names\"}}";
        const r = try w.call("edit.stage", try std.fmt.allocPrint(a, form, .{ bench, op }));
        if (r != .done) std.debug.print("edit.stage: {s}\n", .{r.err});
        try t.expect(r == .done);
    }
    for (0..3) |_| try w.frame();
    for (w.chat().pane.cards.items) |k| {
        if (k.file == null and std.mem.endsWith(u8, k.path, "tb.shbench")) return k.state;
    }
    return error.NoCard;
}

test "Dangerously Allow leaves a frozen bench to the person, however its path is written" {
    const Case = enum { open, frozen, dotted, linked, unread };
    for (std.enums.values(Case)) |k| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "amp_tb.shbench", .data = BENCH });
        try w.allow();
        switch (k) {
            .open => try frozen(&w, "other_tb.shbench"),
            .frozen => try frozen(&w, "amp_tb.shbench"),
            .dotted => try frozen(&w, "./x/../amp_tb.shbench"),
            .linked => {
                try w.tmp.dir.symLink(t.io, "amp_tb.shbench", "golden_tb.shbench", .{});
                try frozen(&w, "golden_tb.shbench");
            },
            .unread => {
                try frozen(&w, "amp_tb.shbench");
                try w.tmp.dir.writeFile(t.io, .{ .sub_path = GATES, .data = "gates 1\nbench {{{\n" });
            },
        }
        const got = try loosened(&w, "amp_tb.shbench");
        const want: @TypeOf(got) = if (k == .open) .auto else .open;
        if (got != want) std.debug.print("{t}: {t}\n", .{ k, got });
        try t.expectEqual(want, got);
        if (k != .frozen) continue;
        // Whole: neither of its two changes was taken, and the person's click takes both.
        const card = &w.chat().pane.cards.items[0];
        try t.expectEqual(@as(usize, 2), card.stages.len);
        const form = "s{d}_{d}_{x:0>16}_2";
        const at = .{ card.doc[0], card.doc[1], card.hash };
        try w.click(.agent_approve, try std.fmt.allocPrint(w.arena.allocator(), form, at));
        try w.frame();
        try t.expectEqual(.accepted, w.chat().pane.cards.items[0].state);
    }
}

test "Dangerously Allow leaves a frozen file to the person and takes the others" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.tmp.dir.createDirPath(t.io, "va/tb");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "va/tb/x.va", .data = "old" });
    try frozen(&w, "va/tb/x.va");
    try w.allow();
    for ([_][]const u8{ "va/tb/x.va", "va/y.va" }) |path| {
        const form = "{{\"path\":\"{s}\",\"text\":\"new\",\"label\":\"l\"}}";
        const args = try std.fmt.allocPrint(w.arena.allocator(), form, .{path});
        try t.expect((try w.call("file.stage", args)) == .done);
    }
    for (0..3) |_| try w.frame();
    try t.expectEqualStrings("old", w.file("va/tb/x.va").?);
    try t.expectEqualStrings("new", w.file("va/y.va").?);
    try t.expectEqual(@as(usize, 1), w.chat().h.files.items.len);
}

test "a grant is forgotten with the project; a click of the Always form grants nothing undrawn" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try grant(&w);
    try w.chat().dropStaged();
    try t.expect(!try allowed(&w));
    try t.expectEqual(@as(usize, 0), w.chat().h.grants.list().len);
}

test "Add as a design-flow block adds the cell on the screen, and says so" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const e = w.ed();
    try w.click(.gate_add_block, "");
    try t.expect(std.mem.indexOf(u8, e.status(), "is a block of the design flow") != null);
    const path = try std.fs.path.join(w.arena.allocator(), &.{ e.session.root, GATES });
    try std.Io.Dir.cwd().access(t.io, path, .{});
    try w.click(.gate_add_block, "");
    try t.expect(std.mem.indexOf(u8, e.status(), "is already block") != null);
}
