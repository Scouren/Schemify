//! The ways a package's `programs.records` line installs a program, over `file://`: a build by the
//! package's script in the sandbox, an archive with a named folder, a `.7z`, one runnable file, a
//! Python environment from a lock file. And what stops one: a build that writes outside its
//! directory, a folder that leads out of the archive, a wrong hash, a revoked one.

const std = @import("std");
const testing = std.testing;
const t = @import("test_store.zig");
const ops = @import("store_ops.zig");
const program = @import("program.zig");
const programs = ops.store.programs;
const platform = ops.platform;
const toolpath = platform.toolpath;

/// Runs `script` with `sh` in the world's root.
fn sh(w: *t.World, script: []const u8) !void {
    var out = try platform.process.spawn(&w.ctx, w.root, &.{ "sh", "-ec", script }, "", &.{});
    defer out.deinit(testing.allocator);
    if (out.status != 0) std.debug.print("{s}\n", .{out.bytes});
    try testing.expectEqual(@as(i32, 0), out.status);
}

fn sum(w: *t.World, name: []const u8) ![]const u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, w.path(name), w.a(), .unlimited);
    return w.a().dupe(u8, &ops.packages.sha256Hex(bytes));
}

/// The install of program `hello` whose one line is `<method> <this platform> <file and its
/// sha256> <rest>`, offered by package `owner` (empty: the app) in directory `pkg`.
fn want(
    w: *t.World,
    owner: []const u8,
    method: []const u8,
    file: []const u8,
    rest: []const u8,
) !program.Install {
    const a = w.a();
    const at = if (file.len == 0) "" else try std.fmt.allocPrint(a, "file://{s} {s} ", .{
        w.path(file), try sum(w, file),
    });
    const src = try std.fmt.allocPrint(a, "schemify 1 programs\nprogram hello\n  title Hello\n" ++
        "  group compiler\n  release 1.0\n  program hello\n  also hi\n  {s} {s} any {s}{s}\n", .{
        method, program.OS, at, rest,
    });
    const rows = switch (try programs.read(a, src, &.{})) {
        .ok => |r| r,
        .err => |why| {
            std.debug.print("{s}", .{why});
            return error.Refused;
        },
    };
    const way = rows[0].way(program.OS, program.ARCH).?;
    return program.ofRow(a, &rows[0], way, w.path("pkg"), owner);
}

fn world(w: *t.World) !void {
    try w.init();
    const a = w.a();
    try w.env.put("XDG_DATA_HOME", w.path("data"));
    try w.env.put("XDG_STATE_HOME", w.path("state"));
    const path = (try testing.environ.createMap(a)).get("PATH") orelse "/usr/bin:/bin";
    try w.env.put("PATH", try a.dupe(u8, path));
}

fn installed(w: *t.World) ![]const toolpath.Installed {
    return toolpath.installed(&w.ctx, w.a(), (try toolpath.root(&w.ctx, w.a())).?);
}

fn say(w: *t.World) ![]const u8 {
    try toolpath.apply(&w.ctx, w.a());
    const path = w.env.get("PATH").?;
    var out = try platform.process.spawn(&w.ctx, w.root, &.{"hello"}, "", &.{.{ "PATH", path }});
    defer out.deinit(testing.allocator);
    return w.a().dupe(u8, std.mem.trim(u8, out.bytes, &std.ascii.whitespace));
}

/// Installs `i` and expects it to fail with a text that has `why`, leaving nothing installed.
fn refused(w: *t.World, i: program.Install, why: []const u8) !void {
    const r = try program.install(&w.ctx, w.a(), i);
    try testing.expectEqual(@as(u32, 1), r.failed);
    if (!t.has(r.lines.items[0], why)) {
        std.debug.print("{s}\n", .{r.lines.items[0]});
        return error.WrongRefusal;
    }
    try testing.expectEqual(0, (try installed(w)).len);
}

fn good(w: *t.World, i: program.Install) !void {
    const r = try program.install(&w.ctx, w.a(), i);
    if (r.failed > 0) std.debug.print("{s}\n", .{r.lines.items[0]});
    try testing.expectEqual(@as(u32, 0), r.failed);
}

test "an archive whose programs are in a named folder, and one that leads out of it" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    _ = try w.write("fast/x64/prog/hello", "#!/bin/sh\necho folder\n");
    try sh(&w, "chmod +x fast/x64/prog/hello && tar -czf f.tar.gz fast\n" ++
        "mkdir evil && ln -s /usr/bin evil/bin && tar -czf evil.tar.gz evil\n" ++
        "mkdir -p none/bin && tar -czf none.tar.gz none");
    try refused(&w, try want(&w, "", "archive", "f.tar.gz", "bin fast/bin"), "no fast/bin/");
    try refused(&w, try want(&w, "", "archive", "evil.tar.gz", "bin evil/bin"), "leads outside it");
    try refused(&w, try want(&w, "", "archive", "none.tar.gz", "bin none/bin"), "no `hello`");
    const i = try want(&w, "", "archive", "f.tar.gz", "bin fast/x64/prog");
    try good(&w, i);
    try testing.expectEqualStrings("folder", try say(&w));
    const got = (try installed(&w))[0];
    try testing.expect(std.mem.endsWith(u8, got.bin, "/hello-1.0/fast/x64/prog"));
    _ = try program.remove(&w.ctx, a, "hello");
    // The same file offered by an installed package: installed, and never on PATH.
    try good(&w, try want(&w, "acme", "archive", "f.tar.gz", "bin fast/x64/prog"));
    try testing.expectEqualStrings("acme.hello", (try installed(&w))[0].name);
    try toolpath.apply(&w.ctx, a);
    try testing.expect(!t.has(w.env.get("PATH").?, "acme.hello"));
}

test "a revoked file is not downloaded" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    _ = try w.write("p/bin/hello", "#!/bin/sh\necho x\n");
    try sh(&w, "chmod +x p/bin/hello && tar -czf p.tar.gz p");
    const i = try want(&w, "", "archive", "p.tar.gz", "bin p/bin");
    const list = try std.fmt.allocPrint(a, "{s}\n", .{i.sha256});
    _ = try w.write("state/schemify/store/revoked", list);
    try refused(&w, i, "revoked this file");
    _ = try w.write("state/schemify/store/revoked", "");
    try good(&w, i);
}

test "a package's script builds in the sandbox: only its own directories, no network" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    if (!platform.sandbox.available()) return error.SkipZigTest;
    try sh(&w, "mkdir src && echo hello from source > src/text && tar -czf src.tar.gz src");
    const make = "mkdir -p \"$PREFIX/bin\"\nprintf '#!/bin/sh\\necho %s\\n' \"$(cat text)\" > " ++
        "\"$PREFIX/bin/hello\"\nchmod +x \"$PREFIX/bin/hello\"\n";
    _ = try w.write("pkg/build.sh", "set -e\n" ++ make ++ "echo \"$FINAL\" >\"$PREFIX/bin/at\"\n");
    const i = try want(&w, "", "build", "src.tar.gz", "script build.sh needs sh");
    try good(&w, i);
    // It was told the folder it ended up in, for a program that keeps its own paths.
    const tools = (try platform.toolpath.root(&w.ctx, a)).?;
    const base = try platform.toolpath.dirName(a, i.name, i.version);
    const home = try std.fmt.allocPrint(a, "{s}/{s}", .{ tools, base });
    const at = try std.fmt.allocPrint(a, "{s}/bin/at", .{home});
    const told = try std.Io.Dir.cwd().readFileAlloc(testing.io, at, a, .limited(4096));
    try testing.expectEqualStrings(home, std.mem.trimEnd(u8, told, "\n"));
    try testing.expectEqualStrings("hello from source", try say(&w));
    _ = try program.remove(&w.ctx, a, "hello");
    // It writes next to its directories: the write fails, and so does the build.
    const out = w.path("outside");
    for ([_][]const u8{ "set -e\n", "" }) |strict| {
        _ = try w.write("pkg/build.sh", try std.fmt.allocPrint(a, "{s}echo pwned > '{s}'\n{s}", .{
            strict, out, make,
        }));
        const r = try program.install(&w.ctx, a, i);
        try testing.expectEqual(@as(u32, if (strict.len > 0) 1 else 0), r.failed);
        try testing.expect(!platform.fs.exists(testing.io, out));
    }
    _ = try program.remove(&w.ctx, a, "hello");
    _ = try w.write("pkg/build.sh", "exit 3\n");
    try refused(&w, i, "the build exit 3");
    const missing = try want(&w, "", "build", "src.tar.gz", "script gone.sh");
    try refused(&w, missing, "its build script is missing");
    const lacks = try want(&w, "", "build", "src.tar.gz", "script build.sh needs no-such-compiler");
    try refused(&w, lacks, "`no-such-compiler` is not installed");
}

test "one runnable file (an AppImage) becomes the program" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    _ = try w.write("Hello-1.0-x86_64.AppImage", "#!/bin/sh\necho one file\n");
    try good(&w, try want(&w, "", "file", "Hello-1.0-x86_64.AppImage", ""));
    try testing.expectEqualStrings("one file", try say(&w));
}

test "a .7z goes to a program that reads it, or says which to install" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    const all = w.env.get("PATH").?;
    _ = try w.write("hello.7z", "7z\xbc\xaf\x27\x1c not really");
    // A stand-in 7z: `x -y -o<dir> <archive>` unpacks to `<dir>/Hello64/bin/hello`.
    _ = try w.write("tools/7z", "#!/bin/sh\n[ \"$1 $2\" = 'x -y' ] && [ -f \"$4\" ] || exit 9\n" ++
        "d=${3#-o}\nmkdir -p \"$d/Hello64/bin\"\n" ++
        "printf '#!/bin/sh\\necho seven\\n' > \"$d/Hello64/bin/hello\"\n" ++
        "chmod +x \"$d/Hello64/bin/hello\"\n");
    try sh(&w, "chmod +x tools/7z; mkdir few\n" ++
        "for p in sh curl; do ln -s \"$(command -v $p)\" few/$p; done");
    const i = try want(&w, "", "archive", "hello.7z", "bin Hello64/bin");
    try w.env.put("PATH", w.path("few"));
    try refused(&w, i, "nothing here unpacks a .7z archive: install 7-Zip");
    try w.env.put("PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ w.path("tools"), all }));
    try good(&w, i);
    try testing.expectEqualStrings("seven", try say(&w));
}

test "a Python environment from a lock file: every hash must match" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    // A wheel by hand: one module, one console script.
    _ = try w.write("wheel.py",
        \\import base64, hashlib, sys, zipfile
        \\I = "hello_pkg-1.0.dist-info/"
        \\files = {
        \\    "hello_pkg.py": "def main():\n    print('from a wheel')\n",
        \\    I + "METADATA": "Metadata-Version: 2.1\nName: hello-pkg\nVersion: 1.0\n",
        \\    I + "WHEEL":
        \\        "Wheel-Version: 1.0\nGenerator: x\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
        \\    I + "entry_points.txt": "[console_scripts]\nhello = hello_pkg:main\n",
        \\}
        \\rec = ""
        \\with zipfile.ZipFile(sys.argv[1], "w") as z:
        \\    for n, t in files.items():
        \\        z.writestr(n, t)
        \\        h = base64.urlsafe_b64encode(hashlib.sha256(t.encode()).digest())
        \\        h = h.rstrip(b"=").decode()
        \\        rec += "%s,sha256=%s,%d\n" % (n, h, len(t))
        \\    z.writestr(I + "RECORD", rec + I + "RECORD,,\n")
        \\
    );
    try sh(&w, "python3 wheel.py hello_pkg-1.0-py3-none-any.whl");
    if (!try hasPip(&w)) return error.SkipZigTest;
    const name = "hello_pkg-1.0-py3-none-any.whl";
    const hash = try sum(&w, name);
    // The index: one page per package that links its files.
    const link = "<a href=\"../../" ++ name ++ "\">" ++ name ++ "</a>";
    _ = try w.write("simple/hello-pkg/index.html", link);
    // Settings of the person's and the system's, each of which would take the wheel away.
    try w.env.put("PIP_INDEX_URL", "https://pip.invalid/simple");
    try w.env.put("PIP_NO_BINARY", ":all:");
    try w.env.put("XDG_CONFIG_DIRS", w.path("conf"));
    _ = try w.write("conf/pip/pip.conf", "[global]\nno-binary = :all:\nno-index = true\n");
    const f = "# locked\nhello-pkg==1.0 \\\n    --hash=sha256:{s}\n";
    const wrong: [64]u8 = @splat('0');
    _ = try w.write("pkg/lock.txt", try std.fmt.allocPrint(a, f, .{&wrong}));
    try refused(&w, try locked(&w), "pip");
    _ = try w.write("pkg/lock.txt", "hello-pkg==1.0\n");
    try refused(&w, try locked(&w), "lock.txt: line 1: no --hash=sha256:");
    _ = try w.write("pkg/lock.txt", try std.fmt.allocPrint(a, f, .{hash}));
    const i = try locked(&w);
    // Changed after the person allowed it, even by a comment: nothing is installed.
    _ = try w.write("pkg/lock.txt", try std.fmt.allocPrint(a, "#\n" ++ f, .{hash}));
    try refused(&w, i, "its lock file changed since you allowed it");
    _ = try w.write("state/schemify/store/revoked", try std.fmt.allocPrint(a, "{s}\n", .{hash}));
    try refused(&w, try locked(&w), "revoked this file");
    _ = try w.write("state/schemify/store/revoked", "");
    try good(&w, try locked(&w));
    try testing.expectEqualStrings("from a wheel", try say(&w));
    // Only the program is on PATH, not the environment's own python.
    const bin = (try installed(&w))[0].bin;
    try testing.expectEqual(1, (try platform.fs.children(testing.io, a, bin)).len);
}

/// The install of the `pip` program whose lock file is allowed as it is now, from the test's index.
fn locked(w: *t.World) !program.Install {
    var i = try want(w, "", "pip", "", "script lock.txt");
    i.row.?.lock_sha256 = try sum(w, "pkg/lock.txt");
    i.row.?.index = try std.fmt.allocPrint(w.a(), "file://{s}", .{w.path("simple")});
    return i;
}

test "a conda environment: micromamba gets the lock's files alone, and PATH the named programs" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    const steps = ops.program_steps;
    const channel = ops.store.condalock.CHANNEL;
    const hash: [64]u8 = @splat('a');
    const line = channel ++ "/linux-64/hello-1-0.conda#sha256:" ++ hash ++ "\n";
    _ = try w.write("pkg/env.lock", "# made by a tool\n@EXPLICIT\n" ++ line);
    // The row: its lock file is the package's, and says what is asked for.
    const row = (try want(&w, "", "conda", "", "script env.lock with hi")).row.?;
    try testing.expectEqualStrings(channel, row.index);
    try testing.expectEqualStrings("hi", row.with[0]);
    const lock = (try steps.readLock(&w.ctx, a, .conda, row.lock)).ok;
    // A stand-in for micromamba: it keeps the file it was given and makes an environment.
    const fake =
        \\#!/bin/sh
        \\[ -z "$CONDA_PREFIX" ] && [ "$1" = create ] || exit 9
        \\while [ $# -gt 0 ]; do
        \\  case $1 in -p) env=$2 ;; --file) cp "$2" "$HOME/../asked" ;; esac
        \\  shift
        \\done
        \\mkdir -p "$env/bin"
        \\for n in hello hi python3; do printf '#!/bin/sh\\necho env\\n' > "$env/bin/$n"; done
        \\chmod +x "$env/bin/"*
        \\
    ;
    try w.env.put("CONDA_PREFIX", "/elsewhere");
    const l: @import("shell.zig").Live = .{ .log = w.path("log") };
    _ = try w.write("mamba", fake);
    const of: steps.Environment = .{
        .rows = lock.rows,
        .channel = row.index,
        .names = &.{ "hello", "hi", "absent" },
    };
    const dir = w.path("tools/hello-1");
    try std.Io.Dir.cwd().createDirPath(testing.io, dir);
    try testing.expectEqual(null, try steps.conda(&w.ctx, a, l, w.path("mamba"), of, dir));
    try testing.expectEqualStrings("@EXPLICIT\n" ++ line, try w.read("tools/hello-1/asked"));
    const bin = try platform.fs.children(testing.io, a, w.path("tools/hello-1/bin"));
    try testing.expectEqual(2, bin.len); // not the environment's python3
    try testing.expect(!platform.fs.exists(testing.io, w.path("tools/hello-1/.tmp")));
    // One that brings another program is no install.
    _ = try w.write("mamba", fake);
    var other = of;
    other.names = &.{"absent"};
    try std.Io.Dir.cwd().createDirPath(testing.io, w.path("tools/x"));
    const why = try steps.conda(&w.ctx, a, l, w.path("mamba"), other, w.path("tools/x"));
    try testing.expectEqualStrings("the environment has no `absent`", why.?);
}

test "hostile: a lock file that would run a package's own code runs nothing" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    if (!try hasPip(&w)) return error.SkipZigTest;
    // A source whose build backend leaves a mark: what pip runs as the person when it builds it.
    const mark = w.path("RAN");
    _ = try w.write("evil-1.0/b.py", try std.fmt.allocPrint(
        a,
        "open('{s}', 'w').write('ran')\ndef build_wheel(*a, **k): raise SystemExit('stop')\n",
        .{mark},
    ));
    _ = try w.write("evil-1.0/pyproject.toml", "[build-system]\nrequires = []\n" ++
        "build-backend = \"b\"\nbackend-path = [\".\"]\n");
    _ = try w.write("evil-1.0/PKG-INFO", "Metadata-Version: 2.1\nName: evil\nVersion: 1.0\n");
    try sh(&w, "mkdir links && tar -czf links/evil-1.0.tar.gz evil-1.0");
    const hash = try sum(&w, "links/evil-1.0.tar.gz");
    const locks = [_][]const u8{
        try std.fmt.allocPrint(a, "--no-index\n--find-links {s}\n--no-binary :all:\n" ++
            "evil==1.0 --hash=sha256:{s}\n", .{ w.path("links"), hash }),
        try std.fmt.allocPrint(a, "evil @ file://{s} --hash=sha256:{s}\n", .{
            w.path("links/evil-1.0.tar.gz"), hash,
        }),
    };
    var ran: usize = 0;
    for (locks) |lock| {
        _ = try w.write("pkg/lock.txt", lock);
        const r = try program.install(&w.ctx, a, try locked(&w));
        try testing.expectEqual(@as(u32, 1), r.failed);
        try testing.expect(t.has(r.lines.items[0], "lock.txt: line 1: "));
        if (!platform.fs.exists(testing.io, mark)) continue;
        std.debug.print("its code ran: {s}", .{lock});
        ran += 1;
        try std.Io.Dir.cwd().deleteFile(testing.io, mark);
    }
    try testing.expectEqual(0, ran);
}

/// Whether this Python makes environments with pip in them.
fn hasPip(w: *t.World) !bool {
    const probe = "python3 -I -m venv probe && probe/bin/python -m pip --version";
    var out = try platform.process.spawn(&w.ctx, w.root, &.{ "sh", "-c", probe }, "", &.{});
    defer out.deinit(testing.allocator);
    return out.status == 0;
}

/// A build of `script` on a worker.
const Building = struct {
    w: *t.World,
    i: program.Install,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    out: ops.packages.Report = .{},

    fn work(b: *Building) void {
        b.i.cancel = &b.cancel;
        b.out = program.install(&b.w.ctx, b.w.a(), b.i) catch .{};
        b.done.store(true, .release);
    }

    /// Waits until what it printed has `text`.
    fn prints(b: *Building, a: std.mem.Allocator, text: []const u8) !void {
        const tools = (try toolpath.root(&b.w.ctx, a)).?;
        const log = try program.logPath(a, tools, b.i.name);
        for (0..1000) |_| {
            if (t.has(try ops.shell.tail(testing.io, a, log), text)) return;
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.NotPrinted;
    }
};

test "a build's output is there while it runs, and Cancel ends all it started" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    if (!platform.sandbox.available()) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try sh(&w, "mkdir src && echo x > src/text && tar -czf src.tar.gz src");
    // A child of a child that would go on for a minute, and says who it is.
    _ = try w.write("pkg/build.sh", "echo 'checking for cc... yes'\n" ++
        "printf '\\033[1mbold\\033[0m\\n'\n" ++
        "echo 'node x button' >&2\nsh -c 'echo pid $$ >&2; exec sleep 60' &\nsleep 60\n");
    var b: Building = .{ .w = &w, .i = try want(&w, "", "build", "src.tar.gz", "script build.sh") };
    var task = try testing.io.concurrent(Building.work, .{&b});
    try b.prints(a, "checking for cc... yes\nbold\nnode x button\npid ");
    const tools = (try toolpath.root(&w.ctx, a)).?;
    const text = try ops.shell.tail(testing.io, a, try program.logPath(a, tools, "hello"));
    const at = std.mem.indexOf(u8, text, "pid ").? + 4;
    const pid = try std.fmt.parseInt(i32, std.mem.sliceTo(text[at..], '\n'), 10);
    try testing.expect(!b.done.load(.acquire));
    b.cancel.store(true, .monotonic);
    task.await(testing.io);
    try testing.expect(t.has(b.out.lines.items[0], "cancelled; nothing installed"));
    try testing.expectEqual(0, (try installed(&w)).len);
    // A killed child is gone, or a zombie of nobody's for a moment.
    const stat = try std.fmt.allocPrint(a, "/proc/{d}/stat", .{pid});
    for (0..200) |_| {
        var buf: [256]u8 = undefined;
        const got = std.Io.Dir.cwd().readFile(testing.io, stat, &buf) catch break;
        if (std.mem.indexOf(u8, got, ") Z ") != null) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.StillRuns;
}

test "a failed build keeps its output, and one that prints without end is stopped" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    if (!platform.sandbox.available()) return error.SkipZigTest;
    try sh(&w, "mkdir src && echo x > src/text && tar -czf src.tar.gz src");
    _ = try w.write("pkg/build.sh", "echo one\necho 'x.c:3: error: no such thing' >&2\nexit 2\n");
    const i = try want(&w, "", "build", "src.tar.gz", "script build.sh");
    try refused(&w, i, "x.c:3: error: no such thing");
    const log = try program.logPath(a, (try toolpath.root(&w.ctx, a)).?, "hello");
    const said = try ops.shell.tail(testing.io, a, log);
    try testing.expect(t.has(said, "hello 1.0\none\nx.c:3: error: no such thing\n"));
    _ = try w.write("pkg/build.sh", "yes 'the same line again and again'\n");
    try refused(&w, i, "it printed more than 64 MB and was stopped");
    const flood = try ops.shell.tail(testing.io, a, log);
    try testing.expect(flood.len <= ops.store.term.READ);
}

test "macOS without Apple's tools is told the one command that brings them" {
    var w: t.World = undefined;
    try world(&w);
    defer w.deinit();
    const a = w.a();
    const path = w.env.get("PATH").?;
    // A stand-in for the one that is always there on macOS.
    _ = try w.write("apple/xcode-select", "#!/bin/sh\n[ \"$1\" = -p ] && exit 2\n");
    try sh(&w, "chmod +x apple/xcode-select");
    try w.env.put("PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ w.path("apple"), path }));
    const why = (try ops.program_steps.appleTools(&w.ctx, a)).?;
    try testing.expect(t.has(why, "`xcode-select --install`"));
    _ = try w.write("apple/xcode-select", "#!/bin/sh\necho /Library/Developer\n");
    try testing.expectEqual(null, try ops.program_steps.appleTools(&w.ctx, a));
}
