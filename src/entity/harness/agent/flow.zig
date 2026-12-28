//! The stage machine as data: the stage definitions (`data/stages.records`: stages in order, each
//! with its gates; each gate's human approvals, freeze patterns and recompute tools) and a
//! project's gate state (`.schemify/tools/flow/gates.records`: blocks, verdicts, freezes, logged
//! bench changes, approvals) in; a block's stage, the gates blocking "done" and the freeze check
//! out.
//!
//! - A block's stage is the first stage, in file order, with a gate that is not green.
//! - A gate is green when its latest current verdict is `green` (or `waived` on a gate that
//!   names `human waiver`, once the person signed it) and every other human approval it names
//!   is recorded. The stop check refuses "done" while any gate is not green.
//! - A frozen bench whose bytes changed fails unless a `bench_change` row names its new hash.
//!
//! Evidence (the skeleton's `core/evidence.zig` underneath): a verdict row may end in a `key`, the
//! hex SHA-256 of every cell file the block reaches, the exported GDS of a gate that names
//! `layout`, and the gate's recompute list when it was checked. A verdict counts only for the exact
//! current key (revision and setup); a keyed row for another key is `stale`, shown but never
//! current. Each gate is its own requirement scoped by its stage, so pre- and post-layout verdicts
//! never stand in for each other, and every gate keeps its own state: no score hides a red one. A
//! row without a key matches any key.
//!
//! Line records: `#` comments; a record unindented, its attributes indented; words split on
//! spaces, `"double quoted"` with `\"` and `\\` escapes. Pure: text in, rows in the caller's
//! arena out; a malformed text is an error text, allocation failure the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const evidence = @import("../core/evidence.zig");
const Digest = @import("../core/artifacts.zig").Digest;

/// The project-relative path of the gate state.
pub const STATE_FILE = ".schemify/tools/flow/gates.records";
/// The stop check's event log.
pub const EVENTS_FILE = ".schemify/tools/flow/events.log";
/// Gates one definition holds.
pub const GATES_MAX = 64;
/// Rows one gate state holds (append-only; a project's whole flow).
pub const ROWS_MAX = 1 << 16;
/// Newest rows of one (block, gate) the evidence check weighs.
pub const HISTORY_MAX = 64;

/// A gate's verdict.
pub const State = enum { green, red, waived, open };

/// What text parses to: the value or what is wrong.
pub fn Parsed(comptime T: type) type {
    return union(enum) { ok: T, err: []const u8 };
}

pub const GateDef = struct {
    id: []const u8,
    stage: []const u8,
    /// Approval kinds (`spec`, `split`, `topology`, `bench`, `signoff`; `waiver` allows one).
    human: []const []const u8 = &.{},
    /// Files hashed into the golden freeze (`<block>`, `<system>`, `<cell>`, `*`).
    freeze: []const []const u8 = &.{},
    /// The recompute tools that decide it.
    recompute: []const []const u8 = &.{},
    /// Its verdict is about the exported GDS too (a `layout` row).
    layout: bool = false,

    fn has(d: GateDef, kind: []const u8) bool {
        for (d.human) |h| if (eql(h, kind)) return true;
        return false;
    }
};

pub const Stages = struct {
    stages: []const []const u8,
    /// Each stage's gates (indices into `gates`), parallel to `stages`.
    stage_gates: []const []const u16,
    gates: []const GateDef,

    /// Reads the definition text (`stages 1` first).
    pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Parsed(Stages) {
        assert(text.len < 1 << 24);
        var stages: std.ArrayList([]const u8) = .empty;
        // Each stage's listed gate ids, flat: (stage index, id).
        var listed: std.ArrayList(Listed) = .empty;
        var gates: std.ArrayList(GateDef) = .empty;
        var lists: [3]std.ArrayList([]const u8) = @splat(.empty);
        var current: enum { none, stage, gate } = .none;
        var header = false;
        var it = std.mem.splitScalar(u8, text, '\n');
        var n: usize = 0;
        while (it.next()) |raw| {
            n += 1;
            const line = std.mem.trimEnd(u8, raw, " \t\r");
            const t = std.mem.trim(u8, line, " \t");
            if (t.len == 0 or t[0] == '#') continue;
            const w = switch (try words(a, line)) {
                .ok => |x| x,
                .err => |e| return at(a, "stages", n, e),
            };
            const indented = line[0] == ' ';
            if (!header) {
                if (indented or !eql(w[0], "stages") or w.len < 2 or !eql(w[1], "1")) {
                    return at(a, "stages", n, "expected `stages 1` first");
                }
                header = true;
                continue;
            }
            if (!indented) {
                if (current == .gate) try closeGate(a, &gates, &lists);
                current = .none;
                if (eql(w[0], "stage") and w.len >= 2) {
                    try stages.append(a, w[1]);
                    current = .stage;
                } else if (eql(w[0], "gate") and w.len >= 3) {
                    if (gates.items.len == GATES_MAX) return at(a, "stages", n, "too many gates");
                    try gates.append(a, .{ .id = w[1], .stage = w[2] });
                    current = .gate;
                }
                continue;
            }
            switch (current) {
                .none => return at(a, "stages", n, "an attribute before any record"),
                .stage => if (eql(w[0], "gates")) {
                    const k: u32 = @intCast(stages.items.len - 1);
                    for (w[1..]) |id| try listed.append(a, .{ k, id });
                },
                .gate => if (w.len >= 2) {
                    const k: ?usize = if (eql(w[0], "human")) 0 else if (eql(w[0], "freeze"))
                        1
                    else if (eql(w[0], "recompute")) 2 else null;
                    if (k) |i| try lists[i].append(a, w[1]);
                    if (eql(w[0], "layout")) gates.items[gates.items.len - 1].layout = true;
                },
            }
        }
        if (current == .gate) try closeGate(a, &gates, &lists);
        if (!header) return .{ .err = "stages: empty, expected `stages 1`" };
        const sg = switch (try resolve(a, stages.items, listed.items, gates.items)) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        };
        return .{ .ok = .{ .stages = stages.items, .stage_gates = sg, .gates = gates.items } };
    }

    /// The gate `id` defines.
    pub fn gate(s: Stages, id: []const u8) ?GateDef {
        for (s.gates) |g| if (eql(g.id, id)) return g;
        return null;
    }

    fn index(s: Stages, id: []const u8) u16 {
        for (s.gates, 0..) |g, i| if (eql(g.id, id)) return @intCast(i);
        unreachable; // callers pass a defined gate
    }
};

/// A stage index and a gate id it lists.
const Listed = struct { u32, []const u8 };

/// Each stage's listed gate ids as gate indices (a flat `(stage, id)` list in stage order).
fn resolve(
    a: Allocator,
    stages: []const []const u8,
    listed: []const Listed,
    gates: []const GateDef,
) Allocator.Error!Parsed([]const []const u16) {
    const sg = try a.alloc([]const u16, stages.len);
    const all = try a.alloc(u16, listed.len);
    var from: usize = 0;
    for (sg, 0..) |*out, k| {
        var to = from;
        while (to < listed.len and listed[to][0] == k) : (to += 1) {
            const id = listed[to][1];
            all[to] = for (gates, 0..) |g, gi| {
                if (eql(g.id, id)) break @intCast(gi);
            } else return .{ .err = try std.fmt.allocPrint(a, "stage {s}: lists gate " ++
                "`{s}`, which no `gate` record defines", .{ stages[k], id }) };
        }
        out.* = all[from..to];
        from = to;
    }
    assert(from == listed.len);
    assert(sg.len == stages.len);
    return .{ .ok = sg };
}

fn closeGate(
    a: Allocator,
    gates: *std.ArrayList(GateDef),
    lists: *[3]std.ArrayList([]const u8),
) Allocator.Error!void {
    const g = &gates.items[gates.items.len - 1];
    g.human = try lists[0].toOwnedSlice(a);
    g.freeze = try lists[1].toOwnedSlice(a);
    g.recompute = try lists[2].toOwnedSlice(a);
}

fn at(a: Allocator, what: []const u8, n: usize, why: []const u8) !Parsed(Stages) {
    return .{ .err = try std.fmt.allocPrint(a, "{s} line {d}: {s}", .{ what, n, why }) };
}

pub const Verdict = struct {
    block: []const u8,
    gate: []const u8,
    state: State,
    note: []const u8 = "",
    /// Hex SHA-256 of the checked revision and setup.
    key: []const u8 = "",
};

/// A gate's state for one block: the verdict word shown and whether it counts.
pub const Seen = struct {
    state: State,
    green: bool,
    /// A verdict exists for another revision or setup (history, never current).
    stale: bool,

    /// The JSON word: a green verdict waiting for approval is `open`.
    pub fn word(s: Seen) []const u8 {
        if (s.green) return "green";
        if (s.state == .green) return "open";
        return @tagName(s.state);
    }
};

pub const GateState = struct {
    /// `(block, cell)`.
    blocks: []const [2][]const u8 = &.{},
    verdicts: []const Verdict = &.{},
    /// `(block, path, sha256 hex)`: the golden freeze.
    benches: []const [3][]const u8 = &.{},
    /// `(block, path, sha256 hex, reason)`: a bench change the person logged.
    changes: []const [4][]const u8 = &.{},
    /// `(block, gate, kind)`: a human approval.
    approvals: []const [3][]const u8 = &.{},

    /// Reads the state text (`gates 1` first; an empty text is an empty state).
    pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Parsed(GateState) {
        var blocks: std.ArrayList([2][]const u8) = .empty;
        var verdicts: std.ArrayList(Verdict) = .empty;
        var benches: std.ArrayList([3][]const u8) = .empty;
        var changes: std.ArrayList([4][]const u8) = .empty;
        var approvals: std.ArrayList([3][]const u8) = .empty;
        var rows: usize = 0;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            n += 1;
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len == 0 or t[0] == '#') continue;
            rows += 1;
            if (rows > ROWS_MAX) return stateAt(a, n, "too many rows");
            const w = switch (try words(a, line)) {
                .ok => |x| x,
                .err => |e| return stateAt(a, n, e),
            };
            const k = w[0];
            if (eql(k, "gates") and w.len == 2 and eql(w[1], "1") and rows == 1) continue;
            if (eql(k, "block") and w.len == 3) {
                try blocks.append(a, .{ w[1], w[2] });
            } else if (eql(k, "verdict") and w.len >= 4 and w.len <= 6) {
                const st = std.meta.stringToEnum(State, w[3]) orelse
                    return stateAt(a, n, "state: green|red|waived|open");
                try verdicts.append(a, .{
                    .block = w[1],
                    .gate = w[2],
                    .state = st,
                    .note = if (w.len > 4) w[4] else "",
                    .key = if (w.len > 5) w[5] else "",
                });
            } else if (eql(k, "bench") and w.len == 4) {
                try benches.append(a, .{ w[1], w[2], w[3] });
            } else if (eql(k, "bench_change") and w.len == 5) {
                try changes.append(a, .{ w[1], w[2], w[3], w[4] });
            } else if (eql(k, "approval") and w.len == 4) {
                try approvals.append(a, .{ w[1], w[2], w[3] });
            } else {
                const why = try std.fmt.allocPrint(a, "not a gate-state row: {s}", .{line});
                return stateAt(a, n, why);
            }
        }
        assert(verdicts.items.len <= ROWS_MAX);
        return .{ .ok = .{
            .blocks = blocks.items,
            .verdicts = verdicts.items,
            .benches = benches.items,
            .changes = changes.items,
            .approvals = approvals.items,
        } };
    }

    /// The cell of `block`, if it is one.
    pub fn cellOf(s: GateState, block: []const u8) ?[]const u8 {
        for (s.blocks) |b| if (eql(b[0], block)) return b[1];
        return null;
    }

    fn approved(s: GateState, block: []const u8, gate: []const u8, kind: []const u8) bool {
        for (s.approvals) |r| {
            if (eql(r[0], block) and eql(r[1], gate) and eql(r[2], kind)) return true;
        }
        return false;
    }

    /// Gate `def` of `block` against the current `key` (null: only unkeyed rows count).
    pub fn seen(s: GateState, st: Stages, def: GateDef, block: []const u8, key: ?[]const u8) Seen {
        const signed = def.has("waiver") and s.approved(block, def.id, "waiver");
        // The newest rows of this (block, gate) as evidence records, newest last.
        var recs: [HISTORY_MAX]evidence.Record = undefined;
        var states: [HISTORY_MAX]State = undefined;
        var n: usize = 0;
        var stale = false;
        var i = s.verdicts.len;
        while (i > 0 and n < HISTORY_MAX) {
            i -= 1;
            const v = s.verdicts[i];
            if (!eql(v.block, block) or !eql(v.gate, def.id)) continue;
            const current = v.key.len == 0 or (key != null and eql(v.key, key.?));
            if (!current) stale = true;
            recs[n] = .{
                .id = @fromBackingInt(@intCast(i + 1)),
                .sequence = i + 1,
                .target = target(def, if (current) key orelse "" else v.key),
                .requirement = requirement(st, def, block),
                .status = switch (v.state) {
                    .green => .passed,
                    .red => .failed,
                    .waived => if (signed) .passed else .inconclusive,
                    .open => .inconclusive,
                },
                .report = Digest.hash(v.note),
            };
            states[n] = v.state;
            n += 1;
        }
        const req = [1]evidence.Requirement{requirement(st, def, block)};
        const now = target(def, key orelse "");
        // tidy: allow(swallowed-error) one requirement, one record per sequence: no error
        const got = evidence.assess(now, &req, recs[0..n]) catch unreachable;
        var state: State = .open;
        for (recs[0..n], states[0..n]) |r, x| if (r.target.eql(now)) {
            state = x; // newest first: the first current row is the latest
            break;
        };
        assert(got.required == 1);
        var humans = true;
        for (def.human) |h| {
            if (!eql(h, "waiver") and !s.approved(block, def.id, h)) humans = false;
        }
        const green = got.complete and humans;
        return .{ .state = state, .green = green, .stale = stale and !got.complete };
    }

    /// The stage `block` is at; null when every gate is green (done).
    pub fn stageOf(s: GateState, st: Stages, block: []const u8, key: ?[]const u8) ?[]const u8 {
        for (st.stage_gates, 0..) |gs, k| for (gs) |g| {
            if (!s.seen(st, st.gates[g], block, key).green) return st.stages[k];
        };
        return null;
    }

    /// The gates of `block` that are not green, in stage order, into `out`.
    pub fn blocking(
        s: GateState,
        a: Allocator,
        st: Stages,
        block: []const u8,
        key: ?[]const u8,
    ) Allocator.Error![]const Blocking {
        var out: std.ArrayList(Blocking) = .empty;
        for (st.stage_gates) |gs| for (gs) |g| {
            const v = s.seen(st, st.gates[g], block, key);
            if (!v.green) try out.append(a, .{ .id = st.gates[g].id, .state = v.state });
        };
        return out.items;
    }

    /// The frozen files of `block` whose bytes no longer match the freeze or a logged
    /// change. `now` gives a path's current hex SHA-256 (null: unreadable, so changed).
    pub fn freezeMismatches(
        s: GateState,
        a: Allocator,
        block: []const u8,
        ctx: anytype,
        comptime now: fn (@TypeOf(ctx), []const u8) ?[64]u8,
    ) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (s.benches) |b| {
            if (!eql(b[0], block)) continue;
            const h = now(ctx, b[1]) orelse {
                try out.append(a, b[1]);
                continue;
            };
            if (eql(&h, b[2])) continue;
            const logged = for (s.changes) |c| {
                if (eql(c[0], block) and eql(c[1], b[1]) and eql(c[2], &h)) break true;
            } else false;
            if (!logged) try out.append(a, b[1]);
        }
        return out.items;
    }
};

pub const Blocking = struct { id: []const u8, state: State };

fn target(def: GateDef, key: []const u8) evidence.Target {
    return .{
        .revision = .{ .id = @fromBackingInt(@intCast(0)), .manifest = Digest.hash(key) },
        // The stage is the experiment scope: pre- and post-layout never match each other.
        .specification = Digest.hash(def.stage),
        .environment = Digest.hash(""),
    };
}

fn requirement(st: Stages, def: GateDef, block: []const u8) evidence.Requirement {
    return .{
        .check = @fromBackingInt(@intCast(st.index(def.id))),
        .config = Digest.hash(def.id),
        .scope = Digest.hash(block),
    };
}

/// A block's files as a verdict binds them, hashed once for all its gates: every cell file it
/// reaches (path and bytes) and its exported GDS (null: none).
pub const Revision = struct { cells: Digest, gds: ?Digest = null };

/// The evidence key of a check: hex SHA-256 of the block's cell files, the exported GDS when
/// the gate is about the layout, and the gate's recompute list (the exact revision and setup
/// the verdict binds).
pub fn keyOf(def: GateDef, rev: Revision) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(&rev.cells.bytes);
    if (def.layout) h.update(if (rev.gds) |*g| &g.bytes else "no gds");
    for (def.recompute) |r| {
        h.update("\x00");
        h.update(r);
    }
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

fn stateAt(a: Allocator, n: usize, why: []const u8) !Parsed(GateState) {
    return .{ .err = try std.fmt.allocPrint(a, "{s} line {d}: {s}", .{ STATE_FILE, n, why }) };
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The words of one line-record line.
pub fn words(a: Allocator, line: []const u8) Allocator.Error!Parsed([]const []const u8) {
    assert(line.len < 1 << 24);
    var out: std.ArrayList([]const u8) = .empty;
    const t = std.mem.trim(u8, line, " ");
    var i: usize = 0;
    while (i < t.len) {
        if (t[i] == ' ') {
            i += 1;
            continue;
        }
        var w: std.ArrayList(u8) = .empty;
        if (t[i] == '"') {
            i += 1;
            // Bounded by the line: ends at the closing quote, or errs at the line's end.
            while (true) : (i += 1) {
                if (i == t.len) return .{ .err = "an unterminated quoted string" };
                const c = t[i];
                if (c == '"') break;
                if (c == '\\') {
                    if (i + 1 == t.len or (t[i + 1] != '"' and t[i + 1] != '\\')) {
                        return .{ .err = "a bad escape in a quoted string" };
                    }
                    i += 1;
                }
                try w.append(a, t[i]);
            }
            i += 1;
        } else while (i < t.len and t[i] != ' ') : (i += 1) try w.append(a, t[i]);
        try out.append(a, w.items);
    }
    if (out.items.len == 0) return .{ .err = "an empty line" };
    assert(out.items.len <= t.len);
    return .{ .ok = out.items };
}

/// `s` as one value: bare when a plain word, else double-quoted with escapes.
pub fn quote(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    var bare = s.len > 0;
    for (s) |c| if (c == ' ' or c == '"' or c == '\\' or c == '#' or std.ascii.isControl(c)) {
        bare = false;
    };
    if (bare) return out.appendSlice(gpa, s);
    try out.append(gpa, '"');
    for (s) |c| {
        if (std.ascii.isControl(c)) continue;
        if (c == '"' or c == '\\') try out.append(gpa, '\\');
        try out.append(gpa, c);
    }
    try out.append(gpa, '"');
}

/// Whether `name` matches `pattern` (`*` any run; the last part an `ends_with`).
pub fn glob(pattern: []const u8, name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, pattern, '*');
    const first = parts.first();
    if (parts.peek() == null) return eql(pattern, name);
    if (!std.mem.startsWith(u8, name, first)) return false;
    var rest = name[first.len..];
    while (parts.next()) |p| {
        if (parts.peek() == null) return std.mem.endsWith(u8, rest, p);
        const i = std.mem.indexOf(u8, rest, p) orelse return false;
        rest = rest[i + p.len ..];
    }
    return true;
}

/// `pattern` for `block` with cell stem `cell`: `<block>`/`<system>` → block, `<cell>` →
/// stem; split at the last `/` into the directory and the file glob.
pub fn freezePattern(
    a: Allocator,
    pattern: []const u8,
    block: []const u8,
    cell: []const u8,
) ![2][]const u8 {
    const p1 = try std.mem.replaceOwned(u8, a, pattern, "<block>", block);
    const p2 = try std.mem.replaceOwned(u8, a, p1, "<system>", block);
    const p = try std.mem.replaceOwned(u8, a, p2, "<cell>", cell);
    const slash = std.mem.lastIndexOfScalar(u8, p, '/') orelse return .{ "", p };
    return .{ p[0..slash], p[slash + 1 ..] };
}

const DEF = "# the flow\nstages 1\nstage S0 spec\n  gates G0\nstage S1 hierarchy\n  " ++
    "gates hierarchy\nstage S3 sizing\n  gates G1 G1f\n\ngate G0 S0\n  title \"Spec " ++
    "\\\"frozen\\\"\"\n  human spec \"the spec table\"\n  freeze <block>/*.shbench\ngate " ++
    "hierarchy S1\n  human split \"the split\"\ngate G1 S3\n  recompute recompute.corners " ++
    "\"every corner\"\n  human waiver \"a waived corner\"\ngate G1f S3\n";

fn stateOf(a: Allocator, rows: []const u8) !GateState {
    const text = try std.mem.concat(a, u8, &.{ "gates 1\nblock ota ota/ota.shcomp\n", rows });
    return (try GateState.parse(a, text)).ok;
}

test "a block's stage is its earliest gate not green" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const st = (try Stages.parse(a, DEF)).ok;
    try std.testing.expectEqual(@as(usize, 3), st.stages.len);
    try std.testing.expectEqualStrings("S3", st.stages[2]);
    try std.testing.expectEqualStrings("<block>/*.shbench", st.gate("G0").?.freeze[0]);
    try std.testing.expectEqualStrings("S0", (try stateOf(a, "")).stageOf(st, "ota", null).?);
    const no_approval = try stateOf(a, "verdict ota G0 green\n");
    try std.testing.expectEqualStrings("S0", no_approval.stageOf(st, "ota", null).?);
    const s = try stateOf(a, "verdict ota G0 green\napproval ota G0 spec\nverdict ota " ++
        "hierarchy green\napproval ota hierarchy split\nverdict ota G1 waived\napproval ota " ++
        "G1 waiver\nverdict ota G1f red\n");
    try std.testing.expectEqualStrings("S3", s.stageOf(st, "ota", null).?);
    const b = try s.blocking(a, st, "ota", null);
    try std.testing.expectEqual(@as(usize, 1), b.len);
    try std.testing.expectEqualStrings("G1f", b[0].id);
    try std.testing.expectEqual(State.red, b[0].state);
    const done = try stateOf(a, "verdict ota G0 green\napproval ota G0 spec\nverdict ota " ++
        "hierarchy green\napproval ota hierarchy split\nverdict ota G1 green\nverdict ota " ++
        "G1f red\nverdict ota G1f green\n");
    try std.testing.expect(done.stageOf(st, "ota", null) == null);
    try std.testing.expectEqual(@as(usize, 0), (try done.blocking(a, st, "ota", null)).len);
    const w = try stateOf(a, "verdict ota G0 waived\napproval ota G0 spec\n");
    try std.testing.expectEqualStrings("S0", w.stageOf(st, "ota", null).?);
    const g1 = st.gate("G1").?;
    const unsigned = try stateOf(a, "verdict ota G1 waived\n");
    try std.testing.expect(!unsigned.seen(st, g1, "ota", null).green);
    const signed = try stateOf(a, "verdict ota G1 waived\napproval ota G1 waiver\n");
    try std.testing.expect(signed.seen(st, g1, "ota", null).green);
}

test "a verdict counts only for its exact revision; another one is stale, never current" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const st = (try Stages.parse(a, DEF)).ok;
    const g = st.gate("G1f").?;
    const v1: Revision = .{ .cells = Digest.hash("cell v1") };
    const k1 = keyOf(g, v1);
    const k2 = keyOf(g, .{ .cells = Digest.hash("cell v2") });
    const rows = try std.fmt.allocPrint(a, "verdict ota G1f green \"\" {s}\n", .{&k1});
    const s = try stateOf(a, rows);
    try std.testing.expect(s.seen(st, g, "ota", &k1).green);
    const old = s.seen(st, g, "ota", &k2);
    try std.testing.expect(!old.green and old.stale);
    try std.testing.expectEqualStrings("open", old.word());
    // A newer red for the current revision wins over an older green; the setup is in the key.
    const red = try std.fmt.allocPrint(a, "{s}verdict ota G1f red x {s}\n", .{ rows, &k1 });
    try std.testing.expectEqual(State.red, (try stateOf(a, red)).seen(st, g, "ota", &k1).state);
    try std.testing.expect(!std.mem.eql(u8, &k1, &keyOf(st.gate("G1").?, v1)));
    // A redrawn layout changes the key of a gate about the layout, and of no other.
    const drawn: Revision = .{ .cells = v1.cells, .gds = Digest.hash("gds") };
    var drc = g;
    drc.layout = true;
    try std.testing.expect(std.mem.eql(u8, &k1, &keyOf(g, drawn)));
    try std.testing.expect(!std.mem.eql(u8, &keyOf(drc, v1), &keyOf(drc, drawn)));
}

test "malformed definitions and states are refused; words and quote round-trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const has = std.mem.indexOf;
    try std.testing.expect(has(u8, (try Stages.parse(a, "stage S0 x\n")).err, "stages 1") != null);
    const g9 = (try Stages.parse(a, "stages 1\nstage S0 x\n  gates G9\n")).err;
    try std.testing.expect(has(u8, g9, "G9") != null);
    const purple = (try GateState.parse(a, "gates 1\nverdict a G0 purple\n")).err;
    try std.testing.expect(has(u8, purple, "line 2") != null);
    try std.testing.expect((try GateState.parse(a, "gates 1\nbench a\n")) == .err);
    try std.testing.expect((try words(a, "a \"b")) == .err);
    const w = (try words(a, "x \"a \\\"b\\\\\" c")).ok;
    try std.testing.expectEqualStrings("a \"b\\", w[1]);
    for ([_][]const u8{ "plain", "two words", "q\"uote", "back\\slash", "" }) |s| {
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(a, "k ");
        try quote(a, &line, s);
        const got = (try words(a, line.items)).ok;
        try std.testing.expectEqualStrings(s, if (got.len > 1) got[1] else "");
    }
    try std.testing.expect(glob("*.shbench", "ota_tb.shbench"));
    try std.testing.expect(glob("ota_*.shbench", "ota_tb.shbench"));
    try std.testing.expect(!glob("ota_*.shbench", "x_tb.shbench"));
    const p = try freezePattern(a, "ota/<cell>_*.shbench", "x", "ota");
    try std.testing.expectEqualStrings("ota", p[0]);
    try std.testing.expectEqualStrings("ota_*.shbench", p[1]);
}

test "a changed bench fails unless its change is logged" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Now = struct {
        bytes: []const u8,
        fn f(n: @This(), _: []const u8) ?[64]u8 {
            return std.fmt.bytesToHex(Digest.hash(n.bytes).bytes, .lower);
        }
    };
    const golden = std.fmt.bytesToHex(Digest.hash("golden").bytes, .lower);
    const rows = try std.fmt.allocPrint(a, "gates 1\nbench ota ota/tb.shbench {s}\n", .{&golden});
    const s = (try GateState.parse(a, rows)).ok;
    const same = try s.freezeMismatches(a, "ota", Now{ .bytes = "golden" }, Now.f);
    try std.testing.expectEqual(@as(usize, 0), same.len);
    const edited = Now{ .bytes = "edited to pass" };
    const changed = try s.freezeMismatches(a, "ota", edited, Now.f);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    const new = std.fmt.bytesToHex(Digest.hash("edited to pass").bytes, .lower);
    const logged = try std.fmt.allocPrint(a, "{s}bench_change ota ota/tb.shbench {s} " ++
        "\"spec moved\"\n", .{ rows, &new });
    const l = (try GateState.parse(a, logged)).ok;
    const fine = try l.freezeMismatches(a, "ota", edited, Now.f);
    try std.testing.expectEqual(@as(usize, 0), fine.len);
}
