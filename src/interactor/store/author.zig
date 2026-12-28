//! Authoring a store listing: a package folder (its `schemify.project`, the `listing` file,
//! `README.md`, `CHANGELOG.md`, its PNGs and module) → the index `Entry` the store would show, with
//! `file://` URLs for a local preview or the release's URLs for the `packages/<name>` file of the
//! index repository. The entry is checked by the index's own parser (`store.entryFile`), so what
//! `check` passes the index CI reads the same way.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ops = @import("store_ops.zig");
const store = ops.store;
const packages = ops.packages;
const platform = ops.platform;
const signed = @import("../../entity/signed/signed.zig");
const Res = ops.Res;
const Context = ops.Context;

pub const LISTING = packages.file.LISTING;
pub const README = packages.file.README;
pub const CHANGELOG = packages.file.CHANGELOG;
/// Most bytes of a `listing` file.
const LISTING_MAX: usize = 16 << 10;
/// A theme's commit outside git.
const ZERO_COMMIT: [40]u8 = @splat('0');

/// Where the entry's files are fetched from: `local` gives `file://` URLs of the files in
/// the folder (a theme release is the folder at its git commit, or zeros outside git);
/// `release` puts each file at `<base>/<file name>` (no trailing `/`), and a theme release
/// is `git` at `repo` and the folder's commit.
pub const Urls = union(enum) {
    local,
    release: struct { base: []const u8, repo: ?[]const u8 = null },
};

/// What `entry` built: the entry and the files its URLs name, in entry order.
pub const Built = struct { entry: store.Entry, files: []const []const u8 };

/// The links one entry makes, each file once; release assets are flat, so two files may not
/// share a name.
const Linker = struct {
    ctx: *const Context,
    a: Allocator,
    dir: []const u8,
    urls: Urls,
    files: std.ArrayList([]const u8) = .empty,

    const Link = struct { url: []const u8, sha256: [32]u8 };

    fn link(k: *Linker, rel: []const u8) Allocator.Error!Res(Link) {
        const a = k.a;
        assert(rel.len > 0);
        const path = try std.fs.path.join(a, &.{ k.dir, rel });
        if (std.mem.indexOf(u8, rel, "..") != null or std.fs.path.isAbsolute(rel)) {
            return .{ .err = try std.fmt.allocPrint(a, "{s}: a file inside the package", .{rel}) };
        }
        const bytes = switch (try platform.fs.read(k.ctx.io, a, path)) {
            .ok => |b| b,
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}{s}", .{
                rel, e[path.len..],
            }) },
        };
        const name = std.fs.path.basename(path);
        const url = switch (k.urls) {
            .local => try std.fmt.allocPrint(a, "file://{s}", .{path}),
            .release => |r| try std.fmt.allocPrint(a, "{s}/{s}", .{ r.base, name }),
        };
        var seen = false;
        for (k.files.items) |f| {
            const same_name = std.mem.eql(u8, std.fs.path.basename(f), name);
            if (same_name and !std.mem.eql(u8, f, path)) return .{ .err = try std.fmt.allocPrint(
                a,
                "{s}: two files named alike (release assets are flat)",
                .{rel},
            ) };
            seen = seen or std.mem.eql(u8, f, path);
        }
        if (!seen) try k.files.append(a, path);
        assert(k.files.items.len > 0);
        return .{ .ok = .{ .url = url, .sha256 = ops.sha256(bytes) } };
    }
};

/// The text of `path`, at most `max` bytes of UTF-8.
fn readText(
    ctx: *const Context,
    a: Allocator,
    path: []const u8,
    max: usize,
) Allocator.Error!Res([]u8) {
    assert(max > 0);
    const bytes = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    if (bytes.len > max) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: over {d} KiB", .{ path, max >> 10 }) };
    }
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: not UTF-8", .{path}) };
    }
    assert(bytes.len <= max);
    return .{ .ok = bytes };
}

/// The entry of the package in `dir` (absolute) released on `day` (days since 1970), and
/// the files its URLs name (what to upload to the release).
pub fn entry(
    ctx: *const Context,
    a: Allocator,
    git: []const u8,
    dir: []const u8,
    urls: Urls,
    day: i32,
) Allocator.Error!Res(Built) {
    assert(std.fs.path.isAbsolute(dir));
    const m = switch (try packages.manifest(ctx, a, dir)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    const text = switch (try readText(ctx, a, try join(a, dir, LISTING), LISTING_MAX)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    const log = switch (try readText(ctx, a, try join(a, dir, CHANGELOG), store.README_MAX)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    const version = packages.file.version(log) orelse
        return .{ .err = "CHANGELOG.md: no `## x.y.z` heading" };
    var k: Linker = .{ .ctx = ctx, .a = a, .dir = dir, .urls = urls };
    const readme = switch (try k.link(README)) {
        .ok => |l| l.url,
        .err => |e| return .{ .err = e },
    };
    var b: Builder = .{ .k = &k, .e = .{
        .name = m.name,
        .publisher = "",
        .kind = if (m.theme != null) .theme else .plugin,
        .license = "",
        .categories = &.{},
        .summary = "",
        .readme = readme,
        .releases = &.{},
    } };
    if (try b.read(text)) |e| return .{ .err = e };
    var it = store.lines(text);
    if (!std.mem.eql(u8, it.next() orelse "", "schemify-listing 1")) {
        return .{ .err = LISTING ++ ":1: expected `schemify-listing 1`" };
    }
    b.e.shown.changelog = switch (try k.link(CHANGELOG)) {
        .ok => |l| l.url,
        .err => |e| return .{ .err = e },
    };
    const release = switch (try b.release(git, &m, version, day)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    b.e.releases = try a.dupe(store.Release, &.{release});
    var e: store.Error = undefined;
    const block = try store.entryTextAlloc(a, &b.e);
    const checked = store.entryFile(a, block, &e) catch |r| return .{
        .err = try ops.refusal(a, r, e),
    };
    assert(std.mem.eql(u8, try store.entryTextAlloc(a, &checked), block));
    assert(k.files.items.len > 0);
    return .{ .ok = .{ .entry = checked, .files = k.files.items } };
}

fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    assert(name.len > 0);
    return std.fs.path.join(a, &.{ dir, name });
}

/// An entry under construction from the listing's lines.
const Builder = struct {
    k: *Linker,
    e: store.Entry,
    grants: std.ArrayList(store.Grant) = .empty,
    tools: std.ArrayList(store.Tool) = .empty,
    shots: std.ArrayList(store.Shot) = .empty,
    images: std.ArrayList(store.Media) = .empty,
    tokens: std.ArrayList(store.Token) = .empty,

    /// Reads the listing's lines after the first. Null, or the error text.
    fn read(b: *Builder, text: []const u8) Allocator.Error!?[]const u8 {
        var it = store.lines(text);
        _ = it.next();
        var n: u32 = 2;
        while (it.next()) |line| : (n += 1) {
            const i = std.mem.indexOfScalar(u8, line, ' ');
            const word = if (i) |x| line[0..x] else line;
            const rest = if (i) |x| line[x + 1 ..] else "";
            switch (try b.apply(word, rest)) {
                .ok => {},
                .bad => return try std.fmt.allocPrint(
                    b.k.a,
                    LISTING ++ ":{d}: {s}: see `schemify plugin check`",
                    .{ n, word },
                ),
                .err => |e| return e,
            }
        }
        b.e.shown.screenshots = b.shots.items;
        b.e.shown.images = b.images.items;
        b.e.shown.tokens = b.tokens.items;
        assert(n >= 2);
        assert(b.e.releases.len == 0);
        return null;
    }

    const Applied = union(enum) { ok, bad, err: []const u8 };

    fn apply(b: *Builder, word: []const u8, rest: []const u8) Allocator.Error!Applied {
        const a = b.k.a;
        const e = &b.e;
        const eq = std.mem.eql;
        assert(e.releases.len == 0);
        if (word.len == 0) return .ok;
        assert(std.mem.indexOfScalar(u8, word, ' ') == null);
        if (eq(u8, word, "publisher")) e.publisher = rest //
        else if (eq(u8, word, "license")) e.license = rest //
        else if (eq(u8, word, "categories")) e.categories = try words(a, rest) //
        else if (eq(u8, word, "summary")) e.summary = rest //
        else if (eq(u8, word, "includes")) e.shown.includes = try words(a, rest) //
        else if (eq(u8, word, "variants")) e.shown.variants = try words(a, rest) //
        else if (eq(u8, word, "icon") or eq(u8, word, "banner") or eq(u8, word, "image")) {
            const l = switch (try b.k.link(rest)) {
                .ok => |l| l,
                .err => |x| return .{ .err = x },
            };
            const m: store.Media = .{ .url = l.url, .sha256 = l.sha256 };
            if (eq(u8, word, "icon")) e.shown.icon = m //
            else if (eq(u8, word, "banner")) e.shown.banner = m //
            else try b.images.append(a, m);
        } else return b.applyPair(word, rest);
        return .ok;
    }

    /// The `word <first> <rest>` lines: screenshot, token, grant, tool.
    fn applyPair(b: *Builder, word: []const u8, rest: []const u8) Allocator.Error!Applied {
        const a = b.k.a;
        const eq = std.mem.eql;
        const i = std.mem.indexOfScalar(u8, rest, ' ');
        const known = eq(u8, word, "screenshot") or eq(u8, word, "token") or
            eq(u8, word, "grant") or eq(u8, word, "tool");
        if (!known or i == null) return .bad;
        const x = rest[0..i.?];
        const y = rest[i.? + 1 ..];
        assert(x.len + y.len + 1 == rest.len);
        assert(b.e.releases.len == 0);
        if (eq(u8, word, "screenshot")) {
            const l = switch (try b.k.link(x)) {
                .ok => |l| l,
                .err => |err| return .{ .err = err },
            };
            try b.shots.append(
                a,
                .{ .media = .{ .url = l.url, .sha256 = l.sha256 }, .caption = y },
            );
        } else if (eq(u8, word, "token")) {
            if (std.mem.indexOfScalar(u8, y, '_') != null) return .bad;
            const rgb = std.fmt.parseInt(u32, y, 16) catch return .bad;
            try b.tokens.append(a, .{ .name = x, .rgb = rgb });
        } else if (eq(u8, word, "grant")) {
            try b.grants.append(a, .{ .word = x, .reason = y });
        } else try b.tools.append(a, .{ .name = x, .description = y });
        return .ok;
    }

    /// The one release: grants in the manifest's request order, each with the listing's
    /// reason; the module (a plugin) or the folder's commit (a theme).
    fn release(
        b: *Builder,
        git: []const u8,
        m: *const packages.locate_mod.Manifest,
        version: store.Version,
        day: i32,
    ) Allocator.Error!Res(store.Release) {
        const a = b.k.a;
        var ordered: std.ArrayList(store.Grant) = .empty;
        for (m.requested) |r| {
            const g = for (b.grants.items) |g| {
                if (std.mem.eql(u8, g.word, r)) break g;
            } else return .{ .err = try std.fmt.allocPrint(
                a,
                LISTING ++ ": no `grant {s} <reason>` for the manifest's request",
                .{r},
            ) };
            try ordered.append(a, g);
        }
        for (b.grants.items) |g| {
            for (m.requested) |r| {
                if (std.mem.eql(u8, g.word, r)) break;
            } else return .{ .err = try std.fmt.allocPrint(
                a,
                LISTING ++ ": grant {s} is not requested by the manifest",
                .{g.word},
            ) };
        }
        // A process plugin may ship no container: the app has its own (`locate.SHIM`).
        const ships = m.shipsModule(b.k.ctx);
        const bytes = if (!ships) "" else switch (try platform.fs.read(b.k.ctx.io, a, m.module)) {
            .ok => |x| x,
            .err => |e| return .{
                .err = try std.fmt.allocPrint(a, "{s} (build the module first)", .{e}),
            },
        };
        const fetch = switch (try b.fetchOf(git, m)) {
            .ok => |f| f,
            .err => |e| return .{ .err = e },
        };
        assert(ordered.items.len == m.requested.len);
        return .{ .ok = .{
            .version = version,
            .fetch = fetch,
            .grants = ordered.items,
            .asset = if (bytes.len == 0) null else .{
                .bytes = std.math.cast(u32, bytes.len) orelse std.math.maxInt(u32),
                .day = day,
            },
            .tools = b.tools.items,
        } };
    }

    fn fetchOf(
        b: *Builder,
        git: []const u8,
        m: *const packages.locate_mod.Manifest,
    ) Allocator.Error!Res(store.Fetch) {
        assert(b.e.kind != .plugin or m.folder or m.module.len > 0);
        const a = b.k.a;
        const ctx = b.k.ctx;
        const dir = b.k.dir;
        if (b.e.kind == .plugin and !m.folder) {
            const module = m.module;
            const rel = if (std.mem.startsWith(u8, module, dir) and module.len > dir.len)
                std.mem.trimStart(u8, module[dir.len..], "/")
            else
                module;
            const l = switch (try b.k.link(rel)) {
                .ok => |l| l,
                .err => |e| return .{ .err = e },
            };
            return .{ .ok = .{ .url = .{ .url = l.url, .sha256 = l.sha256 } } };
        }
        const head = try gitHead(ctx, a, git, dir);
        return switch (b.k.urls) {
            .local => .{ .ok = .{ .git = .{
                .url = try std.fmt.allocPrint(a, "file://{s}", .{dir}),
                .commit = head orelse &ZERO_COMMIT,
            } } },
            .release => |r| .{ .ok = .{ .git = .{
                .url = r.repo orelse return .{
                    .err = "this release is a git commit: it needs its repository URL (--git)",
                },
                .commit = head orelse return .{ .err = "this release is a git commit: commit the folder first" },
            } } },
        };
    }
};

fn words(a: Allocator, rest: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, rest, ' ');
    while (it.next()) |w| try out.append(a, w);
    assert(out.items.len >= 1);
    assert(out.items.len == std.mem.count(u8, rest, " ") + 1);
    return out.items;
}

/// `next` on top of the releases `prev` (the index repository's current entry) lists: the
/// newest `RELEASES_MAX` versions, newest first; every other field is `next`'s.
pub fn merge(a: Allocator, prev: ?store.Entry, next: store.Entry) Allocator.Error!Res(store.Entry) {
    assert(next.releases.len == 1);
    const p = prev orelse return .{ .ok = next };
    if (!std.mem.eql(u8, p.publisher, next.publisher)) return .{ .err = try std.fmt.allocPrint(
        a,
        "publisher {s} is not the listing's ({s})",
        .{ next.publisher, p.publisher },
    ) };
    const newest = next.releases[0].version;
    if (p.releases.len > 0 and p.releases[0].version.order(newest) != .lt) {
        return .{ .err = try std.fmt.allocPrint(a, "{f} is not newer than the listed {f}", .{
            newest, p.releases[0].version,
        }) };
    }
    const n = @min(1 + p.releases.len, store.RELEASES_MAX);
    const rs = try a.alloc(store.Release, n);
    rs[0] = next.releases[0];
    @memcpy(rs[1..], p.releases[0 .. n - 1]);
    for (rs[1..], 0..) |r, i| assert(rs[i].version.order(r.version) == .gt);
    var out = next;
    out.releases = rs;
    return .{ .ok = out };
}

/// The commit checked out in `dir` (40 hex), if it is a git work tree.
fn gitHead(
    ctx: *const Context,
    a: Allocator,
    git: []const u8,
    dir: []const u8,
) Allocator.Error!?[]const u8 {
    assert(dir.len > 0);
    const r = try packages.git.output(ctx, a, &.{ git, "-C", dir, "rev-parse", "HEAD" });
    const head = switch (r) {
        .ok => |h| h,
        .err => return null,
    };
    assert(std.mem.trim(u8, head, &std.ascii.whitespace).len == head.len);
    return if (head.len == 40) head else null;
}
