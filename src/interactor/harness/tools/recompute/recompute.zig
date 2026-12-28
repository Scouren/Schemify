//! The recompute tools: a block and a gate in, the gate's deciding numbers re-derived from raw data
//! (raw files, the frozen bench, the exported GDS, the kit tools' own reports) and a verdict out,
//! never from the agent's report or a run's own summary.
//!
//! Every file a recompute reads goes through the kit refusal (`reads.resolve`): a kit path,
//! or one outside the project, reads as missing. Results are numbers and design names.
//!
//! The verdict: `pass` (the gate's condition holds on raw data), `fail` (it does not, or a
//! reported number differs from the re-measured one), `open` (the evidence is missing or
//! stale: never a pass). `gate.check` runs every recompute its gate names and is green only
//! when all pass. Everything lives in the call's arena.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../../../entity/json/json.zig");
const platform = @import("../../../platform/platform.zig");
const toolcenter = @import("../../../../entity/toolcenter/toolcenter.zig");
const entity = @import("../../../../entity/harness/harness.zig");
const call_mod = @import("../call.zig");
const reads = @import("../reads.zig");
const gate_state = @import("../gate_state.zig");
const reply = @import("../reply.zig");
const specs = @import("specs.zig");
const modes = @import("modes.zig");
const signal = @import("signal.zig");
const design = @import("design.zig");
const layout = @import("layout.zig");
const flow = entity.flow;
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Obj = reply.Obj;
const Arr = reply.Arr;
const LIST_MAX = reply.LIST_MAX;

/// Reasons one recompute keeps (the result shows `LIST_MAX`).
const WHY_MAX: usize = 4 * LIST_MAX;

/// The recompute names, one per name the stage definitions use; `run` has a body for each.
pub const NAMES = [_][]const u8{
    "recompute.bench",       "recompute.yield",      "recompute.center",
    "recompute.equivalence", "recompute.assertions", "recompute.sndr",
    "recompute.em",          "recompute.freeze",     "recompute.burndown",
    "recompute.widths",      "recompute.lookups",    "recompute.labels",
    "recompute.drc",         "recompute.lvs",        "recompute.coupling",
};

pub const Verdict = enum { pass, fail, open };

/// The reasons a recompute collects: any fail fails, else any open is open, else pass.
pub const Why = struct {
    lines: std.ArrayList([]const u8) = .empty,
    failed: bool = false,
    opened: bool = false,

    pub fn fail(w: *Why, a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!void {
        w.failed = true;
        try w.add(a, try std.fmt.allocPrint(a, f, args));
    }

    pub fn open(w: *Why, a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!void {
        w.opened = true;
        try w.add(a, try std.fmt.allocPrint(a, f, args));
    }

    fn add(w: *Why, a: Allocator, line: []const u8) Allocator.Error!void {
        assert(line.len > 0);
        if (w.lines.items.len < WHY_MAX) try w.lines.append(a, line);
    }

    pub fn verdict(w: *const Why) Verdict {
        assert(!(w.failed or w.opened) or w.lines.items.len > 0);
        return if (w.failed) .fail else if (w.opened) .open else .pass;
    }
};

/// One recompute's answer: its verdict, the result object's JSON text and its first reason.
pub const Outcome = struct {
    verdict: Verdict,
    json: []const u8,
    first: []const u8,

    /// `<tool> <verdict>[: <first reason>]`, for the gate's note.
    pub fn summary(o: Outcome, a: Allocator, name: []const u8) Allocator.Error![]const u8 {
        if (o.first.len == 0) return std.fmt.allocPrint(
            a,
            "{s} {s}",
            .{ name, @tagName(o.verdict) },
        );
        return std.fmt.allocPrint(a, "{s} {s}: {s}", .{ name, @tagName(o.verdict), o.first });
    }
};

/// The block a recompute works on, and how it reads the project.
pub const Rc = struct {
    h: *const Harness,
    a: Allocator,
    io: Io,
    name: []const u8,
    /// Project-relative cell path (`.shcomp`, or the system's `.shbench`).
    cell: []const u8,
    stem: []const u8,
    /// The gate whose thresholds apply.
    gate: []const u8,
    /// Project-relative `.shbench` paths: the cell if it is one, its frozen benches, and
    /// `<stem>_*.shbench` beside the cell; sorted, distinct.
    benches: []const []const u8,

    /// The bytes of project file `rel` through the kit refusal, or the reason.
    pub fn read(rc: *const Rc, rel: []const u8) Allocator.Error!platform.Res([]u8) {
        const path = switch (try reads.resolve(rc.h, rc.a, rel)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        };
        return switch (try platform.fs.read(rc.io, rc.a, path)) {
            .ok => |b| .{ .ok = b },
            .err => |e| .{ .err = try std.fmt.allocPrint(rc.a, "{s}: {s}", .{ rel, e }) },
        };
    }

    /// `rel` as bytes, empty when refused or unreadable.
    pub fn text(rc: *const Rc, rel: []const u8) Allocator.Error![]const u8 {
        return switch (try rc.read(rel)) {
            .ok => |b| b,
            .err => "",
        };
    }

    /// The modification time of `rel` (ns), through the kit refusal.
    pub fn mtime(rc: *const Rc, rel: []const u8) Allocator.Error!?i96 {
        const path = switch (try reads.resolve(rc.h, rc.a, rel)) {
            .ok => |p| p,
            .err => return null,
        };
        const st = Io.Dir.cwd().statFile(rc.io, path, .{}) catch return null;
        return st.mtime.nanoseconds;
    }

    /// The entries of kind `kind` directly in project directory `dir`, project-relative,
    /// sorted; nothing for a refused or missing directory.
    pub fn list(
        rc: *const Rc,
        dir: []const u8,
        kind: Io.File.Kind,
    ) Allocator.Error![]const []const u8 {
        const path = switch (try reads.resolve(rc.h, rc.a, dir)) {
            .ok => |p| p,
            .err => return &.{},
        };
        var d = Io.Dir.cwd().openDir(rc.io, path, .{ .iterate = true }) catch return &.{};
        defer d.close(rc.io);
        var out: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        // Bounded by the directory's entries.
        while (it.next(rc.io) catch null) |e| {
            if (e.kind != kind) continue;
            const trimmed = std.mem.trimEnd(u8, dir, "/");
            try out.append(rc.a, try std.fmt.allocPrint(rc.a, "{s}/{s}", .{ trimmed, e.name }));
        }
        std.mem.sort([]const u8, out.items, {}, lessThan);
        return out.items;
    }

    /// The outcome of `tool` with reasons `why` and the numbers object `numbers` (its
    /// members after `tool`, `verdict`, `why`; `{}` for none).
    pub fn outcome(
        rc: *const Rc,
        name: []const u8,
        why: *const Why,
        numbers: []const u8,
    ) Allocator.Error!Outcome {
        assert(std.mem.startsWith(u8, name, "recompute."));
        assert(numbers.len >= 2);
        assert(numbers[0] == '{');
        const v = why.verdict();
        var o = try Obj.begin(rc.a);
        try o.str("tool", name);
        try o.str("verdict", @tagName(v));
        var w: Arr = .{ .a = rc.a };
        for (why.lines.items) |l| try w.pushStr(l);
        try o.raw("why", try w.end());
        if (numbers.len > 2) {
            try o.out.append(rc.a, ',');
            try o.out.appendSlice(rc.a, numbers[1 .. numbers.len - 1]);
        }
        const first = if (why.lines.items.len > 0) why.lines.items[0] else "";
        return .{ .verdict = v, .json = try o.end(), .first = first };
    }
};

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// The block `name` of the gate state, for `gate`; or the reason.
pub fn load(
    h: *const Harness,
    a: Allocator,
    name: []const u8,
    gate: []const u8,
) Allocator.Error!platform.Res(Rc) {
    assert(h.ports.ctx != null);
    const s = switch (try gate_state.state(h, a)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    var cell: ?[]const u8 = null;
    for (s.blocks) |b| if (std.mem.eql(u8, b[0], name)) {
        cell = b[1];
    };
    const c = cell orelse return .{ .err = try gate_state.noBlock(a, name) };
    var rc = of(h, a, name, c, gate);
    const stem = rc.stem;
    var benches: std.ArrayList([]const u8) = .empty;
    if (std.mem.endsWith(u8, c, ".shbench")) try benches.append(a, c);
    for (s.benches) |b| {
        if (!std.mem.eql(u8, b[0], name) or !std.mem.endsWith(u8, b[1], ".shbench")) continue;
        try benches.append(a, b[1]);
    }
    const dir = std.fs.path.dirname(c) orelse "";
    const beside = if (dir.len == 0)
        try std.fmt.allocPrint(a, "{s}_*.shbench", .{stem})
    else
        try std.fmt.allocPrint(a, "{s}/{s}_*.shbench", .{ dir, stem });
    try benches.appendSlice(a, try gate_state.freezeFiles(h, a, beside, name, stem));
    std.mem.sort([]const u8, benches.items, {}, lessThan);
    var n: usize = 0;
    for (benches.items) |b| {
        if (n > 0 and std.mem.eql(u8, benches.items[n - 1], b)) continue;
        benches.items[n] = b;
        n += 1;
    }
    assert(c.len > 0);
    assert(name.len > 0);
    rc.benches = benches.items[0..n];
    return .{ .ok = rc };
}

/// Block `name` of cell `cell` for `gate`, its benches not looked up.
pub fn of(
    h: *const Harness,
    a: Allocator,
    name: []const u8,
    cell: []const u8,
    gate: []const u8,
) Rc {
    assert(h.ports.ctx != null);
    const base = std.fs.path.basename(cell);
    const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
    return .{
        .h = h,
        .a = a,
        .io = h.ports.ctx.?.io,
        .name = name,
        .cell = cell,
        .stem = if (stem.len > 0) stem else name,
        .gate = gate,
        .benches = &.{},
    };
}

/// The block view over bench `rel` for the run readers: named for its file stem, gate G0.
pub fn ofBench(h: *const Harness, a: Allocator, rel: []const u8) Rc {
    var rc = of(h, a, rel, rel, "G0");
    rc.name = rc.stem;
    return rc;
}

/// A recompute tool called by the agent: `{block, gate}` in, the outcome's object out.
pub fn tool(h: *Harness, a: Allocator, name: []const u8, args: Args) Allocator.Error!Reply {
    assert(std.mem.startsWith(u8, name, "recompute."));
    const no_project = "{s}: needs a project";
    if (h.ports.ctx == null) return .{ .err = try std.fmt.allocPrint(a, no_project, .{name}) };
    const gate = args.str("gate");
    const st = try gate_state.stages(a);
    if (st.gate(gate) == null) return .{ .err = try gate_state.noGate(a, st, gate) };
    const rc = switch (try load(h, a, args.str("block"), gate)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    return .{ .done = (try run(&rc, name)).json };
}

/// Whether `name` is a recompute this build runs.
pub fn known(name: []const u8) bool {
    for (NAMES) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Runs recompute `name` for block `rc` (the dispatch every gate check goes through).
pub fn run(rc: *const Rc, name: []const u8) Allocator.Error!Outcome {
    assert(known(name));
    const eql = std.mem.eql;
    const out = if (eql(u8, name, "recompute.bench"))
        try specs.bench(rc)
    else if (eql(u8, name, "recompute.yield"))
        try specs.yieldBound(rc)
    else if (eql(u8, name, "recompute.center"))
        try specs.center(rc)
    else if (eql(u8, name, "recompute.equivalence"))
        try modes.equivalence(rc)
    else if (eql(u8, name, "recompute.assertions"))
        try modes.assertions(rc)
    else if (eql(u8, name, "recompute.sndr"))
        try signal.sndr(rc)
    else if (eql(u8, name, "recompute.em"))
        try signal.em(rc)
    else if (eql(u8, name, "recompute.freeze"))
        try design.freeze(rc)
    else if (eql(u8, name, "recompute.burndown"))
        try design.burndown(rc)
    else if (eql(u8, name, "recompute.widths"))
        try design.widths(rc)
    else if (eql(u8, name, "recompute.lookups"))
        try design.lookups(rc)
    else if (eql(u8, name, "recompute.labels"))
        try layout.labels(rc)
    else if (eql(u8, name, "recompute.drc"))
        try layout.drc(rc)
    else if (eql(u8, name, "recompute.lvs"))
        try layout.lvs(rc)
    else
        try layout.coupling(rc);
    assert(std.mem.indexOf(u8, out.json, name) != null); // an outcome names its tool
    return out;
}
