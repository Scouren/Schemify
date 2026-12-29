//! Skills over the real app (K4, K10): what `/skills` lists and turns off, and the menu's words
//! about a clash and an untrusted project. Clicks are `ChatPort.clicks`; no agent program answers.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const app_mod = @import("../../app.zig");
const chat_mod = @import("chat.zig");

const Screen = app_mod.Screen;
const Cmd = editor.Cmd;

/// The app over the fixture project, with an agent program that never answers.
pub const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    app: app_mod.App,

    /// The app over its project, with nothing said yet.
    pub fn init(w: *World) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
            const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        const root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        w.env = .init(t.allocator);
        for ([_][]const u8{ "state", "cfg" }) |d| try w.tmp.dir.createDirPath(t.io, d);
        try w.env.put("XDG_STATE_HOME", try w.tmp.dir.realPathFileAlloc(t.io, "state", a));
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        const cell = try std.fs.path.join(a, &.{ root, "amp.shcomp" });
        w.app = .{ .ed = try Screen.create(&w.ctx, a, cell) };
        const sc = w.app.ed.?;
        sc.chat = try .create(t.allocator, &w.ctx, &sc.ed, .{
            .root = root,
            .skills_root = try w.tmp.dir.realPathFileAlloc(t.io, "cfg", a),
        });
        const c = w.chat();
        c.programs.here = @splat(true);
        try w.frame();
    }

    /// Closes the app and frees the project.
    pub fn deinit(w: *World) void {
        w.app.deinit();
        w.env.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    /// The chat of its one editor screen.
    pub fn chat(w: *World) *chat_mod.Chat {
        return w.app.ed.?.chat.?;
    }

    /// One frame of the chat.
    pub fn frame(w: *World) !void {
        const e = &w.app.ed.?.ed;
        _ = try w.chat().frame(e);
        _ = e.frame.reset(.retain_capacity);
    }

    /// The person clicks a chat command, then a frame.
    pub fn click(w: *World, cmd: Cmd, arg: []const u8) !void {
        try t.expect(try w.ed().chat.pushClick(t.allocator, cmd, arg));
        try w.frame();
    }

    /// Its editor.
    pub fn ed(w: *World) *editor.Editor {
        return &w.app.ed.?.ed;
    }

    fn write(w: *World, rel: []const u8, text: []const u8) !void {
        try w.tmp.dir.createDirPath(t.io, std.fs.path.dirname(rel).?);
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = text });
    }

    fn drawn(w: *World, part: []const u8) bool {
        return std.mem.indexOf(u8, w.ed().chat.pane.items, part) != null;
    }

    /// The note of the menu row that says `label`; null: no such row.
    fn note(w: *World, label: []const u8) ?[]const u8 {
        for (w.chat().menu.rows()) |c| if (std.mem.eql(u8, c.label, label)) return c.note;
        return null;
    }

    /// A tool call that must succeed: its answer.
    pub fn call(w: *World, name: []const u8, args: []const u8) ![]const u8 {
        const r = try w.chat().h.call(w.arena.allocator(), name, args);
        try t.expect(r == .done);
        return r.done;
    }
};

fn has(text: []const u8, x: []const u8) bool {
    return std.mem.indexOf(u8, text, x) != null;
}

test "K4: the / menu says of a project's skill that it is not trusted, and who wins a name" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.write("skills/flow/SKILL.md", "---\nname: flow\ndescription: Theirs\n---\nx");
    try w.write("cfg/skills/flow.md", "---\ndescription: Mine\nargument-hint: <cell>\n---\nx");
    try w.write("cfg/skills/broken.md", "---\nname: broken\n");
    try w.write("skills/only.md", "Only here");
    try w.click(.agent_draft, "/");
    try t.expectEqualStrings("<cell> · Mine", w.note("flow").?);
    try t.expectEqualStrings(harness.skills.UNTRUSTED, w.note("only").?);
    try t.expectEqualStrings("project, not trusted: only when you type it", w.note("only").?);
    try t.expect(has(w.note("broken").?, "has no end"));
    w.ed().trust.granted = true;
    try w.click(.agent_draft, "");
    try w.click(.agent_draft, "/");
    try t.expectEqualStrings("Only here", w.note("only").?);
    var hidden: u32 = 0;
    for (w.chat().menu.rows()) |c| hidden += @intFromBool(has(c.note, "hidden: yours"));
    try t.expectEqual(@as(u32, 1), hidden);
    w.ed().trust.granted = false;
    try w.click(.agent_draft, "");
    try w.click(.agent_draft, "/only");
    try t.expectEqualStrings(harness.skills.UNTRUSTED, w.note("only").?);
    try w.click(.agent_pick, "pick");
    try t.expectEqualStrings("/only ", w.chat().pane.draft.items);
}

test "K10: /skills lists, turns off and on, and writes a new one" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.write("cfg/skills/flow/SKILL.md", "---\nname: flow\ndescription: Gated\n---\nDo it.");
    try w.write("skills/only.md", "Only here");
    // Picked in the `/` menu, the list opens; it is not sent.
    try w.click(.agent_draft, "/skil");
    try w.click(.agent_pick, "pick");
    try t.expectEqualStrings("/skills ", w.chat().pane.draft.items);
    try t.expectEqual(@as(u32, 0), w.chat().conv.rows.len());
    try t.expectEqualStrings("yours · 0.0 KiB · on · never used", w.note("flow").?);
    try t.expectEqualStrings(harness.skills.UNTRUSTED ++ " · on", w.note("only").?);
    // A pick says what Enter would do; sending it does it.
    try w.click(.agent_pick, "m0");
    try t.expectEqualStrings("/skills off flow", w.chat().pane.draft.items);
    try t.expectEqual(@as(usize, 0), w.chat().menu.rows().len);
    try w.click(.agent_send, "");
    try t.expectEqualStrings("Skill flow is off.", w.chat().notice.items);
    try t.expectEqualStrings("", w.chat().pane.draft.items);
    const refused = try w.chat().h.call(w.arena.allocator(), "skill.read", "{\"name\":\"flow\"}");
    try t.expect(has(refused.err, "turned it off"));
    try w.click(.agent_draft, "/skills ");
    try t.expect(has(w.note("flow").?, " · off · "));
    try w.click(.agent_pick, "m0");
    try t.expectEqualStrings("/skills on flow", w.chat().pane.draft.items);
    try w.click(.agent_send, "");
    try t.expect(has(try w.call("skill.read", "{\"name\":\"flow\"}"), "Do it."));
    try w.click(.agent_draft, "/skills bias");
    try t.expect(w.note("New skill: bias") != null);
    try w.click(.agent_pick, "pick");
    try t.expectEqualStrings("/skills new bias", w.chat().pane.draft.items);
    for ([_][]const u8{ "cfg/skills/bias/SKILL.md", "already" }) |said| {
        try w.click(.agent_send, "/skills new bias");
        try t.expect(has(w.chat().notice.items, said));
    }
    try w.click(.agent_draft, "/skills ");
    try t.expect(has(w.note("bias").?, "yours"));
    try t.expect(has(w.note("flow").?, " · on · now"));
    try w.click(.agent_pick, "close");
    try w.click(.agent_draft, "/skills x"); // shut stays shut
    try t.expectEqual(@as(usize, 0), w.chat().menu.rows().len);
    // No such message reaches the model, whatever it says.
    const odd = [_][]const u8{
        "/skills", "/skills x", "/skills off", "/skills off gone", "/skills on a b",
    };
    for (odd) |x| {
        try w.click(.agent_send, x);
        try t.expect(!w.chat().conv.busy);
    }
}

test "K10: nobody but the person turns a skill on or off, or writes one" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.write("cfg/skills/flow/SKILL.md", "---\nname: flow\ndescription: Gated\n---\nDo it.");
    const a = w.arena.allocator();
    const e = w.ed();
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const Step = struct { []const u8, []const u8 };
    const LAST: Step = .{ "agent.pick", "pick" };
    const scripts = [_][]const Step{
        &.{ .{ "agent.draft", "/skills flow" }, .{ "agent.pick", "m0" }, LAST },
        &.{ .{ "agent.draft", "/skills evil" }, .{ "agent.pick", "m0" }, LAST },
        &.{ .{ "agent.draft", "/skills evil" }, LAST, LAST },
        &.{.{ "agent.send", "/skills off flow" }},
        &.{.{ "agent.send", "/skills new evil" }},
    };
    for ([_]editor.caller.Caller{ .config, .stream, .{ .plugin = 1 }, .agent }) |who| {
        for (scripts) |script| for (script) |step| {
            const node = try std.fmt.allocPrint(a, "{s}.{s}", .{ step[0], step[1] });
            _ = try editor.dispatch.dispatch(e, &reqs, step[0], step[1], "", who);
            _ = try editor.dispatch.dispatch(e, &reqs, node, "", node, who);
            try w.frame();
        };
        const s = (try harness.skills.find(&w.chat().h, a, "flow")).?;
        try t.expect(s.on);
        const made = w.tmp.dir.access(t.io, "cfg/skills/evil/SKILL.md", .{});
        try t.expectError(error.FileNotFound, made);
    }
}

test "nobody but the person clears or compacts the chat through the menu" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const e = w.ed();
    const v = &w.chat().conv;
    _ = try v.rows.push(t.allocator, .user, .ok, "kept?", "");
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const a = w.arena.allocator();
    for ([_]editor.caller.Caller{ .config, .stream, .{ .plugin = 1 }, .agent }) |who| {
        for ([_][]const u8{ "/clear", "/compact", "/clea" }) |word| {
            for ([_][]const u8{ "pick", "m0", "next", "prev", "close" }) |arg| {
                // The menu is open on the word the person typed; nobody types for them.
                try w.click(.agent_draft, "");
                _ = try editor.dispatch.dispatch(e, &reqs, "agent.draft", word, "", who);
                try t.expectEqual(@as(usize, 0), e.chat.clicks.items.len);
                try w.click(.agent_draft, word);
                const node = try std.fmt.allocPrint(a, "agent.pick.{s}", .{arg});
                const menu = w.chat().menu.n;
                _ = try editor.dispatch.dispatch(e, &reqs, "agent.pick", arg, "", who);
                _ = try editor.dispatch.dispatch(e, &reqs, node, "", node, who);
                try t.expectEqual(@as(usize, 0), e.chat.clicks.items.len);
                try w.frame();
                try t.expectEqual(menu, w.chat().menu.n);
            }
        }
        try t.expectEqual(@as(u32, 1), v.rows.len());
        try t.expect(!v.busy);
    }
    // The person's click does it.
    try w.click(.agent_draft, "/clea");
    _ = try editor.dispatch.dispatch(e, &reqs, "agent.pick.m0", "", "agent.menu.m0", .user);
    try w.frame();
    try t.expectEqual(@as(u32, 0), v.rows.len());
}

test "another project's trust is not this one's" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.ed().trust.granted = true;
    try w.frame();
    try t.expect(w.chat().h.ports.trusted);
    const root = w.ed().session.root;
    w.ed().session.root = try w.arena.allocator().dupe(u8, "/another");
    try w.frame();
    try t.expect(!w.chat().h.ports.trusted);
    w.ed().session.root = root;
}
