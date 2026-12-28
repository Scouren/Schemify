//! The best candidate so far of each bench (harness plan T12), kept as data under the project: the
//! run, its worst margin and the text of every document it simulated. A run is a candidate when it
//! is the agent's own `sim.run` over every corner of the bench; one whose every spec passes beats
//! one that fails any, then the larger worst margin wins. A bench whose outputs, bounds or corners
//! changed is another question: its old best is dropped, never compared.
//!
//! Nothing is restored by itself. A run that is worse says so (`settled`), the person is told at
//! the turn's end (`note`), and `best.restore` stages the kept text for the person to accept.
//!
//! Contents: settled, note, restore.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold: once a run, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const run_entity = @import("../../../entity/run/run.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const reach = @import("recompute/reach.zig");
const reads = @import("reads.zig");
const recompute = @import("recompute/recompute.zig");
const reply = @import("reply.zig");
const runs = @import("recompute/runs.zig");
const spec_rows = @import("spec_rows.zig");
const view = @import("view.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Out = std.ArrayList(u8);
const Row = run_entity.spec_table.Row;

/// Where they are kept, project-relative: one file a bench.
const DIR = ".schemify/tools/flow/best";
const HEAD = "best 1";
/// Most bytes of documents a candidate keeps; a larger design has no best.
const BYTES_MAX: usize = 4 << 20;

/// How good a run is.
const Score = struct {
    pass: bool,
    worst: f64,

    fn beats(x: Score, y: Score) bool {
        if (x.pass != y.pass) return x.pass;
        return x.worst > y.worst;
    }
};

/// One kept candidate, its texts in the file's bytes.
const Best = struct {
    id: u32,
    /// What its bench asked (`question`).
    question: u64,
    score: Score,
    spec: []const u8,
    /// `{bytes} {path}` lines and their bytes.
    docs: []const u8,
};

/// A settled run `s` of `tool` with spec table `rows`: kept when it is the best so far, and
/// `,"best"` of the answer: this run, or the better one before it.
// tidy: allow(too-many-parameters) a settled run, its table and where the answer goes
pub fn settled(
    h: *Harness,
    a: Allocator,
    s: *const jobs.Sim,
    tool: []const u8,
    rows: []const Row,
    in: run_entity.spec_table.In,
    out: *Out,
) Allocator.Error!void {
    if (rows.len == 0 or !std.mem.eql(u8, tool, "sim.run")) return;
    if ((try run_entity.spec_table.cornersNotRun(a, in)).len > 0) return;
    const io = h.ports.ctx.?.io;
    var now: Score = .{ .pass = true, .worst = std.math.inf(f64) };
    var spec: []const u8 = rows[0].name;
    for (rows) |*r| {
        const norm = if (r.verdict == .unmeasured) null else r.norm_margin;
        const m = norm orelse -std.math.inf(f64);
        now.pass = now.pass and r.verdict == .pass;
        if (m < now.worst) now.worst, spec = .{ m, r.name };
    }
    const q = question(try s.opened.project.doc(s.opened.top).?.canonical(a));
    const path = try pathOf(h, a, s.rel);
    const old = try read(io, a, path);
    const worse = if (old) |b| b.question == q and !now.beats(b.score) and b.id != s.id else false;
    if (worse) {
        const b = old.?;
        try out.print(a, ",\"best\":{{\"run\":\"r{d}\",\"all_pass\":{}", .{ b.id, b.score.pass });
        try spec_rows.number(a, out, "worst_norm_margin", b.score.worst);
        try reply.field(a, out, "spec", b.spec);
        try out.print(a, ",\"restore\":\"best.restore\"}}", .{});
        if (b.score.beats(now)) try regressed(h, a, s, b, now);
        return;
    }
    const rc = recompute.ofBench(h, a, s.rel);
    const docs = try docsOf(h, &rc, a, s) orelse return;
    var text: Out = .empty;
    try text.print(a, HEAD ++ "\nrun {d}\nquestion {x}\npass {}\nworst {d}\nspec {s}\n", .{
        s.id, q, now.pass, now.worst, spec,
    });
    try text.appendSlice(a, docs);
    if (try platform.fs.writeAtomic(io, a, path, text.items) != null) return; // none is kept
    if (h.best_note.len > 0) h.gpa.free(h.best_note);
    h.best_note = "";
    try out.print(a, ",\"best\":{{\"run\":\"r{d}\",\"all_pass\":{},\"this\":true}}", .{
        s.id, now.pass,
    });
}

/// The note for the person: the last run is worse than a kept one.
fn regressed(h: *Harness, a: Allocator, s: *const jobs.Sim, b: Best, now: Score) !void {
    const word = struct {
        fn of(al: Allocator, x: Score) Allocator.Error![]const u8 {
            const pct = @import("waves.zig").short(100 * x.worst, 3);
            const all = if (x.pass) "every spec passes" else "not every spec passes";
            if (!std.math.isFinite(x.worst)) return all;
            return std.fmt.allocPrint(al, "{s}, worst margin {d} %", .{ all, pct });
        }
    }.of;
    const text = try std.fmt.allocPrint(h.gpa, "Best so far on {s}: r{d} ({s}). The last run, " ++
        "r{d}, is worse ({s}). Ask to restore r{d}: its text is staged for you to accept.", .{
        s.rel, b.id, try word(a, b.score), s.id, try word(a, now), b.id,
    });
    if (h.best_note.len > 0) h.gpa.free(h.best_note);
    h.best_note = text;
}

/// The note a turn ends with, taken; null when the last run was not worse. In `h.gpa`.
pub fn note(h: *Harness) ?[]const u8 {
    if (h.best_note.len == 0) return null;
    defer h.best_note = "";
    return h.best_note;
}

/// What bench text `text` asks: everything but the records a sizing step writes (its vars and
/// instances).
fn question(text: []const u8) u64 {
    var hs = std.hash.Wyhash.init(0);
    var skip = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const inner = l.len > 0 and l[0] == ' ';
        if (!inner) skip = std.mem.startsWith(u8, l, "var ") or std.mem.startsWith(u8, l, "inst ");
        if (skip or l.len == 0) continue;
        hs.update(l);
        hs.update("\n");
    }
    return hs.final();
}

/// Where the best of bench `rel` is kept, absolute.
fn pathOf(h: *const Harness, a: Allocator, rel: []const u8) Allocator.Error![]const u8 {
    const name = std.hash.Wyhash.hash(0, rel);
    return std.fmt.allocPrint(a, "{s}/" ++ DIR ++ "/{x:0>16}", .{ h.ports.root, name });
}

/// The documents `s` simulated: the bench and every project cell it reaches, as staged then, else
/// as on disk; null when they are too large or a file changed since.
fn docsOf(h: *Harness, rc: *const recompute.Rc, a: Allocator, s: *const jobs.Sim) !?[]const u8 {
    const dir = std.mem.trimStart(u8, s.run.runner.cfg.dir[h.ports.root.len..], "/");
    if (try runs.isStale(rc, s.rel, dir)) return null;
    var out: Out = .empty;
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    for (s.opened.extra) |x| {
        const rel = try platform.paths.relPath(a, h.ports.root, x.path) orelse continue;
        try taken.put(a, rel, {});
        try out.print(a, "{d} {s}\n{s}", .{ x.bytes.len, rel, x.bytes });
    }
    for (try reach.files(rc, s.rel)) |f| {
        if (taken.contains(f.rel)) continue;
        try out.print(a, "{d} {s}\n{s}", .{ f.bytes.len, f.rel, f.bytes });
        if (out.items.len > BYTES_MAX) return null;
    }
    return if (out.items.len > BYTES_MAX) null else out.items;
}

/// The candidate kept at `path`; null when there is none or it does not read.
fn read(io: std.Io, a: Allocator, path: []const u8) Allocator.Error!?Best {
    var left: []const u8 = switch (try platform.fs.read(io, a, path)) {
        .ok => |b| b,
        .err => return null,
    };
    var words: [6][]const u8 = undefined;
    const heads = [_][]const u8{ HEAD, "run ", "question ", "pass ", "worst ", "spec " };
    for (&words, heads) |*w, head| {
        const nl = std.mem.indexOfScalar(u8, left, '\n') orelse return null;
        if (!std.mem.startsWith(u8, left[0..nl], head)) return null;
        w.* = left[head.len..nl];
        left = left[nl + 1 ..];
    }
    return .{
        .id = std.fmt.parseInt(u32, words[1], 10) catch return null,
        .question = std.fmt.parseInt(u64, words[2], 16) catch return null,
        .score = .{
            .pass = std.mem.eql(u8, words[3], "true"),
            .worst = std.fmt.parseFloat(f64, words[4]) catch return null,
        },
        .spec = words[5],
        .docs = left,
    };
}

/// `best.restore`: every kept document that is not what the project has now becomes one stage,
/// for the person to accept or reject; a document that is gone is said, never written.
pub fn restore(h: *Harness, a: Allocator, args: toolcenter.Args) Allocator.Error!Reply {
    assert(args.str("bench").len > 0);
    if (h.ports.ctx == null) return .{ .err = "best.restore: needs a project" };
    const port = h.ports.stage orelse return .{ .err = "best.restore: no editor to stage into" };
    const rel = try reads.tidy(a, args.str("bench"));
    const b = try read(h.ports.ctx.?.io, a, try pathOf(h, a, rel)) orelse return .{
        .err = try std.fmt.allocPrint(a, "best.restore: no best run of {s} is kept: a sim.run " ++
            "over every corner keeps one", .{rel}),
    };
    const extra = switch (try view.files(h, a, .staged, rel)) {
        .ok => |x| x,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "best.restore: {s}", .{e}) },
    };
    const what = try std.fmt.allocPrint(a, "restore r{d}", .{b.id});
    var staged: std.ArrayList([]const u8) = .empty;
    var refused: std.ArrayList([]const u8) = .empty;
    var left = b.docs;
    // Bounded by the file: each pass takes a header line and its bytes.
    while (std.mem.indexOfScalar(u8, left, '\n')) |nl| {
        const sp = std.mem.indexOfScalar(u8, left[0..nl], ' ') orelse break;
        const n = std.fmt.parseInt(usize, left[0..sp], 10) catch break;
        if (n > left.len - nl - 1) break;
        const path, const then = .{ left[sp + 1 .. nl], left[nl + 1 ..][0..n] };
        left = left[nl + 1 + n ..];
        const ops = switch (try opsTo(h, a, path, then, extra)) {
            .ok => |x| x,
            .err => |e| {
                try refused.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }));
                continue;
            },
        };
        if (ops.len == 0) continue;
        const label = try @import("gate_state.zig").label(h, a, path, what);
        if (try port.run(port.ctx, path, ops, label)) |why| {
            try refused.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ path, why }));
        } else try staged.append(a, path);
    }
    var out: Out = .empty;
    try out.print(a, "{{\"run\":\"r{d}\",\"all_pass\":{},\"staged\":", .{ b.id, b.score.pass });
    try reply.writeStrs(a, &out, staged.items);
    if (refused.items.len > 0) {
        try out.appendSlice(a, ",\"refused\":");
        try reply.writeStrs(a, &out, refused.items);
    }
    if (staged.items.len + refused.items.len == 0) {
        try reply.field(a, &out, "note", "the project is that run's already");
    }
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// The op text that turns document `path` of the staged view into `then`; empty when it is that.
fn opsTo(
    h: *Harness,
    a: Allocator,
    path: []const u8,
    then: []const u8,
    extra: anytype,
) Allocator.Error!platform.Res([]const u8) {
    const abs = switch (try reads.resolve(h, a, path)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const now = for (extra) |x| {
        if (platform.paths.order(x.path, abs) == .eq) break x.bytes;
    } else switch (try platform.fs.read(h.ports.ctx.?.io, a, abs)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (std.mem.eql(u8, now, then)) return .{ .ok = "" };
    var docs: [2]doc.Document = undefined;
    for ([_][]const u8{ now, then }, &docs) |text, *d| {
        var why: Out = .empty;
        d.* = doc.Document.fromText(a, text, 7, &why) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .err = why.items },
        };
    }
    if (docs[0].kind != docs[1].kind) return .{ .err = "it is another kind of document now" };
    var out: Out = .empty;
    const ops = try doc.diff.diffOps(a, &docs[0], &docs[1]);
    if (ops.len > 0) try doc.optext.opsToText(a, ops, &out);
    return .{ .ok = out.items };
}

test "a bench asks the same whatever its sizes; another bound or analysis is another question" {
    const t = std.testing;
    const spec = "spec g\n  min 1\n\n";
    const tb = "schemify 1 shbench\n\ninst 0a ./x\n  W 2\n\nvar W 2\n  min 1\n\n" ++ spec;
    const q = question(tb);
    const other = "schemify 1 shbench\n\ninst 0a ./x\n  W 9\n\nvar W 7\n\n" ++ spec;
    try t.expectEqual(q, question(other));
    try t.expect(q != question("schemify 1 shbench\n\nvar W 2\n\nspec g\n  min 2\n"));
    try t.expect((Score{ .pass = true, .worst = 0 }).beats(.{ .pass = false, .worst = 9 }));
    try t.expect((Score{ .pass = false, .worst = -0.1 }).beats(.{ .pass = false, .worst = -0.2 }));
    const none: Score = .{ .pass = false, .worst = -std.math.inf(f64) };
    try t.expect(!none.beats(.{ .pass = false, .worst = -5 }));
}
