//! The design steps: the gate and design hash over every selected config, and per job one
//! elaboration and one `sprack` builder script (`deck.py`): the netlist's script, the run's
//! analysis cards (op() `.save`, the Monte Carlo `.option seed`), then
//! `c.write("netlist.cir", <grammar>)`. A blocked or untranslatable job fails with its reason. Pure
//! (elab + netlist); scratch in `a`.
//!
//! Plugin functions (`Design.funcs`, a gm/Id width) are called here, synchronously, so `design` and
//! `prepare` run on the frame, as every caller does: a wasm plugin's call and its buffers are the
//! frame's, and a process plugin's is a line and its answer under the host's lock
//! (plugin/bridge/funcs.zig, plugin/process/calls.zig), cached per argument list. A function that
//! does not answer blocks the design or fails the job: the record's `cached` value is for drawing,
//! never for a simulation.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const expr = @import("../../entity/expr/expr.zig");
const netlist = @import("../netlist/netlist.zig");
const run_entity = @import("../../entity/run/run.zig");
const tools = @import("tools.zig");
const op_save = @import("op_save.zig");
const sources = @import("sources.zig");

const Jobs = run_entity.Jobs;
const Results = run_entity.Results;
const Digest = run_entity.Digest;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Elab = elab.Elab;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Why a design cannot run: cells to open, or error violations as
/// `"{code} {cell} {path} {param}: {detail}"` (or a plugin function that gave no answer).
const Blocked = union(enum) { needs_open: []const u32, violations: []const []const u8 };

/// The elab dialect a simulator's rows are written in: the target itself when it reads SPICE
/// syntax, else ngspice.
pub fn emitDialect(sim: *const tools.SimDesc) elab.Dialect {
    assert(sim.args.len > 0);
    assert(sim.name.len > 0);
    const d = std.meta.stringToEnum(elab.Dialect, sim.name) orelse return .ngspice;
    return if (netlist.dialect.isSpice(d) and d != .espice) d else .ngspice;
}

/// The blocking findings of `e`, or null (texts in `a`).
pub fn gate(a: Allocator, e: *const Elab) Allocator.Error!?Blocked {
    assert(e.cells.items.len > 0);
    if (e.needs_open.items.len > 0) return .{ .needs_open = try a.dupe(u32, e.needs_open.items) };
    var out: std.ArrayList([]const u8) = .empty;
    for (e.violations.rows.items) |v| {
        if (v.code.severity() != .err) continue;
        try out.append(a, try std.fmt.allocPrint(a, "{s} {s} {s} {s}: {s}", .{
            v.code.asStr(), nameOr(e, v.cell), nameOr(e, v.path), nameOr(e, v.param),
            nameOr(
                e,
                v.detail,
            ),
        }));
    }
    assert(out.items.len <= e.violations.rows.items.len);
    return if (out.items.len == 0) null else .{ .violations = out.items };
}

fn nameOr(e: *const Elab, n: elab.Name) []const u8 {
    assert(e.names.ends.items.len > 0 or n == elab.names.NONE);
    if (n == elab.names.NONE) return "-";
    const s = e.names.get(n);
    assert(s.len < std.math.maxInt(u32));
    return s;
}

/// Rust `{:?}` of the needs-open rows (`[1, 2]`).
pub fn rowsDebug(a: Allocator, rows: []const u32) Allocator.Error![]const u8 {
    assert(rows.len < 1 << 20);
    assert(rows.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (rows, 0..) |r, i| try out.print(a, "{s}{d}", .{ if (i == 0) "" else ", ", r });
    try out.append(a, ']');
    return out.items;
}

/// What a run elaborates: the project, its bench and the environment for `${NAME}`.
pub const Design = struct {
    project: *const Project,
    top: DocHandle,
    env: []const doc.Assignment = &.{},
    /// The plugin functions expressions call (`no_funcs`: the CLI, which hosts none).
    funcs: elab.Funcs = elab.no_funcs,
    /// Where relative corner paths resolve; null leaves them as written.
    dirs: ?sources.Dirs = null,
    /// Cards every job gets with its analyses, only for a simulator that keeps names; "" none.
    extra: []const u8 = "",
};

/// A prepared job: its whole `deck.py` (`gpa`-owned) and the sources it needs (in the
/// prepare arena).
pub const Prepared = struct { deck: []u8, sources: []const sources.Source };

/// The run's tables a step writes.
pub const Tables = struct { jobs: *Jobs, results: *Results };

/// The design hash over every config the jobs use, or why the design is blocked.
pub fn design(
    gpa: Allocator,
    a: Allocator,
    in: Design,
    jobs: *const Jobs,
    dialect: elab.Dialect,
) !union(enum) { ok: Digest, blocked: Blocked } {
    assert(in.project.doc(in.top) != null);
    const project = in.project;
    const top = in.top;
    const env = in.env;
    var configs: std.ArrayList(?[]const u8) = .empty;
    for (0..jobs.len()) |j| try configs.append(a, jobs.configOf(@intCast(j)));
    std.sort.block(?[]const u8, configs.items, {}, lessOpt);
    if (configs.items.len == 0) try configs.append(a, null);
    var reached: std.ArrayList(Reached) = .empty;
    for (configs.items, 0..) |c, i| {
        if (i > 0 and eqOpt(configs.items[i - 1], c)) continue;
        var watch: Watch = .{ .inner = in.funcs };
        var e = try elab.elaborateTop(
            gpa,
            project,
            top,
            .{ .config = c, .env = env, .dialect = dialect },
            watch.funcs(),
        );
        defer e.deinit(gpa);
        if (try gate(a, &e)) |b| return .{ .blocked = b };
        if (try watch.blocked(a)) |b| return .{ .blocked = b };
        for (e.cells.items) |cell| if (cell.row != elab.names.NONE)
            try reached.append(
                a,
                .{ .name = try a.dupe(u8, e.names.get(cell.cell)), .row = cell.row },
            );
    }
    std.sort.block(Reached, reached.items, {}, lessReached);
    var texts: std.ArrayList([]const u8) = .empty;
    const bench = try project.doc(top).?.canonical(a);
    try texts.append(a, bench);
    var h = Sha256.init(.{});
    part(&h, "schemify design 1");
    part(&h, try project.writeLock(a));
    for (project.manifest.sets) |s| {
        part(&h, s.name);
        part(&h, s.value);
        try texts.append(a, s.value);
    }
    part(&h, &doc.index.sha256(bench));
    for (reached.items, 0..) |r, i| {
        if (i > 0 and reached.items[i - 1].row == r.row and std.mem.eql(
            u8,
            reached.items[i - 1].name,
            r.name,
        )) continue;
        const cell = try project.interface(r.row).?.canonical(a);
        try texts.append(a, cell);
        part(&h, r.name);
        part(&h, &doc.index.sha256(cell));
    }
    try partEnv(&h, a, texts.items, env);
    var key: std.ArrayList(u8) = .empty;
    for (0..jobs.len()) |j| {
        key.clearRetainingCapacity();
        try jobs.writeKey(a, @intCast(j), &key);
        part(&h, key.items);
    }
    if (dialect != .ngspice) part(&h, dialect.asStr());
    const digest = h.finalResult();
    assert(!std.mem.allEqual(u8, &digest, 0));
    return .{ .ok = digest };
}

/// The variables of `env` that the design's `texts` name (`${NAME}`), and no others: the same
/// design is the same run from another terminal, or after the computer restarted.
fn partEnv(
    h: *Sha256,
    a: Allocator,
    texts: []const []const u8,
    env: []const doc.Assignment,
) Allocator.Error!void {
    for (env) |s| if (try named(a, texts, s.name)) {
        part(h, s.name);
        part(h, s.value);
    };
}

/// Whether one of `texts` reads the variable `name`.
fn named(a: Allocator, texts: []const []const u8, name: []const u8) Allocator.Error!bool {
    const word = try std.fmt.allocPrint(a, "${{{s}", .{name});
    for (texts) |t| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, t, from, word)) |i| {
            from = i + word.len;
            if (from == t.len) return true;
            if (!std.ascii.isAlphanumeric(t[from]) and t[from] != '_') return true;
        }
    }
    return false;
}

/// A cell the design reaches: its name and project row.
const Reached = struct { name: []const u8, row: u32 };

fn lessReached(_: void, x: Reached, y: Reached) bool {
    return switch (std.mem.order(u8, x.name, y.name)) {
        .lt => true,
        .gt => false,
        .eq => x.row < y.row,
    };
}

fn part(h: *Sha256, bytes: []const u8) void {
    assert(bytes.len < 1 << 40);
    comptime assert(@sizeOf(u64) == 8);
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, bytes.len, .little);
    h.update(&len);
    h.update(bytes);
}

fn eqOpt(x: ?[]const u8, y: ?[]const u8) bool {
    assert(x == null or x.?.len > 0);
    assert(y == null or y.?.len > 0);
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

fn lessOpt(_: void, x: ?[]const u8, y: ?[]const u8) bool {
    assert(x == null or x.?.len > 0);
    assert(y == null or y.?.len > 0);
    if (x == null) return y != null;
    if (y == null) return false;
    return std.mem.order(u8, x.?, y.?) == .lt;
}

/// Elaborates the design as job `j` sets it up: its config, corner and parameter
/// overrides (the overrides live in `s`).
// tidy: allow(too-many-parameters) the job, and the registry the caller may have wrapped
pub fn elaborateJob(
    gpa: Allocator,
    s: Allocator,
    in: Design,
    jobs: *const Jobs,
    j: u32,
    dialect: elab.Dialect,
    funcs: elab.Funcs,
) !Elab {
    const r = jobs.assignRange(j);
    const over = try s.alloc(doc.Assignment, r[1] - r[0]);
    for (over, r[0]..) |*o, k| o.* = jobs.assignment(@intCast(k));
    return elab.elaborateTop(gpa, in.project, in.top, .{
        .config = jobs.configOf(j),
        .corner = jobs.cornerOf(j),
        .overrides = over,
        .env = in.env,
        .dialect = dialect,
    }, funcs);
}

/// Prepares job `j`: elaborates it, records its vars and op() vectors, and returns its
/// `deck.py` and sources; null after failing the job (blocked, untranslatable).
pub fn prepare(
    gpa: Allocator,
    a: *std.heap.ArenaAllocator,
    in: Design,
    t: Tables,
    j: u32,
    sim: *const tools.SimDesc,
) !?Prepared {
    const project = in.project;
    const jobs = t.jobs;
    const results = t.results;
    assert(j < jobs.len());
    const s = a.allocator();
    const dialect = emitDialect(sim);
    var watch: Watch = .{ .inner = in.funcs };
    var e = try elaborateJob(gpa, s, in, jobs, j, dialect, watch.funcs());
    defer e.deinit(gpa);
    if (try gate(s, &e) orelse try watch.blocked(s)) |b| {
        try results.fail(gpa, jobs, j, try blockedText(s, b));
        return null;
    }
    try setVars(gpa, results, j, &e);
    if (in.dirs) |d| _ = try sources.resolveCorners(gpa, s, &e, d);
    var script: netlist.Script = .{};
    defer script.deinit(gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(gpa);
    try netlist.emitScript(gpa, a, &e, .{ .source = dialect }, &script, &map);
    var cards: std.ArrayList(u8) = .empty;
    try cards.appendSlice(s, try opCards(gpa, s, results, j, &map, sim));
    const implied = op_save.implied(&e);
    if (op_save.supports(sim) and (implied or op_save.hasCard(&e, ".op"))) {
        // The bench's own `.save` decides what else is kept.
        const all = cards.items.len == 0 and !op_save.hasCard(&e, ".save");
        const devices = try op_save.collect(s, &e, &map, dialect);
        try op_save.cards(s, &devices, sim, all, &cards);
        if (implied and devices.rows.items.len > 0) try cards.appendSlice(s, ".op\n");
    }
    if (in.extra.len > 0 and sim.flags.keeps_names) try cards.appendSlice(s, in.extra);
    if (cards.items.len > 0) try script.appendAnalyses(gpa, s, cards.items);
    // The seed is the simulator's own card: a code block of its grammar, never read as an
    // option (SPRack has no spelling of `seed` to translate it into).
    if (jobs.seedOf(j)) |seed| if (sim.seed.len > 0) {
        var b: [16]u8 = undefined;
        const n = try std.fmt.bufPrint(&b, "{d}", .{seed});
        const card = try std.mem.replaceOwned(u8, s, sim.seed, "{n}", n);
        try script.appendCode(gpa, card, sim.grammar);
    };
    if (script.gaps.items.len > 0) {
        try results.fail(
            gpa,
            jobs,
            j,
            try std.fmt.allocPrint(
                s,
                "untranslated: {s}",
                .{std.mem.trimEnd(u8, script.gaps.items, "\n")},
            ),
        );
        return null;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try script.finish(gpa, run_entity.limits.NETLIST, sim.grammar, &out);
    assert(out.items.len > 0);
    const srcs = try sources.sources(s, project, &e, sim);
    return .{ .deck = try out.toOwnedSlice(gpa), .sources = srcs };
}

/// Resolves job `j`'s op() vectors into `t.results` as `prepare` does and writes nothing
/// else: a saved run re-measured from its raw files has no vectors of its own. Null, or why
/// the design no longer elaborates (the vectors stay missing).
pub fn opVectors(
    gpa: Allocator,
    a: *std.heap.ArenaAllocator,
    in: Design,
    t: Tables,
    j: u32,
    sim: *const tools.SimDesc,
) !?[]const u8 {
    assert(j < t.jobs.len());
    const s = a.allocator();
    const dialect = emitDialect(sim);
    var e = try elaborateJob(gpa, s, in, t.jobs, j, dialect, in.funcs);
    defer e.deinit(gpa);
    if (try gate(s, &e)) |b| return try blockedText(s, b);
    var script: netlist.Script = .{};
    defer script.deinit(gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(gpa);
    try netlist.emitScript(gpa, a, &e, .{ .source = dialect }, &script, &map);
    _ = try opCards(gpa, s, t.results, j, &map, sim);
    return null;
}

/// Job `j`'s MOS devices as `prepare` saves them, texts in `a`; null when the design no
/// longer elaborates or `sim`'s runs save none.
pub fn opDevices(
    gpa: Allocator,
    a: *std.heap.ArenaAllocator,
    in: Design,
    jobs: *const Jobs,
    j: u32,
    sim: *const tools.SimDesc,
) !?op_save.Devices {
    assert(j < jobs.len());
    if (!op_save.supports(sim)) return null;
    const s = a.allocator();
    const dialect = emitDialect(sim);
    var e = try elaborateJob(gpa, s, in, jobs, j, dialect, in.funcs);
    defer e.deinit(gpa);
    if (try gate(s, &e) != null) return null;
    var script: netlist.Script = .{};
    defer script.deinit(gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(gpa);
    try netlist.emitScript(gpa, a, &e, .{ .source = dialect }, &script, &map);
    return try op_save.collect(s, &e, &map, dialect);
}

/// A registry that keeps the name of the first function it could not answer: elaboration took
/// the record's `cached` value for it (or failed, which the gate says).
const Watch = struct {
    inner: elab.Funcs,
    buf: [128]u8 = undefined,
    len: usize = 0,

    /// The registry; it borrows `w`.
    fn funcs(w: *Watch) elab.Funcs {
        assert(w.len == 0);
        return .{ .ctx = w, .callFn = call };
    }

    /// Why the design may not run: a value is not what its function says. Null when every
    /// call was answered.
    fn blocked(w: *const Watch, a: Allocator) Allocator.Error!?Blocked {
        assert(w.len <= w.buf.len);
        if (w.len == 0) return null;
        const why = try std.fmt.allocPrint(a, "plugin function `{s}` gave no answer: turn its " ++
            "plugin on (or, when it is on and busy, run again); a value cached in the file is " ++
            "never simulated", .{w.buf[0..w.len]});
        return .{ .violations = try a.dupe([]const u8, &.{why}) };
    }

    fn call(ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?elab.values.FuncResult {
        const w: *Watch = @ptrCast(@alignCast(ctx.?));
        assert(name.len > 0);
        if (w.inner.call(name, args)) |r| return r;
        if (w.len == 0) {
            w.len = @min(name.len, w.buf.len);
            @memcpy(w.buf[0..w.len], name[0..w.len]);
        }
        return null;
    }
};

/// `cells not open: rows [r1, r2]` or `blocked: {violations joined "; "}`.
fn blockedText(s: Allocator, b: Blocked) Allocator.Error![]const u8 {
    const msg = switch (b) {
        .needs_open => |rows| try std.fmt.allocPrint(
            s,
            "cells not open: rows {s}",
            .{try rowsDebug(s, rows)},
        ),
        .violations => |v| try std.fmt.allocPrint(
            s,
            "blocked: {s}",
            .{try std.mem.join(s, "; ", v)},
        ),
    };
    assert(msg.len > 0);
    return msg;
}

/// Stores each bench var whose elaborated text is a number.
fn setVars(gpa: Allocator, results: *Results, j: u32, e: *const Elab) Allocator.Error!void {
    assert(j < run_entity.limits.JOBS_MAX);
    try results.ensure(gpa, j);
    const b = &e.bench;
    assert(b.var_name.items.len == b.var_text.items.len);
    for (b.var_name.items, b.var_text.items) |n, t| {
        const v = Results.find(results.vars, e.names.get(n)) orelse continue;
        switch (expr.num_text.parseNum(e.names.get(t))) {
            .ok => |x| results.setVar(j, v, x),
            .err => {},
        }
    }
}

/// Resolves every op() signal to the simulator's device vector (or why not) and appends
/// the `.save all` / `.save @v…` cards for the resolved ones.
fn opCards(
    gpa: Allocator,
    s: Allocator,
    results: *Results,
    j: u32,
    map: *const netlist.NameMap,
    sim: *const tools.SimDesc,
) ![]const u8 {
    assert(results.op_vector.items.len == results.rows * results.ops.len);
    var cards: std.ArrayList(u8) = .empty;
    try results.ensure(gpa, j);
    var saves: std.ArrayList(u8) = .empty;
    for (results.ops, 0..) |op, k| {
        const parts = expr.opParts(op);
        var v: run_entity.results.OpVec = undefined;
        if (sim.op_vector.len == 0 or !sim.flags.keeps_names) {
            v = .{ .missing = .{
                .code = .X006,
                .why = try std.fmt.allocPrint(
                    s,
                    "op() needs device operating-point data, which {s} does not provide",
                    .{sim.name},
                ),
            } };
        } else {
            var dev: std.ArrayList(u8) = .empty;
            if (map.spiceDevice(s, parts.instance, &dev)) {
                const lower = try std.ascii.allocLowerString(s, parts.parameter);
                const t1 = try std.mem.replaceOwned(u8, s, sim.op_vector, "{dev}", dev.items);
                v = .{ .vector = try std.mem.replaceOwned(u8, s, t1, "{param}", lower) };
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => v = .{ .missing = .{
                    .code = .X004,
                    .why = try std.fmt.allocPrint(s, "op(): {s}", .{dev.items}),
                } },
            }
        }
        if (v == .vector) try saves.print(
            s,
            "{s} {s}",
            .{ if (saves.items.len == 0) ".save all\n.save" else "", v.vector },
        );
        try results.setOpVector(j, k, v);
    }
    if (saves.items.len > 0) {
        try cards.appendSlice(s, saves.items);
        try cards.append(s, '\n');
    }
    assert(cards.items.len <= saves.items.len + 1);
    return cards.items;
}

test "a run is named by the variables its design reads, not by the terminal it starts in" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const texts = [_][]const u8{ "lib x path ${PDK_ROOT}/lib", "R ${RL}" };
    for ([_]struct { []const doc.Assignment, bool }{
        .{ &.{.{ .name = "TERM", .value = "xterm" }}, false },
        .{ &.{.{ .name = "PDK", .value = "/x" }}, false }, // only the head of a name it reads
        .{ &.{.{ .name = "PDK_ROOT", .value = "/x" }}, true },
        .{ &.{.{ .name = "RL", .value = "1k" }}, true },
    }) |c| {
        var h = Sha256.init(.{});
        const plain = h.peek();
        try partEnv(&h, a, &texts, c[0]);
        try t.expectEqual(c[1], !std.mem.eql(u8, &plain, &h.peek()));
    }
}
