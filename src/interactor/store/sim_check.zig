//! Check of a simulator (`sim.probe` with a simulator in the form): a resistor divider written in
//! its netlist language by the plugin that writes every netlist, run as Simulate would run it,
//! here or on its ssh host, and read back. Only 0.5 V says it works. It runs on the person's
//! click, from the form as typed, saved or not, and over frames: the window never waits.
//!
//! Memory: one run's, in the check's arena. A failure is its text; `error.OutOfMemory` the only
//! error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");
const run = @import("../run/run.zig");
const run_entity = @import("../../entity/run/run.zig");

/// Longest wait: a program that starts and never ends is stopped, and says so.
const TIMEOUT_MS = 60_000;
/// Where it runs in the project, beside the runs.
const DIR = ".schemify/runs/simulator-check";

/// The divider's output as a bench would measure it.
const BENCH =
    \\schemify 1 shbench
    \\
    \\output vout ymax(v(out))
    \\
;

/// What to check: the simulator as the form says it.
pub const In = struct {
    /// The simulator's description; its texts and `command`'s outlive the check.
    sim: *const run.SimDesc,
    command: run.tools.Command,
    host: []const u8,
    /// The project: the plugin writes in it only.
    root: []const u8,
    deck: ?run.deck.Door,
    python_path: []const []const u8,
    ssh: []const u8 = "ssh",
};

/// Whether it works, and the sentence that says so.
pub const Answer = struct { works: bool, text: []const u8 };

/// A check in flight. Pinned: create with `create`, free with `destroy`.
pub const Check = struct {
    arena: std.heap.ArenaAllocator,
    gpa: Allocator,
    ctx: platform.Context,
    plan: run_entity.Plan = .{},
    jobs: run_entity.Jobs,
    results: run_entity.Results = undefined,
    finished: std.ArrayList(u32) = .empty,
    runner: run.Runner = undefined,

    /// Starts checking `in` (its texts are the caller's in `keep`, which the check takes over).
    pub fn create(
        gpa: Allocator,
        ctx: *const platform.Context,
        keep: std.heap.ArenaAllocator,
        in: In,
    ) !*Check {
        assert(in.root.len > 0);
        const c = try gpa.create(Check);
        c.* = .{ .arena = keep, .gpa = gpa, .ctx = ctx.*, .jobs = .init(gpa) };
        errdefer {
            c.jobs.deinit(gpa);
            c.arena.deinit();
            gpa.destroy(c);
        }
        const a = c.arena.allocator();
        var why: std.ArrayList(u8) = .empty;
        var d = try doc.Document.fromText(gpa, BENCH, 1, &why);
        defer d.deinit(gpa);
        var err: run_entity.PlanError = .{};
        c.plan = try run_entity.plan.read(a, &d, &err);
        _ = try c.jobs.push(gpa, .{}, &err);
        c.results = try .init(gpa, &c.plan, @splat(0));
        errdefer c.results.deinit(gpa);
        c.runner = .init(&c.ctx, .{
            .sim = in.sim,
            .command = in.command,
            .deck = in.deck,
            .python_path = in.python_path,
            .dir = try std.fs.path.join(a, &.{ in.root, DIR }),
            .cache = try std.fs.path.join(a, &.{ in.root, ".schemify/build" }),
            .host = if (in.host.len > 0) in.host else null,
            .timeout_ms = TIMEOUT_MS,
            .ssh = in.ssh,
        });
        try c.runner.submit(&c.jobs, &c.results, 0, try deck(a, in.sim.grammar), &.{});
        return c;
    }

    /// Stops what runs and frees everything.
    pub fn destroy(c: *Check) void {
        const gpa = c.gpa;
        c.runner.deinit();
        c.results.deinit(gpa);
        c.jobs.deinit(gpa);
        c.finished.deinit(gpa);
        c.arena.deinit();
        gpa.destroy(c);
    }

    /// One look: null while it runs, then whether it works, and the sentence (the check's).
    pub fn poll(c: *Check) !?Answer {
        try c.runner.poll(&c.plan, &c.jobs, &c.results, &c.finished);
        if (c.runner.busy()) return null;
        assert(c.jobs.len() == 1);
        if (c.jobs.state.items[0] != .done) {
            const m = c.results.error_message.items;
            const text = if (m.len > 0) try saysOf(c.arena.allocator(), m[0]) else "It did not run";
            return .{ .works = false, .text = text };
        }
        const v = c.results.valueOf(0, 0) orelse
            return .{ .works = false, .text = "it ran, and gave no voltage of net `out`" };
        const a = c.arena.allocator();
        const ok = @abs(v - 0.5) < 1e-3;
        const what = "1 V over two 1 kΩ resistors gave ";
        if (ok) return .{ .works = true, .text = "It works: " ++ what ++ "0.5 V" };
        const text = try std.fmt.allocPrint(a, "It ran, but " ++ what ++ "{d} V, not 0.5 V", .{v});
        return .{ .works = false, .text = text };
    }
};

/// A run's failure `text` as the check says it: without the check's own directory, and a missing
/// raw file as what that means of a program that may be no simulator.
fn saysOf(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const at = std.mem.lastIndexOf(u8, text, " (see ") orelse text.len;
    const why = text[0..at];
    if (!std.mem.startsWith(u8, why, "no raw file (")) return why;
    const cut = std.mem.indexOf(u8, why, "): ") orelse why.len;
    const last = std.mem.trim(u8, why[@min(cut + 3, why.len)..], " ");
    const none = "It ran, but wrote no result: is it this simulator?";
    if (last.len == 0) return none;
    return std.fmt.allocPrint(a, none ++ " It said: {s}", .{last});
}

test "a check's failure names no directory of its own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none = "It ran, but wrote no result: is it this simulator?";
    const raw = "no raw file (No such file):  (see /p/0)";
    try std.testing.expectEqualStrings(none, try saysOf(a, raw));
    const said = try saysOf(a, "no raw file (No such file): bad card (see /p/0)");
    try std.testing.expectEqualStrings(none ++ " It said: bad card", said);
    const f = "`ngspice` exited with status 1: no such model";
    try std.testing.expectEqualStrings(f, try saysOf(a, f ++ " (see /p/0)"));
}

/// The divider's script, written for `grammar`.
fn deck(a: Allocator, grammar: []const u8) Allocator.Error![]const u8 {
    assert(grammar.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\import sprack
        \\c = sprack.Circuit("Schemify checks this simulator")
        \\c.V("1", "in", "0", "1")
        \\c.R("1", "in", "out", "1k")
        \\c.R("2", "out", "0", "1k")
        \\c.op()
        \\c.write("netlist.cir",
    );
    try out.append(a, ' ');
    try json.writeStr(grammar, a, &out); // a JSON string is a Python string too
    try out.appendSlice(a, ")\n");
    return out.items;
}
