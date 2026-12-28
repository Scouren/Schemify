//! The store index mirror for an air-gapped site: a signed index URL in → the index copied byte for
//! byte plus every asset it lists, laid out by origin under one directory, and the policy lines
//! that point the app at it. Verbatim, never re-signed: the mirror host can withhold packages but
//! never add or change one.
//!
//! Layout under `out`: `index`; `files/<host>/<path>` for an `https://<host>/<path>` asset,
//! README or git repository (a bare `--mirror` clone); `files/local/<path>` for `file:///`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ops = @import("store_ops.zig");
const gitOut = ops.packages.git.output;
const store = ops.store;
const platform = ops.platform;
const Res = ops.Res;
const Context = ops.Context;

/// What `mirror` copied: assets, READMEs and repositories; the policy lines for the site's
/// workstations (`force store_index`, one `mirror` per origin); the index's last valid day.
pub const Mirrored = struct {
    files: usize,
    policy: []const []const u8,
    expires: [10]u8,
};

/// One mirror run: the git program, the index URL, the keys it must verify against at
/// `now` (seconds since 1970), the output directory and the URL workstations reach it at.
pub const Job = struct {
    git: []const u8 = "git",
    index_url: []const u8,
    keys: []const store.Key,
    out: []const u8,
    base: []const u8,
    now: i64,
};

/// Mirrors the index at `index_url` (verified against `keys` at `now`) and everything it
/// lists into `out`; `base` is the URL the workstations reach `out` at. A failed run leaves
/// the previous `out/index` in place (the index is written last).
pub fn mirror(ctx: *const Context, a: Allocator, job: Job) Allocator.Error!Res(Mirrored) {
    assert(
        std.mem.startsWith(u8, job.base, "https://") or std.mem.startsWith(u8, job.base, "file://"),
    );
    const base = std.mem.trimEnd(u8, job.base, "/");
    const bytes = switch (try platform.http.get(ctx, a, job.index_url, null)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    if (!std.unicode.utf8ValidateSlice(bytes)) return .{ .err = "the index is not UTF-8" };
    var e: store.Error = undefined;
    const index = store.verify(a, bytes, job.keys, job.now, &e) catch |r| return .{
        .err = try std.fmt.allocPrint(a, "the index: {s}", .{try ops.refusal(a, r, e)}),
    };
    var origins: std.ArrayList([]const u8) = .empty;
    var files: usize = 0;
    for (index.entries) |*entry| {
        if (try mirrorEntry(ctx, a, &job, &origins, entry, &files)) |err| return .{ .err = err };
    }
    // The index last, byte for byte: a half-done run never points the site at missing files.
    const at = try std.fs.path.join(a, &.{ job.out, "index" });
    if (try platform.fs.writeAtomic(ctx.io, a, at, bytes)) |x| return .{ .err = x };
    var policy: std.ArrayList([]const u8) = .empty;
    try policy.append(a, try std.fmt.allocPrint(a, "force store_index \"{s}/index\"", .{base}));
    for (origins.items) |o| try policy.append(a, try std.fmt.allocPrint(
        a,
        "mirror {s} {s}/files/{s}/",
        .{ o, base, dirOf(o) },
    ));
    assert(policy.items.len == origins.items.len + 1);
    return .{ .ok = .{ .files = files, .policy = policy.items, .expires = index.expires() } };
}

// ---- private ----

/// Copies every release of `entry` (its fetch, a program's source, then its per-platform
/// builds) and its pages, counting each file into `files`. Null, or the error text.
fn mirrorEntry(
    ctx: *const Context,
    a: Allocator,
    job: *const Job,
    origins: *std.ArrayList([]const u8),
    entry: *const store.Entry,
    files: *usize,
) Allocator.Error!?[]const u8 {
    assert(entry.name.len > 0);
    for (entry.releases) |r| {
        var list: std.ArrayList(store.Fetch) = .empty;
        try list.append(a, r.fetch);
        if (r.source) |x| try list.append(a, .{ .url = .{ .url = x.url, .sha256 = x.sha256 } });
        for (r.builds) |b| try list.append(a, .{ .url = .{ .url = b.url, .sha256 = b.sha256 } });
        for (list.items) |fetch| {
            if (try copyRelease(ctx, a, job, origins, entry.name, fetch)) |err| return err;
            files.* += 1;
        }
    }
    var pages: std.ArrayList([]const u8) = .empty;
    const s = &entry.shown;
    if (entry.readme) |u| try pages.append(a, u);
    if (s.changelog) |u| try pages.append(a, u);
    if (s.icon) |m| try pages.append(a, m.url);
    if (s.banner) |m| try pages.append(a, m.url);
    for (s.screenshots) |x| try pages.append(a, x.media.url);
    for (s.images) |m| try pages.append(a, m.url);
    // The app checks each image against its pin again when it shows it.
    for (pages.items) |u| {
        const dest = switch (try local(a, job.out, u, origins)) {
            .ok => |d| d,
            .err => |x| return x,
        };
        const got = switch (try platform.http.get(ctx, a, u, null)) {
            .ok => |b| b,
            .err => |x| return x,
        };
        if (try platform.fs.writeAtomic(ctx.io, a, dest, got)) |x| return x;
        files.* += 1;
    }
    return null;
}

/// One release: a url asset fetched and checked against its sha, or a git mirror holding
/// the commit. Null, or the error text.
fn copyRelease(
    ctx: *const Context,
    a: Allocator,
    job: *const Job,
    origins: *std.ArrayList([]const u8),
    name: []const u8,
    fetch: store.Fetch,
) Allocator.Error!?[]const u8 {
    const git = job.git;
    const out = job.out;
    assert(name.len > 0);
    const u = switch (fetch) {
        inline else => |f| f.url,
    };
    assert(store.url(u));
    const dest = switch (try local(a, out, u, origins)) {
        .ok => |d| d,
        .err => |x| return x,
    };
    switch (fetch) {
        .url => |f| {
            const got = switch (try platform.http.get(ctx, a, f.url, null)) {
                .ok => |b| b,
                .err => |x| return x,
            };
            if (!std.mem.eql(u8, &ops.sha256(got), &f.sha256)) return try std.fmt.allocPrint(
                a,
                "{s}: {s}: the sha256 differs from the index",
                .{ name, f.url },
            );
            return platform.fs.writeAtomic(ctx.io, a, dest, got);
        },
        .git => |g| if (try clone(ctx, a, git, g.url, dest, g.commit)) |why| {
            return try std.fmt.allocPrint(a, "{s}: {s}: {s}", .{ name, g.url, why });
        },
    }
    return null;
}

/// `url`'s origin (`https://host/` or `file:///`) and the rest of its path.
const Split = struct { origin: []const u8, rest: []const u8 };

fn split(a: Allocator, url: []const u8) Allocator.Error!Res(Split) {
    var s: Split = undefined;
    if (std.mem.startsWith(u8, url, "file:///")) {
        s = .{ .origin = "file:///", .rest = url["file:///".len..] };
    } else if (std.mem.startsWith(u8, url, "https://")) {
        const r = url["https://".len..];
        const i = std.mem.indexOfScalar(u8, r, '/') orelse
            return .{ .err = try std.fmt.allocPrint(a, "{s}: no path", .{url}) };
        s = .{ .origin = url[0 .. "https://".len + i + 1], .rest = r[i + 1 ..] };
    } else return .{ .err = try std.fmt.allocPrint(a, "{s}: not https:// or file:///", .{url}) };
    var plain = s.rest.len > 0;
    var it = std.mem.splitScalar(u8, s.rest, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) plain = false;
    }
    if (!plain) return .{ .err = try std.fmt.allocPrint(a, "{s}: not a plain path", .{url}) };
    assert(std.mem.endsWith(u8, s.origin, "/"));
    assert(s.origin.len + s.rest.len == url.len);
    return .{ .ok = s };
}

/// The directory an origin's files land in: its host, or `local` for `file:///`.
fn dirOf(origin: []const u8) []const u8 {
    if (std.mem.eql(u8, origin, "file:///")) return "local";
    assert(std.mem.startsWith(u8, origin, "https://"));
    return std.mem.trimEnd(u8, origin["https://".len..], "/");
}

/// Where `url` lands under `out`, noting its origin.
fn local(
    a: Allocator,
    out: []const u8,
    url: []const u8,
    origins: *std.ArrayList([]const u8),
) Allocator.Error!Res([]const u8) {
    const s = switch (try split(a, url)) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    assert(out.len > 0);
    const dest = try std.fs.path.join(a, &.{ out, "files", dirOf(s.origin), s.rest });
    assert(std.mem.startsWith(u8, dest, out));
    for (origins.items) |o| {
        if (std.mem.eql(u8, o, s.origin)) break;
    } else try origins.append(a, s.origin);
    return .{ .ok = dest };
}

/// A bare mirror of `url` at `dest` (fetched again when it exists) holding `commit`.
/// Null, or why not.
fn clone(
    ctx: *const Context,
    a: Allocator,
    git: []const u8,
    url: []const u8,
    dest: []const u8,
    commit: []const u8,
) Allocator.Error!?[]const u8 {
    assert(commit.len == 40);
    assert(std.mem.indexOf(u8, dest, "files") != null);
    const head = try std.fs.path.join(a, &.{ dest, "HEAD" });
    const fetched = if (platform.fs.exists(ctx.io, head))
        try gitOut(ctx, a, &.{ git, "-C", dest, "remote", "update", "--prune" })
    else blk: {
        std.Io.Dir.cwd().createDirPath(ctx.io, std.fs.path.dirname(dest).?) catch |e|
            return platform.osText(e);
        break :blk try gitOut(ctx, a, &.{ git, "clone", "--quiet", "--mirror", url, dest });
    };
    if (fetched == .err) return fetched.err;
    const rev = try std.fmt.allocPrint(a, "{s}^{{commit}}", .{commit});
    if (try gitOut(ctx, a, &.{ git, "-C", dest, "cat-file", "-e", rev }) == .err) {
        return try std.fmt.allocPrint(a, "commit {s} is not in the repository", .{commit});
    }
    return null;
}
