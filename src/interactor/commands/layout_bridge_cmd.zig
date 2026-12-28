//! The layout bridge's editor commands: `layout.drc|erc|lvs|pex` ask the package that provides
//! `layout.check` (the built-in checks plugin, found by capability: no plugin is named here) to
//! check the block's exported GDS, one call at a time, and keep its answer as the check's evidence;
//! `layout.open` and `layout.mismatches` ask the `layout.view` provider to open the person's
//! KLayout. `layout.pick` cross-probes a net, `layout.annotate` stages the extraction,
//! `layout.field` picks the checks tab. No command draws a layout: the agent's rla scripts do
//! (Secular). The state is `Editor.layout` (`layout_bridge_state.zig`); the readers are
//! `interactor/layout`. With no provider a command says so. Allocation failure is the only error; a
//! refusal is the status line and the pane's message.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const layout = @import("../layout/layout.zig");
const platform = @import("../platform/platform.zig");
const netlist = @import("../netlist/netlist.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const st = @import("layout_bridge_state.zig");
const net_elab = @import("net_elab.zig");
const ops = @import("layout_bridge_ops.zig");
pub const geometry = @import("layout_review.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;

pub const State = st.State;
const say = st.say;
const sayf = st.sayf;
const callStart = st.callStart;
const q = st.q;
const setup = layout.setup;
const Check = layout.evidence.Check;

/// Runs a layout command of the `open_layout`, `bridge` or `ask` family. Returns whether
/// anything visible changed.
pub fn run(
    e: *Editor,
    reqs: *apply.Reqs,
    cmd: Cmd,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!bool {
    if (cmd == .layout_field and try geometry.field(e, node)) return true;
    assert(e.active() != null);
    const b = &e.layout.b;
    switch (cmd) {
        .layout_field => return b.field(node),
        .layout_open => try ops.openLayout(e),
        else => try bridge(e, reqs, cmd, arg, node),
    }
    return true;
}

/// The decks, mismatches, the net pick and back-annotation: they need a cell.
fn bridge(
    e: *Editor,
    reqs: *apply.Reqs,
    cmd: Cmd,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!void {
    const a = e.frame.allocator();
    const ab = (try st.activeBlock(e, a)) orelse return say(e, "Layout: open a cell first");
    assert(ab.block.len > 0);
    assert(ab.cell.len > 0);
    const at: Job = .{ .check = .drc, .cell = ab.cell, .block = ab.block };
    switch (cmd) {
        .layout_drc => {
            const tool = std.mem.trim(u8, arg, " \t\r\n");
            const known = std.mem.eql(u8, tool, "magic") or std.mem.eql(u8, tool, "klayout") or
                std.mem.eql(u8, tool, "calibre");
            const word = if (known) tool else "";
            try start(e, a, .{ .check = .drc, .tool = word, .cell = at.cell, .block = at.block });
        },
        .layout_lvs => try start(e, a, .{ .check = .lvs, .cell = at.cell, .block = at.block }),
        .layout_pex => try start(e, a, .{ .check = .pex, .cell = at.cell, .block = at.block }),
        .layout_erc => try start(e, a, .{ .check = .erc, .cell = at.cell, .block = at.block }),
        .layout_mismatches => try ops.showMismatches(e, a, ab.cell, ab.block),
        .layout_pick => try ops.pickNet(e, a, node, arg),
        .layout_annotate => try ops.annotate(e, reqs, a, ab.cell, ab.block),
        else => unreachable,
    }
}

fn whatOf(check: Check) []const u8 {
    return switch (check) {
        .drc => "DRC",
        .erc => "ERC",
        .lvs => "LVS",
        .pex => "Extraction",
    };
}

/// One check to run: which, a DRC's program word (`magic`, `klayout`; empty: the step's) and
/// the block of cell `cell` it runs on.
const Job = struct {
    check: Check,
    tool: []const u8 = "",
    cell: []const u8,
    block: []const u8,
};

/// Reads the exported GDS of `job`'s cell as the check starts on it: its hash (null when it does
/// not read), and for a DRC what it draws over the kit's own cells, into `State.over`.
fn readGds(e: *Editor, a: Allocator, job: Job) Allocator.Error!?[64]u8 {
    const over = &e.layout.over;
    over.clearRetainingCapacity();
    try over.appendSlice(e.gpa, "[]");
    const ctx = e.sim.ctx orelse return null;
    const rel = try layout.runs.gdsRel(a, job.block, std.fs.path.stem(job.cell));
    const path = try std.fs.path.join(a, &.{ e.session.root, rel });
    const bytes = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |x| x,
        .err => return null,
    };
    const kit: ?setup.Kit = switch (try ops.kit(e, a)) {
        .ok => |k| k,
        .err => null,
    };
    if (job.check == .drc) if (kit) |k| {
        const got = try layout.foundry.over(ctx.io, a, bytes, k.dir);
        over.clearRetainingCapacity();
        try over.appendSlice(e.gpa, try layout.foundry.hitsJson(a, got.hits));
    };
    assert(over.items.len >= 2);
    return layout.evidence.hashOf(bytes);
}

/// Starts the check of `job`: its request to the `layout.check` provider.
fn start(e: *Editor, a: Allocator, job: Job) Allocator.Error!void {
    assert(job.block.len > 0);
    const what = whatOf(job.check);
    if (e.layout.call != null) return sayf(e, "{s}: a deck is running", .{what});
    const body = switch (try request(e, a, job)) {
        .ok => |x| x,
        .err => |why| return sayf(e, "{s}: {s}", .{ what, why }),
    };
    const call: st.Call = .{
        .cap = "layout.check",
        .ticket = 0,
        .what = what,
        .check = job.check,
        .block = @constCast(job.block),
        .tool = @constCast(if (try st.where(e, a)) |at|
            try layout.setup.toolWord(a, at, job.check, job.tool) orelse ""
        else
            ""),
        .cell = @constCast(job.cell),
        .gds = try readGds(e, a, job),
    };
    if (try callStart(e, a, "layout.check", body, call)) |why| {
        return sayf(e, "{s}: {s}", .{ what, why });
    }
    e.layout.b.running = what;
    try sayf(e, "{s}: running on {s}...", .{ what, job.block });
}

/// The provider's request for `job`: tool, stage, the block's GDS and top cell, for LVS the
/// cell's netlist (written first), the kit's name, the person's deck and program rows.
fn request(e: *Editor, a: Allocator, job: Job) Allocator.Error!platform.Res([]const u8) {
    const check, const cell, const block = .{ job.check, job.cell, job.block };
    assert(cell.len > 0);
    const at = try st.where(e, a) orelse return .{
        .err = "the editor cannot run programs (no rig)",
    };
    const ctx = e.sim.ctx.?;
    if (check == .lvs and std.mem.endsWith(u8, cell, ".shbench")) {
        return .{ .err = "LVS checks a cell (.shcomp), not a bench: open the cell" };
    }
    const stem = std.fs.path.stem(cell);
    const gds = try layout.runs.gdsRel(a, block, stem);
    if (!platform.fs.exists(ctx.io, try std.fs.path.join(a, &.{ e.session.root, gds }))) return .{
        .err = try std.fmt.allocPrint(
            a,
            "no layout of {s} yet: draw its GDS first (an rla script)",
            .{block},
        ),
    };
    // A program with its own rules, or a deck the person named, needs no kit.
    const k: ?setup.Kit = switch (try ops.kit(e, a)) {
        .ok => |x| x,
        .err => null,
    };
    var net: []const u8 = "";
    if (check == .lvs) {
        if (try lvsNetlist(e, a, block, stem)) |why| return .{ .err = why };
        net = try layout.runs.lvsSchematicRel(a, block, stem);
    }
    var o: std.ArrayList(u8) = .empty;
    const tool = try layout.setup.toolWord(a, at, check, job.tool) orelse return .{
        .err = try std.fmt.allocPrint(a, "no {t} program is installed: install one from the " ++
            "store (Layout tab) or name yours in a program row", .{check}),
    };
    try o.print(a, "{{\"tool\":{s},\"stage\":\"{t}\",\"layout\":{s},\"top\":{s}", .{
        try q(a, tool), check, try q(a, gds), try q(a, stem),
    });
    if (net.len > 0) try o.print(a, ",\"netlist\":{s}", .{try q(a, net)});
    if (k) |x| {
        try o.print(a, ",\"pdk\":{s},\"kit_dir\":{s}", .{ try q(a, x.name), try q(a, x.dir) });
    }
    try layout.setup.stepJson(a, at, check, &o);
    try layout.setup.programsJson(a, at, &o);
    try o.append(a, '}');
    return .{ .ok = o.items };
}

/// Writes the active cell's CDL netlist to `lvsSchematicRel`; null, or why not.
fn lvsNetlist(
    e: *Editor,
    a: Allocator,
    block: []const u8,
    stem: []const u8,
) Allocator.Error!?[]const u8 {
    assert(block.len > 0);
    assert(stem.len > 0);
    const h, _ = e.active().?;
    const ctx = e.sim.ctx.?;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    var made = switch (try net_elab.elaborate(e, arena.allocator(), h, .cdl)) {
        .err => |m| return try std.fmt.allocPrint(a, "the cell does not netlist: {s}", .{m}),
        .ok => |x| x,
    };
    defer made.deinit(ctx.gpa);
    if (made.violations.blocking()) return "the cell does not netlist: see the checks panel";
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(e.gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(e.gpa);
    try netlist.emit(e.gpa, &arena, &made, .cdl, &text, &map);
    const rel = try layout.runs.lvsSchematicRel(a, block, stem);
    const path = try std.fs.path.join(a, &.{ e.session.root, rel });
    const dir = std.fs.path.dirname(path).?;
    std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch |err| {
        return try platform.fail(a, dir, err);
    };
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = text.items }) catch |err|
        return try platform.fail(a, path, err);
    return null;
}

/// The frame's step: takes a finished deck's outcome, reads the shown block's verdicts again
/// when it changed or a deck ended, keeps the ideal parts and the programs current. Returns
/// whether anything visible changed.
pub fn step(e: *Editor) Allocator.Error!bool {
    const s = &e.layout;
    const before = s.b.epoch;
    try poll(e);
    try ops.refresh(e);
    return s.b.epoch != before;
}

/// Takes the provider's answer once it is there: a check's becomes evidence (the readers
/// read it at the next frame), a viewer's is its line.
fn poll(e: *Editor) Allocator.Error!void {
    const s = &e.layout;
    assert(s.b.tab < 4);
    const call = s.call orelse return;
    const h = e.host orelse return;
    const poll_fn = h.cap_poll orelse return;
    const a = e.frame.allocator();
    const got = (try poll_fn(h.ctx, a, call.cap, call.ticket)) orelse return;
    s.call = null;
    defer call.free(e.gpa);
    s.b.running = null;
    s.b.last = call.what;
    const compare = std.mem.eql(u8, call.cap, "layout.compare");
    if (compare and got == .ok) return geometry.finish(e, call);
    const text = switch (got) {
        .ok => |t| t,
        .err => |why| return sayf(e, "{s}: {s}", .{ call.what, why }),
    };
    const check = call.check orelse {
        s.b.klayout_live = true;
        return say(e, try viewLine(a, text));
    };
    s.b.forget(); // read again at the next frame
    const io = e.sim.ctx.?.io;
    const over = s.over.items;
    const kept = if (call.gds) |*g| try layout.evidence.stampOver(a, text, g, over) else text;
    if (try layout.evidence.write(io, a, e.session.root, check, call.block, kept)) |why| {
        return sayf(e, "{s}: {s}", .{ call.what, why });
    }
    const r = (try layout.evidence.parse(a, kept)).?;
    const what = call.what;
    const clean = r.clean orelse {
        if (check == .pex and r.why.len == 0) return sayf(e, "PEX: extracted", .{});
        return sayf(e, "{s}: no verdict: {s}", .{ what, r.why });
    };
    if (clean) return sayf(e, "{s}: {s}", .{ what, if (check == .lvs) "it matches" else "clean" });
    const n = if (check == .lvs) r.mismatches.len else r.total;
    const one = if (check == .lvs) "mismatch" else "violation";
    const more = if (n == 1) "" else if (check == .lvs) "es" else "s";
    try sayf(e, "{s}: {d} {s}{s}, listed in the Layout view", .{ what, n, one, more });
}

/// The viewer's answer `{opened, markers, marked}` as the status line says it.
fn viewLine(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const done = "layout.open: in KLayout";
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return done,
    };
    if (v != .object) return done;
    const m = v.object.get("marked") orelse return done;
    if (m != .integer or m.integer <= 0) return done;
    return std.fmt.allocPrint(a, "{s}, {d} marked", .{ done, m.integer });
}

test {
    _ = &run;
    _ = &step;
}
