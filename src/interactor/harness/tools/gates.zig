//! The gate tools and the gate-state writes: `gate.status`, `gate.check` (the only writer of
//! verdicts), `gate.done` (the stop check), `gate.add_block` (after the person's Allow), the
//! person's approvals and logged bench changes, and the flow state the turn's flow line and stop
//! check read. The state file is read fresh on every call (small, append-only), so an approval
//! counts at once.
//!
//! Evidence (`flow.zig`): each verdict row carries the key of the exact revision and setup it
//! checked (every cell file the block reaches, the exported GDS for the layout gates, and the
//! gate's recompute list); a verdict for an older key is stale and never green. `gate.check` runs
//! every recompute its gate names (`recompute/`): never a pass without its recompute.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const entity = @import("../../../entity/harness/harness.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const reads = @import("reads.zig");
const layout = @import("../../layout/layout.zig");
const recompute = @import("recompute/recompute.zig");
const reach = @import("recompute/reach.zig");
const design_mod = @import("recompute/design.zig");
const runs_mod = @import("recompute/runs.zig");
const gate_state = @import("gate_state.zig");
const flow = entity.flow;
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);

/// The longest note a verdict row carries.
pub const NOTE_MAX = 1024;

pub const stages = gate_state.stages;
pub const state = gate_state.state;
pub const append = gate_state.append;
const hashOf = gate_state.hashOf;
const digestOf = gate_state.digestOf;

pub fn run(h: *Harness, a: Allocator, name: []const u8, args: Args) Allocator.Error!Reply {
    assert(std.mem.startsWith(u8, name, "gate."));
    if (h.ports.ctx == null) return reply.notYet(a, name);
    if (eql(name, "gate.status")) return status(h, a);
    if (eql(name, "gate.check")) return check(h, a, args.str("block"), args.str("gate"));
    if (eql(name, "gate.done")) return done(h, a, args.str("block"));
    if (eql(name, "gate.infeasible")) return @import("infeasible.zig").run(h, a, args);
    if (eql(name, "gate.add_block")) {
        const block = args.str("block");
        const cell = args.str("cell");
        if (try addBlock(h, a, block, cell)) |e| {
            return .{ .err = try std.fmt.allocPrint(a, "gate.add_block: {s}", .{e}) };
        }
        var out: Out = .empty;
        try out.appendSlice(a, "{\"block\":");
        try json.writeStr(block, a, &out);
        try out.appendSlice(a, ",\"cell\":");
        try json.writeStr(cell, a, &out);
        try out.appendSlice(a, ",\"note\":\"added: gate.status shows its stage\"}");
        return .{ .done = out.items };
    }
    return reply.notYet(a, name);
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The files a verdict on `block` binds, read and hashed now (null: its cell is unreadable).
pub fn revisionOf(
    h: *const Harness,
    a: Allocator,
    s: flow.GateState,
    block: []const u8,
) Allocator.Error!?flow.Revision {
    const cell = s.cellOf(block) orelse return null;
    if (cell.len == 0) return null;
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena.deinit();
    const rc = recompute.of(h, arena.allocator(), block, cell, "");
    const files = try reach.files(&rc, cell);
    if (files.len == 0) return null;
    var all: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (files) |f| for ([_][]const u8{ f.rel, f.bytes }) |part| {
        all.update(&std.mem.toBytes(@as(u64, part.len)));
        all.update(part);
    };
    const gds = try layout.runs.gdsRel(a, block, rc.stem);
    return .{ .cells = .{ .bytes = all.finalResult() }, .gds = digestOf(h, gds) };
}

/// Gate `def`'s state for `block` against its files now (`rev`).
fn seen(
    a: Allocator,
    st: flow.Stages,
    s: flow.GateState,
    def: flow.GateDef,
    block: []const u8,
    rev: ?flow.Revision,
) Allocator.Error!flow.Seen {
    const key: ?[]const u8 = if (rev) |r| try a.dupe(u8, &flow.keyOf(def, r)) else null;
    return s.seen(st, def, block, key);
}

fn mismatches(
    h: *const Harness,
    a: Allocator,
    s: flow.GateState,
    block: []const u8,
) ![]const []const u8 {
    return s.freezeMismatches(a, block, h, hashOf);
}

fn status(h: *Harness, a: Allocator) Allocator.Error!Reply {
    assert(h.ports.ctx != null);
    const s = switch (try state(h, a)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const st = try stages(a);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"blocks\":[");
    for (s.blocks, 0..) |b, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"block\":");
        try json.writeStr(b[0], a, &out);
        try out.appendSlice(a, ",\"cell\":");
        try json.writeStr(b[1], a, &out);
        const rev = try revisionOf(h, a, s, b[0]);
        try out.appendSlice(a, ",\"stage\":");
        try json.writeStr(try stageOf(a, st, s, b[0], rev), a, &out);
        try out.appendSlice(a, ",\"gates\":[");
        for (st.gates, 0..) |g, j| {
            if (j > 0) try out.append(a, ',');
            try gateJson(a, &out, g.id, try seen(a, st, s, g, b[0], rev));
        }
        try out.appendSlice(a, "],\"burn_down\":");
        const rc = recompute.of(h, a, b[0], b[1], "");
        // Null: the tree does not build (recompute.burndown says why).
        const count = try design_mod.countVa(&rc);
        if (count) |n| try out.print(a, "{d}", .{n}) else try out.appendSlice(a, "null");
        const frozen = (try mismatches(h, a, s, b[0])).len == 0;
        try out.print(a, ",\"freeze\":\"{s}\"}}", .{if (frozen) "ok" else "mismatch"});
    }
    try out.append(a, ']');
    if (s.blocks.len == 0) {
        try out.appendSlice(a, ",\"note\":\"no blocks yet: add one with gate.add_block " ++
            "{block, cell} (the person allows it)\"");
    }
    try out.append(a, '}');
    return .{ .done = out.items };
}

fn gateJson(a: Allocator, out: *Out, id: []const u8, v: flow.Seen) !void {
    try out.appendSlice(a, "{\"id\":");
    try json.writeStr(id, a, out);
    try out.print(a, ",\"state\":\"{s}\"", .{v.word()});
    if (v.stale) try out.appendSlice(a, ",\"stale\":true");
    try out.append(a, '}');
}

fn stageOf(
    a: Allocator,
    st: flow.Stages,
    s: flow.GateState,
    block: []const u8,
    rev: ?flow.Revision,
) ![]const u8 {
    for (st.stage_gates, 0..) |gs, k| for (gs) |g| {
        if (!(try seen(a, st, s, st.gates[g], block, rev)).green) return st.stages[k];
    };
    return "done";
}

fn check(h: *Harness, a: Allocator, block: []const u8, gate: []const u8) Allocator.Error!Reply {
    assert(block.len > 0);
    assert(gate.len > 0);
    const st = try stages(a);
    const def = st.gate(gate) orelse return .{ .err = try gate_state.noGate(a, st, gate) };
    var s = switch (try state(h, a)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (s.cellOf(block) == null) return .{ .err = try gate_state.noBlock(a, block) };
    var notes: std.ArrayList([]const u8) = .empty;
    if (try freeze(h, a, s, def, block, &notes)) |e| return .{ .err = e };
    s = switch (try state(h, a)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    // Read before the evidence: a file that changes meanwhile leaves the verdict stale.
    // A row without a key would count for any revision, so an unreadable cell has no verdict.
    const rev = try revisionOf(h, a, s, block) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "gate.check: the cell {s} of block `{s}` is not readable: restore it, then check again",
        .{ s.cellOf(block).?, block },
    ) };
    const d = switch (try decide(h, a, s, def, block, &notes)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const verdict = d.state;
    const joined = try std.mem.join(a, "; ", notes.items);
    var cut = @min(joined.len, NOTE_MAX);
    while (cut > 0 and cut < joined.len and (joined[cut] & 0xC0) == 0x80) cut -= 1;
    const note = joined[0..cut];
    const line = try gate_state.row(a, "verdict", &.{
        .{ .quoted = block },
        .{ .quoted = gate },
        .{ .plain = @tagName(verdict) },
        .{ .quoted = note },
        .{ .plain = &flow.keyOf(def, rev) },
    });
    if (try append(h, a, line)) |e| return .{ .err = e };
    const now = switch (try state(h, a)) {
        .ok => |x| x,
        .err => s,
    };
    const green = (try seen(a, st, now, def, block, rev)).green;
    const coverage = try coverageOf(h, a, now, block);
    return .{ .done = try checked(a, def, block, d, green, note, coverage) };
}

/// The golden freeze of gate `def`: its patterns in the project and beside the cell, each file
/// hashed at the first check that finds it.
fn freeze(
    h: *Harness,
    a: Allocator,
    s: flow.GateState,
    def: flow.GateDef,
    block: []const u8,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!?[]const u8 {
    const cell = s.cellOf(block).?;
    assert(cell.len > 0);
    const base = std.fs.path.basename(cell);
    const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
    var done_: std.StringHashMapUnmanaged(void) = .empty;
    for (s.benches) |b| if (eql(b[0], block)) try done_.put(a, b[1], {});
    const beside = std.fs.path.dirname(cell) orelse "";
    const dirs = [_][]const u8{ "", beside };
    const searched = dirs[0..if (beside.len > 0) 2 else 1];
    for (def.freeze) |p| for (searched) |dir| for (try gate_state.freezeFiles(
        h,
        a,
        try std.fs.path.join(a, &.{ dir, p }),
        block,
        stem,
    )) |path| {
        if ((try done_.getOrPut(a, path)).found_existing) continue; // frozen already
        const hx = hashOf(h, path) orelse continue;
        const line = try gate_state.row(a, "bench", &.{
            .{ .quoted = block }, .{ .quoted = path }, .{ .plain = &hx },
        });
        if (try append(h, a, line)) |e| return e;
        try notes.append(a, try std.fmt.allocPrint(a, "froze {s}", .{path}));
    };
    return null;
}

/// A check's verdict and its recomputes' result objects, comma-joined.
const Decided = struct { state: flow.State, outcomes: []const u8 = "" };

/// The verdict: red on a changed freeze, open while a recompute is missing, else every
/// recompute of the gate run: red on any fail, open on any open, else green. The error is
/// the block's load refusal.
fn decide(
    h: *Harness,
    a: Allocator,
    s: flow.GateState,
    def: flow.GateDef,
    block: []const u8,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!platform.Res(Decided) {
    assert(block.len > 0);
    assert(def.id.len > 0);
    const changed = try mismatches(h, a, s, block);
    if (changed.len > 0) {
        const list = try std.mem.join(a, ", ", changed);
        try notes.append(a, try std.fmt.allocPrint(a, "frozen files changed: {s}", .{list}));
        return .{ .ok = .{ .state = .red } };
    }
    var missing: Out = .empty;
    for (def.recompute) |r| if (!recompute.known(r)) {
        if (missing.items.len > 0) try missing.appendSlice(a, ", ");
        try missing.appendSlice(a, r);
    };
    if (missing.items.len > 0) {
        // Never a pass without its recompute: the gate stays open.
        const why = "recompute not available yet: {s}";
        try notes.append(a, try std.fmt.allocPrint(a, why, .{missing.items}));
        return .{ .ok = .{ .state = .open } };
    }
    const rc = switch (try recompute.load(h, a, block, def.id)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    var outcomes: Out = .empty;
    var any_fail = false;
    var any_open = false;
    for (def.recompute) |t| {
        const out = try recompute.run(&rc, t);
        try notes.append(a, try out.summary(a, t));
        if (outcomes.items.len > 0) try outcomes.append(a, ',');
        try outcomes.appendSlice(a, out.json);
        any_fail = any_fail or out.verdict == .fail;
        any_open = any_open or out.verdict == .open;
    }
    const verdict: flow.State = if (any_fail) .red else if (any_open) .open else .green;
    return .{ .ok = .{ .state = verdict, .outcomes = outcomes.items } };
}

/// `[{bench, unmeasured, no_bound, no_spec}]` of the block's frozen benches: the specs the newest
/// saved run has no measurement of, those without a bound to judge by, and the outputs no spec
/// asks about. A bench that does not read has an `error`.
fn coverageOf(
    h: *const Harness,
    a: Allocator,
    s: flow.GateState,
    block: []const u8,
) Allocator.Error![]const u8 {
    const rc = recompute.of(h, a, block, s.cellOf(block).?, "");
    var out: Out = .empty;
    try out.append(a, '[');
    var done_: std.StringHashMapUnmanaged(void) = .empty;
    for (s.benches) |b| {
        if (!eql(b[0], block) or !std.mem.endsWith(u8, b[1], ".shbench")) continue;
        if ((try done_.getOrPut(a, b[1])).found_existing) continue;
        if (out.items.len > 1) try out.append(a, ',');
        try out.appendSlice(a, "{\"bench\":");
        try json.writeStr(b[1], a, &out);
        const c = switch (try runs_mod.coverage(&rc, b[1])) {
            .ok => |c| c,
            .err => |e| {
                try reply.field(a, &out, "error", e);
                try out.append(a, '}');
                continue;
            },
        };
        inline for (.{ "unmeasured", "no_bound", "no_spec" }) |name| {
            try out.appendSlice(a, ",\"" ++ name ++ "\":");
            try reply.writeStrs(a, &out, @field(c, name));
        }
        try out.append(a, '}');
    }
    try out.append(a, ']');
    return out.items;
}

// tidy: allow(too-many-parameters) the parts of one answer
fn checked(
    a: Allocator,
    def: flow.GateDef,
    block: []const u8,
    d: Decided,
    green: bool,
    note: []const u8,
    coverage: []const u8,
) Allocator.Error![]const u8 {
    assert(note.len <= NOTE_MAX);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"block\":");
    try json.writeStr(block, a, &out);
    try out.appendSlice(a, ",\"gate\":");
    try json.writeStr(def.id, a, &out);
    try out.print(a, ",\"verdict\":\"{s}\",\"green\":{},\"needs_approval\":[", .{
        @tagName(d.state), green,
    });
    var first = true;
    for (def.human) |kind| if (!eql(kind, "waiver")) {
        if (!first) try out.append(a, ',');
        first = false;
        try json.writeStr(kind, a, &out);
    };
    try out.appendSlice(a, "],\"note\":");
    try json.writeStr(note, a, &out);
    if (coverage.len > 2) try out.print(a, ",\"coverage\":{s}", .{coverage});
    try out.print(a, ",\"recomputes\":[{s}]}}", .{d.outcomes});
    return out.items;
}

fn done(h: *Harness, a: Allocator, block: []const u8) Allocator.Error!Reply {
    assert(block.len > 0);
    const s = switch (try state(h, a)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (s.cellOf(block) == null) return .{ .err = try gate_state.noBlock(a, block) };
    const st = try stages(a);
    const blocking = try red(h, a, st, s, block);
    const io = h.ports.ctx.?.io;
    var line: Out = .empty;
    try line.print(a, "{d} done {s} {s}", .{
        platform.env.unixMs(io), if (blocking.len == 0) "accepted" else "refused", block,
    });
    for (blocking) |b| try line.print(a, " {s}={s}", .{ b.id, @tagName(b.state) });
    try line.append(a, '\n');
    // ponytail: an events log that cannot be written is skipped; the verdict still stands.
    const events = try std.fs.path.join(a, &.{ h.ports.root, flow.EVENTS_FILE });
    _ = try platform.fs.append(io, a, events, line.items);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"block\":");
    try json.writeStr(block, a, &out);
    try out.print(a, ",\"done\":{},\"blocking\":[", .{blocking.len == 0});
    for (blocking, 0..) |b, i| {
        if (i > 0) try out.append(a, ',');
        try gateJson(a, &out, b.id, .{ .state = b.state, .green = false, .stale = false });
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

/// The gates of `block` not green, in stage order.
fn red(
    h: *const Harness,
    a: Allocator,
    st: flow.Stages,
    s: flow.GateState,
    block: []const u8,
) ![]const flow.Blocking {
    var out: std.ArrayList(flow.Blocking) = .empty;
    const rev = try revisionOf(h, a, s, block);
    for (st.stage_gates) |gs| for (gs) |g| {
        const def = st.gates[g];
        const v = try seen(a, st, s, def, block, rev);
        if (!v.green) try out.append(a, .{ .id = def.id, .state = v.state });
    };
    return out.items;
}

/// One gate of the flow line.
pub const Gate = struct { id: []const u8, state: []const u8 };

/// The flow line's data for `block` ("" = no block in focus: no stage, no gates).
pub fn flowState(h: *const Harness, a: Allocator, block: []const u8) Allocator.Error!struct {
    stage: []const u8,
    gates: []const Gate,
} {
    if (block.len == 0 or h.ports.ctx == null) return .{ .stage = "", .gates = &.{} };
    const s = switch (try state(h, a)) {
        .ok => |x| x,
        .err => return .{ .stage = "", .gates = &.{} },
    };
    const st = try stages(a);
    var gates: std.ArrayList(Gate) = .empty;
    const rev = try revisionOf(h, a, s, block);
    for (st.gates) |g| {
        const v = try seen(a, st, s, g, block, rev);
        try gates.append(a, .{ .id = g.id, .state = v.word() });
    }
    return .{ .stage = try stageOf(a, st, s, block, rev), .gates = gates.items };
}

/// Writes `block <block> <cell>`: the person's command, or their Allow of the agent's ask.
/// Null, or why not.
pub fn addBlock(
    h: *const Harness,
    a: Allocator,
    block: []const u8,
    cell: []const u8,
) Allocator.Error!?[]const u8 {
    assert(h.ports.ctx != null);
    var named = block.len > 0 and std.ascii.isAlphabetic(block[0]);
    for (block) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') {
        named = false;
    };
    if (!named) return try std.fmt.allocPrint(a, "`{s}` is not a block name (a letter, then " ++
        "letters, digits, `_`, `-`)", .{block});
    const path = switch (try reads.resolve(h, a, cell)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    const ext = std.fs.path.extension(path);
    const design = eql(ext, ".shcomp") or eql(ext, ".shbench") or eql(ext, ".shprim");
    const io = h.ports.ctx.?.io;
    if (!design or !platform.fs.exists(io, path) or platform.fs.isDir(io, path)) {
        return try std.fmt.allocPrint(a, "{s}: no cell or bench there", .{cell});
    }
    const s = switch (try state(h, a)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    for (s.blocks) |b| if (eql(b[0], block) or eql(b[1], cell)) {
        return try std.fmt.allocPrint(a, "{s} is already block `{s}`", .{ b[1], b[0] });
    };
    const line = try gate_state.row(a, "block", &.{ .{ .quoted = block }, .{ .quoted = cell } });
    return append(h, a, line);
}

/// The person approves `kind` on `gate` of `block`. Null, or the error.
pub fn approve(
    h: *const Harness,
    a: Allocator,
    block: []const u8,
    gate: []const u8,
    kind: []const u8,
) Allocator.Error!?[]const u8 {
    const line = try gate_state.row(a, "approval", &.{
        .{ .quoted = block }, .{ .quoted = gate }, .{ .quoted = kind },
    });
    return append(h, a, line);
}

/// The person logs a changed frozen bench (`reason` says why). Null, or the error.
pub fn logBenchChange(
    h: *const Harness,
    a: Allocator,
    block: []const u8,
    path: []const u8,
    reason: []const u8,
) Allocator.Error!?[]const u8 {
    assert(std.mem.trim(u8, reason, " ").len > 0); // a logged change says why
    const hx = hashOf(h, path) orelse return try std.fmt.allocPrint(a, "{s}: unreadable", .{path});
    const line = try gate_state.row(a, "bench_change", &.{
        .{ .quoted = block }, .{ .quoted = path }, .{ .plain = &hx }, .{ .quoted = reason },
    });
    return append(h, a, line);
}

test "the shipped stage definitions parse: S0..S7, G0 needs spec, G1f is its own gate" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const st = try stages(arena.allocator());
    try std.testing.expectEqual(@as(usize, 8), st.stages.len);
    try std.testing.expectEqualStrings("S7", st.stages[7]);
    const none: flow.GateState = .{};
    try std.testing.expectEqualStrings("S0", none.stageOf(st, "ota", null).?);
    const b = try none.blocking(arena.allocator(), st, "ota", null);
    try std.testing.expectEqual(st.gates.len, b.len);
    try std.testing.expectEqualStrings("spec", st.gate("G0").?.human[0]);
    try std.testing.expect(st.gate("G1f") != null);
}
