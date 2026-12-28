//! Installing and removing a program: one an index entry lists (`kind tool` with a `source` or
//! `build` lines) or one a package's `programs.records` offers (`store.programs`). A `source` is
//! built on this computer for its CPU (the default); the ready-made `build` is what installs when
//! that cannot run or fails. The file downloads with curl to a temp file, its sha256 is checked
//! before anything else (against the pin, and against what the index revoked), `program_steps.zig`
//! unpacks, builds or places it in a temp directory, `STATE` is written last, and one rename makes
//! it `<data>/tools/<name>-<version>/`. Older versions of the same program go after that. The
//! folder its programs are in then reaches `PATH` through `platform.toolpath.apply`.
//!
//! Memory: texts in the caller's arena. Failure: a report line `<name>: error: <why>`; only
//! `error.OutOfMemory` is a Zig error. Nothing here runs the program.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const packages = @import("../packages/packages.zig");
const store = @import("../../entity/store/store.zig");
const ops = @import("store_ops.zig");
const steps = @import("program_steps.zig");
const shell = @import("shell.zig");

const toolpath = platform.toolpath;
const fs = platform.fs;
const Report = packages.Report;

/// This platform's words in a `build` line.
pub const OS = @tagName(builtin.os.tag);
pub const ARCH = @tagName(builtin.cpu.arch);

/// What to install: the source to build here, the ready-made archive, or both (the archive is
/// then what is installed when the build cannot run or fails). `url` empty: no archive.
pub const Install = struct {
    name: []const u8,
    version: []const u8,
    url: []const u8 = "",
    sha256: []const u8 = "",
    source: ?Source = null,
    /// How a package's row lays it out; null: as the index does (one top folder, `bin/` in it).
    row: ?Row = null,
    /// Where the job says what it is doing (`Stage`); null: nowhere.
    stage: ?*std.atomic.Value(Stage) = null,
    /// Cancel: ends what runs, children and all.
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// What an install is doing.
pub const Stage = enum(u8) { download, unpack, build };

/// A source archive and what its build needs on PATH.
pub const Source = struct {
    url: []const u8,
    sha256: []const u8,
    needs: []const []const u8,
    /// The script that builds it, absolute; empty: the archive's own `schemify-build`.
    script: []const u8 = "",
    /// The app ships the script: where there is no sandbox it runs all the same.
    trusted: bool = true,
};

/// A package's row (`store.programs.Way`).
pub const Row = struct {
    method: store.programs.Method,
    /// The folder of the archive the programs are in.
    bin: []const u8 = "bin",
    /// The program's file names, best first: the install holds one of them.
    names: []const []const u8,
    /// An environment's: the lock file, absolute, the sha256 it had when the person allowed it,
    /// where its packages come from, and (`conda`) more programs of it for PATH.
    lock: []const u8 = "",
    lock_sha256: []const u8 = "",
    index: []const u8 = PYPI,
    with: []const []const u8 = &.{},
};

/// The Python package index.
pub const PYPI = "https://pypi.org/simple";

/// `way` of a package's `row` as an install. `dir`: the package's directory (absolute); `owner`:
/// empty for what the app ships, else the package, whose programs stay off `PATH` (a name with a
/// dot: `toolpath.apply`). Texts of `row` are borrowed.
pub fn ofRow(
    a: Allocator,
    row: *const store.programs.Row,
    way: *const store.programs.Way,
    dir: []const u8,
    owner: []const u8,
) Allocator.Error!Install {
    assert(way.method != .page); // the person installs that one
    const script = if (way.script.len > 0) try std.fs.path.join(a, &.{ dir, way.script }) else "";
    var i: Install = .{
        .name = try installName(a, owner, row.id),
        .version = row.release,
        .url = way.url,
        .sha256 = way.sha256,
        .row = .{
            .method = way.method,
            .bin = way.bin,
            .names = try std.mem.concat(a, []const u8, &.{ &.{row.program}, row.also }),
            .lock = script,
            .index = if (way.method == .conda) store.condalock.CHANNEL else PYPI,
            .with = way.with,
        },
    };
    if (way.method == .build) {
        i.source = .{
            .url = way.url,
            .sha256 = way.sha256,
            .needs = way.needs,
            .script = script,
            .trusted = owner.len == 0,
        };
        i.url = "";
        i.sha256 = "";
    }
    return i;
}

/// The name program `id` installs under.
pub fn installName(a: Allocator, owner: []const u8, id: []const u8) Allocator.Error![]const u8 {
    assert(id.len > 0);
    if (owner.len == 0) return id;
    return std.fmt.allocPrint(a, "{s}.{s}", .{ owner, id });
}

/// The `build` line's architecture words this CPU runs, best first.
pub fn levels() []const []const u8 {
    if (builtin.cpu.arch != .x86_64) return &.{ARCH};
    const all = [_][]const u8{ "x86_64_v4", "x86_64_v3", "x86_64" };
    return switch (x86Level()) {
        4 => all[0..],
        3 => all[1..],
        else => all[2..],
    };
}

/// The best build of `r` for this machine.
pub fn best(r: *const store.Release) ?*const store.Build {
    for (levels()) |arch| if (r.buildFor(OS, arch)) |b| return b;
    return null;
}

/// The x86-64 psABI level this CPU and OS support: 4, 3, or 1 (nothing is built for level 2).
fn x86Level() u8 {
    if (builtin.cpu.arch != .x86_64) return 1;
    if (cpuid(0, 0)[0] < 7) return 1;
    const one = cpuid(1, 0)[2];
    const FMA = 1 << 12;
    const OSXSAVE = 1 << 27;
    const AVX = 1 << 28;
    const F16C = 1 << 29;
    const MOVBE = 1 << 22;
    const need = FMA | OSXSAVE | AVX | F16C | MOVBE;
    if (one & need != need) return 1;
    const saved = xgetbv(); // the registers the OS saves: without them the CPU's bits mean nothing
    if (saved & 0x6 != 0x6) return 1;
    const seven = cpuid(7, 0)[1];
    const v3 = (1 << 3) | (1 << 5) | (1 << 8); // BMI1, AVX2, BMI2
    const lzcnt = cpuid(0x8000_0001, 0)[2] & (1 << 5) != 0;
    if (seven & v3 != v3 or !lzcnt) return 1;
    const v4: u32 = (1 << 16) | (1 << 17) | (1 << 28) | (1 << 30) | (1 << 31); // F, DQ, CD, BW, VL
    return if (seven & v4 == v4 and saved & 0xe6 == 0xe6) 4 else 3;
}

/// eax, ebx, ecx, edx of one CPUID leaf.
fn cpuid(leaf: u32, sub: u32) [4]u32 {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [leaf] "{eax}" (leaf),
          [sub] "{ecx}" (sub),
    );
    return .{ a, b, c, d };
}

fn xgetbv() u32 {
    return asm volatile ("xgetbv"
        : [lo] "={eax}" (-> u32),
        : [c] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
}

/// Installs `i` under the tools directory; the report holds one line.
pub fn install(ctx: *const platform.Context, a: Allocator, i: Install) Allocator.Error!Report {
    const locked = if (i.row) |r| r.method.locked() else false;
    assert(i.url.len > 0 or i.source != null or locked);
    var r: Report = .{};
    var how: []const u8 = "";
    var why: ?[]const u8 = null;
    if (locked) why = try run(ctx, a, i, null);
    if (i.source) |s| {
        why = try run(ctx, a, i, .{ .url = s.url, .sha256 = s.sha256, .build = s });
        how = if (why == null) ", built for this computer" else "";
    }
    if (i.url.len > 0 and (i.source == null or why != null)) {
        const failed = why;
        why = try run(ctx, a, i, .{ .url = i.url, .sha256 = i.sha256 });
        if (failed) |f| how = try std.fmt.allocPrint(a, ", ready-made (building it failed: {s})", .{f});
    }
    if (why) |w| try r.fail(a, i.name, w) else {
        try r.ok(a, i.name, try std.fmt.allocPrint(a, "installed {s}{s}", .{ i.version, how }));
    }
    assert(r.lines.items.len == 1);
    return r;
}

/// Removes every installed version of program `name`.
pub fn remove(ctx: *const platform.Context, a: Allocator, name: []const u8) Allocator.Error!Report {
    assert(name.len > 0);
    var r: Report = .{};
    const tools = (try toolpath.root(ctx, a)) orelse {
        try r.fail(a, name, "no data directory");
        return r;
    };
    var gone: u32 = 0;
    for (try toolpath.installed(ctx, a, tools)) |t| {
        if (!std.mem.eql(u8, t.name, name)) continue;
        if (try fs.removeTree(ctx.io, a, t.dir)) |why| {
            try r.fail(a, name, why);
            return r;
        }
        gone += 1;
    }
    cleanup(ctx, a, &.{try logPath(a, tools, name)});
    if (gone == 0) try r.fail(a, name, "not installed") else try r.ok(a, name, "removed");
    return r;
}

/// One file to install from; `build` non-null: it holds source.
const Archive = struct { url: []const u8, sha256: []const u8, build: ?Source = null };

/// The failure text, or null when `i` is installed from `from` (null: an environment,
/// which downloads by its lock file).
fn run(
    ctx: *const platform.Context,
    a: Allocator,
    i: Install,
    from: ?Archive,
) Allocator.Error!?[]const u8 {
    assert(i.version.len > 0);
    if (from) |f| if (f.build) |s| if (try steps.lacks(ctx, a, s.needs)) |why| return why;
    const tools = (try toolpath.root(ctx, a)) orelse return "no data directory";
    const base = try toolpath.dirName(a, i.name, i.version);
    const dir = try std.fs.path.join(a, &.{ tools, base });
    const part = try std.fmt.allocPrint(a, "{s}/.{s}.part", .{ tools, base });
    const archive = try archivePath(a, tools, i.name, i.version);
    const src = try std.fmt.allocPrint(a, "{s}/.{s}.src", .{ tools, base });
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(ctx.io, tools) catch |e| return platform.osText(e);
    defer cleanup(ctx, a, &.{ part, archive, src });
    cleanup(ctx, a, &.{ part, src });
    const bin = if (i.row) |r| r.bin else "bin";
    const l: shell.Live = .{ .log = try logPath(a, tools, i.name), .cancel = i.cancel };
    shell.begin(ctx.io, l, try std.fmt.allocPrint(a, "{s} {s}\n", .{ i.name, i.version }));
    if (from) |f| {
        say(i, .download);
        if (try download(ctx, a, l, f, archive)) |why| return why;
        say(i, .unpack);
        if (f.build) |s| {
            const plan: steps.Unpack = .{ .archive = archive, .to = src, .url = f.url };
            if (try steps.unpack(ctx, a, l, plan)) |why| return why;
            say(i, .build);
            const at: steps.Places = .{ .src = src, .prefix = part, .final = dir };
            if (try steps.build(ctx, a, l, s, at)) |why| return why;
        } else if (i.row != null and i.row.?.method == .file) {
            if (try steps.place(ctx, a, l, archive, part, i.row.?.names[0])) |why| return why;
        } else {
            const plan: steps.Unpack = .{
                .archive = archive,
                .to = part,
                .url = f.url,
                .strip = i.row == null,
            };
            if (try steps.unpack(ctx, a, l, plan)) |why| return why;
        }
    } else {
        // An environment names its own directory: it is made in place, without `STATE`.
        cleanup(ctx, a, &.{dir});
        if (try environment(ctx, a, l, i, .{ .archive = archive, .dir = dir })) |why| {
            cleanup(ctx, a, &.{dir});
            return why;
        }
    }
    const at = if (from == null) dir else part;
    if (try steps.holds(ctx, a, at, bin, if (i.row) |r| r.names else &.{})) |why| return why;
    if (from != null and from.?.build == null) for (if (i.row) |r| r.names else &.{i.name}) |n| {
        const exe = try std.fs.path.join(a, &.{ at, bin, n });
        if (steps.needsLoader(ctx, exe)) if (steps.foreign(ctx)) |why| return why;
    };
    const state = try std.fmt.allocPrint(a, "ok {s}{s}\nbin {s}\n", .{
        if (from) |f| f.sha256 else @tagName(i.row.?.method),
        if (from != null and from.?.build != null) " built" else "",
        bin,
    });
    const mark = try std.fs.path.join(a, &.{ at, toolpath.STATE });
    if (try fs.writeAtomic(ctx.io, a, mark, state)) |why| return why;
    if (from != null) {
        cleanup(ctx, a, &.{dir});
        cwd.rename(part, cwd, dir, ctx.io) catch |e| return platform.osText(e);
    }
    return dropOlder(ctx, a, tools, i);
}

/// Makes the environment of `i` in `at.dir`: from the lock file as the person allowed it, with no
/// file the index revoked. `at.archive` is where micromamba lands.
fn environment(
    ctx: *const platform.Context,
    a: Allocator,
    l: shell.Live,
    i: Install,
    at: struct { archive: []const u8, dir: []const u8 },
) Allocator.Error!?[]const u8 {
    const r = &i.row.?;
    assert(r.method.locked());
    const lock = switch (try steps.readLock(ctx, a, r.method, r.lock)) {
        .ok => |x| x,
        .err => |why| return why,
    };
    if (!std.mem.eql(u8, lock.sha256, r.lock_sha256)) {
        return "its lock file changed since you allowed it; press Install again";
    }
    for (lock.rows) |x| for (x.hashes) |h| if (try revoked(ctx, a, h)) return REVOKED;
    if (r.method == .conda) {
        const tool = steps.mamba orelse return "conda-forge has nothing for this system";
        if (steps.foreign(ctx)) |why| return why;
        say(i, .download);
        const f: Archive = .{ .url = tool[0], .sha256 = tool[1] };
        if (try download(ctx, a, l, f, at.archive)) |why| return why;
        say(i, .unpack);
        return steps.conda(ctx, a, l, at.archive, .{
            .rows = lock.rows,
            .channel = r.index,
            .names = try std.mem.concat(a, []const u8, &.{ r.names[0..1], r.with }),
        }, at.dir);
    }
    say(i, .build);
    return steps.pip(ctx, a, l, .{
        .rows = lock.rows,
        .index = r.index,
        .name = r.names[0],
    }, at.dir);
}

const REVOKED = "the store index revoked this file; nothing downloaded";

/// Whether the index revoked the file with this sha256.
fn revoked(ctx: *const platform.Context, a: Allocator, sha256: []const u8) Allocator.Error!bool {
    assert(sha256.len == 64);
    const state = (try platform.env.stateDir(ctx, a)) orelse return false;
    for (try ops.revoked(ctx, a, state)) |h| if (std.mem.eql(u8, h, sha256)) return true;
    return false;
}

/// What the last install of `name` printed (`shell.zig`); it stays when the install fails.
pub fn logPath(a: Allocator, tools: []const u8, name: []const u8) Allocator.Error![]const u8 {
    assert(tools.len > 0);
    return std.fmt.allocPrint(a, "{s}/.{s}.log", .{ tools, name });
}

/// Where the file of `name` at `version` is while it downloads (its size is the progress).
pub fn archivePath(
    a: Allocator,
    tools: []const u8,
    name: []const u8,
    version: []const u8,
) Allocator.Error![]const u8 {
    assert(tools.len > 0);
    return std.fmt.allocPrint(a, "{s}/.{s}-{s}.archive", .{ tools, name, version });
}

/// Downloads `f` to `to` and checks it: the sha256 is the pin, and not one the index revoked.
fn download(
    ctx: *const platform.Context,
    a: Allocator,
    l: shell.Live,
    f: Archive,
    to: []const u8,
) Allocator.Error!?[]const u8 {
    assert(f.sha256.len == 64);
    if (try revoked(ctx, a, f.sha256)) return REVOKED;
    const curl = try platform.http.fetchWords(a, f.url, to);
    if (try shell.run(ctx, a, l, std.fs.path.dirname(to).?, curl, "curl")) |why| return why;
    const bytes = switch (try fs.read(ctx.io, a, to)) {
        .ok => |b| b,
        .err => |e| return e,
    };
    const got = packages.sha256Hex(bytes);
    if (std.mem.eql(u8, &got, f.sha256)) return null;
    const fmt = "sha256 mismatch: got {s}, want {s}; nothing unpacked";
    return try std.fmt.allocPrint(a, fmt, .{ &got, f.sha256 });
}

fn say(i: Install, stage: Stage) void {
    if (i.stage) |s| s.store(stage, .monotonic);
}

/// Removes the other versions of the program just installed.
fn dropOlder(
    ctx: *const platform.Context,
    a: Allocator,
    tools: []const u8,
    i: Install,
) Allocator.Error!?[]const u8 {
    for (try toolpath.installed(ctx, a, tools)) |t| {
        if (!std.mem.eql(u8, t.name, i.name) or std.mem.eql(u8, t.version, i.version)) continue;
        if (try fs.removeTree(ctx.io, a, t.dir)) |why| return why;
    }
    return null;
}

/// Best effort: a leftover temp file or directory is overwritten by the next install.
fn cleanup(ctx: *const platform.Context, a: Allocator, paths: []const []const u8) void {
    for (paths) |p| {
        if (!fs.exists(ctx.io, p)) continue;
        // tidy: allow(swallowed-error) a leftover temp path is replaced by the next install
        _ = fs.removeTree(ctx.io, a, p) catch {};
    }
}
