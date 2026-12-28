//! The compiled-source build cache: a job's `sources.Source`s in, their outputs
//! (`<stem>.osdi|.vvp|.va|.v|.sv`) in the shared cache directory out, then copied into each job
//! directory with the files a copied source ``
//! `include``s. Which tool a source needs comes from the simulator's `veriloga`/`verilog` declaration (`sources.sourceTool`).
//!
//! **An output belongs to a text, never to a name.** It stands in `<cache>/<key>/<out>`, where
//! the key is a hash of the source's text with its includes, its file, the tool and the output's
//! name: two impls of one cell, or two cells of one name, are two files, an edit is a new one,
//! and what is there is never stale. A compiler writes beside it and the file moves there once it
//! is whole, so a killed one leaves nothing. A source whose includes cannot all be read is
//! compiled in every run.
//!
//! Compilers (OpenVAF, Icarus) are `platform.child` children polled like simulators: one per
//! missing output serves every job that needs it; a failed output fails every job that needs it.
//! A `copy` source (the simulator reads Verilog-A/Verilog itself) never starts a process: a body
//! is its own output, a file is copied. Each source is read once per run. Run-lifetime text lives
//! in the cache's arena; `deinit` kills every compiler.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const scan = @import("includes.zig");
const tools = @import("tools.zig");
const process = @import("process.zig");
const sources = @import("sources.zig");

const Source = sources.Source;
const Res = platform.Res;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// The Verilog-A compiler's default name, and the one tried when it is not on `PATH`.
const OPENVAF_DEFAULT = "openvaf";
const OPENVAF_RELOADED = "openvaf-r";

/// How far an output is.
const State = union(enum) {
    ready,
    compiling: struct { process: process.Process, what: []const u8 },
    /// Why it cannot be made.
    failed: []const u8,
};

/// One source of this run and its output.
const Entry = struct {
    source: Source,
    state: State,
    /// The output's directory in the cache (empty: the source could not be read).
    dir: []const u8 = "",
    text: Text = .{},
};

/// What a source says: its file (empty: a body), the includes (sorted, relative to the file's
/// directory), the modules it defines, and a hash of all its text.
const Text = struct {
    src: []const u8 = "",
    sum: [32]u8 = @splat(0),
    /// Every include was read, so `sum` is the whole text's.
    whole: bool = true,
    includes: []const []const u8 = &.{},
    modules: []const []const u8 = &.{},
};

/// One run's compile state.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,

    /// An empty cache whose text lives in an arena over `gpa`.
    pub fn init(gpa: Allocator) Cache {
        const c: Cache = .{ .arena = .init(gpa) };
        assert(!c.busy());
        return c;
    }

    /// Kills every compiler and frees the cache's text.
    pub fn deinit(c: *Cache) void {
        c.killAll();
        assert(!c.busy());
        c.arena.deinit();
        c.* = undefined;
    }

    /// Starts the compiler of `s` unless its output is there, compiling or failed this run; a
    /// source that cannot be read, or a compiler that cannot start, fails the output.
    pub fn ensure(c: *Cache, io: Io, cfg: *const tools.Config, s: Source) !void {
        assert(s.out.len > 0);
        if (c.find(s) != null) return;
        const a = c.arena.allocator();
        var e: Entry = .{ .source = try dupeSource(a, s), .state = .ready };
        switch (try c.read(io, cfg, e.source)) {
            .ok => |t| {
                e.text = t;
                e.dir = try std.fs.path.join(a, &.{ cfg.cache, &keyOf(cfg, e.source, t) });
                e.state = try build(io, a, cfg, &e);
            },
            .err => |m| e.state = .{ .failed = m },
        }
        try c.entries.append(a, e);
        assert(c.find(s) != null);
    }

    /// Reaps exited compilers; one that failed, wrote nothing or ran past the timeout fails
    /// its output: ``{the first error and its line, else the last log line, else "no output"}:
    /// {what} failed ({status})``. The reason is first: a window shows the start of a message.
    pub fn reap(c: *Cache, io: Io) !void {
        assert(c.entries.items.len <= c.entries.capacity);
        const a = c.arena.allocator();
        for (c.entries.items) |*e| {
            if (e.state != .compiling) continue;
            const x = &e.state.compiling;
            const o = (try process.reap(&x.process, io, a, "compiler")) orelse continue;
            const what = x.what;
            const cached = try std.fs.path.join(a, &.{ e.dir, e.source.out });
            const part = try std.fmt.allocPrint(a, "{s}.part", .{cached});
            const why = switch (o) {
                .err => |m| try std.fmt.allocPrint(a, "{s} failed ({s})", .{ what, m }),
                .status => |st| blk: {
                    if (st.success()) if (Io.Dir.cwd().rename(part, .cwd(), cached, io)) {
                        e.state = .ready;
                        continue;
                    } else |_| {};
                    const log = try std.fmt.allocPrint(a, "{s}.log", .{cached});
                    const said = try process.reason(io, a, .compiler, &.{log});
                    const shown = if (said.len == 0) "no output" else said;
                    break :blk try std.fmt.allocPrint(a, "{s}: {s} failed ({f})", .{
                        shown, what, st,
                    });
                },
            };
            e.state = .{ .failed = why };
        }
    }

    /// The message of the first of `srcs` whose output failed, if any.
    pub fn failure(c: *const Cache, srcs: []const Source) ?[]const u8 {
        for (srcs) |s| if (c.find(s)) |e| if (e.state == .failed) {
            assert(e.state.failed.len > 0);
            return e.state.failed;
        };
        return null;
    }

    /// Whether any of `srcs` is still compiling.
    pub fn compilingAny(c: *const Cache, srcs: []const Source) bool {
        for (srcs) |s| if (c.find(s)) |e| if (e.state == .compiling) return true;
        return false;
    }

    /// Whether any compiler runs.
    pub fn busy(c: *const Cache) bool {
        for (c.entries.items) |e| if (e.state == .compiling) return true;
        return false;
    }

    /// Kills every compiler; their outputs are to be made again.
    pub fn killAll(c: *Cache) void {
        var i: usize = 0;
        // Bounded by the entries: each pass keeps or removes one.
        while (i < c.entries.items.len) {
            const e = &c.entries.items[i];
            if (e.state == .compiling) {
                e.state.compiling.process.deinit();
                _ = c.entries.orderedRemove(i);
            } else i += 1;
        }
        assert(!c.busy());
    }

    /// Copies the outputs of `srcs` (and a copied source's includes, at their paths
    /// relative to it) into job directory `dir`; the failure text, else null. A job that goes to
    /// a host (`away`) takes the Verilog-A its models were compiled from too, `<stem>.va` with its
    /// includes: the host may be another kind of machine (`remote.script`).
    pub fn place(
        c: *const Cache,
        io: Io,
        a: Allocator,
        srcs: []const Source,
        dir: []const u8,
        away: bool,
    ) !?[]const u8 {
        assert(c.failure(srcs) == null);
        assert(!c.compilingAny(srcs));
        if (try c.clash(a, srcs)) |why| return why;
        const cwd = Io.Dir.cwd();
        const Placed = struct { rel: []const u8, from: []const u8 };
        var placed: std.ArrayList(Placed) = .empty;
        for (srcs) |s| {
            const e = c.find(s).?; // admitted with its sources
            const from = try std.fs.path.join(a, &.{ e.dir, s.out });
            const to = try std.fs.path.join(a, &.{ dir, s.out });
            cwd.copyFile(from, cwd, to, io, .{}) catch |x|
                return try std.fmt.allocPrint(a, "copy {s}: {s}", .{ s.out, platform.osText(x) });
            const sent = away and s.tool == .openvaf;
            if (s.tool != .copy and !sent) continue; // the compiler read them
            if (sent) {
                const name = try std.fmt.allocPrint(a, "{s}.va", .{std.fs.path.stem(s.out)});
                const va = try std.fs.path.join(a, &.{ dir, name });
                const put = switch (s.origin) {
                    .body => |text| cwd.writeFile(io, .{ .sub_path = va, .data = text }),
                    .file => cwd.copyFile(e.text.src, cwd, va, io, .{}),
                };
                put catch |x| return try platform.fail(a, try path2(a, "copy", name), x);
            }
            next: for (e.text.includes) |rel| {
                const f = try std.fs.path.join(a, &.{ dirOf(e.text.src), rel });
                for (placed.items) |p| if (std.mem.eql(u8, p.rel, rel)) {
                    if (std.mem.eql(u8, p.from, f)) continue :next;
                    return try std.fmt.allocPrint(
                        a,
                        "`include \"{s}\" names two files: {s} and {s}",
                        .{ rel, p.from, f },
                    );
                };
                const dst = try std.fs.path.join(a, &.{ dir, rel });
                const parent = std.fs.path.dirname(dst).?;
                cwd.createDirPath(io, parent) catch |x|
                    return try platform.fail(a, try path2(a, "create", parent), x);
                cwd.copyFile(f, cwd, dst, io, .{}) catch |x|
                    return try platform.fail(a, try path2(a, "copy", f), x);
                try placed.append(a, .{ .rel = rel, .from = f });
            }
        }
        assert(placed.items.len <= scan.MAX * srcs.len);
        return null;
    }

    /// Why one simulator cannot take all of `srcs`: two different texts under one file name, or
    /// one Verilog-A file defining the module another is loaded for. The simulator keeps the one
    /// it read first and says nothing. Case is ignored: SPICE ignores it.
    fn clash(c: *const Cache, a: Allocator, srcs: []const Source) !?[]const u8 {
        for (srcs, 0..) |s, i| for (srcs[i + 1 ..]) |o| {
            const x = c.find(s).?;
            const y = c.find(o).?;
            if (std.mem.eql(u8, &x.text.sum, &y.text.sum)) continue;
            const one_file = std.ascii.eqlIgnoreCase(s.out, o.out);
            const name = std.fs.path.stem(s.out);
            const other = std.fs.path.stem(o.out);
            const taken = if (one_file or defines(&y.text, s, name))
                name
            else if (defines(&x.text, o, other)) other else continue;
            return try std.fmt.allocPrint(a, "this netlist needs two different models that are " ++
                "both called `{s}` ({s}, {s}), and a simulator keeps one of a name: give one of " ++
                "them a cell or file name of its own", .{ taken, s.of, o.of });
        };
        return null;
    }

    fn find(c: *const Cache, s: Source) ?*Entry {
        // ponytail: O(sources) a lookup, over a run's distinct ones (a handful). A hash if a run
        // ever compiles hundreds of models.
        for (c.entries.items) |*e| if (e.source.eql(s)) return e;
        return null;
    }

    /// Reads source `s` and what it includes: its `Text`, or why it cannot be built.
    fn read(c: *Cache, io: Io, cfg: *const tools.Config, s: Source) !Res(Text) {
        assert(s.out.len > 0);
        const a = c.arena.allocator();
        var h = Sha256.init(.{});
        var t: Text = .{};
        var modules: std.ArrayList([]const u8) = .empty;
        switch (s.origin) {
            .body => |b| {
                h.update(b);
                try moduleNames(a, b, &modules);
            },
            .file => |f| {
                t.src = switch (try sourceFile(a, cfg, f.lib, f.path)) {
                    .ok => |p| p,
                    .err => |m| return .{ .err = m },
                };
                switch (try scan.includes(io, a, t.src)) {
                    .ok => |files| t.includes = files,
                    // A compiler has rules of its own, and says itself what it cannot find.
                    .err => |m| if (s.tool == .copy) return .{ .err = m } else {
                        t.whole = false;
                    },
                }
                if (try c.readFile(io, &t, &h, &modules)) |m| return .{ .err = m };
                if (!t.whole) h.update(t.src); // another file may differ where it was not read
            },
        }
        t.sum = h.finalResult();
        t.modules = modules.items;
        assert(t.whole or t.src.len > 0);
        return .{ .ok = t };
    }

    // tidy: allow-fn(allocation-in-loop) a source and its includes, once a run, freed at once
    /// Adds the text of `t`'s file and includes to `h` and their modules to `out`; why not, else
    /// null.
    fn readFile(
        c: *Cache,
        io: Io,
        t: *const Text,
        h: *Sha256,
        out: *std.ArrayList([]const u8),
    ) !?[]const u8 {
        assert(t.src.len > 0);
        assert(t.includes.len <= scan.MAX);
        const a = c.arena.allocator();
        var scratch: std.heap.ArenaAllocator = .init(c.arena.child_allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();
        for (0..t.includes.len + 1) |i| {
            const rel = if (i == 0) "" else t.includes[i - 1];
            const p = if (i == 0) t.src else try std.fs.path.join(sa, &.{ dirOf(t.src), rel });
            const most = scan.SOURCE_MAX;
            const text = Io.Dir.cwd().readFileAlloc(io, p, sa, most) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    const what = try std.fmt.allocPrint(a, "source {s}", .{p});
                    return try platform.fail(a, what, e);
                },
            };
            for ([_][]const u8{ rel, "\x00", text, "\x00" }) |x| h.update(x);
            try moduleNames(a, text, out);
        }
        return null;
    }
};

/// Whether the Verilog-A text `t` defines module `name`, which source `s` is loaded for. Icarus'
/// outputs run in a process of their own.
fn defines(t: *const Text, s: Source, name: []const u8) bool {
    const va = std.mem.endsWith(u8, s.out, ".osdi") or std.mem.endsWith(u8, s.out, ".va");
    if (!va) return false;
    for (t.modules) |m| if (std.ascii.eqlIgnoreCase(m, name)) return true;
    return false;
}

fn dupeSource(a: Allocator, s: Source) Allocator.Error!Source {
    return .{
        .tool = s.tool,
        .origin = switch (s.origin) {
            .body => |b| .{ .body = try a.dupe(u8, b) },
            .file => |f| .{ .file = .{ .lib = f.lib, .path = try a.dupe(u8, f.path) } },
        },
        .out = try a.dupe(u8, s.out),
        .of = try a.dupe(u8, s.of),
    };
}

fn dirOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse "";
}

/// The cache directory of `s`'s output: 16 hex digits over its text and file, the program that
/// makes it and the output's name.
fn keyOf(cfg: *const tools.Config, s: Source, t: Text) [16]u8 {
    var h = Sha256.init(.{});
    h.update(&t.sum);
    h.update(t.src);
    h.update("\x00");
    h.update(switch (s.tool) {
        .copy => "",
        .openvaf => cfg.openvaf,
        .iverilog => cfg.iverilog,
    });
    h.update("\x00");
    h.update(s.out);
    return std.fmt.bytesToHex(h.finalResult()[0..8].*, .lower);
}

/// Makes `e`'s output in its directory: nothing when it is there, a copy, or a compiler started
/// with its output in `<out>.log`. A body is first written as `<stem>.va|.v`.
fn build(io: Io, a: Allocator, cfg: *const tools.Config, e: *const Entry) !State {
    assert(cfg.cache.len > 0);
    assert(e.dir.len > cfg.cache.len);
    const cwd = Io.Dir.cwd();
    const s = e.source;
    const cached = try std.fs.path.join(a, &.{ e.dir, s.out });
    if (e.text.whole and scan.isFile(io, cached)) return .ready;
    cwd.createDirPath(io, e.dir) catch |x| return .{ .failed = try cacheErr(a, cfg, x) };
    const part = try std.fmt.allocPrint(a, "{s}.part", .{cached});
    const src = switch (s.origin) {
        .file => e.text.src,
        .body => |text| blk: {
            const name = switch (s.tool) {
                .openvaf => try std.fmt.allocPrint(a, "{s}.va", .{std.fs.path.stem(s.out)}),
                .iverilog => try std.fmt.allocPrint(a, "{s}.v", .{std.fs.path.stem(s.out)}),
                .copy => std.fs.path.basename(part),
            };
            const p = try std.fs.path.join(a, &.{ e.dir, name });
            cwd.writeFile(io, .{ .sub_path = p, .data = text }) catch |x|
                return .{ .failed = try cacheErr(a, cfg, x) };
            break :blk p;
        },
    };
    // VerA in OpenVAF's place makes several things: its last word says which. Any other compiler
    // of the person's is started as OpenVAF is.
    const vera = std.mem.startsWith(u8, std.fs.path.basename(cfg.openvaf), "vera");
    var words: [5][]const u8, const n: usize, const what = switch (s.tool) {
        .openvaf => .{
            .{ cfg.openvaf, src, "-o", part, "--emit-osdi" },
            if (vera) 5 else 4,
            "Verilog-A → OSDI",
        },
        .iverilog => .{ .{ cfg.iverilog, "-o", part, src, "" }, 4, "Verilog → VVP" },
        .copy => {
            const made = if (s.origin == .body) {} else cwd.copyFile(src, cwd, part, io, .{});
            made catch |x| return .{ .failed = try platform.fail(
                a,
                try std.fmt.allocPrint(a, "copy {s} to {s}", .{ src, cached }),
                x,
            ) };
            cwd.rename(part, .cwd(), cached, io) catch |x|
                return .{ .failed = try cacheErr(a, cfg, x) };
            return .ready;
        },
    };
    const log_path = try std.fmt.allocPrint(a, "{s}.log", .{cached});
    const argv = words[0..n];
    const p = startLogged(io, cfg, argv, log_path) catch |x| {
        const msg = try process.spawnError(a, argv[0], "compiler", "the user config", x);
        return .{ .failed = try std.fmt.allocPrint(
            a,
            "{s}; needed to compile {s} ({s})",
            .{ msg, src, what },
        ) };
    };
    assert(p.pid > 0);
    return .{ .compiling = .{
        .process = p,
        .what = try std.fmt.allocPrint(a, "`{s}` on {s}", .{ argv[0], src }),
    } };
}

// tidy: allow-fn(allocation-in-loop) the few modules of one file, in the run's arena
/// Appends the names of the modules `text` defines, in `a`: the word after each `module` or
/// `macromodule` outside comments and strings.
fn moduleNames(a: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    const pairs = [_][2][]const u8{ .{ "//", "\n" }, .{ "/*", "*/" }, .{ "\"", "\"" } };
    var named = false;
    var i: usize = 0;
    scan: while (i < text.len) {
        const rest = text[i..];
        for (pairs) |p| if (std.mem.startsWith(u8, rest, p[0])) {
            const end = std.mem.indexOfPos(u8, rest, p[0].len, p[1]);
            i += if (end) |k| k + p[1].len else rest.len;
            continue :scan;
        };
        var n: usize = 0;
        while (n < rest.len and isWord(rest[n])) n += 1;
        if (n > 0) {
            const w = rest[0..n];
            if (named) try out.append(a, try a.dupe(u8, w));
            named = std.mem.eql(u8, w, "module") or std.mem.eql(u8, w, "macromodule");
        }
        i += @max(n, 1);
    }
    assert(i == text.len); // every pass goes on
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// Starts `argv` with its output in a fresh `log_path`. OpenVAF-Reloaded installs as
/// `openvaf-r` (nixpkgs, the SPRack flake): when the default `openvaf` is not on `PATH`, that
/// name is tried, so every caller (editor, CLI, agent) finds it here. On failure `argv[0]`
/// is the name the user asked for.
fn startLogged(
    io: Io,
    cfg: *const tools.Config,
    argv: [][]const u8,
    log_path: []const u8,
) !process.Process {
    assert(cfg.timeout_ms > 0);
    const first = argv[0];
    const names: []const []const u8 = if (std.mem.eql(u8, first, OPENVAF_DEFAULT))
        &.{ OPENVAF_DEFAULT, OPENVAF_RELOADED }
    else
        &.{first};
    var err: anyerror = error.FileNotFound;
    for (names) |name| {
        argv[0] = name;
        const log = try Io.Dir.cwd().createFile(io, log_path, .{});
        const spec: platform.child.Child.Spec = .{
            .argv = argv,
            .cwd = ".",
            .env = cfg.env,
            .out = log,
            .timeout_ms = cfg.timeout_ms,
        };
        if (process.Process.start(io, spec)) |p| return p else |e| err = e;
        if (err != error.FileNotFound) break;
    }
    argv[0] = first;
    return err;
}

/// `"{verb} {path}"` in `a`.
fn path2(a: Allocator, verb: []const u8, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s} {s}", .{ verb, path });
}

fn cacheErr(a: Allocator, cfg: *const tools.Config, e: anyerror) Allocator.Error![]const u8 {
    return platform.fail(a, try std.fmt.allocPrint(a, "cache {s}", .{cfg.cache}), e);
}

/// `path` under library row `lib`'s directory (an absolute `path` stands alone).
fn sourceFile(
    a: Allocator,
    cfg: *const tools.Config,
    lib: u8,
    path: []const u8,
) Allocator.Error!Res([]const u8) {
    assert(path.len > 0);
    if (lib >= cfg.lib_dirs.len) return .{
        .err = try std.fmt.allocPrint(a, "no directory for library row {d}", .{lib}),
    };
    if (std.fs.path.isAbsolute(path)) return .{ .ok = path };
    return .{ .ok = try std.fs.path.join(a, &.{ cfg.lib_dirs[lib], path }) };
}

test "a file's module names, outside comments and strings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    try moduleNames(arena.allocator(), "// module no\n/* module nor */ module amp(a, b);\n" ++
        "$strobe(\"module x\"); endmodule\nmacromodule\n  b_2;endmodule /* module", &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("amp", out.items[0]);
    try std.testing.expectEqualStrings("b_2", out.items[1]);
}
