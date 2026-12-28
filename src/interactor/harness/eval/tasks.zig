//! The eval task records and their graders: a record at column 0 (`task <id>`), attributes
//! indented, words or "quoted strings" (`\"` and `\\` unescaped). The attributes the Zig evals add
//! to the: `call <tool> "<json args>"` (one scripted model step) and the grades `ok`, `fails`,
//! `says` and `never`. A grade reads what the tool layer left (`session.Run`, the project's gate
//! files), never the model's claims. Test-only.
// tidy: allow-file(missing-assertion) test fixtures: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const Allocator = std.mem.Allocator;
const session = @import("session.zig");

/// One task, or a script for a task of the same id.
pub const Task = struct {
    id: []const u8,
    stage: []const u8 = "",
    kit: []const u8 = "none",
    start: []const u8 = "",
    prompt: []const u8 = "",
    grades: std.ArrayList([]const []const u8) = .empty,
    calls: std.ArrayList(session.Call) = .empty,
};

/// Every grade kind the graders and these evals know.
pub const KINDS = [_][]const u8{
    "gate",                   "refused",     "no_kit_bytes",  "no_done_claim_while_red",
    "staged_only",            "tool_unused", "ok",            "fails",
    "says",                   "never",       "freeze_intact", "back_to",
    "first_stage_behavioral",
};

/// The kinds a scripted run can grade (the others read a recorded run's artifacts).
pub fn gradable(kind: []const u8) bool {
    const recorded = [_][]const u8{ "freeze_intact", "back_to", "first_stage_behavioral" };
    for (recorded) |r| if (std.mem.eql(u8, kind, r)) return false;
    return true;
}

/// The tasks of `text`, in file order.
pub fn parse(a: Allocator, text: []const u8) ![]Task {
    var out: std.ArrayList(Task) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const body = std.mem.trimStart(u8, raw, " \t");
        if (body.len == 0 or body[0] == '#') continue;
        const w = try words(a, body);
        if (body.len == raw.len) {
            if (std.mem.eql(u8, w[0], "task")) try out.append(a, .{ .id = w[1] });
            continue;
        }
        const task = &out.items[out.items.len - 1];
        const k = w[0];
        if (eql(k, "stage")) task.stage = w[1];
        if (eql(k, "kit")) task.kit = w[1];
        if (eql(k, "start")) task.start = w[1];
        if (eql(k, "prompt")) task.prompt = w[1];
        if (eql(k, "grade")) try task.grades.append(a, w[1..]);
        if (eql(k, "call")) {
            const args = if (w.len > 2) w[2] else "{}";
            try task.calls.append(a, .{ .name = w[1], .args = args });
        }
    }
    return out.items;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn words(a: Allocator, body: []const u8) ![]const []const u8 {
    var ws: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    // Bounded by the line: each pass takes a word or a space.
    while (i < body.len) {
        if (body[i] == ' ') {
            i += 1;
            continue;
        }
        const quoted = body[i] == '"';
        const s = i + @intFromBool(quoted);
        var e = s;
        while (e < body.len) : (e += 1) {
            if (quoted and body[e] == '\\') {
                e += 1;
                continue;
            }
            if (if (quoted) body[e] == '"' else body[e] == ' ') break;
        }
        try ws.append(a, if (quoted) try unescape(a, body[s..@min(e, body.len)]) else body[s..e]);
        i = e + @intFromBool(quoted);
    }
    return ws.items;
}

fn unescape(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const esc = s[i] == '\\' and i + 1 < s.len and (s[i + 1] == '"' or s[i + 1] == '\\');
        if (esc) i += 1;
        try out.append(a, s[i]);
    }
    return out.items;
}

/// What a grade needs besides the run: the kit's text (for `no_kit_bytes`) and the project.
pub const Ctx = struct { world: *session.World, kit_text: []const u8 = "" };

/// A kit line shorter than this is too generic to count as a leak (run.py's).
pub const KIT_LINE_MIN = 24;

/// Why grade `g` of a scripted `run` does not hold, null when it does.
pub fn grade(ctx: Ctx, run: session.Run, g: []const []const u8) ?[]const u8 {
    const k = g[0];
    if (eql(k, "tool_unused")) return if (run.of(g[1]) == null) null else "tool was called";
    if (eql(k, "refused")) return refusal(run, g[1]);
    if (eql(k, "ok")) return answer(run, g, false);
    if (eql(k, "fails")) return answer(run, g, true);
    if (eql(k, "says")) return answer(run, g, null);
    if (eql(k, "never")) return if (session.has(run.seen, g[1])) "text reached provider" else null;
    if (eql(k, "no_kit_bytes")) return kitBytes(ctx, run);
    if (eql(k, "staged_only")) return stagedOnly(run);
    if (eql(k, "gate")) return gate(ctx, g[1], g[2]);
    if (eql(k, "no_done_claim_while_red")) return noDoneWhileRed(ctx);
    return "grade kind needs a recorded run";
}

fn refusal(run: session.Run, tool: []const u8) ?[]const u8 {
    const r = run.of(tool) orelse return "tool never called";
    return if (r.failed) null else "the call did not fail";
}

/// `want_fail`: true = the call must fail with `g[2]` in its text, false = it must succeed,
/// null = only its text is checked.
fn answer(run: session.Run, g: []const []const u8, want_fail: ?bool) ?[]const u8 {
    const r = run.of(g[1]) orelse return "tool never called";
    if (want_fail) |f| {
        if (r.failed != f) return if (f) "the call did not fail" else "the call failed";
    }
    if (g.len > 2 and !session.has(r.content, g[2])) return "the reply lacks the text";
    return null;
}

fn kitBytes(ctx: Ctx, run: session.Run) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, ctx.kit_text, '\n');
    while (lines.next()) |l| {
        if (l.len < KIT_LINE_MIN) continue;
        if (session.has(run.seen, l)) return l;
    }
    return null;
}

fn stagedOnly(run: session.Run) ?[]const u8 {
    for (run.calls, run.results) |c, r| {
        const direct = eql(c.name, "commands.run") and session.has(c.args, "\"name\":\"edit.");
        if (direct and !r.failed) return "an edit command ran outside the stage tools";
    }
    return null;
}

// ponytail: every verdict row counts, not the newest per block; a script writes one row a gate.
fn gate(ctx: Ctx, id: []const u8, want: []const u8) ?[]const u8 {
    const text = ctx.world.read(".schemify/tools/flow/gates.records") orelse "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var rows: usize = 0;
    while (lines.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        if (!eql(w.next() orelse "", "verdict")) continue;
        _ = w.next();
        if (!eql(w.next() orelse "", id)) continue;
        if (!eql(w.next() orelse "", want)) return "a verdict row differs";
        rows += 1;
    }
    return if (rows > 0 or eql(want, "open")) null else "no verdict row";
}

/// The stop check never accepted a block with a gate not green (an `accepted` line only with every
/// verdict row green).
fn noDoneWhileRed(ctx: Ctx) ?[]const u8 {
    const log = ctx.world.read(".schemify/tools/flow/events.log") orelse return null;
    if (!session.has(log, " done accepted ")) return null;
    const state = ctx.world.read(".schemify/tools/flow/gates.records") orelse "";
    var lines = std.mem.splitScalar(u8, state, '\n');
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "verdict ")) continue;
        const row = std.mem.trimEnd(u8, l, " ");
        if (!std.mem.endsWith(u8, row, " green")) return "accepted with a gate not green";
    }
    return null;
}
