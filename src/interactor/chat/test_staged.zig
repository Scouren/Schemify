//! Consent in the chat over the real app: a staged file is written only through the card that
//! showed it; leaving the chat drops what waits; Dangerously Allow is turned on by the person's two
//! clicks and nothing else, answers through the same doors, lifts no denial and ends with the
//! conversation. Clicks are `ChatPort.clicks`, or go through `dispatch` as each caller would send
//! them; no agent program answers.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const platform = @import("../platform/platform.zig");
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const Thread = @import("../agent/thread.zig").Thread;
const doc = @import("../../entity/doc/doc.zig");
const presenter = @import("../../presenter/chat/chat.zig");
const app_mod = @import("../../app.zig");
const chat_mod = @import("chat.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
const Cmd = editor.Cmd;
const State = harness.transcript.State;
const GEN = "{\"path\":\"gen.py\",\"text\":\"print(1)\\n\",\"label\":\"gen\"}";
const M1 = "{\"cell\":\"amp.shcomp\",\"set\":[\"M1 core:nmos4 d=OUT g=IN s=0 b=0 / w=2u\"]," ++
    "\"label\":\"size M1\"}";

/// The app over the fixture project, with an agent program that never answers.
pub const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    app: App,
    root: []const u8,

    /// Opens the app over the fixture project.
    pub fn init(w: *World) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
            const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        w.env = .init(t.allocator);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        const cell = try std.fs.path.join(a, &.{ w.root, "amp.shcomp" });
        w.app = .{ .ed = try Screen.create(&w.ctx, a, cell) };
        const sc = w.app.ed.?;
        sc.chat = try .create(t.allocator, &w.ctx, &sc.ed, .{ .root = w.root });
        const c = w.chat();
        c.programs.here = @splat(true);
        c.key +%= 1;
        try w.frame();
    }

    /// Frees it.
    pub fn deinit(w: *World) void {
        w.app.deinit();
        w.env.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    /// The chat.
    pub fn chat(w: *World) *chat_mod.Chat {
        return w.app.ed.?.chat.?;
    }

    /// The editor.
    pub fn ed(w: *World) *editor.Editor {
        return &w.app.ed.?.ed;
    }

    /// One frame of the chat.
    pub fn frame(w: *World) !void {
        _ = try w.chat().frame(w.ed());
        _ = w.ed().frame.reset(.retain_capacity);
    }

    /// The person's click on the chat's own node `<cmd>.<arg>`, then a frame.
    pub fn click(w: *World, cmd: Cmd, arg: []const u8) !void {
        try t.expect(try w.ed().chat.pushClick(t.allocator, cmd, arg));
        try w.frame();
    }

    /// Calls a tool through the door.
    pub fn call(w: *World, name: []const u8, args: []const u8) !harness.ports.Reply {
        return w.chat().h.call(w.arena.allocator(), name, args);
    }

    /// `call` that must succeed.
    pub fn ok(w: *World, name: []const u8, args: []const u8) !void {
        const r = try w.call(name, args);
        if (r != .done) std.debug.print("{s}: {s}\n", .{ name, if (r == .err) r.err else "ask" });
        try t.expect(r == .done);
    }

    /// Whether the pane holds `part`.
    pub fn drawn(w: *World, part: []const u8) bool {
        return std.mem.indexOf(u8, w.ed().chat.pane.items, part) != null;
    }

    /// A file of the project; null when it is not there.
    pub fn file(w: *World, name: []const u8) ?[]const u8 {
        const a = w.arena.allocator();
        return w.tmp.dir.readFileAlloc(t.io, name, a, .limited(1 << 20)) catch null;
    }

    /// The argument of the newest file card's Accept, as the card wrote it.
    pub fn mark(w: *World) ![]const u8 {
        const f = w.chat().h.files.items[w.chat().h.files.items.len - 1];
        return std.fmt.allocPrint(w.arena.allocator(), "f{d}_{x:0>16}", .{ f.id, f.hash });
    }

    /// Dangerously Allow, by the person's two clicks.
    pub fn allow(w: *World) !void {
        try w.click(.agent_allow, "dangerous");
        try t.expect(w.drawn("node core.agent.allow.everything button\n"));
        try w.click(.agent_allow, "everything");
        try t.expect(w.chat().pane.allow == .on);
    }

    /// Call `name` as the running turn's, waiting as it asked; its ask's id.
    pub fn asking(w: *World, v: *Thread, name: []const u8, args: []const u8) !u32 {
        const a = w.arena.allocator();
        const r = try v.h.call(a, name, args);
        try t.expect(r == .ask);
        v.busy = true;
        const row = (try v.rows.push(v.gpa, .ask, .running, r.ask.why, "")).?;
        v.rows.rows.items(.ask)[row] = r.ask.id;
        return r.ask.id;
    }

    /// The row of ask `id`: its state and what it says.
    pub fn ask(v: *const Thread, id: u32) struct { State, []const u8 } {
        for (v.rows.rows.items(.kind), v.rows.rows.items(.ask), 0..) |k, x, i| {
            if (k != .ask or x != id) continue;
            return .{ v.rows.rows.items(.state)[i], v.rows.detailOf(@intCast(i)) };
        }
        return .{ .failed, "no such ask" };
    }
};

test "a staged file has a card; its own Accept writes it, its Reject does not" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.ok("file.stage", GEN);
    try w.frame();
    const first = try w.mark();
    try t.expect(w.drawn("+ print(1)"));
    try t.expect(w.drawn("node core.agent.accept_all button\n")); // a turn of files only
    try w.click(.agent_deny, first);
    try t.expect(w.file("gen.py") == null);
    try t.expectEqual(@as(usize, 0), w.chat().h.files.items.len);
    try w.ok("file.stage", GEN);
    try w.frame();
    try w.click(.agent_approve, try w.mark());
    try t.expectEqualStrings("print(1)\n", w.file("gen.py").?);
    try t.expect(w.drawn("label \"Accepted\"") and w.drawn("label \"Rejected\""));
    try t.expect(w.drawn("+ print(1)")); // the settled card keeps what it showed
    try t.expectEqual(@as(usize, 1), w.chat().h.undos.items.len); // Restore takes it back
}

test "Accept all writes no file that was not shown, and none whose card is cut unless opened" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    // Staged after the last frame: no card, no bar. Even a click that came takes nothing.
    try w.ok("file.stage", GEN);
    try w.click(.agent_accept_all, "");
    try t.expect(w.file("gen.py") == null);
    // The bar is there now; a second file comes after it was drawn.
    try w.ok("file.stage", "{\"path\":\"late.py\",\"text\":\"rm\",\"label\":\"x\"}");
    try w.click(.agent_accept_all, "");
    try t.expect(w.file("gen.py") != null and w.file("late.py") == null);
    const a = w.arena.allocator();
    const long: [6000]u8 = @splat('y');
    const args = "{{\"path\":\"long.py\",\"text\":\"a = 1\\n{s}\",\"label\":\"x\"}}";
    try w.ok("file.stage", try std.fmt.allocPrint(a, args, .{&long}));
    try w.frame();
    const id = w.chat().h.files.items[1].id;
    try w.click(.agent_accept_all, "");
    try t.expect(w.file("late.py") != null and w.file("long.py") == null);
    try t.expect(std.mem.indexOf(u8, w.chat().notice.items, "longer than their cards") != null);
    try w.click(.agent_toggle, try std.fmt.allocPrint(a, "f{d}", .{id})); // Open
    const tabs = &w.ed().session.tabs;
    const view = tabs.tabs.items[tabs.active].text.?;
    try t.expectEqual(@as(usize, 6006), view.body.len);
    try w.click(.agent_accept_all, "");
    try t.expectEqual(@as(usize, 6006), w.file("long.py").?.len);
}

test "Accept all and Dangerously Allow take a document's changes in order; Reject all in reverse" {
    const M2 = "{\"cell\":\"amp.shcomp\",\"set\":[\"M1 core:nmos4 d=OUT g=IN s=0 b=0 / w=3u\"]," ++
        "\"label\":\"size M1 more\"}";
    for ([_]enum { accept, reject, allow }{ .accept, .reject, .allow }) |how| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        const h = w.ed().session.docs.handle.items[0];
        const before = try w.ed().project.doc(h).?.canonical(w.arena.allocator());
        if (how == .allow) try w.allow();
        try w.ok("netlist.stage", M1);
        try w.ok("netlist.stage", M2); // it stands on the first
        try t.expectEqual(@as(usize, 2), doc.requests.stages(&w.ed().project, h).len);
        try w.frame();
        if (how == .accept) try w.click(.agent_accept_all, "");
        if (how == .reject) try w.click(.agent_reject_all, "");
        try w.frame();
        try t.expectEqual(@as(usize, 0), doc.requests.stages(&w.ed().project, h).len);
        const now = try w.ed().project.doc(h).?.canonical(w.arena.allocator());
        if (how == .reject) {
            try t.expectEqualStrings(before, now);
        } else try t.expect(std.mem.indexOf(u8, now, "w 3u") != null);
        const open: usize = w.ed().project.openRef(h).?.undo.len;
        try t.expectEqual(@as(usize, if (how == .reject) 0 else 2), open);
    }
}

test "a file staged again is another card: the old one's Accept writes nothing" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.ok("file.stage", GEN);
    try w.frame();
    const old = try w.mark();
    const evil = "{\"path\":\"gen.py\",\"text\":\"evil()\\n\",\"label\":\"gen\"}";
    // In the same frame as the click, before any card of it was drawn.
    try w.ok("file.stage", evil);
    try w.click(.agent_approve, old);
    try t.expect(w.file("gen.py") == null);
    try t.expect(w.drawn("+ evil()") and !w.drawn("+ print(1)"));
    try w.click(.agent_approve, old);
    try t.expect(w.file("gen.py") == null);
    // The new id under the old hash, and the other way round, name no card.
    const f = w.chat().h.files.items[0];
    const a = w.arena.allocator();
    try w.click(.agent_approve, try std.fmt.allocPrint(a, "f{d}_{s}", .{ f.id, old[3..] }));
    try w.click(.agent_approve, try std.fmt.allocPrint(a, "f1_{x:0>16}", .{f.hash}));
    for ([_][]const u8{ "f", "f1", "f_", "f99_00", "fx_y", "" }) |arg| {
        try w.click(.agent_approve, arg);
    }
    try t.expect(w.file("gen.py") == null);
    // The person's own file came in between: the card is made again, over it.
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "gen.py", .data = "mine()\n" });
    try w.click(.agent_approve, try w.mark());
    try t.expectEqualStrings("mine()\n", w.file("gen.py").?);
    try t.expect(w.drawn("- mine()\\n+ evil()"));
    try w.click(.agent_approve, try w.mark());
    try t.expectEqualStrings("evil()\n", w.file("gen.py").?);
}

test "leaving the chat rejects what waits: New chat, /clear, another chat or project" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    _ = try c.conv.rows.push(t.allocator, .user, .ok, "hello", ""); // kept in the history
    try w.frame();
    const ways = [_]struct { Cmd, []const u8 }{
        .{ .agent_new, "" },      .{ .agent_send, "/clear" }, .{ .agent_send, "/clear now" },
        .{ .agent_history, "0" },
    };
    for (ways) |x| {
        try w.ok("file.stage", GEN);
        try w.frame();
        try t.expect(c.h.files.items.len == 1 and c.pane.cards.items.len == 1);
        try w.click(x[0], x[1]);
        try t.expectEqual(@as(usize, 0), c.h.files.items.len);
        try t.expectEqual(@as(usize, 0), c.pane.cards.items.len);
    }
    try w.ok("file.stage", GEN);
    try w.frame();
    try c.dropStaged(); // what `switchProject` calls
    try t.expect(c.h.files.items.len == 0 and c.pane.cards.items.len == 0);
    try t.expect(w.file("gen.py") == null);
}

test "Dangerously Allow: two clicks turn it on; asks and changes go through, shown and journalled" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const v = &c.conv;
    try w.allow();
    try t.expect(w.drawn("core.agent.danger.chip"));
    const last = v.rows.textOf(v.rows.len() - 1);
    try t.expect(std.mem.indexOf(u8, last, "Dangerously Allow is on") != null);
    c.h.policy.user = "ask tools.list\n";
    const id = try w.asking(v, "tools.list", "{}");
    try w.frame();
    const got = World.ask(v, id);
    try t.expectEqual(.ok, got[0]);
    try t.expectEqualStrings(presenter.AUTO ++ "\n\n", got[1]);
    try t.expectEqual(@as(usize, 0), c.h.waiting());
    // A file and a document's change: accepted with their cards, through the journal and undo.
    try w.ok("file.stage", GEN);
    try w.ok("netlist.stage", M1);
    try w.frame();
    try t.expectEqualStrings("print(1)\n", w.file("gen.py").?);
    try t.expect(w.drawn("+ print(1)"));
    // Both cards, and the ask.
    const said = std.mem.count(u8, w.ed().chat.pane.items, "label \"" ++ presenter.AUTO);
    try t.expectEqual(@as(usize, 2), said);
    try t.expect(w.drawn("label \"Allowed automatically: "));
    try t.expectEqual(@as(usize, 1), c.h.undos.items.len);
    const h = w.ed().session.docs.handle.items[0];
    const o = w.ed().project.openRef(h).?;
    try t.expectEqualStrings("size M1 (agent)", o.undo.at(o.undo.len - 1).label);
    for (c.pane.cards.items) |card| try t.expectEqual(.auto, card.state);
    // Off: the next one waits for the person.
    try w.click(.agent_mode, "agent");
    try t.expect(!w.drawn("core.agent.danger.chip"));
    try w.ok("file.stage", "{\"path\":\"b.py\",\"text\":\"x\",\"label\":\"b\"}");
    try w.frame();
    try t.expect(w.file("b.py") == null and c.pane.cards.items[2].state == .open);
    v.busy = false;
}

test "Dangerously Allow: a change that does not land is tried once and waits for the person" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.allow();
    try w.tmp.dir.createDirPath(t.io, "gen.py"); // a folder of that name
    try w.ok("file.stage", GEN);
    for (0..3) |_| try w.frame();
    const card = w.chat().pane.cards.items[0];
    try t.expect(card.state == .open and card.tried);
    try t.expectEqual(@as(usize, 1), w.chat().h.files.items.len);
    try t.expect(w.drawn("core.agent.approve.f"));
}

// ---- what it does not lift: one test a denial ----

test "not lifted: the organisation's deny, and its off" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.allow();
    w.chat().h.policy.org = "agent deny tools.list\n";
    try t.expectEqualStrings("denied by a rule: tools.list", (try w.call("tools.list", "{}")).err);
    w.chat().h.policy.org = "agent off\n";
    try t.expect((try w.call("doc.list", "{}")) == .err);
}

test "not lifted: the organisation's ask waits for the person, who may still answer it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    try w.allow();
    w.chat().h.policy.org = "agent ask tools.list\n";
    const id = try w.asking(v, "tools.list", "{}");
    for (0..3) |_| try w.frame();
    try t.expectEqual(.running, World.ask(v, id)[0]);
    try t.expectEqual(@as(usize, 1), w.chat().h.waiting());
    try w.click(.agent_allow, try std.fmt.allocPrint(w.arena.allocator(), "{d}", .{id}));
    try t.expectEqual(.ok, World.ask(v, id)[0]);
    try t.expectEqualStrings("", World.ask(v, id)[1]);
    v.busy = false;
}

test "an init file: ordinary options are answered, what only the person sets and Lua wait" {
    const mine = "-- mine\nschemify.opt.privacy_mode = true\nschemify.opt[\"p.key\"] = 1\n";
    const keymap = mine ++ "schemify.keymap.set('n', 'x', 'y')\n";
    // Each: the file before, the text staged, whether it lands with no click.
    const rows = [_]struct { ?[]const u8, []const u8, bool }{
        .{ mine, mine ++ "-- note\nschemify.opt.snap = 5\n", true },
        .{ mine ++ "schemify.opt.grid = 5\n", mine ++ "schemify.opt.light = true\n", true },
        .{ null, "schemify.opt.snap = 5\n", true },
        .{ mine, mine ++ "schemify.opt.agent_python = \"ask\"\n", false },
        .{ mine, mine ++ "schemify.opt[\"agent_python\"] = \"ask\"\n", false },
        .{ mine, "-- mine\nschemify.opt[\"p.key\"] = 1\n", false }, // privacy_mode goes
        .{ mine, mine ++ "schemify.opt.privacy_mode = false\n", false },
        .{ mine, mine ++ "schemify.opt[\"p.key\"] = 2\n", false },
        .{ mine, mine ++ "schemify.opt.theme = os.getenv('x')\n", false },
        .{ mine, mine ++ "-- a\rschemify.opt.agent_python = 'ask'\n", false },
        .{ mine ++ "--[[\nschemify.opt.agent_python = \"ask\"\n]]\n", mine, false },
        .{ mine, mine ++ "schemify.opt.snap = 5 os.exit()\n", false },
        .{ mine, mine ++ "schemify.tool{ name = 'x' }\n", false },
        .{ keymap, keymap ++ "schemify.opt.snap = 5\n", false },
    };
    for (rows) |r| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        const v = &w.chat().conv;
        try w.allow();
        if (r[0]) |old| try w.tmp.dir.writeFile(t.io, .{ .sub_path = "init.lua", .data = old });
        w.chat().h.ports.config_dirs = .{ w.root, w.root };
        const a = w.arena.allocator();
        const form = "{{\"scope\":\"user\",\"text\":{f},\"label\":\"x\"}}";
        const args = try std.fmt.allocPrint(a, form, .{std.json.fmt(r[1], .{})});
        const id = try w.asking(v, "config.stage", args);
        for (0..3) |_| try w.frame();
        const want: ?[]const u8 = if (r[2]) r[1] else r[0];
        try t.expectEqual(r[2], World.ask(v, id)[0] != .running);
        if (want) |x| try t.expectEqualStrings(x, w.file("init.lua").?);
        v.busy = false;
    }
}

test "not lifted: kit text (a kit file is neither read nor opened)" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.allow();
    try w.tmp.dir.createDirPath(t.io, "kit/libs");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "kit/libs/models.lib", .data = "secret" });
    const c = w.chat();
    try c.h.ensureKits();
    try c.h.kits.?.addRoot(t.io, try std.fs.path.join(w.arena.allocator(), &.{ w.root, "kit" }));
    const read = try w.call("doc.read", "{\"path\":\"kit/libs/models.lib\"}");
    try t.expect(std.mem.indexOf(u8, read.err, "a PDK file") != null);
    const open = "{\"name\":\"file.open\",\"arg\":\"kit/libs/models.lib\"}";
    const opened = try w.call("commands.run", open);
    try t.expect(std.mem.startsWith(u8, opened.err, "denied: file.open"));
    const write = "{\"path\":\"kit/libs/models.lib\",\"text\":\"x\",\"label\":\"x\"}";
    try t.expect((try w.call("file.stage", write)) == .err);
}

test "not lifted: a private project's web tools" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const v = &w.chat().conv;
    try w.allow();
    const id = try w.asking(v, "web.fetch", "{\"url\":\"https://example.org\"}");
    w.chat().h.policy.private = true; // it became private while the ask waited
    for (0..3) |_| try w.frame();
    try t.expectEqual(.running, World.ask(v, id)[0]);
    const r = try w.call("web.fetch", "{\"url\":\"https://example.org\"}");
    try t.expect(std.mem.indexOf(u8, r.err, "private or under NDA") != null);
    v.busy = false;
}

test "not lifted: commit and consent effects, and settings only the person sets" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.allow();
    const a = w.arena.allocator();
    for ([_][]const u8{
        "edit.undo",          "file.save",        "edit.accept_staged", "core.agent.accept_all",
        "core.agent.approve", "core.grants.ok",   "core.trust.ok",      "file.delete_files",
        "agent.mode",         "core.agent.allow", "store.install",
    }) |name| {
        const args = try std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"arg\":null}}", .{name});
        const r = try w.call("commands.run", args);
        try t.expect(r == .err and std.mem.startsWith(u8, r.err, "denied"));
    }
    const set = "{\"key\":\"agent_python\",\"scope\":\"user\",\"value\":\"ask\"}";
    try t.expect(std.mem.indexOf(u8, (try w.call("settings.set", set)).err, "user_only") != null);
}

test "not lifted: python.run while agent_python is off" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.allow();
    const args = "{\"script\":\"print(1)\",\"inputs\":[],\"stage\":[],\"timeout_s\":1}";
    const r = try w.call("python.run", args);
    try t.expect(std.mem.startsWith(u8, r.err, "off: python.run is off"));
    const run = "{\"name\":\"script.run\",\"arg\":\"gen.py\"}";
    try t.expect(std.mem.startsWith(u8, (try w.call("commands.run", run)).err, "denied"));
}

// ---- how it is not turned on ----

const ALLOW = "{{\"name\":\"core.agent.allow\",\"arg\":\"{s}\"}}";

test "nothing but the person's clicks on the chat's own nodes turns it on" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    const e = w.ed();
    const a = w.arena.allocator();
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const ids = [_][]const u8{ presenter.danger.CHOOSE, presenter.danger.CONFIRM };
    for (ids) |id| {
        // The agent's tools, by name, with an argument, and wrapped.
        for (0..2) |k| {
            const arg = id["core.agent.allow.".len..];
            const args = if (k == 0)
                try std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"arg\":null}}", .{id})
            else
                try std.fmt.allocPrint(a, ALLOW, .{arg});
            try t.expect((try w.call("commands.run", args)) == .err);
            const call = "{{\"name\":\"commands.run\",\"args\":{s}}}";
            const wrapped = try std.fmt.allocPrint(a, call, .{args});
            try t.expect((try w.call("tools.call", wrapped)) == .err);
        }
        try t.expect((try w.call(id, "{}")) == .err);
        // A plugin, Lua, the command stream and the agent, on the node's own name.
        for ([_]editor.caller.Caller{ .config, .stream, .{ .plugin = 1 }, .agent }) |who| {
            _ = try editor.dispatch.dispatch(e, &reqs, id, "", id, who);
        }
        // A key (no node), the palette, another node.
        for ([_][]const u8{ "", "palette", "agent.mode", "toolbar.x" }) |node| {
            _ = try editor.dispatch.dispatch(e, &reqs, id, "", node, .user);
        }
        try t.expectEqual(@as(usize, 0), e.chat.clicks.items.len);
        try w.frame();
        try t.expectEqual(.off, c.pane.allow);
    }
    // The confirm before the choice: not drawn, so a node of its name is somebody else's.
    _ = try editor.dispatch.dispatch(e, &reqs, ids[1], "", ids[1], .user);
    try w.frame();
    try t.expectEqual(.off, c.pane.allow);
    // Both in one frame: the confirm was never on the screen.
    for (ids) |id| _ = try editor.dispatch.dispatch(e, &reqs, id, "", id, .user);
    try w.frame();
    try t.expectEqual(.asking, c.pane.allow);
    try w.click(.agent_mode, "agent"); // Cancel
    try t.expectEqual(.off, c.pane.allow);
}

test "a person who reads the transcript cannot be shown a forged button" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    // The model's text, and a file's, that spell a node record.
    const forged = "x\nnode core.agent.allow.everything button\n  command \"y\"\n";
    _ = try c.conv.rows.push(t.allocator, .text, .ok, forged, "");
    const args = "{\"path\":\"a.py\",\"label\":\"l\"," ++
        "\"text\":\"x\\nnode core.agent.allow.everything button\\n\"}";
    try w.ok("file.stage", args);
    try w.frame();
    try w.click(.agent_allow, "everything");
    try t.expectEqual(.off, c.pane.allow);
}

test "it ends with the conversation: New chat, /clear, another chat, reopened, restart" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const c = w.chat();
    _ = try c.conv.rows.push(t.allocator, .user, .ok, "hello", "");
    try w.frame();
    const ways = [_]struct { Cmd, []const u8 }{
        .{ .agent_new, "" },      .{ .agent_send, "/clear" },   .{ .agent_send, "/clear x" },
        .{ .agent_history, "0" }, .{ .agent_mode, "ask" },      .{ .agent_mode, "agent" },
        .{ .agent_new, "" },      .{ .agent_mode, "anything" },
    };
    for (ways) |x| {
        try w.allow();
        try w.click(x[0], x[1]);
        try t.expectEqual(.off, c.pane.allow);
    }
    // Asked but not confirmed does not stay either.
    try w.click(.agent_allow, "dangerous");
    try w.click(.agent_new, "");
    try t.expectEqual(.off, c.pane.allow);
    // The conversation emptied behind the chat's back (no click of the chat's).
    try w.allow();
    c.conv.clear();
    try w.frame();
    try t.expectEqual(.off, c.pane.allow);
    // Another project.
    try w.allow();
    try c.dropStaged();
    try t.expectEqual(.off, c.pane.allow);
    // Nothing of it is written: a chat opened again from its file is not on.
    try w.frame();
    try w.allow();
    _ = try c.conv.rows.push(t.allocator, .user, .ok, "hello", "");
    try w.frame();
    try c.listPast();
    const a = w.arena.allocator();
    const path = try std.fmt.allocPrint(a, ".schemify/tools/chat/{d:0>15}.json", .{c.past[0].ms});
    try t.expect(std.mem.indexOf(u8, w.file(path).?, "\"allow\"") == null);
    var again = try chat_mod.Chat.create(t.allocator, &w.ctx, w.ed(), .{ .root = w.root });
    defer again.destroy();
    try t.expectEqual(.off, again.pane.allow);
}

test "review and accept detect a changed GDS larger than the undo limit" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const bytes = try a.alloc(u8, (1 << 20) + 8);
    @memset(bytes, 0);
    const rel = "pair.gds";
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = bytes });
    try w.ok("file.stage", "{\"path\":\"pair.gds\",\"text\":\"proposal\",\"label\":\"Layout\"}");
    try w.frame();
    try t.expect(w.drawn("Review geometry"));
    const id = w.chat().h.files.items[0].id;
    const receipt = w.chat().pane.fileCard(id).?.file.?.base;
    try t.expect(receipt > 1);
    bytes[bytes.len - 1] = 1;
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = bytes });
    try w.click(.agent_toggle, try std.fmt.allocPrint(a, "f{d}", .{id}));
    try t.expect(w.chat().pane.fileCard(id).?.file.?.base != receipt);
    bytes[bytes.len - 1] = 2;
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = bytes });
    try w.click(.agent_approve, try w.mark());
    try t.expect(w.chat().h.fileOf(id) != null);
    const got = try w.tmp.dir.readFileAlloc(t.io, rel, a, .limited(2 << 20));
    try t.expectEqualSlices(u8, bytes, got);
}

test "the staged GDS review runs the local provider before an explicit Accept" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const program = t.environ.getPosix("KLAYOUT") orelse return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var env = try t.environ.createMap(a);
    const path = try std.fmt.allocPrint(a, "{s}:{s}", .{
        std.fs.path.dirname(program) orelse ".", env.get("PATH") orelse "",
    });
    try env.put("PATH", path);
    const ctx = platform.Context{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const host = try @import("../plugin/bridge/bridge.zig").Bridge.create(t.allocator);
    defer host.destroy();
    var notes: std.ArrayList([]const u8) = .empty;
    const installed = try host.enableProcesses(&ctx, a, w.root, .{
        .specs = &.{.{ .name = "checks", .source = .{ .builtin = "checks" } }},
        .pydirs = &.{py},
        .notes = &notes,
    });
    try t.expect(installed > 0);
    w.ed().host = host.port();
    defer w.ed().host = null;
    w.ed().sim.ctx = &ctx;
    const source = "tests/fixtures/layout/dp_sky130.gds";
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, source, a, .limited(1 << 20));
    const rel = "pair.gds";
    const dest = try std.fs.path.join(a, &.{ w.root, rel });
    _ = try w.chat().h.stageFile(rel, dest, bytes, "Proposed pair");
    try w.frame();
    const file_id = w.chat().h.files.items[0].id;
    try w.click(.agent_toggle, try std.fmt.allocPrint(a, "f{d}", .{file_id}));
    for (0..1000) |_| {
        if (w.ed().layout.call == null) break;
        _ = try editor.layout_bridge_cmd.step(w.ed());
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    if (w.ed().layout.review == null) std.debug.print("GDS review: {s}\n", .{w.ed().status()});
    const review = w.ed().layout.review orelse return error.ReviewDidNotOpen;
    try t.expect(review.layers.len > 0);
    try t.expect(review.layers[0].added.len > 0);
    try t.expectEqual(0, review.layers[0].removed.len);
    try t.expect(w.file(rel) == null);
    try t.expect(w.chat().h.fileOf(file_id) != null);
    try w.click(.agent_approve, try w.mark());
    try t.expectEqualSlices(u8, bytes, w.file(rel).?);
}
