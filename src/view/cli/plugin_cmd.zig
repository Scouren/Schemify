//! `plugin new | check | preview | publish | pack`: author a store listing over `store_ops`
//! (scaffold, lint, entry, merge) and `packages` (the package file). Flags are `--x value` pairs
//! (`--print` takes none; a missing value is ""); `dir` is the first word, else `.`. Texts in the
//! command's arena. `preview` ends in the window (`Cli.window`), its store on the listing.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../../entity/config/config.zig");
const packages = @import("../../interactor/packages/packages.zig");
const platform = @import("../../interactor/platform/platform.zig");
const signed = @import("../../entity/signed/signed.zig");
const store = @import("../../entity/store/store.zig");
const store_ops = @import("../../interactor/store/store_ops.zig");
const cli = @import("cli.zig");
const usage = @import("usage.zig");
const pack_cmd = @import("pack_cmd.zig");

const Cli = cli.Cli;
const Flag = [2][]const u8;

/// Where a listing's pull request goes: its `store/` holds the listings.
const INDEX_REPO = "Scouren/Schemify";
/// The pull request's body.
const PR_BODY = "Listing update from `schemify plugin publish`.";

/// One `plugin` subcommand; exit 1 when the package has problems.
pub fn plugin(c: *Cli, cfg: *const config.Config, words: []const []const u8) !u8 {
    assert(c.cwd.len > 0);
    assert(words.len < 1 << 16);
    if (words.len == 0) return bad(c);
    var pos: std.ArrayList([]const u8) = .empty;
    var flags: std.ArrayList(Flag) = .empty;
    var i: usize = 1;
    // Bounded by `words`: every pass consumes at least one word.
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (std.mem.eql(u8, w, "--print")) {
            try flags.append(c.a, .{ w, "" });
        } else if (std.mem.startsWith(u8, w, "--")) {
            i += 1;
            try flags.append(c.a, .{ w, if (i < words.len) words[i] else "" });
        } else try pos.append(c.a, w);
    }
    const shown = if (pos.items.len > 0) pos.items[0] else ".";
    const dir = try platform.paths.absolute(c.a, c.cwd, shown);
    const day = signed.today(@intCast(platform.env.unixMs(c.ctx.io) / 1000));
    const git = pack_cmd.git(c, cfg);
    const sub = words[0];
    const f = flags.items;
    if (eq(sub, "new")) return new(c, git, pos.items, f);
    if (eq(sub, "check")) return check(c, git, dir, shown, day);
    if (eq(sub, "preview")) return preview(c, git, dir, day, flag(f, "--print") != null);
    if (eq(sub, "publish")) return publish(c, git, dir, day, f);
    if (eq(sub, "pack")) return pack(c, dir, shown, f);
    return bad(c);
}

// ---- private ----

fn bad(c: *const Cli) !u8 {
    try c.err.writeAll(usage.PLUGIN);
    return cli.USAGE_ERROR;
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn flag(flags: []const Flag, name: []const u8) ?[]const u8 {
    assert(std.mem.startsWith(u8, name, "--"));
    for (flags) |kv| if (eq(kv[0], name)) return kv[1];
    return null;
}

/// `$TMPDIR`, else `/tmp` (Rust's `env::temp_dir`).
fn tmp(c: *const Cli) []const u8 {
    return c.ctx.environ.get("TMPDIR") orelse "/tmp";
}

/// `new <kind> <name>`: the Python template, or the SDK's of `--lang`, cloned when `--sdk` is a URL
/// or absent.
fn new(c: *const Cli, git: []const u8, pos: []const []const u8, flags: []const Flag) !u8 {
    assert(git.len > 0);
    assert(flags.len < 1 << 16);
    if (pos.len != 2) return bad(c);
    const kind = pos[0];
    const name = pos[1];
    const lang = flag(flags, "--lang") orelse store_ops.scaffold_mod.PYTHON;
    const own = eq(kind, "theme") or eq(lang, store_ops.scaffold_mod.PYTHON);
    const sdk = flag(flags, "--sdk") orelse store_ops.scaffold_mod.SDK;
    const clone = try std.fmt.allocPrint(c.a, "{s}/schemify-sdk-{d}", .{
        tmp(c), std.os.linux.getpid(),
    });
    var local = sdk;
    if (!own and !platform.fs.isDir(c.ctx.io, sdk)) {
        try c.err.print("plugin new: git clone --depth 1 {s}\n", .{sdk});
        try c.err.flush();
        const argv = [_][]const u8{ git, "clone", "-q", "--depth", "1", sdk, clone };
        if (try store_ops.packages.git.output(c.context(), c.a, &argv) == .err) {
            try c.err.print("plugin new: cannot clone {s} (pass --sdk <checkout>)\n", .{sdk});
            return cli.USAGE_ERROR;
        }
        local = clone;
    }
    const made = try store_ops.scaffold_mod.scaffold(c.context(), c.a, .{
        .kind = kind,
        .name = name,
        .lang = lang,
        .sdk = try platform.paths.absolute(c.a, c.cwd, local),
        .out = try platform.paths.absolute(c.a, c.cwd, name),
        .publisher = flag(flags, "--publisher") orelse "your-org",
    });
    _ = try platform.fs.removeTree(c.ctx.io, c.a, clone);
    const files = switch (made) {
        .ok => |x| x,
        .err => |e| {
            try c.err.print("plugin new: {s}\n", .{e});
            return cli.USAGE_ERROR;
        },
    };
    const next = if (own) "edit them, then" else "build the module, then";
    try c.err.print("plugin new: {d} files in {s}/; {s} `schemify plugin check {s}`\n", .{
        files.len, name, next, name,
    });
    return cli.OK;
}

fn check(c: *const Cli, git: []const u8, dir: []const u8, shown: []const u8, day: i32) !u8 {
    const problems = try store_ops.check_mod.check(c.context(), c.a, git, dir, day);
    for (problems) |p| try c.err.print("plugin check: {s}\n", .{p});
    if (problems.len > 0) return cli.DESIGN_ERROR;
    try c.err.print("plugin check: {s}: ready for the store index\n", .{shown});
    return cli.OK;
}

/// `preview`: the listing as an unsigned local index (installs nothing).
fn preview(c: *Cli, git: []const u8, dir: []const u8, day: i32, print: bool) !u8 {
    assert(git.len > 0);
    assert(dir[0] == '/');
    const built = switch (try store_ops.author.entry(c.context(), c.a, git, dir, .local, day)) {
        .ok => |b| b,
        .err => |e| {
            try c.err.print("plugin preview: {s}\n", .{e});
            return cli.DESIGN_ERROR;
        },
    };
    const file = try std.fmt.allocPrint(c.a, "{s}/schemify-preview/{s}/index", .{
        tmp(c), built.entry.name,
    });
    const text = try store.previewText(c.a, &.{built.entry});
    if (try platform.fs.writeAtomic(c.ctx.io, c.a, file, text)) |e| {
        try c.err.print("plugin preview: {s}\n", .{e});
        return cli.USAGE_ERROR;
    }
    try c.out.print("{s}\n", .{file});
    if (print) return cli.OK;
    c.window = try c.a.dupe([]const u8, &.{ "--store-preview", file });
    return cli.OK;
}

/// `pack`: `<name>-<version>.schemify-plugin` in `--out` (default: the folder) and its sha256.
fn pack(c: *const Cli, dir: []const u8, shown: []const u8, flags: []const Flag) !u8 {
    assert(dir[0] == '/');
    assert(shown.len > 0);
    const p = switch (try packages.packDir(c.context(), c.a, dir, flag(flags, "--version"))) {
        .ok => |p| p,
        .err => |e| {
            try c.err.print("plugin pack: {s}\n", .{e});
            return cli.DESIGN_ERROR;
        },
    };
    const out = try std.fs.path.join(c.a, &.{ flag(flags, "--out") orelse shown, p.name });
    std.Io.Dir.cwd().writeFile(c.ctx.io, .{ .sub_path = out, .data = p.bytes }) catch |e| {
        try c.err.print("plugin pack: {s}: {s}\n", .{ out, platform.osText(e) });
        return cli.USAGE_ERROR;
    };
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(p.bytes, &sum, .{});
    try c.out.print("{s}\nsha256 {s}\n", .{ out, &std.fmt.bytesToHex(sum, .lower) });
    return cli.OK;
}

/// `publish`: the `packages/<name>` entry from the release, merged over the index
/// checkout's, and the pull request (through `gh` when it is installed).
fn publish(c: *const Cli, git: []const u8, dir: []const u8, day: i32, flags: []const Flag) !u8 {
    assert(git.len > 0);
    assert(dir[0] == '/');
    const ctx = c.context();
    const local = switch (try store_ops.author.entry(ctx, c.a, git, dir, .local, day)) {
        .ok => |b| b.entry,
        .err => |e| return fail(c, e),
    };
    const version = try std.fmt.allocPrint(c.a, "{f}", .{local.releases[0].version});
    const release = "https://github.com/{s}/{s}/releases/download/v{s}";
    const base = if (flag(flags, "--base")) |b|
        std.mem.trimEnd(u8, b, "/")
    else
        try std.fmt.allocPrint(c.a, release, .{ local.publisher, local.name, version });
    const repo = flag(flags, "--git") orelse try origin(c, git, dir);
    const urls: store_ops.author.Urls = .{ .release = .{ .base = base, .repo = repo } };
    const built = switch (try store_ops.author.entry(ctx, c.a, git, dir, urls, day)) {
        .ok => |b| b,
        .err => |e| return fail(c, e),
    };
    const index = flag(flags, "--index");
    const target = if (index) |i|
        try std.fs.path.join(c.a, &.{ i, "packages", built.entry.name })
    else
        null;
    var prev: ?store.Entry = null;
    if (target) |t| switch (try platform.fs.read(c.ctx.io, c.a, t)) {
        .err => {},
        .ok => |bytes| {
            var e: store.Error = undefined;
            prev = store.entryFile(c.a, bytes, &e) catch |x| return fail(c, try std.fmt.allocPrint(
                c.a,
                "the listed entry: {s}",
                .{try store_ops.refusal(c.a, x, e)},
            ));
        },
    };
    if (prev) |p| if (p.releases.len > 0) {
        const r = p.releases[0];
        const granted = try c.a.alloc([]const u8, r.grants.len);
        for (granted, r.grants) |*w, g| w.* = g.word;
        for (try store_ops.newGrants(c.a, granted, &built.entry.releases[0])) |g| {
            try c.err.print("plugin publish: new grant {s} (reviewed by hand): {s}\n", .{
                g.word, g.reason,
            });
        }
    };
    const merged = switch (try store_ops.author.merge(c.a, prev, built.entry)) {
        .ok => |m| m,
        .err => |e| return fail(c, e),
    };
    const text = try store.entryTextAlloc(c.a, &merged);
    try c.err.print("plugin publish: attach these files to release v{s}:\n", .{version});
    const names = try std.mem.join(c.a, " ", built.files);
    try c.err.print("  gh release upload v{s} {s}\n", .{ version, names });
    const t = target orelse {
        try c.out.writeAll(text);
        try c.err.print("plugin publish: add the lines above as store/packages/{s} in a pull " ++
            "request to {s}\n", .{ merged.name, INDEX_REPO });
        return cli.OK;
    };
    if (try platform.fs.writeAtomic(c.ctx.io, c.a, t, text)) |e| return fail(c, e);
    try c.err.print("plugin publish: wrote {s}\n", .{t});
    return pullRequest(c, git, index.?, merged.name, version);
}

fn fail(c: *const Cli, e: []const u8) !u8 {
    try c.err.print("plugin publish: {s}\n", .{e});
    return cli.DESIGN_ERROR;
}

/// Commits the entry on a branch of the checkout and opens the pull request with `gh`, or
/// prints the steps when `gh` is not installed.
fn pullRequest(
    c: *const Cli,
    git: []const u8,
    index: []const u8,
    name: []const u8,
    version: []const u8,
) !u8 {
    assert(name.len > 0);
    assert(version.len > 0);
    const branch = try std.fmt.allocPrint(c.a, "listing/{s}-{s}", .{ name, version });
    const title = try std.fmt.allocPrint(c.a, "{s} {s}", .{ name, version });
    const file = try std.fmt.allocPrint(c.a, "packages/{s}", .{name});
    const steps = [_][]const []const u8{
        &.{ git, "switch", "-c", branch },
        &.{ git, "add", file },
        &.{ git, "commit", "-m", title },
        &.{ git, "push", "-u", "origin", branch }, // gh opens a pull request of a pushed branch
        &.{ "gh", "pr", "create", "--repo", INDEX_REPO, "--title", title, "--body", PR_BODY },
    };
    const gh = runOk(c, &.{ "gh", "--version" }, null);
    if (!gh) {
        try c.err.print("plugin publish: no `gh`; in {s} run:\n", .{index});
        for (steps) |s| try c.err.print("  {s}\n", .{try std.mem.join(c.a, " ", s)});
        return cli.OK;
    }
    for (steps) |s| {
        const line = try std.mem.join(c.a, " ", s);
        try c.err.print("+ {s}\n", .{line});
        // tidy: allow(flush-in-loop) the step's line shows before the step runs
        try c.err.flush();
        if (!runOk(c, s, index)) {
            try c.err.print("plugin publish: `{s}` failed; the entry is written, finish " ++
                "by hand\n", .{line});
            return cli.DESIGN_ERROR;
        }
    }
    return cli.OK;
}

/// Runs `argv` (in `cwd`) to its end; whether it exited 0.
fn runOk(c: *const Cli, argv: []const []const u8, cwd: ?[]const u8) bool {
    const r = std.process.run(c.a, c.ctx.io, .{
        .argv = argv,
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
    }) catch return false;
    return r.term == .exited and r.term.exited == 0;
}

/// The `origin` remote of the package's checkout as an `https://` URL, `.git` trimmed.
fn origin(c: *const Cli, git: []const u8, dir: []const u8) !?[]const u8 {
    const r = std.process.run(c.a, c.ctx.io, .{
        .argv = &.{ git, "-C", dir, "remote", "get-url", "origin" },
    }) catch return null;
    if (r.term != .exited or r.term.exited != 0) return null;
    const url = std.mem.trim(u8, r.stdout, " \t\r\n");
    const https = if (std.mem.startsWith(u8, url, "git@github.com:"))
        try std.fmt.allocPrint(c.a, "https://github.com/{s}", .{url["git@github.com:".len..]})
    else
        url;
    if (!std.mem.startsWith(u8, https, "https://")) return null;
    var out = https;
    while (std.mem.endsWith(u8, out, ".git")) out = out[0 .. out.len - 4];
    return out;
}
