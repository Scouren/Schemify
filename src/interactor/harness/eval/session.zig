//! The evals' scripted-model session: a project in a temporary directory, a harness over it, and a
//! model that is a list of tool calls, played through the real door (`tools/call.zig`). What a run
//! leaves is read from the tool layer's records: the results (`Run.results`), the project's files,
//! the door's outcome log. Test-only.
// tidy: allow-file(missing-assertion) test fixtures: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const call = @import("../tools/call.zig");

/// One scripted model step: a tool call.
pub const Call = struct { name: []const u8, args: []const u8 = "{}" };

/// What one call was answered.
pub const Res = struct { content: []const u8, failed: bool };

/// A finished run: the calls played with their results.
pub const Run = struct {
    calls: []const Call,
    results: []const Res,
    /// Every result, a line each.
    seen: []const u8,

    /// The first result of tool `name` (called itself or through `tools.call`), null when
    /// the model never called it.
    pub fn of(r: Run, name: []const u8) ?Res {
        var buf: [96]u8 = undefined;
        const via = std.fmt.bufPrint(&buf, "\"name\":\"{s}\"", .{name}) catch return null;
        for (r.calls, r.results) |c, x| {
            if (std.mem.eql(u8, c.name, name)) return x;
            if (std.mem.eql(u8, c.name, "tools.call") and has(c.args, via)) return x;
        }
        return null;
    }
};

/// A temporary project, its context and the arena everything of a run lives in.
pub const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,

    /// An empty project directory (`schemify.project` only).
    pub fn init(w: *World) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        w.env = .init(a);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        const head = "schemify 1 project\n";
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "schemify.project", .data = head });
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
    }

    pub fn deinit(w: *World) void {
        w.tmp.cleanup();
        w.arena.deinit();
    }

    /// Writes `data` at project-relative `rel`, its directories made.
    pub fn write(w: *World, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try w.tmp.dir.createDirPath(t.io, d);
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = data });
    }

    /// The file at `rel` as it is now, or null.
    pub fn read(w: *World, rel: []const u8) ?[]const u8 {
        const a = w.arena.allocator();
        return w.tmp.dir.readFileAlloc(t.io, rel, a, .limited(1 << 22)) catch null;
    }

    /// Copies the files of directory `from` (a repo-relative path) into the project.
    pub fn copyFixture(w: *World, from: []const u8) !void {
        const a = w.arena.allocator();
        var dir = try std.Io.Dir.cwd().openDir(t.io, from, .{ .iterate = true });
        defer dir.close(t.io);
        var walk = try dir.walk(a);
        while (try walk.next(t.io)) |e| {
            if (e.kind != .file) continue;
            const bytes = try dir.readFileAlloc(t.io, e.path, a, .limited(1 << 22));
            try w.write(e.path, bytes);
        }
    }

    /// A door over this project; `p.root` and `p.ctx` are set here.
    pub fn harness(w: *World, ports: call.Ports) call.Harness {
        var p = ports;
        p.root = w.root;
        p.ctx = &w.ctx;
        return call.Harness.init(t.allocator, p, .{});
    }

    /// Plays `calls` at the door of `h`, one after another, waiting for the job each starts; every
    /// ask gets the harness's unattended answer (`Ports.unattended`).
    pub fn play(w: *World, h: *call.Harness, calls: []const Call) !Run {
        const a = w.arena.allocator();
        const results = try a.alloc(Res, calls.len);
        for (calls, results) |c, *r| {
            const reply = try h.call(a, c.name, c.args);
            const task = switch (reply) {
                .pending => |id| id,
                .ask => return error.Asked,
                else => {
                    r.* = .{ .content = try reply.content(a), .failed = !reply.ok() };
                    continue;
                },
            };
            var n: usize = 0;
            while (h.tasks.find(task).?.state == .running and n < 5000) : (n += 1) {
                try h.tick();
                try t.io.sleep(.fromMilliseconds(2), .awake);
            }
            const x = h.tasks.find(task).?;
            r.* = .{ .content = try a.dupe(u8, x.out), .failed = x.state != .done };
        }
        var seen: std.ArrayList(u8) = .empty;
        for (results) |r| try seen.print(a, "{s}\n", .{r.content});
        return .{ .calls = calls, .results = results, .seen = seen.items };
    }
};

/// Whether `hay` holds `needle`.
pub fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Evals whose property does not hold yet, by id, each a gap its owner closes. A gap check that
/// fails while listed skips its test; one that fails unlisted fails it; one that holds passes
/// either way.
const OPEN_GAPS = [_][]const u8{};

/// `ok` is whether the property of gap `id` holds.
pub fn gap(id: []const u8, ok: bool) error{ SkipZigTest, EvalFailed }!void {
    if (ok) return;
    for (OPEN_GAPS) |g| if (std.mem.eql(u8, g, id)) return error.SkipZigTest;
    return error.EvalFailed;
}
