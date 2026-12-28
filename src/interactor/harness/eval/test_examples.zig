//! Every example of `tools.records` run as the model would run it (harness-plan E1): the example
//! is what the prompt and each argument error teach, so a wrong one costs every session a failed
//! call. The calls go through the real door over `data/evals/fixtures/examples`, the project the
//! examples name, in the catalogue's order, with ngspice, SPRack and cktImg (`nix develop`; the
//! test skips without them). The work an example starts is waited for, and is judged too.
//!
//! Each example must succeed, or be listed in `EXPECTED` with words of its message and why. A
//! listed example that succeeds, or fails with other words, fails the test: the list never goes
//! stale. An example that succeeds must also show something to the person
//! (`interactor/agent/show.zig`): a summary or a body, with no JSON in it. `SCHEMIFY_EVAL_DUMP=1`
//! prints every example's outcome and what its row shows.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const run_mod = @import("../../run/run.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../commands/editor.zig");
const json = @import("../../../entity/json/json.zig");
const call = @import("../tools/call.zig");
const show = @import("../../agent/show.zig");
const editor_stage = @import("../tools/editor_stage.zig");
const editor_ui = @import("../tools/editor_ui.zig");
const Draw = @import("../tools/test_draw_plugin.zig").Draw;
const fakes = @import("fakes.zig");
const session = @import("session.zig");
const drive = @import("drive.zig");
const Layout = @import("layout_provider.zig").Layout;

const CELL = "ota/ota.shcomp";
const PROJECT = "src/interactor/harness/data/evals/fixtures/examples";
/// 2 ms frames the work of one example may take.
const TICKS_MAX = 30_000;

/// An example that fails here: words of its message, and why that is right (or who fixes it).
const Fails = struct { []const u8, []const u8, []const u8 };

const CONFIG = "no config in this run";
const DOOR = "the plugin door cannot start jobs";
const EXPECTED = [_]Fails{
    .{ "netlist.translate", DOOR, "a long plugin job: the tests' plugin door has no `start`" },
    .{ "netlist.to_script", DOOR, "as netlist.translate" },
    .{ "waves.show", "no simulator rig", "the wave view needs the app's" },
    .{ "pdk.devices", "no library `sky130_fd_pr`", "the fixture has no kit" },
    .{ "ui.screenshot", "screenshot", "there is no window" },
    .{ "settings.list", CONFIG, "tools/test_config.zig has one" },
    .{ "settings.set", CONFIG, "as settings.list" },
    .{ "keymap.list", CONFIG, "as settings.list" },
    .{ "config.read", "no project init file", "as settings.list" },
    .{ "config.stage", "no project init file", "as settings.list" },
    .{ "python.run", "python.run is off", "off until the person turns it on" },
    .{ "web.fetch", "Failed to connect", "a closed local port: nothing leaves the machine" },
    .{ "artifact.read", "no artifact `a1b2`", "an id is a session's own" },
    .{ "gate.infeasible", "meets `vend`: it is feasible", "tools/test_analog.zig has one" },
    .{ "waves.noise", "no noise analysis", "tools/test_analog.zig has one" },
    .{ "skill.read", "no skill of that name", "core ships none" },
};

fn expected(tool: []const u8) ?Fails {
    for (EXPECTED) |f| if (std.mem.eql(u8, f[0], tool)) return f;
    return null;
}

/// The door of the examples: the real executors, editor, simulator and drawing plugins; the
/// recording store and command doors.
const Rig = struct {
    w: session.World,
    e: editor.Editor,
    reqs: editor.apply.Reqs = .empty,
    stage: editor_stage.EditorStage(editor),
    ui: editor_ui.EditorUi(editor),
    store: fakes.Store = .{},
    door: fakes.Door = .{},
    draw: Draw,
    layout: Layout,
    h: call.Harness,

    fn init(r: *Rig, sprack: []const u8) !void {
        r.* = .{
            .w = undefined,
            .e = undefined,
            .stage = undefined,
            .ui = .{ .e = &r.e },
            .draw = undefined,
            .layout = undefined,
            .h = undefined,
        };
        try r.w.init();
        const a = r.w.arena.allocator();
        for ([_][]const u8{ "PATH", "LD_LIBRARY_PATH" }) |k| {
            if (t.environ.getPosix(k)) |v| try r.w.env.put(k, v);
        }
        try r.w.env.put("HOME", r.w.root); // nothing of the person's is read
        try r.w.env.put("SCHEMIFY_SPRACK", sprack);
        try r.w.copyFixture(PROJECT);
        r.e = try drive.openEditor(r.w.root);
        r.stage = .{ .e = &r.e, .reqs = &r.reqs, .root = r.w.root, .io = t.io };
        const abs = try std.fs.path.join(a, &.{ r.w.root, CELL });
        const opened = try editor.stage_port.open(&r.e, a, abs, CELL, r.w.read(CELL).?);
        try t.expect(opened == null);
        r.draw = (try Draw.start(t.allocator, a, t.io, r.w.root, &r.w.env)).?;
        try r.draw.startSprack(a, t.io, &r.w.env);
        try r.layout.init(a, &r.draw, r.w.root, &r.w.env);
        r.h = r.w.harness(.{
            .root = "",
            .unattended = .yes,
            .stage = r.stage.port(),
            .ui = r.ui.port(),
            .store = r.store.port(),
            .door = r.door.port(),
            .plugin = r.layout.door(),
            .dyn = &r.draw.dyn,
            .sim = .{
                .desc = run_mod.tools.builtin("ngspice").?,
                .python_path = try a.dupe([]const u8, &.{sprack}),
            },
        });
    }

    fn deinit(r: *Rig) void {
        r.h.deinit();
        r.draw.deinit();
        r.reqs.deinit(t.allocator);
        r.e.deinit();
        r.w.deinit();
    }

    /// The person rejects what an example staged: the next one is about the project itself, not a
    /// staged edit of another's.
    fn reject(r: *Rig) !void {
        for (r.e.session.docs.handle.items) |h| {
            while (true) { // ends: each pass drops the newest stage
                const list = doc.requests.stages(&r.e.project, h);
                if (list.len == 0) break;
                try editor.apply.pushReq(&r.e, &r.reqs, h, .{ .reject = list[list.len - 1].id });
                try t.expect(try editor.apply.applyReqs(&r.e, &r.reqs));
            }
        }
    }

    /// Calls `row`'s example and waits for the work it started: what it answered or ended with.
    fn example(r: *Rig, row: *const toolcenter.Tool) !session.Res {
        const a = r.w.arena.allocator();
        // A fetch of the example page would leave the machine: a closed local port instead.
        const closed = "{\"url\":\"http://127.0.0.1:1/x\",\"offset\":null}";
        const args = if (std.mem.eql(u8, row.name, "web.fetch")) closed else row.example;
        const task = r.h.tasks.next;
        const got = try r.h.call(a, row.name, args);
        for (0..TICKS_MAX) |_| {
            if (r.h.jobs.items.len == 0) break;
            try r.h.tick();
            try t.io.sleep(.fromMilliseconds(2), .awake);
        } else return error.WorkNeverEnded;
        try r.reject();
        if (r.h.tasks.find(task)) |k| return .{ .content = k.out, .failed = k.state != .done };
        return .{ .content = try got.content(a), .failed = !got.ok() };
    }
};

/// Whether `got` is what `row`'s example must do; prints what is not.
fn judged(row: *const toolcenter.Tool, got: session.Res) bool {
    const head = got.content[0..@min(got.content.len, 240)];
    const dump = t.environ.getPosix("SCHEMIFY_EVAL_DUMP") != null;
    if (dump) std.debug.print("EXAMPLE {s} {s}: {s}\n", .{
        row.name, if (got.failed) "FAILS" else "ok", head,
    });
    const want = expected(row.name);
    const right = if (want) |f| got.failed and session.has(got.content, f[1]) else !got.failed;
    if (!right) std.debug.print("{s}: its example {s} ({s}): {s}\n", .{
        row.name,
        if (got.failed) "fails" else "succeeds",
        if (want) |f| f[1] else "listed nowhere",
        head,
    });
    return right;
}

/// What the row of `tool`'s example shows of its result.
fn shown(a: std.mem.Allocator, tool: *const toolcenter.Tool, content: []const u8) ![]const u8 {
    var tree: json.Tree = .empty;
    const args = (try json.parse(&tree, a, tool.example)).ok;
    return show.project(a, tool.ui, &tree, args, content);
}

/// Whether `text`, a row's `show`, is worth showing: a line or a body, and no JSON in either (a
/// summary's field that names a container, a body that fell back to the raw text).
fn readable(tool: []const u8, text: []const u8) bool {
    const body = if (std.mem.cutScalar(u8, text, '\n')) |c| std.mem.trim(u8, c[1], "\n") else "";
    const json_like = for ([_][]const u8{ "{\"", "\":", "\",\"" }) |m| {
        if (std.mem.indexOf(u8, body, m) != null) break true;
    } else false;
    const ok = body.len > 0 and !json_like;
    if (!ok) std.debug.print("{s}: its row shows {s}: {s}\n", .{
        tool, if (json_like) "JSON" else "nothing", text,
    });
    return ok;
}

test "eval: every example of tools.records runs, or fails as it is listed" {
    const sprack = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const path = t.environ.getPosix("PATH") orelse return error.SkipZigTest;
    if (!onPath(path, "ngspice")) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(sprack);
    defer r.deinit();
    // The saved run the wave and result reads are about, before its place in the order.
    const first = try r.example(toolcenter.table.find("sim.run").?);
    try t.expect(!first.failed);
    var bad: usize = 0;
    for (toolcenter.table.FILE_ORDER) |i| {
        const row = &toolcenter.table.CORE[i];
        const got = try r.example(row);
        bad += @intFromBool(!judged(row, got));
        if (got.failed) continue;
        const text = try shown(r.w.arena.allocator(), row, got.content);
        bad += @intFromBool(!readable(row.name, text));
        if (t.environ.getPosix("SCHEMIFY_EVAL_DUMP") == null) continue;
        std.debug.print("SHOW {s}\n{s}\n\n", .{ row.name, text });
    }
    for (EXPECTED) |f| try t.expect(toolcenter.table.lookup(f[0]) != null and f[2].len > 0);
    if (bad > 0) return error.ExamplesFail;
}

fn onPath(path: []const u8, program: []const u8) bool {
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (dirs.next()) |d| {
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ d, program }) catch continue;
        if (std.Io.Dir.cwd().access(t.io, p, .{})) |_| return true else |_| {}
    }
    return false;
}
