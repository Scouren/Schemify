//! Test harness: one host plus the tables the frame spine owns (events, snapshots, request queues),
//! driven one frame per `deliver`, recording a transcript in the exact format of
//! tests/fixtures/plugin/PROVENANCE so each test compares against the golden. Test-only: it reads
//! fixtures through `std.testing.io`.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const Fault = plugin.Fault;

/// Reads `rel` (relative to the repository root) into a fresh allocation.
pub fn fixture(gpa: Allocator, rel: []const u8) ![]u8 {
    const full = try std.fs.path.join(gpa, &.{ ".", rel });
    defer gpa.free(full);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, gpa, .limited(64 << 20));
}

/// Doc 1 (`lib/top.shcomp`) and one net per pin count, net 0 named `longName()`.
// tidy: allow-fn(allocation-in-loop) test fixture names, built once per world
pub fn netSnapshots(gpa: Allocator, pin_counts: []const u32) !abi.Snapshots {
    assert(pin_counts.len > 0);
    var t = try abi.Snapshots.init(gpa);
    errdefer t.deinit(gpa);
    try docRow(gpa, &t);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try a.alloc([]const u8, pin_counts.len);
    for (names, 0..) |*n, i| n.* = try std.fmt.allocPrint(a, "n{d}", .{i});
    names[0] = longName();
    try t.fillStrings(gpa, .nets, abi.col.nets.name, names);
    const ones = try a.alloc(u16, pin_counts.len);
    @memset(ones, 1);
    try t.fill(gpa, .nets, abi.col.nets.width, u16, ones);
    const zeros = try a.alloc(u8, pin_counts.len);
    @memset(zeros, 0);
    try t.fill(gpa, .nets, abi.col.nets.global, u8, zeros);
    try t.fill(gpa, .nets, abi.col.nets.pin_count, u32, pin_counts);
    assert(t.check() == null);
    return t;
}

/// Fills the `docs` table with document 1, `lib/top.shcomp`, cell `top`.
pub fn docRow(gpa: Allocator, t: *abi.Snapshots) !void {
    try t.fill(gpa, .docs, abi.col.docs.handle, u32, &.{1});
    try t.fill(gpa, .docs, abi.col.docs.kind, u8, &.{1});
    try t.fill(gpa, .docs, abi.col.docs.dirty, u8, &.{0});
    try t.fillStrings(gpa, .docs, abi.col.docs.path, &.{"lib/top.shcomp"});
    try t.fillStrings(gpa, .docs, abi.col.docs.cell, &.{"top"});
    assert(t.rows(.docs) == 1);
}

/// Net 0's name, long enough that the SDK's first string buffer guess overflows.
pub const long_name = blk: {
    const xs: [100]u8 = @splat('x');
    break :blk "n0" ++ xs;
};

fn longName() []const u8 {
    return long_name;
}

/// The host and the app-side tables, plus the transcript.
pub const World = struct {
    gpa: Allocator,
    plugins: plugin.Plugins,
    events: plugin.PluginEvents = .{},
    snapshots: abi.Snapshots,
    queues: plugin.RequestQueues,
    out: std.ArrayList(u8) = .empty,
    seen: [10]usize = @splat(0),
    seen_recorded: u64 = 0,
    epoch: u32 = 0,
    /// Memory of values tests get back (fault lists, call results).
    scratch: std.heap.ArenaAllocator,

    /// No plugins; nets with pin counts 5, 4, 1, 1.
    pub fn init(gpa: Allocator) !World {
        return initWith(gpa, try netSnapshots(gpa, &.{ 5, 4, 1, 1 }));
    }

    /// No plugins; `snapshots` taken over.
    pub fn initWith(gpa: Allocator, snapshots: abi.Snapshots) World {
        const w: World = .{
            .gpa = gpa,
            .plugins = .init(gpa),
            .snapshots = snapshots,
            .queues = .init(gpa),
            .scratch = .init(gpa),
        };
        assert(w.plugins.ids().len == 0);
        return w;
    }

    /// Frees everything.
    pub fn deinit(w: *World) void {
        w.plugins.deinit();
        w.events.deinit(w.gpa);
        w.snapshots.deinit(w.gpa);
        w.queues.deinit();
        w.out.deinit(w.gpa);
        w.scratch.deinit();
    }

    /// Replaces the snapshots.
    pub fn setSnapshots(w: *World, snapshots: abi.Snapshots) void {
        w.snapshots.deinit(w.gpa);
        w.snapshots = snapshots;
    }

    fn line(w: *World, comptime fmt: []const u8, args: anytype) !void {
        try w.out.print(w.gpa, fmt, args);
    }

    fn q(w: *World, bytes: []const u8) !void {
        try w.out.append(w.gpa, '"');
        for (bytes) |b| {
            if (b >= 0x20 and b <= 0x7e and b != '"' and b != '\\') {
                try w.out.append(w.gpa, b);
            } else {
                try w.out.print(w.gpa, "\\x{x:0>2}", .{b});
            }
        }
        try w.out.append(w.gpa, '"');
    }

    /// Loads a module (recorded); a failure dumps.
    pub fn tryLoad(
        w: *World,
        name: []const u8,
        wasm: []const u8,
        grants: []const []const u8,
        fuel: u64,
    ) !?u32 {
        try w.line("load ", .{});
        try w.q(name);
        const id = w.plugins.load(name, wasm, grants, fuel) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try w.line(" -> {s}\n", .{abi.codeOf(@errorCast(e)).wireName()});
            try w.dump();
            return null;
        };
        try w.line(" -> {d}\n", .{id});
        return id;
    }

    /// Loads a module that must load and runs the frame that delivers its `load`.
    pub fn load(
        w: *World,
        name: []const u8,
        wasm: []const u8,
        grants: []const []const u8,
        fuel: u64,
    ) !u32 {
        const id = (try w.tryLoad(name, wasm, grants, fuel)).?;
        try w.frame();
        return id;
    }

    /// One frame: deliver the queued events, then clear them.
    pub fn frame(w: *World) !void {
        try plugin.deliver(&w.plugins, &w.events, &w.snapshots, &w.queues);
        w.events.clear();
        try w.line("frame\n", .{});
        try w.dump();
    }

    /// Queues `event` for `target` and runs a frame.
    pub fn send(w: *World, target: ?u32, event: abi.Event) !void {
        try w.events.push(w.gpa, target, &event);
        try w.frame();
    }

    /// Sends command `name` to `target`; returns the faults it added that the ring kept.
    pub fn command(w: *World, target: u32, name: []const u8) ![]const Fault {
        const before = w.plugins.health().recorded();
        try w.send(target, .{ .command = .{ .name = name, .args = "" } });
        return w.faultsSince(before);
    }

    /// The faults recorded after `before` that the ring still holds, oldest first.
    pub fn faultsSince(w: *World, before: u64) ![]const Fault {
        const h = w.plugins.health();
        const added: usize = @intCast(h.recorded() - before);
        const kept = @min(added, h.len());
        const out = try w.scratch.allocator().alloc(Fault, kept);
        for (out, h.len() - kept..) |*f, i| f.* = h.get(i);
        return out;
    }

    /// Every fault the ring holds.
    pub fn faults(w: *World) ![]const Fault {
        return w.faultsSince(w.plugins.health().recorded() - w.plugins.health().len());
    }

    /// Unloads `id` (recorded).
    pub fn unload(w: *World, id: u32) !void {
        const r = w.plugins.unload(id, &w.snapshots, &w.queues);
        if (r) |_| {
            try w.line("unload {d} -> ok\n", .{id});
        } else |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            try w.line("unload {d} -> E_GONE\n", .{id});
        }
        try w.dump();
        return r;
    }

    /// Calls pure function `fn_id` of `id` (recorded); returns the result or the code.
    pub fn call(w: *World, id: u32, fn_id: u32, args: []const u8) !CallResult {
        const before = w.out.items.len;
        var result: std.ArrayList(u8) = .empty;
        const a = w.scratch.allocator();
        const r = w.plugins.call(id, fn_id, args, &result, a);
        try w.line("call {d} {d} ", .{ id, fn_id });
        try w.q(args);
        var got: CallResult = undefined;
        if (r) |_| {
            try w.line(" -> ok ", .{});
            try w.q(result.items);
            got = .{ .ok = result.items };
        } else |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const code = abi.codeOf(@errorCast(e));
            try w.line(" -> {s}", .{code.wireName()});
            got = .{ .err = code };
        }
        try w.line("\n", .{});
        try w.dump();
        assert(w.out.items.len > before);
        assert(got != .ok or std.unicode.utf8ValidateSlice(got.ok));
        return got;
    }

    /// Resets the queues and the transcript's queue cursors.
    pub fn clearQueues(w: *World) void {
        w.queues.clear();
        w.seen = @splat(0);
    }

    /// The codes of `fs`, in order (into the scratch arena).
    pub fn codes(w: *World, fs: []const Fault) ![]const abi.Code {
        const out = try w.scratch.allocator().alloc(abi.Code, fs.len);
        for (out, fs) |*c, f| c.* = f.code;
        return out;
    }

    /// Compares the transcript with tests/fixtures/plugin/transcripts/<name>.txt.
    pub fn expectTranscript(w: *World, name: []const u8) !void {
        const rel = try std.fmt.allocPrint(
            w.gpa,
            "tests/fixtures/plugin/transcripts/{s}.txt",
            .{name},
        );
        defer w.gpa.free(rel);
        const want = try fixture(w.gpa, rel);
        defer w.gpa.free(want);
        if (!std.mem.eql(u8, want, w.out.items) and
            try std.testing.environ.contains(w.gpa, "SCHEMIFY_BLESS"))
        {
            const full = try std.fs.path.join(w.gpa, &.{ ".", rel });
            defer w.gpa.free(full);
            const io = std.testing.io;
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = w.out.items });
            return;
        }
        try std.testing.expectEqualStrings(want, w.out.items);
    }

    /// Records the whole state (every fault the ring holds, every queue row, the
    /// composition), as a dump after a fresh start would.
    pub fn recordAll(w: *World) !void {
        w.seen = @splat(0);
        w.seen_recorded = w.plugins.health().recorded() - w.plugins.health().len();
        w.epoch = w.plugins.composedEpoch() +% 1;
        try w.dump();
    }

    fn dump(w: *World) !void {
        const p = &w.plugins;
        assert(w.seen_recorded <= p.health().recorded());
        for (p.ids()) |id| {
            if (p.fuelLeft(id)) |f| try w.line(
                "fuel {d} {d}\n",
                .{ id, f },
            ) else try w.line("fuel {d} busy\n", .{id});
        }
        for (try w.faultsSince(w.seen_recorded)) |f| {
            try w.line("fault {d} {s} ", .{ f.plugin, f.code.wireName() });
            try w.q(f.detail);
            try w.line("\n", .{});
        }
        w.seen_recorded = p.health().recorded();
        try w.dumpQueues();
        if (p.composedEpoch() != w.epoch) {
            w.epoch = p.composedEpoch();
            try w.dumpComposed();
        }
    }

    fn dumpQueues(w: *World) !void {
        const qs = &w.queues;
        assert(w.seen[0] <= qs.edits.items.len);
        assert(w.seen[3] <= qs.logs.items.len);
        for (qs.edits.items[w.seen[0]..]) |e| {
            try w.line("edit {d} {d} {s} ", .{ e.plugin, e.doc, e.mode.wireName() });
            try w.q(e.label);
            try w.line(" ", .{});
            try w.q(e.ops);
            try w.line("\n", .{});
        }
        for (qs.runs.items[w.seen[1]..]) |r| {
            try w.line("run {d} ", .{r.plugin});
            try w.q(r.bench);
            try w.line(" ", .{});
            try w.q(r.config);
            try w.line(" ", .{});
            try w.q(r.corner);
            for (r.vary) |v| {
                try w.line(" ", .{});
                try w.q(v.name);
                try w.line("=", .{});
                try w.q(v.value);
            }
            try w.line("\n", .{});
        }
        for (qs.timers.items[w.seen[2]..]) |t| try w.line(
            "timer {d} {d} {d}\n",
            .{ t.plugin, t.id, t.ms },
        );
        for (qs.logs.items[w.seen[3]..]) |l| {
            try w.line("log {d} {s} ", .{ l.plugin, l.level.wireName() });
            try w.q(l.text);
            try w.line("\n", .{});
        }
        try w.dumpRequests();
        w.seen = .{
            qs.edits.items.len,    qs.runs.items.len,     qs.timers.items.len,
            qs.logs.items.len,     qs.io.items.len,       qs.evals.items.len,
            qs.commands.items.len, qs.compares.items.len, qs.texts.items.len,
            qs.states.items.len,
        };
    }

    fn dumpRequests(w: *World) !void {
        const qs = &w.queues;
        assert(w.seen[4] <= qs.io.items.len);
        assert(w.seen[8] <= qs.texts.items.len);
        for (qs.io.items[w.seen[4]..]) |r| {
            try w.line("io {d} {d} {s}", .{ r.plugin, r.handle, r.op.debugName() });
            for (r.args) |a| {
                try w.line(" ", .{});
                try w.q(a);
            }
            try w.line(" data ", .{});
            try w.q(r.data);
            try w.line("\n", .{});
        }
        for (qs.evals.items[w.seen[5]..]) |e| {
            try w.line("eval {d} {d} {d} ", .{ e.plugin, e.handle, e.doc });
            try w.q(e.expr);
            try w.line("\n", .{});
        }
        for (qs.commands.items[w.seen[6]..]) |c| {
            try w.line("command {d} ", .{c.plugin});
            try w.q(c.name);
            try w.line(" ", .{});
            try w.q(c.arg);
            try w.line("\n", .{});
        }
        for (qs.compares.items[w.seen[7]..]) |c| {
            try w.line("compare {d} {d} ", .{ c.plugin, c.doc });
            try w.q(c.label);
            try w.line(" ", .{});
            try w.q(c.old);
            try w.line("\n", .{});
        }
        for (qs.texts.items[w.seen[8]..]) |t| {
            try w.line("text {d} ", .{t.plugin});
            try w.q(t.title);
            try w.line(" ", .{});
            try w.q(t.body);
            try w.line("\n", .{});
        }
        for (qs.states.items[w.seen[9]..]) |t| {
            try w.line("state {d} ", .{t.plugin});
            try w.q(t.body);
            try w.line("\n", .{});
        }
    }

    fn dumpComposed(w: *World) !void {
        const c = w.plugins.composed();
        assert(c.functions.name.len <= c.records.len);
        try w.line("composed\n", .{});
        for (c.records) |r| {
            try w.line("rec {s} ", .{r.kind.wireName()});
            try w.q(r.scope);
            try w.line(" ", .{});
            try w.q(r.key);
            try w.line(" {d} ", .{r.owner});
            try w.q(r.text);
            try w.line("\n", .{});
        }
        for (w.plugins.composed().overrides) |v| {
            try w.line("over {s} ", .{v.kind.wireName()});
            try w.q(v.scope);
            try w.line(" ", .{});
            try w.q(v.key);
            try w.line(" {d} {d}\n", .{ v.loser, v.winner });
        }
        const f = &c.functions;
        for (f.name, f.plugin, f.fn_id, f.arity) |n, pl, id, ar| {
            try w.line("fn ", .{});
            try w.q(n);
            try w.line(" {d} {d} {d}\n", .{ pl, id, ar });
        }
    }
};

/// What a recorded `call` returned.
const CallResult = union(enum) { ok: []const u8, err: abi.Code };
