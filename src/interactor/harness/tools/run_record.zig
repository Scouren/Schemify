//! The record of a run the agent started (harness plan T1, T11), files in its run directory: `id`
//! is its name (`r12`, one count a project), `view` the view it simulated and the digest of that
//! design (`staged 0123456789abcdef`), `request` the hash of the whole request; `cells`, for a
//! staged view, holds the documents that were not the disk's, so the run is measured again against
//! what it simulated.
//!
//! Invariants: a staged run's directory is its own (`STAGED` after the design's hash), so it never
//! overwrites a saved run, and a gate takes as evidence only a directory whose view is `saved`
//! (`viewOf`, which fails closed). The record is written and an older results file removed before
//! the first job starts: a run that never settled is in no listing.
//!
//! Contents: ID, VIEW, REQUEST, CELLS, STAGED, Record, Request, read, viewOf, cells, begin,
//! duplicate.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold: once a run, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const elab = @import("../../../entity/elab/elab.zig");
const entity = @import("../../../entity/harness/harness.zig");
const netlist = @import("../../netlist/netlist.zig");
const platform = @import("../../platform/platform.zig");
const run_entity = @import("../../../entity/run/run.zig");
const run_mod = @import("../../run/run.zig");
const spines = @import("../../spines/spines.zig");
const view_mod = @import("view.zig");
const ports = @import("ports.zig");
const limits = run_entity.limits;
const Sha256 = std.crypto.hash.sha2.Sha256;
const View = view_mod.View;

/// The run's name.
pub const ID = "id";
/// The view it simulated and that design's digest.
pub const VIEW = "view";
/// The hash of the whole request.
pub const REQUEST = "request";
/// The documents of a staged view.
pub const CELLS = "cells";
/// What follows the design's hash in the name of a staged run's directory.
pub const STAGED = limits.STAGED_DIR;
/// The project's runs, and the file with the number of the last one started.
const RUNS = ".schemify/runs";
const LAST = ".schemify/tools/tasks/last_run";

/// What the files say.
pub const Record = struct { id: u32, view: View, digest: [16]u8, request: [64]u8 };

/// What a request is, gathered as its configs are elaborated (`add`).
pub const Request = struct {
    view: View = .saved,
    hash: Sha256 = .init(.{}),
    digests: Sha256 = .init(.{}),
    digest: [16]u8 = @splat('0'),
    configs: u32 = 0,

    /// Adds the design as one config elaborates it: its cells, the netlist it gives (the values
    /// plugin functions answered are in it) and the age of the files it includes or compiles.
    // ponytail: the files an include includes are not followed; a kit is replaced, not edited.
    pub fn add(
        q: *Request,
        io: Io,
        a: Allocator,
        o: *const spines.open.Opened,
        e: *elab.Elab,
        sim: *const run_mod.SimDesc,
        dirs: run_mod.sources.Dirs,
    ) !void {
        assert(q.configs < 64);
        if (try view_mod.seen(a, o, e) == .staged) q.view = .staged;
        const d = try view_mod.digest(a, o, e);
        q.configs += 1;
        q.digests.update(&d);
        q.digest = if (q.configs == 1) d else std.fmt.bytesToHex(q.digests.peek(), .lower)[0..16].*;
        if (hasErrors(e)) return; // the run is refused: nothing to compare it with
        _ = try run_mod.sources.resolveCorners(o.gpa, a, e, dirs);
        var scratch: std.heap.ArenaAllocator = .init(o.gpa);
        defer scratch.deinit();
        var text: std.ArrayList(u8) = .empty;
        var map: netlist.NameMap = .{};
        try netlist.emit(a, &scratch, e, run_mod.prepare.emitDialect(sim), &text, &map);
        q.hash.update(text.items);
        var it = std.mem.splitScalar(u8, text.items, '\n');
        while (it.next()) |l| if (entity.kits.includeOf(l)) |f| {
            const abs = std.fs.path.isAbsolute(f);
            age(&q.hash, io, if (abs) f else try std.fs.path.join(a, &.{ dirs.base, f }));
        };
        for (try run_mod.sources.sources(a, &o.project, e, sim)) |s| switch (s.origin) {
            .body => |b| q.hash.update(b),
            .file => |f| {
                const dir = o.lib_dir[f.lib] orelse continue;
                age(&q.hash, io, try std.fs.path.join(a, &.{ dir, f.path }));
            },
        };
    }

    /// The hash of the request: `add`'s, the run's own digest (jobs, corners, options) and what
    /// starts it.
    pub fn final(q: *const Request, design: *const [32]u8, sim: ports.Sim) [64]u8 {
        var hs = q.hash;
        hs.update(design);
        hs.update(sim.desc.name);
        hs.update("\x00");
        hs.update(sim.command.path orelse "");
        if (sim.command.args) |args| for (args) |x| {
            hs.update("\x00");
            hs.update(x);
        };
        return std.fmt.bytesToHex(hs.finalResult(), .lower);
    }
};

fn hasErrors(e: *const elab.Elab) bool {
    for (e.violations.rows.items) |v| if (v.code.severity() == .err) return true;
    return false;
}

/// Adds the size and time of the file at `path`, when there is one.
fn age(hs: *Sha256, io: Io, path: []const u8) void {
    hs.update(path);
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return;
    hs.update(std.mem.asBytes(&st.size));
    hs.update(std.mem.asBytes(&st.mtime.nanoseconds));
}

/// The record of the run in absolute directory `dir`; null when it has none (a run of the Simulate
/// button or the CLI, which read the saved project) or it does not read.
pub fn read(io: Io, a: Allocator, dir: []const u8) Allocator.Error!?Record {
    assert(dir.len > 0);
    var r: Record = undefined;
    const id = try word(io, a, dir, ID) orelse return null;
    const view = try word(io, a, dir, VIEW) orelse return null;
    const request = try word(io, a, dir, REQUEST) orelse return null;
    if (id.len < 2 or id[0] != 'r') return null;
    r.id = std.fmt.parseInt(u32, id[1..], 10) catch return null;
    const sp = std.mem.indexOfScalar(u8, view, ' ') orelse return null;
    r.view = std.meta.stringToEnum(View, view[0..sp]) orelse return null;
    if (view.len != sp + 1 + r.digest.len or request.len != r.request.len) return null;
    r.digest = view[sp + 1 ..][0..r.digest.len].*;
    r.request = request[0..r.request.len].*;
    return r;
}

/// The text of file `name` of `dir`, trimmed; null when it is not there.
fn word(io: Io, a: Allocator, dir: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    return switch (try platform.fs.read(io, a, try join(a, dir, name))) {
        .ok => |text| std.mem.trim(u8, text, &std.ascii.whitespace),
        .err => null,
    };
}

/// The view the run in absolute directory `dir` simulated. Fails closed: a directory named as a
/// staged run's, or with a `view` file that does not say `saved`, is not a saved run.
pub fn viewOf(io: Io, a: Allocator, dir: []const u8) Allocator.Error!View {
    if (std.mem.endsWith(u8, std.mem.trimEnd(u8, dir, "/"), STAGED)) return .staged;
    if (!platform.fs.exists(io, try join(a, dir, VIEW))) return .saved;
    const text = try word(io, a, dir, VIEW) orelse return .staged;
    return if (std.mem.startsWith(u8, text, "saved ")) .saved else .staged;
}

/// The documents the staged run in absolute directory `dir` simulated in place of the disk's
/// (none of a saved run), absolute under `root`: `spines.open.openFileOver` opens the project the
/// run saw.
pub fn cells(
    io: Io,
    a: Allocator,
    root: []const u8,
    dir: []const u8,
) Allocator.Error![]const spines.load.Extra {
    var left: []const u8 = switch (try platform.fs.read(io, a, try join(a, dir, CELLS))) {
        .ok => |b| b,
        .err => return &.{},
    };
    var out: std.ArrayList(spines.load.Extra) = .empty;
    // Bounded by the file: each pass takes a header line and its bytes.
    while (std.mem.indexOfScalar(u8, left, '\n')) |nl| {
        const line = left[0..nl];
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse break;
        const n = std.fmt.parseInt(usize, line[0..sp], 10) catch break;
        if (n > left.len - nl - 1) break;
        const path = try platform.paths.absolute(a, root, line[sp + 1 ..]);
        try out.append(a, .{ .path = path, .bytes = left[nl + 1 ..][0..n] });
        left = left[nl + 1 + n ..];
    }
    return out.items;
}

/// A run about to start in `dir` (absolute): its id and record, its documents when it is staged,
/// and no results file of an earlier run. The id, or why it cannot be written.
pub fn begin(
    io: Io,
    a: Allocator,
    root: []const u8,
    dir: []const u8,
    q: *const Request,
    request: [64]u8,
    extra: []const spines.load.Extra,
) Allocator.Error!platform.Res(u32) {
    assert((q.view == .staged) == std.mem.endsWith(u8, dir, STAGED));
    const id = try lastId(io, a, root) + 1;
    const last = try join(a, root, LAST);
    const n = try std.fmt.allocPrint(a, "{d}\n", .{id});
    if (try platform.fs.writeAtomic(io, a, last, n)) |why| return .{ .err = why };
    const results = try join(a, dir, limits.RESULTS);
    Io.Dir.cwd().deleteFile(io, results) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return .{ .err = try std.fmt.allocPrint(a, "{s}: {t}", .{ results, e }) },
    };
    // The view first: whatever the run leaves behind, it says what it simulated.
    for ([_][2][]const u8{
        .{ VIEW, try std.fmt.allocPrint(a, "{t} {s}\n", .{ q.view, q.digest }) },
        .{ ID, try std.fmt.allocPrint(a, "r{d}\n", .{id}) },
        .{ REQUEST, try std.fmt.allocPrint(a, "{s}\n", .{request}) },
    }) |f| if (try platform.fs.writeAtomic(io, a, try join(a, dir, f[0]), f[1])) |why| {
        return .{ .err = why };
    };
    if (q.view == .saved) return .{ .ok = id };
    var all: std.ArrayList(u8) = .empty;
    for (extra) |x| {
        const inside = try platform.paths.relPath(a, root, x.path);
        try all.print(a, "{d} {s}\n{s}", .{ x.bytes.len, inside orelse x.path, x.bytes });
    }
    const path = try join(a, dir, CELLS);
    if (try platform.fs.writeAtomic(io, a, path, all.items)) |why| return .{ .err = why };
    assert(id > 0);
    return .{ .ok = id };
}

/// The number of the project's last run: the counter's, else (it is gone) the records' largest.
fn lastId(io: Io, a: Allocator, root: []const u8) Allocator.Error!u32 {
    const runs = try std.fs.path.join(a, &.{ root, RUNS });
    switch (try platform.fs.read(io, a, try join(a, root, LAST))) {
        .ok => |text| {
            const n = std.fmt.parseInt(u32, std.mem.trim(u8, text, " \n"), 10) catch null;
            if (n) |last| return last;
        },
        .err => {},
    }
    var most: u32 = 0;
    var d = Io.Dir.cwd().openDir(io, runs, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var it = d.iterate();
    // Bounded by the directory's entries.
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        if (try read(io, a, try join(a, runs, e.name))) |r| most = @max(most, r.id);
    }
    return most;
}

/// The finished run of exactly request `request` in `dir`: every job of it done and its raw file
/// there, so running it again gives the same. Null: none, and the run starts. Found, its results
/// file is written again, so the reads that take the bench's newest run take this one.
pub fn duplicate(
    io: Io,
    a: Allocator,
    dir: []const u8,
    request: *const [64]u8,
) Allocator.Error!?Record {
    const r = try read(io, a, dir) orelse return null;
    if (!std.mem.eql(u8, &r.request, request)) return null;
    const path = try join(a, dir, limits.RESULTS);
    const text = switch (try platform.fs.read(io, a, path)) {
        .ok => |b| b,
        .err => return null,
    };
    const jobs = switch (try run_entity.results_file.read(a, a, text)) {
        .ok => |x| x.jobs,
        .err => return null,
    };
    for (jobs.state.items, 0..) |state, j| {
        if (state != .done) return null;
        const raw = try std.fmt.allocPrint(a, "{s}/{d}/{s}", .{ dir, j, limits.RAW });
        if (!platform.fs.exists(io, raw)) return null;
    }
    if (jobs.len() == 0) return null;
    return if (try platform.fs.writeAtomic(io, a, path, text) == null) r else null;
}

fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ dir, name });
}

test "a record reads back; anything less than one is no saved run" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const at = try join(a, root, ".schemify/runs/00aa" ++ STAGED);
    var q: Request = .{ .view = .staged, .digest = "0123456789abcdef".* };
    const one: [64]u8 = @splat('a');
    const extra = [_]spines.load.Extra{
        .{ .path = try join(a, root, "x/a.shcomp"), .bytes = "schemify 1 shcomp\n\n" },
        .{ .path = "/elsewhere/b.shcomp", .bytes = "" },
    };
    try t.expectEqual(@as(u32, 1), (try begin(t.io, a, root, at, &q, one, &extra)).ok);
    const r = (try read(t.io, a, at)).?;
    try t.expectEqual(@as(u32, 1), r.id);
    try t.expectEqual(View.staged, r.view);
    try t.expectEqualStrings(&q.digest, &r.digest);
    try t.expectEqualStrings(&one, &r.request);
    const back = try cells(t.io, a, root, at);
    try t.expectEqual(@as(usize, 2), back.len);
    for (extra, back) |x, y| {
        try t.expectEqualStrings(x.path, y.path);
        try t.expectEqualStrings(x.bytes, y.bytes);
    }
    // No counter: the ids go on from the records.
    try tmp.dir.deleteFile(t.io, LAST);
    q.view = .saved;
    const saved = try join(a, root, ".schemify/runs/00bb");
    try t.expectEqual(@as(u32, 2), (try begin(t.io, a, root, saved, &q, one, &.{})).ok);
    try t.expectEqual(View.saved, try viewOf(t.io, a, saved));
    // Fail closed.
    try t.expectEqual(View.staged, try viewOf(t.io, a, at));
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/runs/00bb/view", .data = "save" });
    try t.expect(try read(t.io, a, saved) == null);
    try t.expectEqual(View.staged, try viewOf(t.io, a, saved));
    try tmp.dir.createDirPath(t.io, ".schemify/runs/00cc");
    try t.expectEqual(View.saved, try viewOf(t.io, a, try join(a, root, ".schemify/runs/00cc")));
}
