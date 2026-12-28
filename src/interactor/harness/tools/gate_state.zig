//! The gate state file and what reads and writes it: the built-in stages, the state parsed fresh,
//! the one writer of its rows, the hashes the rows bind and the files a freeze names. The gate
//! tools themselves (`gates.zig`) and the recomputes (`recompute/`) both stand on this file, so
//! neither imports the other for it.
//!
//! Whose word a verdict is: the app's own. Its log lies in the app's state folder, one a project
//! (`logPath`), and that is what is read; the project's `flow.STATE_FILE` is a copy for the person
//! and their version control. An agent has its own tools for files, and a project comes from
//! anywhere: a green gate, an approval or a logged change written into the copy counts for
//! nothing. Of the copy only what adds a duty is taken: a block, and a frozen file.
//!
//! Contents: STAGES, Word, stages, state, hashOf, digestOf, freezeFiles, append, row, frozen,
//! guarded, label, frozenNote, noBlock, noGate.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const entity = @import("../../../entity/harness/harness.zig");
const call_mod = @import("call.zig");
const reads = @import("reads.zig");
const flow = entity.flow;
const Harness = call_mod.Harness;
const Out = std.ArrayList(u8);

/// The built-in stage definitions.
pub const STAGES = @embedFile("../data/stages.records");

/// The first line of a gate log.
const HEAD = "gates 1\n";

/// One word of a state row: `quoted` goes through `flow.quote`; `plain` as it is (a verdict
/// word, a hash).
pub const Word = union(enum) { quoted: []const u8, plain: []const u8 };

/// The parsed built-in stages (they are tested to parse).
pub fn stages(a: Allocator) Allocator.Error!flow.Stages {
    return (try flow.Stages.parse(a, STAGES)).ok;
}

/// The project's gate state, or the error text.
pub fn state(h: *const Harness, a: Allocator) Allocator.Error!flow.Parsed(flow.GateState) {
    return switch (try logText(h, a)) {
        .ok => |text| flow.GateState.parse(a, text),
        .err => |e| .{ .err = e },
    };
}

/// The app's own log of the project's gates; null when there is no state folder to keep it in
/// (then the project's file is all there is).
fn logPath(h: *const Harness, a: Allocator) Allocator.Error!?[]const u8 {
    if (h.ports.state.len == 0) return null;
    const root = try realOf(h.ports.ctx.?.io, a, h.ports.root);
    const id = std.hash.Fnv1a_64.hash(std.mem.trimEnd(u8, root, "/"));
    return try std.fmt.allocPrint(a, "{s}/flow/{x:0>16}/gates.records", .{ h.ports.state, id });
}

/// The app's log, with the blocks and frozen files the project's copy has beyond it.
fn logText(h: *const Harness, a: Allocator) Allocator.Error!flow.Parsed([]const u8) {
    const copy = try std.fs.path.join(a, &.{ h.ports.root, flow.STATE_FILE });
    const theirs = switch (try textOf(h, a, copy)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const own_path = try logPath(h, a) orelse return .{ .ok = theirs };
    const own = switch (try textOf(h, a, own_path)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    var out: Out = .empty;
    try out.appendSlice(a, if (own.len == 0) HEAD else own);
    var lines = std.mem.tokenizeScalar(u8, theirs, '\n');
    while (lines.next()) |line| {
        const duty = std.mem.startsWith(u8, line, "block ") or
            std.mem.startsWith(u8, line, "bench ");
        if (duty and !holds(own, line)) try out.print(a, "{s}\n", .{line});
    }
    return .{ .ok = out.items };
}

/// The text of file `path`; "" when there is none.
fn textOf(
    h: *const Harness,
    a: Allocator,
    path: []const u8,
) Allocator.Error!flow.Parsed([]const u8) {
    const io = h.ports.ctx.?.io;
    if (!platform.fs.exists(io, path)) return .{ .ok = "" };
    return switch (try platform.fs.read(io, a, path)) {
        .ok => |text| .{ .ok = text },
        .err => |e| .{ .err = e },
    };
}

fn holds(text: []const u8, line: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |x| if (std.mem.eql(u8, x, line)) return true;
    return false;
}

/// Hex SHA-256 of project file `rel` (null: refused or unreadable).
pub fn hashOf(h: *const Harness, rel: []const u8) ?[64]u8 {
    const d = digestOf(h, rel) orelse return null;
    return std.fmt.bytesToHex(d.bytes, .lower);
}

/// SHA-256 of project file `rel` (null: refused or unreadable).
pub fn digestOf(h: *const Harness, rel: []const u8) ?entity.artifacts.Digest {
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = switch (reads.resolve(h, a, rel) catch return null) {
        .ok => |p| p,
        .err => return null,
    };
    const bytes = switch (platform.fs.read(h.ports.ctx.?.io, a, path) catch return null) {
        .ok => |b| b,
        .err => return null,
    };
    return entity.artifacts.Digest.hash(bytes);
}

/// The project files `pattern` names for `block` (cell stem `stem`), sorted.
pub fn freezeFiles(
    h: *const Harness,
    a: Allocator,
    pattern: []const u8,
    block: []const u8,
    stem: []const u8,
) ![]const []const u8 {
    assert(pattern.len > 0);
    const p = try flow.freezePattern(a, pattern, block, stem);
    const io = h.ports.ctx.?.io;
    const dir_path = try std.fs.path.join(a, &.{ h.ports.root, p[0] });
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    // Bounded by the directory's entries.
    while (it.next(io) catch null) |e| {
        if (e.kind != .file or !flow.glob(p[1], e.name)) continue;
        const rel = if (p[0].len == 0)
            try a.dupe(u8, e.name)
        else
            try std.fs.path.join(a, &.{ p[0], e.name });
        try out.append(a, rel);
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return out.items;
}

/// Appends one row to the gate state and writes the project's copy of it. Null, or the error.
pub fn append(h: *const Harness, a: Allocator, row_text: []const u8) Allocator.Error!?[]const u8 {
    assert(std.mem.indexOfScalar(u8, row_text, '\n') == null);
    const io = h.ports.ctx.?.io;
    const was = switch (try logText(h, a)) {
        .ok => |x| if (x.len == 0) HEAD else x,
        .err => |e| return e,
    };
    const text = try std.mem.concat(a, u8, &.{ was, row_text, "\n" });
    if (try logPath(h, a)) |own| if (try platform.fs.writeAtomic(io, a, own, text)) |e| {
        return try std.fmt.allocPrint(a, "{s}: {s}", .{ own, e });
    };
    const copy = try std.fs.path.join(a, &.{ h.ports.root, flow.STATE_FILE });
    const e = try platform.fs.writeAtomic(io, a, copy, text) orelse return null;
    return try std.fmt.allocPrint(a, "{s}: {s}", .{ flow.STATE_FILE, e });
}

/// The state row `verb word...`: one space between the words, as `flow.GateState.parse`
/// reads them back.
pub fn row(a: Allocator, verb: []const u8, words: []const Word) Allocator.Error![]const u8 {
    var out: Out = .empty;
    try out.appendSlice(a, verb);
    for (words) |w| {
        try out.append(a, ' ');
        switch (w) {
            .quoted => |s| try flow.quote(a, &out, s),
            .plain => |s| try out.appendSlice(a, s),
        }
    }
    return out.items;
}

/// Whether project file `rel` is frozen (a gate's check hashed it): a change of it turns the
/// gates of its block red.
pub fn frozen(h: *const Harness, a: Allocator, rel: []const u8) Allocator.Error!bool {
    if (h.ports.ctx == null) return false;
    const s = switch (try state(h, a)) {
        .ok => |x| x,
        .err => return false,
    };
    const want = try reads.tidy(a, rel);
    for (s.benches) |b| if (std.mem.eql(u8, try reads.tidy(a, b[1]), want)) return true;
    return false;
}

/// Whether a change of the file at absolute path `abs` is the person's alone to take: it is
/// frozen, under any spelling of its path or through a link, or the gate state does not read and
/// nobody knows.
pub fn guarded(h: *const Harness, a: Allocator, abs: []const u8) Allocator.Error!bool {
    assert(std.fs.path.isAbsolute(abs));
    const ctx = h.ports.ctx orelse return true;
    const s = switch (try state(h, a)) {
        .ok => |x| x,
        .err => return true,
    };
    const want = try realOf(ctx.io, a, abs);
    for (s.benches) |b| {
        const path = try std.fs.path.join(a, &.{ h.ports.root, b[1] });
        if (platform.paths.order(try realOf(ctx.io, a, path), want) == .eq) return true;
    }
    return false;
}

/// `path` with its links followed; of one that does not exist, its tidy spelling.
fn realOf(io: std.Io, a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => reads.tidy(a, path),
    };
}

/// What a stage of `rel` is called: the agent's words `what`, and that the bench is frozen when
/// it is. The card that shows its change shows this over it.
pub fn label(
    h: *const Harness,
    a: Allocator,
    rel: []const u8,
    what: []const u8,
) Allocator.Error![]const u8 {
    const mark = if (try frozen(h, a, rel)) ", FROZEN bench: gates turn red" else "";
    return std.fmt.allocPrint(a, "{s}{s} (agent)", .{ what, mark });
}

/// What the model is told of such a stage (`,"frozen":...` of its answer), or "".
pub fn frozenNote(h: *const Harness, a: Allocator, rel: []const u8) Allocator.Error![]const u8 {
    if (!try frozen(h, a, rel)) return "";
    return ",\"frozen\":\"this bench is frozen: its gates are red until the person accepts the " ++
        "change as theirs. A spec you cannot meet is gate.infeasible, never another bound\"";
}

/// The refusal for a block the project has not added.
pub fn noBlock(a: Allocator, block: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "no block `{s}` (gate.status lists them)", .{block});
}

/// The refusal for a gate the stages do not define, naming the ones they do.
pub fn noGate(a: Allocator, st: flow.Stages, gate: []const u8) Allocator.Error![]const u8 {
    var ids: Out = .empty;
    for (st.gates, 0..) |g, i| {
        if (i > 0) try ids.appendSlice(a, ", ");
        try ids.appendSlice(a, g.id);
    }
    return std.fmt.allocPrint(a, "no gate `{s}`; the gates: {s}", .{ gate, ids.items });
}

// ---- private ----

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}
