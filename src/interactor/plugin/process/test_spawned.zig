//! What a program a wasm module starts may see (`spawned.zig`): real programs under the real
//! sandbox. Skips where the kernel has none.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const platform = @import("../../platform/platform.zig");
const spawned = @import("spawned.zig");

const t = std.testing;
const gpa = t.allocator;

/// Directories in the cache, outside /tmp: every confined program may write /tmp by name.
const World = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    base: []const u8,

    fn init(w: *World) !void {
        if (!platform.sandbox.available()) return error.SkipZigTest;
        w.tmp = t.tmpDir(.{});
        w.arena = .init(gpa);
        const a = w.arena.allocator();
        w.base = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        w.env = try t.environ.createMap(gpa);
        for ([_][2][]const u8{
            .{ "HOME", "home" },   .{ "XDG_STATE_HOME", "state" },
            .{ "SECRET_KEY", "" }, .{ "GIT_AUTHOR_NAME", "" },
        }) |kv| if (kv[1].len > 0) try w.env.put(kv[0], w.path(kv[1]));
        try w.env.put("SECRET_KEY", "hunter2");
        w.ctx = .{ .io = t.io, .gpa = gpa, .environ = &w.env };
        for ([_][]const u8{ "home/.ssh", "state", "p", "out" }) |d| {
            try w.tmp.dir.createDirPath(t.io, d);
        }
        try w.put("home/.ssh/id", "ssh-key");
        try w.put("home/.gitconfig", "[user]\n  name = From Config\n  email = a@b\n");
        try w.put("out/secret", "outside");
        try w.put("p/a.txt", "one\n");
    }

    fn deinit(w: *World) void {
        w.env.deinit();
        w.arena.deinit();
        w.tmp.cleanup();
    }

    fn path(w: *World, rel: []const u8) []const u8 {
        return std.fs.path.join(w.arena.allocator(), &.{ w.base, rel }) catch unreachable;
    }

    fn put(w: *World, rel: []const u8, text: []const u8) !void {
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = text });
    }

    /// `argv` as the plugin `vc` starts it in `p`: its status and output.
    fn run(w: *World, p: []const u8, grants: []const []const u8, argv: []const []const u8) !Out {
        const a = w.arena.allocator();
        var s = switch (try spawned.start(&w.ctx, gpa, a, .{
            .name = "vc",
            .grants = grants,
            .root = p,
            .program = argv[0],
            .argv = argv,
        })) {
            .ok => |s| s,
            .err => |why| return .{ .status = -100, .text = why },
        };
        var proc = platform.process.spawnStart(&w.ctx, p, s.argv, "", s.env) catch |e| {
            s.env.deinit();
            return e;
        };
        defer proc.deinit();
        for (0..2000) |_| {
            if (try proc.tryFinish()) |o| {
                var out = o;
                defer out.deinit(gpa);
                return .{ .status = out.status, .text = try a.dupe(u8, out.bytes) };
            }
            t.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return error.Timeout;
    }

    /// `script` under `sh`.
    fn sh(w: *World, grants: []const []const u8, script: []const u8) !Out {
        return w.run(w.path("p"), grants, &.{ "sh", "-c", script });
    }

    /// git outside the sandbox, to make the fixtures.
    fn git(w: *World, dir: []const u8, argv: []const []const u8) !void {
        const a = w.arena.allocator();
        const all = try std.mem.concat(a, []const u8, &.{ &.{"git"}, argv });
        var o = try platform.process.spawn(&w.ctx, dir, all, "", &.{
            .{ "HOME", w.path("home") },
        });
        defer o.deinit(gpa);
        if (o.status == -platform.E_GONE) return error.SkipZigTest;
        if (o.status != 0) {
            std.debug.print("{s}\n", .{o.bytes});
            return error.Git;
        }
    }
};

const Out = struct {
    status: i32,
    text: []const u8,

    fn has(o: Out, s: []const u8) bool {
        return std.mem.indexOf(u8, o.text, s) != null;
    }
};

test "a module's program: the environment is the grants', not the app's" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const bare = try w.sh(&.{ "read_project", "spawn:sh" }, "env; echo end");
    try t.expect(bare.has("end"));
    try t.expect(!bare.has("hunter2"));
    try t.expect(!bare.has(w.path("home"))); // HOME is the plugin's own directory
    const named = try w.sh(&.{ "spawn:sh", "read:SECRET_KEY" }, "env");
    try t.expect(named.has("SECRET_KEY=hunter2"));
}

test "a module's program reads and writes what its grants name, and nothing else" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const peek = try std.fmt.allocPrint(
        a,
        "cat a.txt; cat {s}/out/secret; cat {s}/home/.ssh/id; ls {s}/home; echo end",
        .{ w.base, w.base, w.base },
    );
    const none = try w.sh(&.{"spawn:sh"}, peek);
    for ([_][]const u8{ "one", "outside", "ssh-key" }) |s| try t.expect(!none.has(s));
    const reads = try w.sh(&.{ "spawn:sh", "read_project" }, peek);
    try t.expect(reads.has("one"));
    try t.expect(reads.has("end"));
    try t.expect(!reads.has("outside") and !reads.has("ssh-key"));
    _ = try w.sh(&.{ "spawn:sh", "read_project" }, "echo two > a.txt");
    const write = try std.fmt.allocPrint(a, "echo two > a.txt; echo x > {s}/out/new", .{w.base});
    try t.expectEqualStrings("one\n", try w.tmp.dir.readFileAlloc(t.io, "p/a.txt", a, .limited(9)));
    _ = try w.sh(&.{ "spawn:sh", "write_project" }, write);
    try t.expectEqualStrings("two\n", try w.tmp.dir.readFileAlloc(t.io, "p/a.txt", a, .limited(9)));
    try t.expectError(error.FileNotFound, w.tmp.dir.access(t.io, "out/new", .{}));
    // Its own directory is under the app's state, and it keeps it between runs.
    _ = try w.sh(&.{"spawn:sh"}, "echo kept > \"$HOME/note\"");
    try t.expect((try w.sh(&.{"spawn:sh"}, "cat \"$HOME/note\"")).has("kept"));
    const way_out = try spawned.start(&w.ctx, gpa, a, .{
        .name = "../../p",
        .grants = &.{"spawn:sh"},
        .root = w.path("p"),
        .program = "sh",
        .argv = &.{"sh"},
    });
    try t.expect(way_out == .err);
}

test "git finds the person's settings and nothing else of theirs" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const p = w.path("p");
    try w.git(p, &.{ "init", "-q" });
    const name = try w.run(p, &.{ "read_project", "spawn:git" }, &.{ "git", "config", "user.name" });
    try t.expectEqualStrings("From Config\n", name.text);
    // A git that the plugin points elsewhere reads no key.
    const key = try w.run(p, &.{ "read_project", "spawn:git" }, &.{
        "git", "-c", "alias.x=!cat \"$HOME/.ssh/id\"", "x",
    });
    try t.expect(!key.has("ssh-key"));
}

test "git in the project, below its repository, and in a worktree" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const grants = &[_][]const u8{ "read_project", "spawn:git" };
    const status = &[_][]const u8{ "git", "status", "--porcelain=v1", "." };
    // The repository is the project.
    const repo = w.path("out");
    try w.tmp.dir.createDirPath(t.io, "out/sub");
    try w.put("out/sub/b.txt", "b\n");
    try w.git(repo, &.{ "init", "-q" });
    try w.git(repo, &.{ "add", "." });
    try w.git(repo, &.{ "commit", "-qm", "one" });
    try w.put("out/sub/b.txt", "changed\n");
    try t.expect((try w.run(repo, grants, status)).has("M sub/b.txt"));
    // The project is a directory of it: the metadata above is readable, the files are not.
    const sub = w.path("out/sub");
    const low = try w.run(sub, grants, status);
    try t.expectEqual(@as(i32, 0), low.status);
    try t.expect(low.has("M sub/b.txt"));
    const show = try w.run(sub, grants, &.{ "git", "show", "HEAD:sub/b.txt" });
    try t.expectEqualStrings("b\n", show.text);
    const up = &[_][]const u8{ "git", "-c", "alias.x=!cat ../secret; cat secret", "x" };
    try t.expect(!(try w.run(sub, grants, up)).has("outside"));
    // Never writable, whatever the grants: a hook there would run as the person.
    const hook = "alias.x=!echo x > \"$(git rev-parse --git-dir)/hooks/pre-commit\"";
    const rw = &[_][]const u8{ "read_project", "write_project", "spawn:git" };
    _ = try w.run(sub, rw, &.{ "git", "-c", hook, "x" });
    try t.expectError(error.FileNotFound, w.tmp.dir.access(t.io, "out/.git/hooks/pre-commit", .{}));
    // Without read_project the repository above is closed too.
    try t.expect((try w.run(sub, &.{"spawn:git"}, status)).status != 0);
    // A linked worktree: the repository is elsewhere, and points back.
    try w.git(repo, &.{ "worktree", "add", "-q", w.path("tree") });
    try w.put("tree/sub/b.txt", "in the tree\n");
    const tree = try w.run(w.path("tree"), grants, status);
    try t.expect(tree.has("M sub/b.txt"));
    // A `.git` file that names a place which does not point back grants nothing.
    try w.tmp.dir.createDirPath(t.io, "evil");
    try w.tmp.dir.createDirPath(t.io, "out/.git/modules/m");
    try w.put("out/.git/modules/m/HEAD", "ref: refs/heads/main\n");
    for ([_][]const u8{
        "home/.ssh", "out/.git", "out/.git/worktrees/tree", "out/.git/modules/m",
    }) |target| {
        const text = try std.fmt.allocPrint(a, "gitdir: {s}\n", .{w.path(target)});
        try w.put("evil/.git", text);
        const cat = try std.fmt.allocPrint(
            a,
            "alias.x=!cat {s}/HEAD {s}/id",
            .{ w.path(target), w.path(target) },
        );
        const got = try w.run(w.path("evil"), grants, &.{ "git", "-c", cat, "x" });
        try t.expect(!got.has("ref:") and !got.has("ssh-key"));
        const sh_grants = &[_][]const u8{ "read_project", "spawn:git" };
        const direct = try w.run(w.path("evil"), sh_grants, &.{ "git", "log", "-1" });
        try t.expect(!direct.has("one"));
    }
}

test "Version-Control's commands run confined: jj, hg, svn" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const p = w.path("p");
    const rw = [_][]const u8{ "read_project", "write_project", "network" };
    var ran: usize = 0;
    for ([_]struct { prog: []const u8, setup: []const u8, cmds: []const []const u8 }{
        .{
            .prog = "jj",
            .setup = "jj --quiet git init . && jj --quiet describe -m one && " ++
                "jj --quiet new && echo two > a.txt",
            .cmds = &.{ "jj root", "jj diff --summary --color=never", "jj file show -r @- a.txt" },
        },
        .{
            .prog = "hg",
            .setup = "hg init . && hg add -q a.txt && hg commit -q -u me -m one && echo two > a.txt",
            .cmds = &.{ "hg root", "hg status --color=never .", "hg cat -r . a.txt" },
        },
        .{
            .prog = "svn",
            .setup = "svnadmin create ../repo && svn co -q \"file://$(dirname \"$PWD\")/repo\" . --force && " ++
                "svn add -q a.txt && svn ci -q -m one && svn up -q && echo two > a.txt",
            .cmds = &.{
                "svn info --non-interactive .",
                "svn status --non-interactive",
                "svn cat --non-interactive -r BASE a.txt",
                "svn diff --non-interactive a.txt",
            },
        },
    }) |v| {
        try w.tmp.dir.deleteTree(t.io, "p");
        try w.tmp.dir.createDirPath(t.io, "p");
        try w.put("p/a.txt", "one\n");
        var made = try platform.process.spawn(&w.ctx, p, &.{ "sh", "-c", v.setup }, "", &.{
            .{ "HOME", w.path("home") },
        });
        defer made.deinit(gpa);
        if (made.status == 127) continue; // not installed here
        if (made.status != 0) std.debug.print("{s} setup: {s}\n", .{ v.prog, made.bytes });
        try t.expectEqual(@as(i32, 0), made.status);
        ran += 1;
        const spawn = try std.mem.concat(a, u8, &.{ "spawn:", v.prog });
        const grants = try std.mem.concat(a, []const u8, &.{ &rw, &.{spawn} });
        for (v.cmds) |c| {
            var argv: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, c, ' ');
            while (it.next()) |x| try argv.append(a, x);
            const got = try w.run(p, grants, argv.items);
            if (got.status != 0) std.debug.print("{s}: {d} {s}\n", .{ c, got.status, got.text });
            try t.expectEqual(@as(i32, 0), got.status);
            if (std.mem.indexOf(u8, c, "status") != null or std.mem.indexOf(u8, c, "summary") != null) {
                try t.expect(got.has("M ") and got.has("a.txt"));
            }
            if (std.mem.indexOf(u8, c, "cat") != null or std.mem.indexOf(u8, c, "show") != null) {
                try t.expectEqualStrings("one\n", got.text);
            }
        }
    }
    if (ran == 0) return error.SkipZigTest;
}
