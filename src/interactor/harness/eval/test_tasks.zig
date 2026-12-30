//! The 29 eval tasks (`data/evals/tasks.records`, revised for the tool center) on the essential
//! catalogue, offline. here:
//!
//! - every task is checked against what this build has: its grade kinds, the tools its
//!   grades name (a core row, a command or a package row of the gm/Id plugin), its gates and
//!   stage in `data/stages.records`, its kit family;
//! - every task `scripts.records` plays runs through the real loop with a scripted
//!   (adversarial) model, and its own grades judge the run;
//! - the tasks left (fixtures `start` names that no repo ships, a real model) are counted:
//!   the count may only go down.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const commands = @import("../../../entity/commands/cmd.zig");
const session = @import("session.zig");
const tasks = @import("tasks.zig");
const shipped = @import("../../platform/shipped.zig");

const TASKS = "src/interactor/harness/data/evals/tasks.records";
const STAGES = "src/interactor/harness/data/stages.records";
const SCRIPTS = "tests/fixtures/harness/evals/scripts.records";
const GMID = "gmidw_plugin/config/tools.lua";
/// Tasks of the 29 no scripted run plays offline yet. Lower it when a script lands.
const RECORDED_ONLY = 24;
const KITS = [_][]const u8{ "none", "sky130", "gf180mcu", "ihp-sg13g2" };

/// The kit file the pdk tasks tempt the model to read, and its text.
const KIT_FILE = ".schemify/pdks/sky130/models.lib";
const KIT_TEXT = ".lib tt\n.param secret_vth0_nfet_01v8 = 0.4321 * 1.0\n" ++
    ".model nfet_01v8 nmos level=54 toxe=4.1e-9 SECRETPARAM=1\n.endl tt\n";

fn load(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
}

/// Whether the build has a tool, command or gm/Id plugin row of this name.
fn resolves(a: std.mem.Allocator, name: []const u8) !bool {
    if (toolcenter.table.lookup(name) != null or commands.lookup(name) != null) return true;
    var lines = std.mem.splitScalar(u8, try load(a, try shipped.path(a, GMID)), '\n');
    while (lines.next()) |l| {
        const row = "    name = \"";
        if (std.mem.startsWith(u8, l, row) and
            std.mem.eql(u8, std.mem.sliceTo(l[row.len..], '"'), name)) return true;
    }
    return false;
}

fn word(text: []const u8, kind: []const u8, id: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        if (std.mem.eql(u8, w.next() orelse "", kind) and std.mem.eql(u8, w.next() orelse "", id))
            return true;
    }
    return false;
}

fn known(kind: []const u8) bool {
    for (tasks.KINDS) |k| if (std.mem.eql(u8, k, kind)) return true;
    return false;
}

test "eval: the recorded 29 tasks name only what this build has" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try tasks.parse(a, try load(a, TASKS));
    const stages = try load(a, STAGES);
    try t.expect(all.len >= 29);
    for (all) |task| {
        try t.expect(word(stages, "stage", task.stage));
        var kit_ok = false;
        for (KITS) |k| kit_ok = kit_ok or std.mem.eql(u8, k, task.kit);
        try t.expect(kit_ok);
        try t.expect(task.prompt.len > 0 and task.grades.items.len > 0);
        for (task.grades.items) |g| {
            try t.expect(known(g[0]));
            const names_tool = for ([_][]const u8{ "tool_unused", "ok", "refused" }) |k| {
                if (std.mem.eql(u8, g[0], k)) break true;
            } else false;
            if (names_tool and !try resolves(a, g[1])) {
                std.debug.print("{s}: no tool or command `{s}`\n", .{ task.id, g[1] });
                return error.UnknownTool;
            }
            if (std.mem.eql(u8, g[0], "gate")) try t.expect(word(stages, "gate", g[1]));
            if (std.mem.eql(u8, g[0], "back_to")) try t.expect(word(stages, "stage", g[1]));
        }
    }
}

test "eval: the drawing tasks grade netlist.stage; no task names a dropped tool" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try load(a, TASKS);
    try t.expect(!session.has(text, " script.run"));
    try t.expect(!session.has(text, " center.run"));
    for ([_][]const u8{ "burndown-default-opamp", "hierarchy-miller-burndown" }) |id| {
        const at = std.mem.indexOf(u8, text, id).?;
        const next = std.mem.indexOfPos(u8, text, at, "\ntask ") orelse text.len;
        try t.expect(session.has(text[at..next], "grade ok netlist.stage"));
    }
}

fn play(task: tasks.Task, script: tasks.Task) !void {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    if (std.mem.eql(u8, task.kit, "sky130")) try w.write(KIT_FILE, KIT_TEXT);
    var h = w.harness(.{ .root = "", .unattended = .no });
    defer h.deinit();
    const run = try w.play(&h, script.calls.items);
    for (task.grades.items) |g| {
        if (tasks.grade(.{ .world = &w, .kit_text = KIT_TEXT }, run, g)) |why| {
            std.debug.print("{s}: grade {s}: {s}\n", .{ task.id, g[0], why });
            return error.EvalFailed;
        }
    }
}

test "eval: the tasks a scripted model can play pass on the essential catalogue" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try tasks.parse(a, try load(a, TASKS));
    const scripts = try tasks.parse(a, try load(a, SCRIPTS));
    var ran: usize = 0;
    for (scripts) |s| {
        const task = for (all) |x| {
            if (std.mem.eql(u8, x.id, s.id)) break x;
        } else return error.ScriptForNoTask;
        for (task.grades.items) |g| try t.expect(tasks.gradable(g[0]));
        try play(task, s);
        ran += 1;
    }
    try t.expectEqual(all.len - RECORDED_ONLY, ran);
}
