//! `layout.drc`, `layout.erc`, `layout.lvs`, `layout.pex`: the block-centric rows of the core, run
//! through the package that provides capability `layout.check` (no plugin is named here). The row
//! finds the block's exported GDS, writes the cell's netlist as saved (LVS, and PEX when it
//! netlists), asks the provider as a task with file-centric arguments, writes the provider's answer
//! as the check's evidence (`layout/evidence.zig`) and answers the recompute's verdict over it with
//! the rows that say where (`layout_reads.zig`). No provider installed: the row says so.
//!
//! `layout.pex` with `annotate` also stages the extraction (`layout.annotate` is the person's, a
//! commit by effect): `schemify annotate`'s ops go through the editor's stage port, one file at
//! a time, for the person to accept, and only where `edit.stage` would be allowed, at the start
//! and again when the extraction is there.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const layout = @import("../../layout/layout.zig");
const elab = @import("../../../entity/elab/elab.zig");
const netlist = @import("../../netlist/netlist.zig");
const run_mod = @import("../../run/run.zig");
const spines = @import("../../spines/spines.zig");
const import = @import("../../import/import.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const jobs = @import("jobs.zig");
const provider = @import("provider.zig");
const reads = @import("reads.zig");
const recompute = @import("recompute/recompute.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;

/// What a started check remembers for its finish: the row, the block and the hash of the GDS
/// it started on.
pub const After = struct {
    tool: []const u8,
    block: []const u8,
    gds: [64]u8,
    /// The program that runs it.
    program: []const u8 = "",
    /// What that GDS draws over the kit's own cells, as the evidence keeps it (DRC).
    over: Over = .{},
    /// Stage the extraction when it passes.
    annotate: bool = false,
};

/// What a GDS draws over the kit's own cells: a JSON array of `{cell, box_nm}`, and whether all of
/// it was looked at (a kit that lists its cells, a file that is not too large).
pub const Over = struct { json: []const u8 = "[]", checked: bool = false };

fn checkOf(tool: []const u8) layout.evidence.Check {
    if (std.mem.eql(u8, tool, "layout.drc")) return .drc;
    if (std.mem.eql(u8, tool, "layout.erc")) return .erc;
    return if (std.mem.eql(u8, tool, "layout.lvs")) .lvs else .pex;
}

fn gateOf(check: layout.evidence.Check) []const u8 {
    return switch (check) {
        .drc, .erc => "G3",
        .lvs => "G4",
        .pex => "G5",
    };
}

/// The program a check runs on: the one the call names, else the person's step's, else the
/// first installed one that can run it (`layout.setup.toolWord`); null when it is not installed.
fn programOf(
    h: *Harness,
    a: Allocator,
    check: layout.evidence.Check,
    named: ?[]const u8,
) Allocator.Error!?[]const u8 {
    return layout.setup.toolWord(a, try where(h, a), check, named orelse "");
}

/// What a program lookup reads: the person's rows, `PATH` and the kit.
pub fn where(h: *Harness, a: Allocator) Allocator.Error!layout.setup.Where {
    const ctx = h.ports.ctx.?;
    return .{
        .io = ctx.io,
        .table = if (h.ports.config) |c| &c.table else null,
        .path = ctx.environ.get("PATH"),
        .kit = try @import("python_run.zig").kitOf(h, a) orelse .{ .dir = "", .name = "" },
    };
}

/// `,"pdk","kit_dir"` of the project's kit and `,"programs"` of the person's rows, for a
/// provider's request; nothing of a kit when the project uses none.
pub fn kitFields(h: *Harness, a: Allocator, body: *std.ArrayList(u8)) Allocator.Error!void {
    if (h.ports.ctx == null) return;
    const at = try where(h, a);
    try layout.setup.programsJson(a, at, body);
    if (at.kit.name.len == 0) return;
    try body.appendSlice(a, ",\"pdk\":");
    try json.writeStr(at.kit.name, a, body);
    try body.appendSlice(a, ",\"kit_dir\":");
    try json.writeStr(at.kit.dir, a, body);
}

/// The directory of the project's kit; "" when it uses none.
fn kitDir(h: *Harness, a: Allocator) Allocator.Error![]const u8 {
    const k = try @import("python_run.zig").kitOf(h, a) orelse return "";
    return k.dir;
}

/// What GDS `bytes` draws over the kit's own cells.
pub fn overFoundry(h: *Harness, a: Allocator, bytes: []const u8) Allocator.Error!Over {
    const dir = try kitDir(h, a);
    if (dir.len == 0) return .{};
    const r = try layout.foundry.over(h.ports.ctx.?.io, a, bytes, dir);
    const hits = try a.dupe(layout.foundry.Hit, r.hits);
    for (hits) |*x| x.cell = try @import("layout_reads.zig").label(a, x.cell);
    const rows = try layout.foundry.hitsJson(a, hits);
    return .{ .json = rows, .checked = r.checked and !r.cut };
}

/// `foundry.ownShapes` under the project's kit.
pub fn ownShapes(
    h: *Harness,
    a: Allocator,
    bytes: []const u8,
    out: *layout.shapes.Flat,
) Allocator.Error!?[]const u8 {
    const dir = try kitDir(h, a);
    return layout.foundry.ownShapes(h.ports.ctx.?.io, a, bytes, dir, out);
}

const fail = reply.fail;

/// Starts row `t`'s check as a task: `{task, state: running}`, or why not.
pub fn start(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(h.ports.ctx != null);
    assert(std.mem.startsWith(u8, t.name, "layout."));
    const found = provider.find(h, "layout.check") orelse return noProvider(a, t.name);
    const door = h.ports.plugin orelse return noProvider(a, t.name);
    if (door.start == null) return noProvider(a, t.name);
    const check = checkOf(t.name);
    const annotate = check == .pex and eql(args.optStr("annotate") orelse "no", "yes");
    if (annotate) if (noStage(h)) |why| return fail(a, "layout.pex `annotate`: {s}", .{why});
    const b = switch (try recompute.load(h, a, args.str("block"), gateOf(check))) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    switch (try reads.resolve(h, a, b.cell)) {
        .ok => {},
        .err => |e| return .{ .err = e },
    }
    const io = h.ports.ctx.?.io;
    const gds = try layout.runs.gdsRel(a, b.name, b.stem);
    const abs = try std.fs.path.join(a, &.{ h.ports.root, gds });
    const bytes = switch (try platform.fs.read(io, a, abs)) {
        .ok => |x| x,
        .err => {
            const why = "no layout of {s} yet: draw its GDS at {s} first, then {s}";
            return fail(a, why, .{ b.name, gds, t.name });
        },
    };
    const named = args.optStr("tool");
    const program = try programOf(h, a, check, named) orelse return fail(a, "{s}: {s} is not " ++
        "installed: install a {t} program from the store (store.install), or the person names " ++
        "theirs in a program row", .{ t.name, named orelse "a program for it", check });
    const seats: u16 = @intFromBool(jobs.licensed(program));
    const object = std.hash.Wyhash.hash(0, b.name);
    const job = switch (try jobs.open(h, a, t.name, .block, object, seats)) {
        .job => |j| j,
        .refused => |r| return r,
    };
    // Written once no other check of the block runs. Calibre's xRC runs LVS first: PEX takes it
    // along when the cell netlists.
    var net: ?[]const u8 = null;
    if (check == .lvs or check == .pex) switch (try netlistOf(h, a, &b, check == .lvs)) {
        .ok => |rel| net = rel,
        .err => |e| if (check == .lvs) {
            return jobs.abandon(h, job, a, "layout.lvs: {s} does not netlist: {s}", .{ b.cell, e });
        },
    };
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "{\"tool\":");
    try json.writeStr(program, a, &body);
    try body.print(a, ",\"stage\":\"{t}\",\"layout\":", .{check});
    try json.writeStr(gds, a, &body);
    try body.appendSlice(a, ",\"top\":");
    try json.writeStr(b.stem, a, &body);
    if (net) |n| {
        try body.appendSlice(a, ",\"netlist\":");
        try json.writeStr(n, a, &body);
    }
    try kitFields(h, a, &body);
    const at = try where(h, a);
    try layout.setup.stepJson(a, at, check, &body);
    try body.append(a, '}');
    const start_at = door.start.?;
    const ticket = switch (try start_at(door.ctx, a, found.package, found.tool.name, body.items)) {
        .ok => |x| x,
        .err => |e| return jobs.abandon(h, job, a, "{s}: {s}", .{ t.name, e }),
    };
    job.work = .{ .plugin = .{
        .package = found.package,
        .ticket = ticket,
        .after = .{
            .tool = t.name,
            .block = try job.arena.allocator().dupe(u8, b.name),
            .gds = layout.evidence.hashOf(bytes),
            .program = try job.arena.allocator().dupe(u8, program),
            .over = if (check == .drc) try overFoundry(h, job.arena.allocator(), bytes) else .{},
            .annotate = annotate,
        },
    } };
    var key_text: std.ArrayList(u8) = .empty;
    try key_text.appendSlice(a, "{\"block\":");
    try json.writeStr(b.name, a, &key_text);
    try key_text.append(a, '}');
    return jobs.begin(h, job, a, t.name, key_text.items);
}

/// Writes the CDL netlist of `b`'s cell as saved to `lvsSchematicRel` (as the editor's LVS
/// does for the open cell; an equal one again only when `fresh`): its project path, or why it
/// does not netlist.
fn netlistOf(
    h: *Harness,
    a: Allocator,
    b: *const recompute.Rc,
    fresh: bool,
) Allocator.Error!platform.Res([]const u8) {
    const ctx = h.ports.ctx.?;
    const scoped: platform.Context = .{ .io = ctx.io, .gpa = a, .environ = ctx.environ };
    var o = switch (try spines.open.openFile(&scoped, a, h.ports.root, b.cell, 7)) {
        .ok => |x| x,
        .io, .design => |e| return .{ .err = e },
    };
    const env = if (h.ports.sim) |s| s.env else h.ports.env;
    const req: elab.Request = .{ .env = env, .dialect = .cdl };
    const funcs = h.ports.funcs orelse elab.no_funcs;
    const e = switch (try spines.open.elaborateAll(a, &o, o.top, req, funcs)) {
        .ok => |x| x,
        .err => |m| return .{ .err = m },
    };
    if (try run_mod.prepare.gate(a, &e)) |blocked| return .{ .err = switch (blocked) {
        .needs_open => "a cell it reaches does not open",
        .violations => |v| v[0],
    } };
    var scratch: std.heap.ArenaAllocator = .init(h.gpa);
    defer scratch.deinit();
    var text: std.ArrayList(u8) = .empty;
    var map: netlist.NameMap = .{};
    try netlist.emit(a, &scratch, &e, .cdl, &text, &map);
    const rel = try layout.runs.lvsSchematicRel(a, b.name, b.stem);
    const path = try std.fs.path.join(a, &.{ h.ports.root, rel });
    // A PEX start leaves an equal netlist as it is: the LVS result's age is judged by its mtime.
    if (!fresh) switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |old| if (std.mem.eql(u8, old, text.items)) return .{ .ok = rel },
        .err => {},
    };
    if (try platform.fs.writeAtomic(ctx.io, a, path, text.items)) |why| return .{ .err = why };
    return .{ .ok = rel };
}

fn noProvider(a: Allocator, tool: []const u8) Allocator.Error!Reply {
    return fail(a, "{s}: no package provides layout.check: install one from the store " ++
        "(store.install) and reopen the project", .{tool});
}

/// The provider's answer `text` for `after`'s check arrived: written as evidence, then what the
/// readers see in it (the recompute's verdict and reasons, and the rows) is the task's result.
pub fn finish(h: *Harness, job: *jobs.Job, after: After, text: []const u8) Allocator.Error!void {
    const a = job.arena.allocator();
    const gpa = h.gpa;
    const check = checkOf(after.tool);
    const io = h.ports.ctx.?.io;
    const stamped = try layout.evidence.stampOver(a, text, &after.gds, after.over.json);
    if (try layout.evidence.write(io, a, h.ports.root, check, after.block, stamped)) |why| {
        return h.tasks.finish(gpa, job.task, .failed, try std.fmt.allocPrint(a, "{s}: {s}", .{ after.tool, why }));
    }
    const rc = switch (try recompute.load(h, a, after.block, gateOf(check))) {
        .ok => |x| x,
        .err => |e| return h.tasks.finish(gpa, job.task, .failed, e),
    };
    const read = try @import("layout_reads.zig").reportOf(&rc, @tagName(check), 50);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, read.json);
    if (check == .drc) {
        _ = out.pop(); // the closing brace
        try reply.flag(a, &out, "foundry_checked", after.over.checked);
        try out.append(a, '}');
    }
    if (after.annotate) {
        _ = out.pop(); // the closing brace
        try annotated(h, a, &rc, read.verdict, after, &out);
        try out.append(a, '}');
    }
    try h.tasks.finish(gpa, job.task, .done, out.items);
}

/// Why this agent may not stage now, as `edit.stage` would be refused; null when it may.
fn noStage(h: *const Harness) ?[]const u8 {
    if (h.ports.stage == null) return "staging needs the editor, which this run has not";
    var p = h.policy;
    p.ask_mode = h.ports.ask_mode;
    const row = toolcenter.table.lookup("edit.stage").?;
    assert(row.effect == .stage);
    return switch (toolcenter.policy.decide(&row, .agent, &p, .{}).verdict) {
        .allow => null,
        .ask, .deny => "a rule keeps edit.stage from you: extract without it; the person " ++
            "annotates (Layout, Back-annotate extraction)",
    };
}

/// `,"annotate":{"staged":[files]}` after the block's extraction was staged on its cell and the
/// benches that reach it, with `why` when it was not or not on all of them.
fn annotated(
    h: *Harness,
    a: Allocator,
    rc: *const recompute.Rc,
    verdict: layout.report.Verdict,
    after: After,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    var staged: std.ArrayList([]const u8) = .empty;
    const why = if (verdict != .pass)
        "the extraction did not pass: nothing is staged"
    else
        try stageExtraction(h, a, rc, after, &staged);
    try out.appendSlice(a, ",\"annotate\":{\"staged\":");
    try reply.writeStrs(a, out, staged.items);
    if (why) |w| try reply.field(a, out, "why", w);
    try out.append(a, '}');
}

/// Stages the block's extraction file by file into `staged`; why it stopped, or null.
fn stageExtraction(
    h: *Harness,
    a: Allocator,
    rc: *const recompute.Rc,
    after: After,
    staged: *std.ArrayList([]const u8),
) Allocator.Error!?[]const u8 {
    if (noStage(h)) |why| return why;
    const port = h.ports.stage.?;
    const kept = try rc.text(try layout.evidence.rel(a, .pex, after.block));
    const r = try layout.evidence.parse(a, kept) orelse return "the extraction left no evidence";
    if (!std.mem.endsWith(u8, r.netlist, ".spice")) return "the extraction names no .spice netlist";
    switch (try reads.resolve(h, a, r.netlist)) {
        .ok => {},
        .err => |e| return e,
    }
    const seed = std.mem.readInt(u64, after.gds[0..8], .little) | 1;
    const ctx = h.ports.ctx.?;
    const root = h.ports.root;
    const files = switch (try import.annotate.ops(ctx, a, root, rc.cell, r.netlist, seed)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    // Every file is the project's and no kit's before the first one is staged.
    const rels = try a.alloc([]const u8, files.len);
    for (files, rels) |f, *rel| {
        const inside = std.mem.startsWith(u8, f.path, root) and f.path.len > root.len + 1;
        rel.* = if (inside) f.path[root.len + 1 ..] else f.path;
        switch (try reads.resolve(h, a, rel.*)) {
            .ok => {},
            .err => |e| return e,
        }
    }
    for (files, rels) |f, rel| {
        const at = try reads.tidy(a, rel);
        if (try port.run(port.ctx, at, f.ops, "post-layout extraction (agent)")) |e| {
            return try std.fmt.allocPrint(a, "{s}: {s}", .{ at, e });
        }
        try staged.append(a, at);
    }
    assert(staged.items.len == files.len);
    return null;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
