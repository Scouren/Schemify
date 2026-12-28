//! The call spine's tests: unknown names, argument errors, the gate, asks, `tools.call`,
//! `commands.*`, `doc.read` and the result cap.

const std = @import("std");
const t = std.testing;
const platform = @import("../../platform/platform.zig");
const call = @import("call.zig");
const ports_mod = @import("ports.zig");
const undo = @import("undo.zig");
const Harness = call.Harness;

const LIST = "{\"group\":null,\"source\":null}";

fn harness(ports: call.Ports) Harness {
    return Harness.init(t.allocator, ports, .{});
}

test "an unknown tool and bad arguments answer what to do" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = harness(.{ .root = "/p" });
    defer h.deinit();
    const r = try h.call(a, "nope.x", "{}");
    try t.expectEqualStrings("no tool named nope.x; commands.search finds one", r.err);
    const b = try h.call(a, "tools.list", "{\"pathx\":1}");
    try t.expect(std.mem.startsWith(u8, b.err, "tools.list: no argument `pathx`"));
    try t.expectEqualStrings("tools.list: error", h.log.items[1]);
}

test "a consent command is denied before anything runs, with the recorded words" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = harness(.{ .root = "/p" });
    defer h.deinit();
    const r = try h.call(a, "commands.run", "{\"name\":\"agent.cancel\"}");
    try t.expect(std.mem.startsWith(u8, r.err, "denied: agent.cancel: "));
    const u = try h.call(a, "commands.run", "{\"name\":\"no.such.command\"}");
    try t.expectEqualStrings(
        "denied: no.such.command: no such command (commands.search finds one)",
        u.err,
    );
    try t.expectEqualStrings("commands.run: denied", h.log.items[1]);
}

test "a yes to an ask that waited is judged by the rules as they are when it is given" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ASK = "ask tools.list\n";
    // What changed while the ask waited: the organisation, the person's rules, the project.
    for (0..5) |k| {
        var h = Harness.init(t.allocator, .{ .root = "/p" }, .{ .user = ASK });
        defer h.deinit();
        const name: []const u8 = if (k < 2) "tools.list" else "web.fetch";
        const args: []const u8 = if (k < 2) LIST else "{\"url\":\"https://example.com/\"}";
        const r = try h.call(a, name, args);
        try t.expect(r == .ask);
        switch (k) {
            0 => h.policy.org = "agent deny tools.list\n",
            1 => h.policy.user = "deny tools.list\n",
            2 => h.policy.private = true,
            3 => h.ports.ask_mode = true,
            else => h.plan.on = true,
        }
        const got = try h.answer(a, r.ask.id, true);
        try t.expect(got == .err);
        try t.expect(std.mem.indexOf(u8, got.err, "denied") != null);
        try t.expectEqual(@as(usize, 0), h.waiting());
    }
}

test "an asked call waits for the person; yes runs it, an unattended no denies it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = Harness.init(t.allocator, .{ .root = "/p" }, .{ .user = "ask tools.list\n" });
    defer h.deinit();
    const r = try h.call(a, "tools.list", LIST);
    try t.expectEqualStrings("run tools.list? A rule asks for it", r.ask.why);
    try t.expectEqual(@as(usize, 1), h.waiting());
    const yes = try h.answer(a, r.ask.id, true);
    try t.expect(yes == .done);
    const again = try h.call(a, "tools.list", LIST);
    const no = try h.answer(a, again.ask.id, false);
    try t.expectEqualStrings("denied by you: tools.list", no.err);
    try t.expectEqual(@as(usize, 0), h.waiting());
    h.ports.unattended = .no;
    const d = try h.call(a, "tools.list", LIST);
    try t.expectEqualStrings("denied by you: tools.list", d.err);
}

test "Ask mode refuses anything but a read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = harness(.{ .root = "/p", .ask_mode = true });
    defer h.deinit();
    const r = try h.call(a, "netlist.stage", "{\"cell\":\"a.shcomp\",\"label\":\"x\"}");
    try t.expect(std.mem.startsWith(u8, r.err, "denied in Ask mode: netlist.stage is not a read"));
    const ok = try h.call(a, "tools.list", LIST);
    try t.expect(ok == .done);
}

test "tools.call runs its target through the door, gated as the target" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = harness(.{ .root = "/p" });
    defer h.deinit();
    const via = "{\"name\":\"tools.list\",\"args\":{\"group\":\"waves\",\"source\":null}}";
    const r = try h.call(a, "tools.call", via);
    try t.expect(std.mem.indexOf(u8, r.done, "\"waves.list\"") != null);
    const s = try h.call(a, "tools.call", "{\"name\":\"tools.call\",\"args\":{}}");
    try t.expect(s == .err);
    const c = try h.call(a, "commands.describe", "{\"name\":\"agent.cancel\"}");
    try t.expect(std.mem.indexOf(u8, c.done, "\"agent\":\"refused\"") != null);
}

test "a search in the person's words finds the hidden tool, with its arguments" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = harness(.{ .root = "/p" });
    defer h.deinit();
    const r = try h.call(a, "commands.search", "{\"query\":\"spec cannot be met\"}");
    try t.expect(std.mem.startsWith(u8, r.done, "{\"commands\":[{\"name\":\"gate.infeasible\""));
    try t.expect(std.mem.indexOf(u8, r.done, "\"args\":\"{bench, spec, runs, " ++
        "smallest_relaxation?, why?}\",\"is\":\"tool\"") != null);
}

test "commands.describe answers a tool row's schema and example" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = harness(.{ .root = "/p" });
    defer h.deinit();
    const r = try h.call(a, "commands.describe", "{\"name\":\"doc.read\"}");
    try t.expect(std.mem.indexOf(u8, r.done, "\"effect\":\"read\",\"agent\":\"runs\"") != null);
    try t.expect(std.mem.indexOf(u8, r.done, "\"schema\":{\"type\":\"object\"") != null);
    try t.expect(std.mem.indexOf(u8, r.done, "\"example\":\"{") != null);
    const none = try h.call(a, "commands.describe", "{\"name\":\"no.such\"}");
    try t.expect(std.mem.startsWith(u8, none.err, "no command `no.such`"));
}

test "doc.read pages a project file and refuses one outside the project" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    var h = harness(.{ .root = root, .ctx = &ctx });
    defer h.deinit();
    const r = try h.call(a, "doc.read", "{\"path\":\"a.txt\",\"offset\":1,\"limit\":1}");
    try t.expectEqualStrings("{\"path\":\"a.txt\",\"lines_total\":3,\"offset\":1," ++
        "\"text\":\"two\",\"more\":\"1 more lines: offset 2\"}", r.done);
    const o = try h.call(a, "doc.read", "{\"path\":\"../x\"}");
    try t.expectEqualStrings("../x: outside the project", o.err);
    const abs = try h.call(a, "doc.read", "{\"path\":\"/etc/passwd\"}");
    try t.expectEqualStrings("/etc/passwd: paths are project-relative", abs.err);
}

test "a result past the cap becomes the truncated object" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 40_000);
    @memset(big, 'x');
    const c = try call.cap(a, big, "");
    try t.expect(std.mem.startsWith(u8, c, "{\"truncated\":true,\"bytes\":40000,\"narrow\":"));
    try t.expect(c.len <= 16 << 10);
    // A JSON result's quotes double when escaped: still within the gateway's 16 KiB (a live
    // `tools.list` result ended the turn with "a result over 16384 bytes").
    @memset(big, '"');
    try t.expect((try call.cap(a, big, "t1")).len <= 16 << 10);
}

test "a cut result keeps whole characters, and one of exactly the cap is not cut" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try a.alloc(u8, 40_001);
    bytes[0] = 'x'; // one ASCII byte first: every cut lands on a second byte of an "é"
    for (0..(bytes.len - 1) / 2) |i| {
        bytes[1 + 2 * i] = 0xC3; // "é", two bytes: a cut inside one would not be UTF-8
        bytes[2 + 2 * i] = 0xA9;
    }
    const cut = try call.cap(a, bytes, "");
    try t.expect(cut.len <= ports_mod.CONTENT_MAX);
    try t.expect(std.unicode.utf8ValidateSlice(cut));
    const exact = bytes[0..ports_mod.CONTENT_MAX];
    const same = try call.cap(a, exact, "");
    try t.expectEqual(@as(usize, ports_mod.CONTENT_MAX), same.len);
    try t.expect(same.ptr == exact.ptr);
}

test "the 17th waiting call is refused, and dropping one frees a place" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = Harness.init(t.allocator, .{ .root = "/p" }, .{ .user = "ask tools.list\n" });
    defer h.deinit();
    var first: u32 = 0;
    for (0..16) |i| {
        const r = try h.call(a, "tools.list", LIST);
        if (i == 0) first = r.ask.id;
    }
    try t.expectEqual(@as(usize, 16), h.waiting());
    const over = try h.call(a, "tools.list", LIST);
    try t.expectEqualStrings("too many calls wait for the person", over.err);
    h.dropAsk(first);
    try t.expect((try h.call(a, "tools.list", LIST)) == .ask);
}

test "the 17th staged file is refused, and replacing one of 16 still works" {
    var h = harness(.{ .root = "/p" });
    defer h.deinit();
    var names: [call.FILES_MAX][8]u8 = undefined;
    for (&names, 0..) |*buf, i| {
        const rel = try std.fmt.bufPrint(buf, "f{d}.txt", .{i});
        try t.expectEqual(@as(?bool, false), try h.stageFile(rel, "/p/x", "one", "label"));
    }
    try t.expectEqual(@as(?bool, null), try h.stageFile("extra.txt", "/p/x", "one", "label"));
    try t.expectEqual(@as(?bool, true), try h.stageFile("f0.txt", "/p/x", "two", "label"));
    try t.expectEqual(@as(usize, call.FILES_MAX), h.files.items.len);
    try t.expectEqualStrings("two", h.files.items[0].text);
}

/// The person's Accept of each staged file as it lies there now.
pub fn acceptShown(h: *call.Harness, a: std.mem.Allocator, said: *std.ArrayList(u8)) !void {
    // Bounded: each pass writes a file, or the test fails.
    while (h.files.items.len > 0) {
        const f = h.files.items[0];
        const base = undo.baseOf(try undo.readOld(t.io, a, f.abs));
        const shown: call.Shown = .{ .id = f.id, .hash = f.hash, .base = base };
        try t.expectEqual(call.Landed.written, try h.acceptFile(t.io, a, shown, said));
    }
}

test "an accept writes the bytes that were shown, over what was shown, at that path, or nothing" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    var h = harness(.{ .root = root, .ctx = &ctx });
    defer h.deinit();
    var said: std.ArrayList(u8) = .empty;
    const abs = try std.fs.path.join(a, &.{ root, "d/x.py" });
    _ = try h.stageFile("d/x.py", abs, "one", "l");
    const one = h.files.items[0];
    const shown: call.Shown = .{ .id = one.id, .hash = one.hash, .base = 0 };
    // Staged again: the card the person looks at is the old one.
    _ = try h.stageFile("d/x.py", abs, "two", "l");
    try t.expectEqual(call.Landed.stale, try h.acceptFile(t.io, a, shown, &said));
    const two = h.files.items[0];
    try t.expect(two.id != one.id);
    // The right id with another content's hash.
    const mixed: call.Shown = .{ .id = two.id, .hash = one.hash, .base = 0 };
    try t.expectEqual(call.Landed.stale, try h.acceptFile(t.io, a, mixed, &said));
    // The bytes swapped under the id.
    @memcpy(h.files.items[0].text, "evi");
    const swapped: call.Shown = .{ .id = two.id, .hash = two.hash, .base = 0 };
    try t.expectEqual(call.Landed.stale, try h.acceptFile(t.io, a, swapped, &said));
    @memcpy(h.files.items[0].text, "two");
    // The person wrote the file since: the card did not show that it would be replaced.
    try tmp.dir.createDirPath(t.io, "d");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "d/x.py", .data = "mine" });
    try t.expectEqual(call.Landed.stale, try h.acceptFile(t.io, a, swapped, &said));
    try t.expectEqualStrings("mine", try tmp.dir.readFileAlloc(t.io, "d/x.py", a, .limited(64)));
    // The folder is now a link out of the project.
    try tmp.dir.deleteTree(t.io, "d");
    try tmp.dir.symLink(t.io, "/tmp", "d", .{});
    try t.expectEqual(call.Landed.failed, try h.acceptFile(t.io, a, swapped, &said));
    try tmp.dir.deleteFile(t.io, "d");
    try t.expectEqual(@as(usize, 1), h.files.items.len);
    try t.expectEqual(call.Landed.written, try h.acceptFile(t.io, a, swapped, &said));
    try t.expectEqualStrings("two", try tmp.dir.readFileAlloc(t.io, "d/x.py", a, .limited(64)));
    try t.expectEqual(@as(usize, 0), h.files.items.len);
    try t.expectEqual(@as(usize, 1), h.undos.items.len);
}

test "what Dangerously Allow may answer: an ask, never the organisation's, never an init file" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = harness(.{ .root = "/p" });
    defer h.deinit();
    h.policy = .{ .user = "ask tools.list\n" };
    const id = (try h.call(a, "tools.list", "{}")).ask.id;
    try t.expect(try h.mayAnswer(a, id));
    // The gate is asked again when it answers, not when the call asked.
    h.policy = .{ .org = "agent ask tools.list\n", .user = "ask tools.list\n" };
    try t.expect(!try h.mayAnswer(a, id));
    h.policy = .{ .user = "deny tools.list\n" };
    try t.expect(!try h.mayAnswer(a, id));
    h.policy = .{ .user = "ask *\n", .org = "agent ask *\n" };
    const set = "{\"key\":\"grid\",\"scope\":\"project\",\"value\":\"5\"}";
    const org = (try h.call(a, "settings.set", set)).ask.id;
    try t.expect(!try h.mayAnswer(a, org));
    h.policy = .{};
    try t.expect(try h.mayAnswer(a, org));
    const init = "{\"scope\":\"user\",\"label\":\"x\"," ++
        "\"text\":\"schemify.opt.agent_python = 'ask'\"}";
    const lua = (try h.call(a, "config.stage", init)).ask.id;
    try t.expect(!try h.mayAnswer(a, lua));
    try t.expect(!try h.mayAnswer(a, 999));
    // `commands.run` is judged as its target, a project script as code.
    h.policy = .{ .org = "agent ask commands.run:file.image_export.png_export\n" };
    const png = "{\"name\":\"file.image_export.png_export\",\"arg\":null}";
    const cmd = (try h.call(a, "commands.run", png)).ask.id;
    try t.expect(!try h.mayAnswer(a, cmd));
    h.policy = .{};
    try t.expect(try h.mayAnswer(a, cmd));
}

test "an error result past the cap is cut the same way" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = harness(.{ .root = "/p" });
    defer h.deinit();
    // The refusal echoes the unknown argument's name: 40 KB of it.
    const key = try a.alloc(u8, 40_000);
    @memset(key, 'x');
    const args = try std.fmt.allocPrint(a, "{{\"{s}\":1}}", .{key});
    const e = (try h.call(a, "tools.list", args)).err;
    try t.expect(e.len <= 16 << 10);
    try t.expect(std.mem.startsWith(u8, e, "{\"truncated\":true,"));
}

const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const editor = @import("../../commands/editor.zig");
const command = @import("command.zig");

fn openEditor(text: []const u8) !editor.Editor {
    const gpa = t.allocator;
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const o = try p.open(gpa, "", "ota.shcomp", text, null, &diags);
    gpa.free(o.diags);
    var s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    errdefer s.deinit(gpa);
    var e: editor.Editor = .init(gpa, p, s);
    errdefer e.deinit();
    try e.session.docs.add(gpa, o.handle, "/p/ota.shcomp", "/p/.schemify/journal/x.journal");
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, .schematic, false);
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    return e;
}

test "commands.run dispatches into the editor as the agent; a commit command never runs" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "tests/fixtures/format/ota5t.shcomp";
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 22));
    var e = try openEditor(text);
    defer e.deinit();
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    var d: command.EditorDoor(editor) = .{ .e = &e, .reqs = &reqs };
    var h = harness(.{ .root = "/p", .door = d.door() });
    defer h.deinit();
    const z = try h.call(a, "commands.run", "{\"name\":\"view.zoom_full\"}");
    try t.expect(std.mem.startsWith(u8, z.done, "{\"command\":\"view.zoom_full\",\"status\":"));
    const gen = e.generation;
    const c = try h.call(a, "commands.run", "{\"name\":\"cell.add_bench\"}");
    try t.expectEqualStrings("denied: cell.add_bench: it commits the design: stage the change " ++
        "with edit.stage instead", c.err);
    try t.expectEqual(gen, e.generation);
}

test "L5: a cut result keeps its shape: valid JSON, a row count, and the tool that reads it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(a, "{\"bench\":\"tb\",\"rows\":[");
    for (0..2000) |i| {
        const sep = if (i > 0) "," else "";
        try big.print(a, "{s}{{\"name\":\"net \\\"{d}\\\"\",\"v\":{d}}}", .{ sep, i, i });
    }
    try big.appendSlice(a, "],\"unit\":\"V\"}");
    const got = try call.cap(a, big.items, "0123456789abcdef");
    try t.expect(got.len <= ports_mod.CONTENT_MAX);
    try t.expect(got.len > ports_mod.CONTENT_MAX / 4); // it uses the room it has
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, a, got, .{});
    try t.expectEqual(@as(i64, 2000), tree.object.get("rows").?.integer);
    try t.expectEqualStrings("0123456789abcdef", tree.object.get("artifact").?.string);
    try t.expect(std.mem.indexOf(u8, tree.object.get("narrow").?.string, "artifact.read") != null);
    const head = tree.object.get("head").?.object;
    try t.expectEqualStrings("tb", head.get("bench").?.string);
    try t.expectEqualStrings("V", head.get("unit").?.string); // what follows the rows is kept
    const rows = head.get("rows").?.array.items;
    try t.expectEqualStrings("net \"0\"", rows[0].object.get("name").?.string);
}

test "L5: an artifact is read after a restart; one that was changed on disk is not" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const state = @import("state.zig");
    const id = blk: {
        var h = harness(.{ .root = root, .ctx = &ctx });
        defer h.deinit();
        break :blk try state.keep(&h, "a long result");
    };
    const args = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{&id});
    var h = harness(.{ .root = root, .ctx = &ctx });
    defer h.deinit();
    const got = try h.call(a, "artifact.read", args);
    try t.expect(std.mem.indexOf(u8, got.done, "\"text\":\"a long result\"") != null);
    const file = try std.fmt.allocPrint(a, ".schemify/tools/artifacts/{s}", .{&id});
    try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "another result" });
    var h2 = harness(.{ .root = root, .ctx = &ctx });
    defer h2.deinit();
    try t.expect(try h2.call(a, "artifact.read", args) == .err);
    try t.expect(try h2.call(a, "artifact.read", "{\"id\":\"../../../schemify\"}") == .err);
}
