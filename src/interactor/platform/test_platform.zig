//! Platform tests: files (atomic replace, append, removes, tails, the sorted listing with its
//! skips, depth cap and links), processes (output order, status, stdin feeding, env, a missing
//! program, the polled start, the deadline child), the dirs golden (`dirs.expected`), the clipboard
//! tool table and the deterministic project archive.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const platform = @import("platform.zig");
const fs = platform.fs;
const process = platform.process;
const env = platform.env;
const dirs = @import("../../entity/config/dirs.zig");

const io = testing.io;
const gpa = testing.allocator;

/// A scratch directory under `.zig-cache/tmp`, as a path relative to the build root.
pub const Tmp = struct {
    t: testing.TmpDir,

    pub fn init() Tmp {
        assert(testing.allocator.vtable == gpa.vtable);
        return .{ .t = testing.tmpDir(.{}) };
    }

    pub fn join(s: *Tmp, a: std.mem.Allocator, rel: []const u8) ![]const u8 {
        assert(rel.len > 0);
        assert(rel[0] != '/');
        return std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ s.t.sub_path, rel });
    }

    pub fn root(s: *Tmp, a: std.mem.Allocator) ![]const u8 {
        assert(s.t.sub_path.len > 0);
        return std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{s.t.sub_path});
    }
};

pub fn context(map: *std.process.Environ.Map) platform.Context {
    assert(map.count() < 1 << 16);
    return .{ .io = io, .gpa = gpa, .environ = map };
}

test "files: atomic replace, append, remove, tail, mtime" {
    var tmp = Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try tmp.join(a, "deep/er/state");
    try testing.expectEqual(null, try fs.writeAtomic(io, a, f, "one"));
    try testing.expectEqual(null, try fs.writeAtomic(io, a, f, "two"));
    try testing.expectEqualStrings("two", (try fs.read(io, a, f)).ok);
    try testing.expect(!fs.exists(io, try tmp.join(a, "deep/er/state.schemify-tmp")));
    try testing.expectEqual(null, try fs.append(io, a, f, "+3"));
    try testing.expectEqualStrings("two+3", (try fs.read(io, a, f)).ok);
    const tail = (try fs.readTail(io, a, f, 2)).ok;
    try testing.expectEqualStrings("+3", tail.bytes);
    try testing.expect(tail.cut);
    const whole = (try fs.readTail(io, a, f, 99)).ok;
    try testing.expectEqualStrings("two+3", whole.bytes);
    try testing.expect(!whole.cut);
    try testing.expect(fs.mtimeUnixS(io, f).? > 1_600_000_000);
    try testing.expect(fs.isDir(io, try tmp.join(a, "deep")));
    try testing.expect(!fs.isDir(io, f));
    const below = try tmp.join(a, "deep/er/state/below");
    const e = (try fs.writeAtomic(io, a, below, "x")).?;
    try testing.expect(std.mem.indexOf(u8, e, "state") != null);
    const missing = (try fs.read(io, a, try tmp.join(a, "nope"))).err;
    try testing.expect(std.mem.endsWith(u8, missing, "nope: No such file or directory"));
    try testing.expect((try fs.remove(io, a, try tmp.join(a, "deep"))) != null);
    try testing.expectEqual(null, try fs.remove(io, a, f));
    try testing.expect(!fs.exists(io, f));
    try testing.expectEqual(null, try fs.removeTree(io, a, try tmp.join(a, "deep")));
    try testing.expect(!fs.exists(io, try tmp.join(a, "deep")));
    try testing.expect((try fs.removeTree(io, a, try tmp.join(a, "deep"))) != null);
}

test "files: the listing is sorted, skips hidden, target and skip paths, caps depth" {
    var tmp = Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][]const u8{
        "b",                    "a/c",    "a-c",    "a/b/z", ".hid/x",
        "target/x",             "skip/x", "s/.dot", "s/t",   "1/2/3/4/5/6/7/8/f8",
        "1/2/3/4/5/6/7/8/9/f9",
    };
    for (files) |f| try testing.expectEqual(null, try fs.writeAtomic(io, a, try tmp.join(a, f), f));
    const root = try tmp.root(a);
    try tmp.t.dir.symLink(io, "a", "link", .{ .is_directory = true });
    try tmp.t.dir.symLink(io, "nowhere", "broken", .{});
    // Out of the root: a directory, a file, and a sibling whose name only starts like the root's.
    try tmp.t.dir.symLink(io, "/etc", "etc", .{ .is_directory = true });
    try tmp.t.dir.symLink(io, "/etc/passwd", "passwd", .{});
    var out: std.ArrayList([]const u8) = .empty;
    try fs.listFiles(io, a, root, &.{try tmp.join(a, "skip")}, &out);
    const want = [_][]const u8{
        "1/2/3/4/5/6/7/8/f8", "a/b/z", "a/c", "a-c", "b", "broken", "link/b/z", "link/c", "s/t",
    };
    try testing.expectEqual(want.len, out.items.len);
    for (want, out.items) |w, got| try testing.expectEqualStrings(try tmp.join(a, w), got);
    out.clearRetainingCapacity();
    try tmp.t.dir.symLink(io, "../a-c", "a/side", .{}); // out of `a`, into a name `a` starts
    try fs.listFiles(io, a, try tmp.join(a, "a"), &.{}, &out);
    try testing.expectEqual(2, out.items.len);
    out.clearRetainingCapacity();
    try fs.listFiles(io, a, try tmp.join(a, "missing"), &.{}, &out);
    try testing.expectEqual(0, out.items.len);
}

test "process: output order, status, stdin, env, a missing program" {
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    try map.put("PATH", "/run/current-system/sw/bin:/usr/bin:/bin");
    const ctx = context(&map);
    var o = try process.spawn(
        &ctx,
        ".",
        &.{ "sh", "-c", "echo err >&2; cat; echo \"$X\"; exit 3" },
        "in\n",
        &.{.{ "X", "x!" }},
    );
    defer o.deinit(gpa);
    try testing.expectEqual(3, o.status);
    try testing.expectEqualStrings("in\nx!\nerr\n", o.bytes);
    var g = try process.spawn(&ctx, ".", &.{"schemify-no-such-program"}, "", &.{});
    defer g.deinit(gpa);
    try testing.expectEqual(-2, g.status);
    try testing.expectEqualStrings("schemify-no-such-program: No such file or directory", g.bytes);
    var k = try process.spawn(&ctx, ".", &.{ "sh", "-c", "kill -9 $$" }, "", &.{});
    defer k.deinit(gpa);
    try testing.expectEqual(-1, k.status);
}

test "process: the program is looked up on the child's PATH, as Rust's Command does" {
    var tmp = Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const bin = try std.fmt.allocPrint(a, "{s}/{s}", .{
        try std.process.currentPathAlloc(io, a),
        try tmp.join(a, "bin"),
    });
    try cwd.createDirPath(io, bin);
    const tool = try std.fmt.allocPrint(a, "{s}/schemify-test-tool", .{bin});
    var f = try cwd.createFile(io, tool, .{ .permissions = .executable_file });
    try f.writeStreamingAll(io, "#!/bin/sh\necho found\n");
    f.close(io);
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = context(&map);
    const path = try std.fmt.allocPrint(a, "/nonexistent:{s}:/bin", .{bin});
    var o = try process.spawn(&ctx, ".", &.{"schemify-test-tool"}, "", &.{.{ "PATH", path }});
    defer o.deinit(gpa);
    try testing.expectEqual(0, o.status);
    try testing.expectEqualStrings("found\n", o.bytes);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(tool, process.onPath(io, &buf, "schemify-test-tool", path));
    try testing.expectEqualStrings("nope", process.onPath(io, &buf, "nope", path));
    try testing.expectEqualStrings("./x", process.onPath(io, &buf, "./x", path));
    try testing.expectEqualStrings("x", process.onPath(io, &buf, "x", null));
}

test "process: a large stdin with output before reading does not deadlock" {
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = context(&map);
    const big = try gpa.alloc(u8, 4 << 20);
    defer gpa.free(big);
    @memset(big, 'q');
    var o = try process.spawn(
        &ctx,
        ".",
        &.{ "sh", "-c", "head -c 3000000 /dev/zero; wc -c" },
        big,
        &.{},
    );
    defer o.deinit(gpa);
    try testing.expectEqual(0, o.status);
    try testing.expectEqual(3_000_000 + 8, o.bytes.len);
}

test "process: a started child is polled to its result once" {
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = context(&map);
    var s = try process.spawnStart(&ctx, ".", &.{ "sh", "-c", "cat; echo done" }, "hi ", null);
    defer s.deinit();
    var tries: u32 = 0;
    const out = while (tries < 1000) : (tries += 1) {
        if (try s.tryFinish()) |r| break r;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    } else return error.TestTimeout;
    var r = out;
    defer r.deinit(gpa);
    try testing.expectEqualStrings("hi done\n", r.bytes);
    try testing.expectEqual(null, try s.tryFinish());
}

fn pollChild(c: *platform.child.Child) !platform.child.Outcome {
    assert(!c.done);
    // Bounded: 2000 polls of 5 ms each.
    for (0..2000) |_| {
        if (c.poll(io)) |o| return o;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return error.TestTimeout;
}

test "child: polled to its status, killed at its deadline, killed on deinit" {
    var tmp = Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const out_path = try tmp.join(a, "out");
    const Child = platform.child.Child;
    const argv = [_][]const u8{ "sh", "-c", "echo hi; echo no >&2; exit 4" };
    const err_path = try tmp.join(a, "err");
    var c = try Child.start(io, .{
        .argv = &argv,
        .cwd = ".",
        .out = try cwd.createFile(io, out_path, .{}),
        .err = try cwd.createFile(io, err_path, .{}),
        .timeout_ms = 10_000,
    });
    defer c.deinit();
    const o = try pollChild(&c);
    try testing.expectEqual(4, o.status.exited);
    try testing.expectEqualStrings("hi\n", (try fs.read(io, a, out_path)).ok);
    const slow = [_][]const u8{ "sleep", "5" };
    var t = try Child.start(io, .{
        .argv = &slow,
        .cwd = ".",
        .out = try cwd.createFile(io, out_path, .{}),
        .err = try cwd.createFile(io, err_path, .{}),
        .timeout_ms = 50,
    });
    defer t.deinit();
    try testing.expectEqual(50, (try pollChild(&t)).timed_out);
    try testing.expect(t.elapsedMs(io) < 4000);
    var k = try Child.start(io, .{
        .argv = &slow,
        .cwd = ".",
        .out = try cwd.createFile(io, out_path, .{}),
        .err = try cwd.createFile(io, err_path, .{}),
        .timeout_ms = 10_000,
    });
    try testing.expectEqual(null, k.poll(io));
    k.deinit();
}

test "child: what a finished group child left behind is killed" {
    var tmp = Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmp.join(a, "pid");
    var c = try platform.child.Child.start(io, .{
        .argv = &.{ "sh", "-c", "sleep 30 & echo $!" },
        .cwd = ".",
        .out = try std.Io.Dir.cwd().createFile(io, path, .{}),
        .timeout_ms = 10_000,
        .group = true,
    });
    defer c.deinit();
    try testing.expectEqual(0, (try pollChild(&c)).status.exited);
    const text = (try fs.read(io, a, path)).ok;
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
    for (0..1000) |_| { // gone once its new parent has reaped it
        std.posix.kill(pid, @fromBackingInt(0)) catch return;
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    return error.TestStillRuns;
}

test "files: a directory others write to is read without following links or waiting on FIFOs" {
    var tmp = Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const d = tmp.t.dir;
    try d.createDirPath(io, "out/sub");
    try d.createDirPath(io, "away");
    try d.writeFile(io, .{ .sub_path = "away/secret", .data = "s" });
    try d.writeFile(io, .{ .sub_path = "out/sub/ok", .data = "fine" });
    try d.symLink(io, "../away/secret", "out/link", .{});
    try d.symLink(io, "../away", "out/dir", .{});
    const out = try tmp.join(a, "out");
    const fifo = try std.fmt.allocPrintSentinel(a, "{s}/fifo", .{out}, 0);
    _ = std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o600, 0);
    try testing.expectEqualStrings("fine", (try fs.readOwn(io, a, out, "sub/ok", 4)).ok);
    for ([_][]const u8{ "link", "dir/secret", "fifo", "none", "sub" }) |rel| {
        try testing.expect((try fs.readOwn(io, a, out, rel, 64)) == .err);
    }
    try testing.expect((try fs.readOwn(io, a, out, "sub/ok", 3)) == .err); // past the cap
    var got: std.ArrayList([]const u8) = .empty;
    try fs.listOwn(io, a, out, &got);
    try testing.expectEqual(1, got.items.len);
    try testing.expect(std.mem.endsWith(u8, got.items[0], "/sub/ok"));
    got.clearRetainingCapacity();
    try fs.listOwn(io, a, try tmp.join(a, "out/dir"), &got); // the directory itself a link
    try testing.expectEqual(0, got.items.len);
}

test "golden: dirs per environment equal the golden" {
    const want = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "tests/fixtures/cli/dirs.expected",
        gpa,
        .limited(1 << 20),
    );
    defer gpa.free(want);
    var lines = std.mem.tokenizeScalar(u8, want, '\n');
    const Env = struct { []const u8, []const [2][]const u8 };
    const envs = [_]Env{
        .{ "empty", &.{} },
        .{ "home", &.{.{ "HOME", "/home/u" }} },
        .{
            "xdg",
            &.{
                .{ "HOME", "/h" },
                .{ "XDG_CONFIG_HOME", "/cfg//" },
                .{ "XDG_DATA_HOME", "rel" },
                .{ "XDG_STATE_HOME", "/st" },
                .{ "XDG_CACHE_HOME", "" },
            },
        },
        .{ "app", &.{ .{ "HOME", "/h" }, .{ "SCHEMIFY_APPNAME", "schemify-dev" } } },
        .{ "badapp", &.{ .{ "HOME", "/h" }, .{ "SCHEMIFY_APPNAME", ".." } } },
        .{ "emptyapp", &.{ .{ "HOME", "/h/" }, .{ "SCHEMIFY_APPNAME", "" } } },
        .{ "win", &.{ .{ "LOCALAPPDATA", "C:\\L\\" }, .{ "TEMP", "C:/T" } } },
        .{
            "winxdg",
            &.{
                .{ "LOCALAPPDATA", "C:\\L" },
                .{ "XDG_CONFIG_HOME", "\\\\srv\\c" },
                .{ "XDG_DATA_HOME", "/unix" },
                .{ "TEMP", "rel" },
            },
        },
        .{ "relhome", &.{.{ "HOME", "rel" }} },
    };
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    for (envs) |e| {
        var map = std.process.Environ.Map.init(gpa);
        defer map.deinit();
        for (e[1]) |kv| try map.put(kv[0], kv[1]);
        const ctx = context(&map);
        for ([_]dirs.Os{ .unix, .windows }) |os| {
            for ([_]dirs.Dir{ .config, .data, .state, .cache }) |d| {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                got.clearRetainingCapacity();
                try got.print(gpa, "{s} {t} {t} ", .{ e[0], os, d });
                switch (try dirs.stdpath(arena.allocator(), d, os, env.dirEnv(&ctx))) {
                    .ok => |p| try got.print(gpa, "ok {s}", .{p}),
                    .err => |t| try got.print(gpa, "err {s}", .{t}),
                }
                try testing.expectEqualStrings(lines.next().?, got.items);
            }
        }
    }
    try testing.expectEqual(null, lines.next());
}

test "environment, clock, clipboard table" {
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    try map.put("HOME", "/home/u");
    const ctx = context(&map);
    try testing.expectEqualStrings("/home/u", env.envVar(&ctx, "HOME").?);
    try testing.expectEqual(null, env.envVar(&ctx, "NOPE"));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "/home/u/.local/state/schemify",
        (try env.stateDir(&ctx, arena.allocator())).?,
    );
    try testing.expect(env.unixMs(io) > 1_600_000_000_000);
    try testing.expect(env.seed(io) != 0);
    const c = platform.clipboard;
    try testing.expectEqual(3, c.tools(.linux, true).len);
    try testing.expectEqualStrings("wl-copy", c.tools(.linux, true)[0].write[0]);
    try testing.expectEqualStrings("xclip", c.tools(.linux, false)[0].write[0]);
    try testing.expectEqualStrings("pbpaste", c.tools(.macos, false)[0].read[0]);
}

test "a path too long to be there, as a person may type it, is not there" {
    const long: [2 * std.fs.max_path_bytes]u8 = @splat('x');
    try testing.expect(!fs.exists(io, &long));
    try testing.expect(!fs.isDir(io, &long));
    try testing.expect(!fs.readOnly(io, &long));
}

test "a file written over keeps its permissions" {
    var tmp = Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmp.join(a, "x");
    try testing.expectEqual(null, try fs.writeAtomic(io, a, path, "1"));
    try testing.expect(!fs.readOnly(io, path));
    const cwd = std.Io.Dir.cwd();
    try cwd.setFilePermissions(io, path, .fromMode(0o440), .{});
    try testing.expectEqual(null, try fs.writeAtomic(io, a, path, "2"));
    try testing.expectEqualStrings("2", (try fs.read(io, a, path)).ok);
    const st = try cwd.statFile(io, path, .{});
    try testing.expectEqual(0o440, st.permissions.toMode() & 0o777);
}

test "project archive: listed files under <name>/, deterministic" {
    var tmp = Tmp.init();
    defer tmp.t.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "proj/top.shcomp", "proj/lib/a.shprim", "proj/.git/x" }) |f| {
        try testing.expectEqual(null, try fs.writeAtomic(io, a, try tmp.join(a, f), f));
    }
    const root = try tmp.join(a, "proj");
    const out = try tmp.join(a, "proj/out/all.zip"); // inside: it does not hold itself
    try testing.expectEqual(null, try platform.project.exportProject(io, a, root, out));
    const bytes = (try fs.read(io, a, out)).ok;
    var rows: std.ArrayList(@import("../../entity/zip/zip.zig").Entry) = .empty;
    try testing.expectEqual(null, try @import("../../entity/zip/zip.zig").read(a, bytes, 1 << 20, &rows));
    try testing.expectEqual(2, rows.items.len);
    try testing.expectEqualStrings("proj/lib/a.shprim", rows.items[0].name);
    try testing.expectEqualStrings("proj/top.shcomp", rows.items[1].name);
    try testing.expectEqual(null, try platform.project.exportProject(io, a, root, out));
    try testing.expectEqualSlices(u8, bytes, (try fs.read(io, a, out)).ok);
}
