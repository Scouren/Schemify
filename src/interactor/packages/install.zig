//! `sync`, `update` and `restore`: one install per spec in spec order, then the lock rows. Sources:
//! `index` installs its pinned fetch; `path` is used in place; `git` clones and checks out a
//! detached commit; `file` unpacks a pinned package file; `url` downloads with curl to a temp file,
//! checks the sha256, then renames. A built-in spec fetches nothing and gets no lock row.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pk = @import("packages.zig");
const platform = pk.platform;
const git = pk.git;
const lock = pk.lock;
const PackSpec = pk.PackSpec;
const Report = pk.Report;
const Res = pk.Res;

/// How far a sync may move an installed package.
pub const Mode = enum(u2) {
    /// Install missing ones (at the locked commit when known); leave installed ones.
    sync,
    /// Move every package to its spec's newest state.
    update,
    /// Move every package to its lock row.
    restore,
};

/// A package's lock row as `one` compares against it.
const Row = struct { resolved: []const u8, hash: []const u8 };

/// What `one` did: the commit, URL or directory installed, the module's sha256 and the
/// report text.
const Outcome = struct {
    resolved: []const u8,
    hash: []const u8,
    what: []const u8,
    kind: pk.Kind = .plugin,
};

/// Installs missing packages and writes their lock rows.
pub fn sync(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const pk.Paths,
) Allocator.Error!Report {
    assert(specs.len <= pk.PACKS_MAX);
    assert(paths.lock.len > 0);
    return run(ctx, a, specs, paths, .sync);
}

/// Moves every package to its spec's newest state and rewrites the lock rows.
pub fn update(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const pk.Paths,
) Allocator.Error!Report {
    assert(specs.len <= pk.PACKS_MAX);
    assert(paths.lock.len > 0);
    return run(ctx, a, specs, paths, .update);
}

/// Makes every listed package exactly what the lockfile says.
pub fn restore(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const pk.Paths,
) Allocator.Error!Report {
    assert(specs.len <= pk.PACKS_MAX);
    assert(paths.lock.len > 0);
    return run(ctx, a, specs, paths, .restore);
}

fn run(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const pk.Paths,
    mode: Mode,
) Allocator.Error!Report {
    assert(specs.len <= pk.PACKS_MAX);
    var report: Report = .{};
    var l = switch (try lock.read(ctx, a, paths.lock)) {
        .ok => |l| l,
        .err => |e| {
            try report.fail(a, pk.LOCKFILE, e);
            return report;
        },
    };
    for (specs) |*spec| {
        const r = lock.findPackage(&l, spec.name);
        if (pk.isBuiltin(spec)) {
            if (r) |k| lock.dropRow(&l, k);
            switch (try pk.locate(ctx, a, spec, paths)) {
                .ok => |i| try report.ok(a, spec.name, try std.fmt.allocPrint(
                    a,
                    "built-in {s}",
                    .{i.builtin.?.version()},
                )),
                .err => |e| try report.fail(a, spec.name, e),
            }
            continue;
        }
        const row: ?Row = if (r) |k| .{
            .resolved = l.rows.items(.resolved)[k],
            .hash = l.rows.items(.hash)[k],
        } else null;
        switch (try one(ctx, a, spec, paths, mode, row)) {
            .ok => |o| {
                try lock.setRow(a, &l, .{
                    .ty = o.kind,
                    .name = spec.name,
                    .kind = pk.word(spec.source),
                    .resolved = o.resolved,
                    .hash = o.hash,
                });
                if (try consentRefusal(ctx, a, spec, paths, o.kind)) |why| {
                    try report.fail(a, spec.name, why);
                } else try report.ok(a, spec.name, o.what);
            },
            .err => |e| try report.fail(a, spec.name, e),
        }
    }
    if (try lock.write(ctx, a, paths.lock, &l)) |e| try report.fail(a, pk.LOCKFILE, e);
    assert(report.lines.items.len >= specs.len);
    assert(report.lines.items.len <= specs.len + 1);
    return report;
}

/// Installs or moves one package (never a built-in).
// tidy: allow(recursion) depth 1: an index spec recurses once into its git or url fetch
fn one(
    ctx: *const pk.Context,
    a: Allocator,
    spec: *const PackSpec,
    paths: *const pk.Paths,
    mode: Mode,
    row: ?Row,
) Allocator.Error!Res(Outcome) {
    assert(!pk.isBuiltin(spec));
    const dir = try pk.locate_mod.packageDir(a, spec, paths);
    const got: [2][]const u8 = switch (spec.source) {
        .index => |ix| {
            assert(ix.fetch.* == .git or ix.fetch.* == .url);
            var pinned = spec.*;
            pinned.source = ix.fetch.*;
            var out = switch (try one(ctx, a, &pinned, paths, mode, row)) {
                .ok => |o| o,
                .err => |e| return .{ .err = e },
            };
            out.what = try std.fmt.allocPrint(a, "{s} {s}", .{ out.what, ix.version });
            return .{ .ok = out };
        },
        .path => |p| if (platform.fs.isDir(ctx.io, p)) .{ p, "local" } else return .{
            .err = try std.fmt.allocPrint(a, "{s} is not a directory", .{p}),
        },
        .git => |g| switch (try gitInstall(
            ctx,
            a,
            spec.name,
            g.url,
            g.rev,
            paths,
            dir,
            mode,
            row,
        )) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        },
        .file => |f| switch (try pk.file.install(ctx, a, f.path, f.sha256, spec.name, dir)) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        },
        .url => |u| switch (try urlInstall(ctx, a, spec.name, u.url, u.sha256, paths, dir)) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        },
        .builtin => unreachable,
    };
    const m = switch (try pk.locate_mod.locateIn(ctx, a, dir, spec.name)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    const hashed = try pk.locate_mod.lockFile(ctx, a, m.wasm, dir);
    const bytes = switch (try platform.fs.read(ctx.io, a, hashed)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    const hash = try a.dupe(u8, &pk.sha256Hex(bytes));
    if (mode == .restore) if (row) |r| if (!std.mem.eql(
        u8,
        r.hash,
        hash,
    )) return .{ .err = try std.fmt.allocPrint(
        a,
        "content {s} differs from the lock {s}",
        .{ pk.short(hash), pk.short(r.hash) },
    ) };
    assert(hash.len == 64);
    return .{ .ok = .{ .resolved = got[0], .hash = hash, .what = got[1], .kind = m.kind } };
}

// tidy: allow(too-many-parameters) the install step: the spec's three fields and the run's
fn gitInstall(
    ctx: *const pk.Context,
    a: Allocator,
    name: []const u8,
    url: []const u8,
    rev: ?[]const u8,
    paths: *const pk.Paths,
    dir: []const u8,
    mode: Mode,
    row: ?Row,
) Allocator.Error!Res([2][]const u8) {
    assert(name.len > 0);
    assert(url.len > 0);
    assert(paths.pack.len > 0);
    const g = paths.git;
    const fresh = !platform.fs.exists(ctx.io, try std.fs.path.join(a, &.{ dir, ".git" }));
    if (fresh) {
        std.Io.Dir.cwd().createDirPath(
            ctx.io,
            paths.pack,
        ) catch |e| return .{ .err = platform.osText(e) };
        switch (try git.run(ctx, a, g, paths.pack, &.{ "clone", "--quiet", url, name })) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
    }
    const target: ?[]const u8 = if (mode == .restore and row != null)
        row.?.resolved
    else if (mode == .update) blk: {
        if (!fresh) switch (try git.run(
            ctx,
            a,
            g,
            dir,
            &.{ "fetch", "--quiet", "--tags", "origin" },
        )) {
            .ok => {},
            .err => |e| return .{ .err = e },
        };
        break :blk switch (try git.newest(ctx, a, g, dir, rev)) {
            .ok => |c| c,
            .err => |e| return .{ .err = e },
        };
    } else if (fresh and row != null)
        row.?.resolved
    else if (fresh) switch (try git.newest(ctx, a, g, dir, rev)) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    } else null;
    if (target) |c| {
        const spec = try std.fmt.allocPrint(a, "{s}^{{commit}}", .{c});
        if (try git.run(ctx, a, g, dir, &.{ "cat-file", "-e", spec }) == .err) {
            switch (try git.run(ctx, a, g, dir, &.{ "fetch", "--quiet", "--tags", "origin" })) {
                .ok => {},
                .err => |e| return .{ .err = e },
            }
        }
        switch (try git.run(ctx, a, g, dir, &.{ "checkout", "--quiet", "--detach", c })) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
    }
    const head = switch (try git.run(ctx, a, g, dir, &.{ "rev-parse", "HEAD" })) {
        .ok => |h| h,
        .err => |e| return .{ .err = e },
    };
    const what = if (fresh) "installed" else if (target != null) "checked out" else "ok";
    assert(head.len > 0);
    return .{ .ok = .{ head, try std.fmt.allocPrint(a, "{s} {s}", .{ what, pk.short(head) }) } };
}

// tidy: allow(too-many-parameters) the url step: the spec's three fields and the paths
fn urlInstall(
    ctx: *const pk.Context,
    a: Allocator,
    name: []const u8,
    url: []const u8,
    want: []const u8,
    paths: *const pk.Paths,
    dir: []const u8,
) Allocator.Error!Res([2][]const u8) {
    assert(url.len > 0);
    assert(paths.pack.len > 0);
    assert(want.len == 64);
    const file = try std.fmt.allocPrint(a, "{s}/{s}.wasm", .{ dir, name });
    switch (try platform.fs.read(ctx.io, a, file)) {
        .ok => |b| if (std.mem.eql(u8, &pk.sha256Hex(b), want)) return .{ .ok = .{ url, "ok" } },
        .err => {},
    }
    if (try download(ctx, a, url, want, paths.pack, dir, file)) |e| return .{ .err = e };
    return .{ .ok = .{ url, "downloaded" } };
}

/// Downloads `url` into `<pack>/.<dir name>.download`, checks its sha256 against `want`,
/// and only then moves it to `file` (inside `dir`); on a mismatch the temp file goes.
// tidy: allow(too-many-parameters) the download: url, pin and the three paths
fn download(
    ctx: *const pk.Context,
    a: Allocator,
    url: []const u8,
    want: []const u8,
    pack: []const u8,
    dir: []const u8,
    file: []const u8,
) Allocator.Error!?[]const u8 {
    assert(std.mem.startsWith(u8, file, dir));
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(ctx.io, pack) catch |e| return platform.osText(e);
    const tmp = try std.fmt.allocPrint(
        a,
        "{s}/.{s}.download",
        .{ pack, std.fs.path.basename(dir) },
    );
    switch (try platform.http.get(ctx, a, url, tmp)) {
        .ok => {},
        .err => |e| {
            // tidy: allow(swallowed-error) curl may have written nothing
            cwd.deleteFile(ctx.io, tmp) catch {};
            return e;
        },
    }
    const bytes = switch (try platform.fs.read(ctx.io, a, tmp)) {
        .ok => |b| b,
        .err => |e| return e,
    };
    const got = pk.sha256Hex(bytes);
    if (!std.mem.eql(u8, &got, want)) {
        // tidy: allow(swallowed-error) best effort: the mismatch is the error reported
        cwd.deleteFile(ctx.io, tmp) catch {};
        return try std.fmt.allocPrint(
            a,
            "sha256 mismatch: got {s}, want {s}; nothing installed",
            .{ &got, want },
        );
    }
    cwd.createDirPath(ctx.io, dir) catch |e| return platform.osText(e);
    cwd.rename(tmp, cwd, file, ctx.io) catch |e| return platform.osText(e);
    assert(pk.locate_mod.isFile(ctx, file));
    return null;
}

/// A wrapper installed without its grant: the refusal that asks for consent; null for a plugin or a
/// granted wrapper.
fn consentRefusal(
    ctx: *const pk.Context,
    a: Allocator,
    spec: *const PackSpec,
    paths: *const pk.Paths,
    kind: pk.Kind,
) Allocator.Error!?[]const u8 {
    assert(spec.name.len > 0);
    if (kind == .plugin) return null;
    const i = switch (try pk.locate(ctx, a, spec, paths)) {
        .ok => |i| i,
        .err => |e| return e,
    };
    assert(i.kind == kind);
    if (i.denied.len == 0) return null;
    const grant = i.denied[0];
    const what = if (kind == .simulator) "runs Python for its decks" else "runs the tools it names";
    return try std.fmt.allocPrint(a, "{s} wrapper installed but off: it {s}; consent with " ++
        "grant = {{ '{s}' }} in its schemify.pack.add spec", .{ kind.word(), what, grant });
}
