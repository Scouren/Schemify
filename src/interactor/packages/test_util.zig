//! Test scaffolding shared by the package tests: a scratch directory as an absolute path, a context
//! over the real environment, a spec builder, a git helper that commits as `t` without signing, and
//! the lock rows read back through the format layer.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const pk = @import("packages.zig");

pub const io = testing.io;
pub const gpa = testing.allocator;

/// A scratch directory and an arena for one test.
pub const World = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: pk.Context,
    root: []const u8,
    cwd: []const u8,

    pub fn init(w: *World) !void {
        w.tmp = testing.tmpDir(.{});
        w.arena = .init(gpa);
        const ar = w.arena.allocator();
        w.env = try testing.environ.createMap(ar);
        w.ctx = .{ .io = io, .gpa = gpa, .environ = &w.env };
        w.root = try w.tmp.dir.realPathFileAlloc(io, ".", ar);
        w.cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", ar);
        assert(std.fs.path.isAbsolute(w.root));
    }

    pub fn deinit(w: *World) void {
        w.tmp.cleanup();
        w.arena.deinit();
    }

    pub fn a(w: *World) std.mem.Allocator {
        return w.arena.allocator();
    }

    /// `root/rel`.
    pub fn path(w: *World, rel: []const u8) []const u8 {
        assert(rel.len > 0);
        return std.fs.path.join(w.a(), &.{ w.root, rel }) catch @panic("oom");
    }

    /// the test `paths`: `data/pack`, `config/schemify-pack.lock`, `git`.
    pub fn paths(w: *World) pk.Paths {
        return .{
            .pack = w.path("data/pack"),
            .lock = w.path("config/schemify-pack.lock"),
            .git = "git",
        };
    }

    pub fn write(w: *World, rel: []const u8, bytes: []const u8) !void {
        const p = w.path(rel);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(p).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = bytes });
    }

    pub fn read(w: *World, p: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, p, w.a(), .unlimited);
    }

    pub fn exists(_: *World, p: []const u8) bool {
        _ = std.Io.Dir.cwd().statFile(io, p, .{}) catch return false;
        return true;
    }

    /// Runs `git -C dir -c user.name=t -c user.email=t@t -c commit.gpgsign=false args…`;
    /// trimmed stdout.
    pub fn git(w: *World, dir: []const u8, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(w.a(), &.{
            "git", "-C",             dir,  "-c",                   "user.name=t",
            "-c",  "user.email=t@t", "-c", "commit.gpgsign=false",
        });
        try argv.appendSlice(w.a(), args);
        const r = try std.process.run(w.a(), io, .{ .argv = argv.items });
        if (!(r.term == .exited and r.term.exited == 0)) {
            std.debug.print("git {s}: {s}\n", .{ args[0], r.stderr });
            return error.GitFailed;
        }
        return std.mem.trim(u8, r.stdout, &std.ascii.whitespace);
    }

    /// The `plugin` lock rows as `name kind resolved hash` lines.
    pub fn lockRows(w: *World, p: *const pk.Paths) ![]const []const u8 {
        const l = switch (try pk.lock.read(&w.ctx, w.a(), p.lock)) {
            .ok => |l| l,
            .err => |e| {
                std.debug.print("{s}\n", .{e});
                return error.BadLock;
            },
        };
        var out: std.ArrayList([]const u8) = .empty;
        const s = l.rows.slice();
        for (0..s.len) |i| {
            if (!std.mem.eql(u8, s.items(.ty)[i], "plugin")) continue;
            try out.append(w.a(), try std.fmt.allocPrint(w.a(), "{s} {s} {s} {s}", .{
                s.items(.name)[i], s.items(.kind)[i], s.items(.resolved)[i], s.items(.hash)[i],
            }));
        }
        return out.items;
    }

    pub fn row(
        w: *World,
        name: []const u8,
        kind: []const u8,
        resolved: []const u8,
        bytes: []const u8,
    ) []const u8 {
        return std.fmt.allocPrint(
            w.a(),
            "{s} {s} {s} {s}",
            .{ name, kind, resolved, &pk.sha256Hex(bytes) },
        ) catch @panic("oom");
    }
};

pub fn spec(name: []const u8, source: pk.Source) pk.PackSpec {
    return .{ .name = name, .source = source };
}

/// Fails with the report's lines printed.
pub fn expectFailed(r: pk.Report, n: u32) !void {
    if (r.failed != n) {
        for (r.lines.items) |l| std.debug.print("  {s}\n", .{l});
        return error.TestUnexpectedResult;
    }
}

pub fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}
