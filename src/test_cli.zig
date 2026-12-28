//! The headless verbs against the binary (`zig build test-cli`): each case of
//! `tests/fixtures/cli/verbs/cases` builds a scratch directory, runs `schemify` there and records
//! every exit code, stdout, stderr and file it names; the record must equal the case's golden,
//! which the `schemify` (dev-cli) wrote (PROVENANCE there).
//!
//! Usage: `test_cli <schemify> <fixtures-dir> <version> [--bin <exe>] [--version <v>]
//! [--bless] [--only <case>]`. `--bin` and `--version` (later wins) swap in another binary,
//! `--bless` rewrites the goldens. Paths print as `$DIR` (the scratch directory) and `$FIX`
//! (the fixtures); the version line as `schemify $VERSION`.
//!
//! Directives (one per line; words split on spaces, `"…"` with `\n \" \\` escapes; `$DIR`
//! and `$FIX` expand): `case <name>`, `copy <fixture> <dest>`, `write <dest> <text>`,
//! `append <dest> <text>`, `replace <dest> <from> <to>`, `mkdir <dest>`, `cd <dest>`,
//! `env <NAME> <value>`, `stdin <text>` (the next run's), `run <args…>`, `code <args…>` (the
//! code only), `show <file>`, `exists <file>`, `sock <socket> <request>`
//! (`rpc --listen` and one reply line), `exec <file>` (chmod 755), `rm <file>`. `show` takes
//! one `*` directory component, or a trailing `/*` (the least name). `$PATH` expands to the
//! harness's `PATH`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const signed = @import("entity/signed/signed.zig");

/// Words one directive holds at most.
const WORDS_MAX = 64;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len < 4) return error.Usage;
    var h: Harness = .{
        .io = io,
        .a = a,
        .bin = argv[1],
        .fix = argv[2],
        .version = argv[3],
        .base_env = init.environ_map,
    };
    var only: ?[]const u8 = null;
    var i: usize = 4;
    // Bounded by argv.
    while (i < argv.len) : (i += 1) {
        const w = argv[i];
        if (eq(w, "--bless")) h.bless = true else if (i + 1 < argv.len) {
            i += 1;
            if (eq(w, "--bin")) h.bin = argv[i];
            if (eq(w, "--version")) h.version = argv[i];
            if (eq(w, "--only")) only = argv[i];
        }
    }
    h.bin = try std.Io.Dir.cwd().realPathFileAlloc(io, h.bin, a);
    h.fix = try std.Io.Dir.cwd().realPathFileAlloc(io, h.fix, a);
    const cases_path = try std.fs.path.join(a, &.{ h.fix, "cli/verbs/cases" });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, cases_path, a, .limited(1 << 20));
    const failed = try h.all(text, only);
    std.debug.print("test-cli: {d} case(s), {d} failed\n", .{ h.cases, failed });
    return if (failed == 0) 0 else 1;
}

const Harness = struct {
    io: Io,
    a: Allocator,
    bin: []const u8,
    fix: []const u8,
    version: []const u8,
    base_env: *const std.process.Environ.Map,
    bless: bool = false,
    cases: u32 = 0,
    // One case's state.
    dir: []const u8 = "",
    cwd: []const u8 = "",
    env: std.process.Environ.Map = undefined,
    stdin: []const u8 = "",
    record: std.ArrayList(u8) = .empty,
    name: []const u8 = "",

    /// Runs every case (or `only`); the number that differ from their goldens.
    fn all(h: *Harness, text: []const u8, only: ?[]const u8) !u32 {
        var failed: u32 = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var on = false;
        // Bounded by the cases file.
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words: [WORDS_MAX][]const u8 = undefined;
            const n = try h.split(line, &words);
            if (eq(words[0], "case")) {
                if (on and !try h.finish()) failed += 1;
                on = only == null or eq(only.?, words[1]);
                if (on) try h.begin(words[1]);
                continue;
            }
            if (on) try h.step(words[0..n]);
        }
        if (on and !try h.finish()) failed += 1;
        return failed;
    }

    fn begin(h: *Harness, name: []const u8) !void {
        h.cases += 1;
        h.name = name;
        const tmp = h.base_env.get("TMPDIR") orelse "/tmp";
        h.dir = try std.fmt.allocPrint(h.a, "{s}/schemify-cli-{s}-{d}", .{
            tmp, name, std.os.linux.getpid(),
        });
        std.Io.Dir.cwd().deleteTree(h.io, h.dir) catch {};
        try std.Io.Dir.cwd().createDirPath(h.io, h.dir);
        h.cwd = h.dir;
        h.env = try h.base_env.clone(h.a);
        // No verb opens a window: a case that would must fail, not show one.
        for ([_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY" }) |k| _ = h.env.swapRemove(k);
        _ = h.env.swapRemove("SCHEMIFY_APPNAME");
        const xdg = [_][2][]const u8{
            .{ "XDG_CONFIG_HOME", ".xdg/config" },
            .{ "XDG_DATA_HOME", ".xdg/data" },
            .{ "XDG_STATE_HOME", ".xdg/state" },
        };
        for (xdg) |kv| try h.env.put(kv[0], try std.fs.path.join(h.a, &.{ h.dir, kv[1] }));
        h.stdin = "";
        h.record = .empty;
    }

    /// Compares (or blesses) the record; true when it equals the golden.
    fn finish(h: *Harness) !bool {
        const golden = try std.fmt.allocPrint(h.a, "{s}/cli/verbs/{s}.golden", .{ h.fix, h.name });
        const got = try h.normal(h.record.items);
        std.Io.Dir.cwd().deleteTree(h.io, h.dir) catch {};
        if (h.bless) {
            try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = golden, .data = got });
            return true;
        }
        const want = std.Io.Dir.cwd().readFileAlloc(h.io, golden, h.a, .limited(16 << 20)) catch {
            std.debug.print("{s}: no golden (bless it)\n", .{h.name});
            return false;
        };
        if (std.mem.eql(u8, want, got)) return true;
        const at = std.mem.indexOfDiff(u8, want, got).?;
        const head = want[0..@min(at, want.len)];
        const from = if (std.mem.lastIndexOfScalar(u8, head, '\n')) |x| x + 1 else 0;
        std.debug.print("{s}: differs at byte {d}\n--- want\n{s}\n--- got\n{s}\n", .{
            h.name, at, want[from..@min(want.len, at + 300)], got[from..@min(got.len, at + 300)],
        });
        return false;
    }

    fn step(h: *Harness, w: []const []const u8) !void {
        const op = w[0];
        if (eq(op, "copy")) return h.copy(try h.fixPath(w[1]), try h.inDir(w[2]));
        if (eq(op, "write")) return h.writeFile(try h.inDir(w[1]), w[2]);
        if (eq(op, "append")) return h.writeFile(try h.inDir(w[1]), try std.mem.concat(h.a, u8, &.{
            try h.read(try h.inDir(w[1])), w[2],
        }));
        if (eq(op, "replace")) {
            const p = try h.inDir(w[1]);
            const old = try h.read(p);
            const at = std.mem.indexOf(u8, old, w[2]) orelse return error.NoMatch;
            const parts = [_][]const u8{ old[0..at], w[3], old[at + w[2].len ..] };
            return h.writeFile(p, try std.mem.concat(h.a, u8, &parts));
        }
        if (eq(op, "rm")) return std.Io.Dir.cwd().deleteFile(h.io, try h.inDir(w[1]));
        if (eq(op, "mkdir")) return std.Io.Dir.cwd().createDirPath(h.io, try h.inDir(w[1]));
        if (eq(op, "cd")) {
            h.cwd = try h.inDir(w[1]);
            return;
        }
        if (eq(op, "env")) return h.env.put(w[1], w[2]);
        if (eq(op, "stdin")) {
            h.stdin = w[1];
            return;
        }
        if (eq(op, "run") or eq(op, "code")) return h.runOne(w[1..], eq(op, "run"));
        if (eq(op, "show")) {
            const p = try h.glob(try h.inDir(w[1]));
            const body = h.read(p) catch "(missing)\n";
            try h.record.print(h.a, "== {s}\n", .{w[1]});
            return h.block(body);
        }
        if (eq(op, "exists")) {
            const p = try h.inDir(w[1]);
            const yes = if (std.Io.Dir.cwd().statFile(h.io, p, .{})) |_| true else |_| false;
            return h.record.print(h.a, "exists {s} {}\n", .{ w[1], yes });
        }
        if (eq(op, "sock")) return h.sock(try h.inDir(w[1]), w[2]);
        if (eq(op, "exec")) {
            const mode: std.Io.File.Permissions = .fromMode(0o755);
            return std.Io.Dir.cwd().setFilePermissions(h.io, try h.inDir(w[1]), mode, .{});
        }
        return error.UnknownDirective;
    }

    /// Runs the binary with `args` in the case's cwd; records the code (and the streams).
    fn runOne(h: *Harness, args: []const []const u8, streams: bool) !void {
        const in_path = try std.fs.path.join(h.a, &.{ h.dir, ".stdin" });
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = in_path, .data = h.stdin });
        h.stdin = "";
        const out_path = try std.fs.path.join(h.a, &.{ h.dir, ".stdout" });
        const err_path = try std.fs.path.join(h.a, &.{ h.dir, ".stderr" });
        const cwd = std.Io.Dir.cwd();
        const fin = try cwd.openFile(h.io, in_path, .{});
        defer fin.close(h.io);
        const fout = try cwd.createFile(h.io, out_path, .{});
        defer fout.close(h.io);
        const ferr = try cwd.createFile(h.io, err_path, .{});
        defer ferr.close(h.io);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(h.a, h.bin);
        try argv.appendSlice(h.a, args);
        var child = try std.process.spawn(h.io, .{
            .argv = argv.items,
            .cwd = .{ .path = h.cwd },
            .environ_map = &h.env,
            .stdin = .{ .file = fin },
            .stdout = .{ .file = fout },
            .stderr = .{ .file = ferr },
        });
        const term = try child.wait(h.io);
        const code: i32 = if (term == .exited) term.exited else -1;
        try h.record.appendSlice(h.a, "$");
        for (args) |x| try h.record.print(h.a, " {s}", .{x});
        try h.record.print(h.a, "\ncode {d}\n", .{code});
        if (!streams) return;
        try h.record.appendSlice(h.a, "-- stdout\n");
        try h.block(try h.read(out_path));
        try h.record.appendSlice(h.a, "-- stderr\n");
        try h.block(try h.read(err_path));
    }

    /// `rpc --listen <socket>` in the background, one request, its reply line.
    fn sock(h: *Harness, path: []const u8, request: []const u8) !void {
        const err_path = try std.fs.path.join(h.a, &.{ h.dir, ".sockerr" });
        const ferr = try std.Io.Dir.cwd().createFile(h.io, err_path, .{});
        defer ferr.close(h.io);
        var child = try std.process.spawn(h.io, .{
            .argv = &.{ h.bin, "--clean", "rpc", "--listen", path },
            .cwd = .{ .path = h.cwd },
            .environ_map = &h.env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .{ .file = ferr },
        });
        defer child.kill(h.io);
        const ua = try std.Io.net.UnixAddress.init(path);
        var tries: u32 = 0;
        // Bounded: 500 tries of 10 ms.
        const stream = while (tries < 500) : (tries += 1) {
            if (ua.connect(h.io)) |s| break s else |_| {
                try h.io.sleep(.fromMilliseconds(10), .awake);
            }
        } else return error.NoListener;
        defer stream.close(h.io);
        var wb: [4096]u8 = undefined;
        var rb: [4096]u8 = undefined;
        var w = stream.writer(h.io, &wb);
        try w.interface.print("{s}\n", .{request});
        try w.interface.flush();
        var r = stream.reader(h.io, &rb);
        const line = try r.interface.takeDelimiterInclusive('\n');
        try h.record.print(h.a, "sock {s}\n", .{request});
        try h.block(try h.a.dupe(u8, line));
    }

    /// `text` with a trailing newline, or a marker when it has none.
    fn block(h: *Harness, text: []const u8) !void {
        try h.record.appendSlice(h.a, text);
        if (text.len > 0 and text[text.len - 1] != '\n') {
            try h.record.appendSlice(h.a, "\n\\ no newline\n");
        }
    }

    /// `$DIR`, `$FIX` and the version line put back; Rust's ` (os error N)` suffix dropped.
    fn normal(h: *Harness, text: []const u8) ![]const u8 {
        var t = try std.mem.replaceOwned(u8, h.a, text, h.dir, "$DIR");
        t = try std.mem.replaceOwned(u8, h.a, t, h.fix, "$FIX");
        const v = try std.fmt.allocPrint(h.a, "schemify {s}\n", .{h.version});
        t = try std.mem.replaceOwned(u8, h.a, t, v, "schemify $VERSION\n");
        var out: std.ArrayList(u8) = .empty;
        var rest = t;
        // Bounded by the text: each pass consumes up to one suffix.
        while (std.mem.indexOf(u8, rest, " (os error ")) |i| {
            const close = std.mem.indexOfScalarPos(u8, rest, i, ')') orelse break;
            try out.appendSlice(h.a, rest[0..i]);
            rest = rest[close + 1 ..];
        }
        try out.appendSlice(h.a, rest);
        return hashes(h.a, out.items);
    }

    /// `p` with its one `*` component replaced by the first entry of that directory
    /// (the run directory, named by the design hash).
    fn glob(h: *Harness, p: []const u8) ![]const u8 {
        const star = std.mem.indexOf(u8, p, "/*/") orelse
            if (std.mem.endsWith(u8, p, "/*")) p.len - 2 else return p;
        var d = std.Io.Dir.cwd().openDir(h.io, p[0..star], .{ .iterate = true }) catch return p;
        defer d.close(h.io);
        var it = d.iterate();
        var first: ?[]const u8 = null;
        // Bounded by the directory: the least name, so the pick does not depend on the OS.
        while (try it.next(h.io)) |x| {
            if (first == null or std.mem.order(u8, x.name, first.?) == .lt) {
                first = try h.a.dupe(u8, x.name);
            }
        }
        const name = first orelse return p;
        if (star + 2 == p.len) return std.mem.concat(h.a, u8, &.{ p[0 .. star + 1], name });
        return std.mem.concat(h.a, u8, &.{ p[0 .. star + 1], name, p[star + 2 ..] });
    }

    fn inDir(h: *Harness, rel: []const u8) ![]const u8 {
        if (rel.len > 0 and rel[0] == '/') return rel;
        return std.fs.path.join(h.a, &.{ h.dir, rel });
    }

    fn fixPath(h: *Harness, rel: []const u8) ![]const u8 {
        return std.fs.path.join(h.a, &.{ h.fix, rel });
    }

    fn read(h: *Harness, p: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(h.io, p, h.a, .limited(16 << 20));
    }

    fn writeFile(h: *Harness, p: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(p)) |d| try std.Io.Dir.cwd().createDirPath(h.io, d);
        try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = p, .data = data });
    }

    /// Copies a file or a directory tree (`cp -r`).
    fn copy(h: *Harness, from: []const u8, to: []const u8) !void {
        const st = try std.Io.Dir.cwd().statFile(h.io, from, .{});
        if (st.kind != .directory) return h.writeFile(to, try h.read(from));
        var d = try std.Io.Dir.cwd().openDir(h.io, from, .{ .iterate = true });
        defer d.close(h.io);
        var it = d.iterate();
        // Bounded by the fixture tree (a few levels).
        while (try it.next(h.io)) |e| {
            const f = try std.fs.path.join(h.a, &.{ from, e.name });
            const t = try std.fs.path.join(h.a, &.{ to, e.name });
            try h.copy(f, t);
        }
        try std.Io.Dir.cwd().createDirPath(h.io, to);
    }

    /// Splits one directive into words, expanding `$DIR` and `$FIX`.
    fn split(h: *Harness, line: []const u8, out: *[WORDS_MAX][]const u8) !usize {
        var n: usize = 0;
        var i: usize = 0;
        // Bounded by the line.
        while (i < line.len) {
            if (line[i] == ' ') {
                i += 1;
                continue;
            }
            var word: std.ArrayList(u8) = .empty;
            if (line[i] == '"') {
                i += 1;
                while (i < line.len and line[i] != '"') : (i += 1) {
                    if (line[i] == '\\' and i + 1 < line.len) {
                        i += 1;
                        try word.append(h.a, switch (line[i]) {
                            'n' => '\n',
                            't' => '\t',
                            else => line[i],
                        });
                    } else try word.append(h.a, line[i]);
                }
                i += 1;
            } else while (i < line.len and line[i] != ' ') : (i += 1) try word.append(h.a, line[i]);
            var t = try std.mem.replaceOwned(u8, h.a, word.items, "$DIR", h.dir);
            t = try std.mem.replaceOwned(u8, h.a, t, "$FIX", h.fix);
            t = try std.mem.replaceOwned(u8, h.a, t, "$PATH", h.base_env.get("PATH") orelse "");
            if (n == WORDS_MAX) return error.TooManyWords;
            out[n] = t;
            n += 1;
        }
        assert(n > 0);
        return n;
    }
};

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

/// The design hash (`design <64 hex>`) and run directories (`runs/<16 hex>`) as `$HASH`
/// and `runs/$RUN`: the hash covers the process environment, which differs per run.
fn hashes(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    // Bounded by the text: each pass consumes at least one byte.
    while (i < text.len) {
        const rest = text[i..];
        if (std.mem.startsWith(u8, rest, "design ") and hexRun(rest[7..]) >= 64) {
            try out.appendSlice(a, "design $HASH");
            i += 7 + 64;
        } else if (std.mem.startsWith(u8, rest, "at 0x") and hexRun(rest[5..]) > 0) {
            try out.appendSlice(a, "at $ADDR");
            i += 5 + hexRun(rest[5..]);
        } else if (std.mem.startsWith(u8, rest, "runs/") and hexRun(rest[5..]) == 16) {
            try out.appendSlice(a, "runs/$RUN");
            i += 5 + 16;
        } else {
            try out.append(a, text[i]);
            i += 1;
        }
    }
    return out.items;
}

fn hexRun(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and std.ascii.isHex(s[n]) and !std.ascii.isUpper(s[n])) n += 1;
    return n;
}
