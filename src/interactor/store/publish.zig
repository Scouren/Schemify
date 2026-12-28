//! Publishing the store index: an index repository checkout (`packages/<name>` files, optional
//! `revoked`) → the signed index plus a copy of every file it names, as the site serves them:
//! `index`, `assets/<sha256>` (release modules and program builds), `media/<sha256>` (icons,
//! banners, screenshots, README images, READMEs, changelogs). Every pinned file is fetched and
//! checked against its pin before anything is written, and every URL is rewritten under `base`, so
//! a reviewed file can never be swapped. A `git` release keeps its URL: the commit pins it. The
//! result is read back with the app's own verifier before it is written, `index` last. Run by the
//! owner's `tools/owner/store-publish`; nothing in the app calls it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ops = @import("store_ops.zig");
const signed = @import("../../entity/signed/signed.zig");
const store = ops.store;
const platform = ops.platform;
const Res = ops.Res;
const Ed25519 = std.crypto.sign.Ed25519;

/// Largest program build copied, bytes (an ngspice or VACASK archive).
const BUILD_MAX = 512 << 20;

/// One publish: the private seed and its key id, the checkout, the output directory, the URL
/// the directory is served at, the serial and the dates (`YYYY-MM-DD`).
pub const Job = struct {
    seed: [32]u8,
    key: u8,
    repo: []const u8,
    out: []const u8,
    base: []const u8,
    serial: u64,
    published: []const u8,
    expires: []const u8,
};

/// What a publish wrote.
pub const Done = struct { entries: usize, files: usize, revoked: usize };

/// The files being written: `(path, bytes)`, each path once.
const Bucket = struct {
    ctx: *const ops.Context,
    a: Allocator,
    base: []const u8,
    files: std.ArrayList([2][]const u8) = .empty,
    /// Why the last call answered `error.Refused`.
    why: []const u8 = "",

    const Err = error{ Refused, OutOfMemory };

    fn refuse(b: *Bucket, comptime fmt: []const u8, args: anytype) Err {
        b.why = try std.fmt.allocPrint(b.a, fmt, args);
        return error.Refused;
    }

    fn get(b: *Bucket, url: []const u8) Err![]u8 {
        return switch (try platform.http.get(b.ctx, b.a, url, null)) {
            .ok => |x| x,
            .err => |e| b.refuse("{s}: {s}", .{ url, e }),
        };
    }

    /// Keeps `bytes` as `<dir>/<sha256>`; its URL under the base.
    fn put(b: *Bucket, dir: []const u8, bytes: []const u8) Err![]const u8 {
        const rel = try std.fmt.allocPrint(
            b.a,
            "{s}/{s}",
            .{ dir, &std.fmt.bytesToHex(ops.sha256(bytes), .lower) },
        );
        for (b.files.items) |f| {
            if (std.mem.eql(u8, f[0], rel)) break;
        } else try b.files.append(b.a, .{ rel, bytes });
        return std.fmt.allocPrint(b.a, "{s}/{s}", .{ b.base, rel });
    }

    /// `url`'s bytes, which must hash to `sha256`, kept under `assets`.
    fn asset(b: *Bucket, url: []const u8, sha256: [32]u8) Err![]const u8 {
        const bytes = try b.get(url);
        if (bytes.len > BUILD_MAX) return b.refuse("{s}: over {d} MiB", .{ url, BUILD_MAX >> 20 });
        if (!std.mem.eql(u8, &ops.sha256(bytes), &sha256)) return b.refuse(
            "{s}: sha256 is not the listing's",
            .{url},
        );
        return b.put("assets", bytes);
    }

    /// A pinned image, checked as the app does (cap, pin, PNG).
    fn media(b: *Bucket, m: store.Media, cap: usize) Err!store.Media {
        return switch (try ops.media(b.ctx, b.a, &m, cap, null)) {
            .ok => |bytes| .{ .url = try b.put("media", bytes), .sha256 = m.sha256 },
            .err => |e| b.refuse("{s}", .{e}),
        };
    }

    /// A README or changelog: UTF-8 of at most `README_MAX` bytes.
    fn text(b: *Bucket, url: []const u8) Err![]const u8 {
        const bytes = try b.get(url);
        if (bytes.len > store.README_MAX) return b.refuse(
            "{s}: over {d} KiB",
            .{ url, store.README_MAX >> 10 },
        );
        if (!std.unicode.utf8ValidateSlice(bytes)) return b.refuse("{s}: not UTF-8", .{url});
        return bytes;
    }

    /// `e` with every pinned file kept and its URL the copy's.
    fn entry(b: *Bucket, e0: store.Entry) Err!store.Entry {
        assert(e0.releases.len > 0);
        var e = e0;
        const s = &e.shown;
        if (s.icon) |m| {
            s.icon = try b.media(m, store.ICON_MAX);
            if (!iconSize(b.files.items[b.files.items.len - 1][1])) {
                return b.refuse("{s}: the icon is not 256 x 256", .{m.url});
            }
        }
        if (s.banner) |m| s.banner = try b.media(m, store.BANNER_MAX);
        const shots = try b.a.dupe(store.Shot, s.screenshots);
        for (shots) |*x| x.media = try b.media(x.media, store.SHOT_MAX);
        s.screenshots = shots;
        const old = s.images;
        const images = try b.a.dupe(store.Media, s.images);
        for (images) |*m| m.* = try b.media(m.*, store.SHOT_MAX);
        s.images = images;
        if (s.changelog) |u| s.changelog = try b.put("media", try b.text(u));
        if (e.readme) |u| e.readme = try b.put(
            "media",
            try moved(b.a, u, try b.text(u), old, images),
        );
        const releases = try b.a.dupe(store.Release, e.releases);
        for (releases) |*r| {
            switch (r.fetch) {
                .url => |u| r.fetch.url.url = try b.asset(u.url, u.sha256),
                .git => {},
            }
            const builds = try b.a.dupe(store.Build, r.builds);
            for (builds) |*x| x.url = try b.asset(x.url, x.sha256);
            r.builds = builds;
            if (r.source) |*x| x.url = try b.asset(x.url, x.sha256);
        }
        e.releases = releases;
        return e;
    }
};

/// Whether a PNG's header says 256 x 256.
fn iconSize(png: []const u8) bool {
    if (png.len < 24) return false;
    const w = std.mem.readInt(u32, png[16..20], .big);
    const h = std.mem.readInt(u32, png[20..24], .big);
    return w == store.ICON_PX and h == store.ICON_PX;
}

/// The README `text` at `url` with each image alone on its line that resolves to a listed
/// image pointing at that image's copy; every other line unchanged.
fn moved(
    a: Allocator,
    url: []const u8,
    text: []const u8,
    old: []const store.Media,
    new: []const store.Media,
) Allocator.Error![]const u8 {
    assert(old.len == new.len);
    var out: std.ArrayList(u8) = .empty;
    var it = store.lines(text);
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        const at = if (std.mem.startsWith(u8, t, "![") and std.mem.endsWith(u8, t, ")"))
            std.mem.lastIndexOf(u8, t, "](")
        else
            null;
        const to = if (at) |i| blk: {
            const abs = (try store.resolve(a, url, t[i + 2 .. t.len - 1])) orelse break :blk null;
            for (old, new) |o, n| if (std.mem.eql(u8, o.url, abs)) break :blk n.url;
            break :blk null;
        } else null;
        if (to) |u| try out.print(
            a,
            "{s}]({s})\n",
            .{ t[0..at.?], u },
        ) else try out.print(a, "{s}\n", .{line});
    }
    return out.items;
}

/// Publishes `job`; on a refusal nothing is written.
pub fn publish(ctx: *const ops.Context, a: Allocator, job: Job) Allocator.Error!Res(Done) {
    if (job.key == store.PREVIEW_KEY) return .{ .err = "key id 0 is the unsigned preview's" };
    const base = std.mem.trimEnd(u8, job.base, "/");
    if (!std.mem.startsWith(u8, base, "https://") and !std.mem.startsWith(u8, base, "file://")) {
        return .{ .err = "the base URL is https:// (or file:// for a test)" };
    }
    const from = signed.day(job.published) orelse return .{ .err = "published: YYYY-MM-DD" };
    const to = signed.day(job.expires) orelse return .{ .err = "expires: YYYY-MM-DD" };
    if (job.serial == 0 or to < from) return .{
        .err = "serial 1 or more; expires not before published",
    };
    const pair = Ed25519.KeyPair.generateDeterministic(job.seed) catch
        return .{ .err = "not an ed25519 seed" };

    assert(job.out.len > 0);
    assert(job.repo.len > 0);
    var b: Bucket = .{ .ctx = ctx, .a = a, .base = base };
    const entries = switch (try listings(&b, job.repo)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const gone = switch (try revoked(ctx, a, 32, job.repo)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    const commits = switch (try revoked(ctx, a, 20, job.repo)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    const index: store.Index = .{
        .serial = job.serial,
        .published_day = from,
        .expires_day = to,
        .entries = entries,
        .revoked = gone,
        .revoked_commits = commits,
        .key = job.key,
    };
    var w: std.Io.Writer.Allocating = .init(a);
    store.body(&index, &w.writer) catch return error.OutOfMemory;
    const body = w.written();
    const text = signed.sign(pair, body, try a.alloc(u8, body.len + 139));
    // The app's own verifier reads it back: only what verifies is written.
    var e: store.Error = undefined;
    const key: store.Key = .{ .id = job.key, .public = pair.public_key.toBytes() };
    _ = store.verify(a, text, &.{key}, @as(i64, from) * 86_400, &e) catch |r| return .{
        .err = try std.fmt.allocPrint(
            a,
            "the index would not verify: {s}",
            .{try ops.refusal(a, r, e)},
        ),
    };
    for (b.files.items) |f| {
        const at = try std.fs.path.join(a, &.{ job.out, f[0] });
        if (try platform.fs.writeAtomic(ctx.io, a, at, f[1])) |why| return .{ .err = why };
    }
    const at = try std.fs.path.join(a, &.{ job.out, "index" });
    if (try platform.fs.writeAtomic(ctx.io, a, at, text)) |why| return .{ .err = why };
    return .{
        .ok = .{ .entries = entries.len, .files = b.files.items.len, .revoked = gone.len + commits.len },
    };
}

/// Every listing of the checkout `repo`, its files kept in `b` and its URLs the copies'.
fn listings(b: *Bucket, repo: []const u8) Allocator.Error!Res([]const store.Entry) {
    assert(repo.len > 0);
    const a = b.a;
    var entries: std.ArrayList(store.Entry) = .empty;
    for (try names(b.ctx, a, repo)) |n| {
        const path = try std.fs.path.join(a, &.{ repo, "packages", n });
        const text = switch (try platform.fs.read(b.ctx.io, a, path)) {
            .ok => |t| t,
            .err => |e| return .{ .err = e },
        };
        var e: store.Error = undefined;
        const one = store.entryFile(a, text, &e) catch |r| return .{ .err = try std.fmt.allocPrint(
            a,
            "packages/{s}: {s}",
            .{ n, try ops.refusal(a, r, e) },
        ) };
        if (!std.mem.eql(u8, one.name, n)) return .{ .err = try std.fmt.allocPrint(
            a,
            "packages/{s}: lists entry {s}",
            .{ n, one.name },
        ) };
        try entries.append(a, b.entry(one) catch |r| switch (r) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return .{
                .err = try std.fmt.allocPrint(a, "packages/{s}: {s}", .{ n, b.why }),
            },
        });
    }
    if (entries.items.len > store.ENTRIES_MAX) return .{ .err = "more than 1024 packages" };
    return .{ .ok = entries.items };
}

/// The files of `packages/`, sorted, hidden ones left out.
fn names(
    ctx: *const ops.Context,
    a: Allocator,
    repo: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const dir = try std.fs.path.join(a, &.{ repo, "packages" });
    const d = std.Io.Dir.cwd().openDir(ctx.io, dir, .{ .iterate = true }) catch return out.items;
    defer d.close(ctx.io);
    var it = d.iterate();
    while (it.next(ctx.io) catch null) |f| {
        if (f.kind == .file and f.name[0] != '.') try out.append(a, try a.dupe(u8, f.name));
    }
    std.mem.sortUnstable([]const u8, out.items, {}, ops.less);
    return out.items;
}

/// The `revoked` file's entries of `n` bytes (32: module sha256s, 20: git commits), ascending,
/// each once. A line that is neither is refused, so a typo never publishes as "not revoked".
fn revoked(
    ctx: *const ops.Context,
    a: Allocator,
    comptime size: usize,
    repo: []const u8,
) Allocator.Error!Res([]const [size]u8) {
    const text = switch (try platform.fs.read(
        ctx.io,
        a,
        try std.fs.path.join(a, &.{ repo, "revoked" }),
    )) {
        .ok => |t| t,
        .err => "",
    };
    var out: std.ArrayList([size]u8) = .empty;
    var it = store.lines(text);
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0) continue;
        if (signed.unhex(32, l) == null and signed.unhex(20, l) == null) return .{
            .err = try std.fmt.allocPrint(a, "revoked: {s}: no sha256 and no git commit", .{l}),
        };
        try out.append(a, signed.unhex(size, l) orelse continue);
    }
    std.mem.sortUnstable([size]u8, out.items, {}, lessHash(size));
    var n: usize = 0;
    for (out.items) |h| {
        if (n > 0 and std.mem.eql(u8, &out.items[n - 1], &h)) continue;
        out.items[n] = h;
        n += 1;
    }
    assert(n <= out.items.len);
    return .{ .ok = out.items[0..n] };
}

fn lessHash(comptime size: usize) fn (void, [size]u8, [size]u8) bool {
    return struct {
        fn f(_: void, x: [size]u8, y: [size]u8) bool {
            return std.mem.lessThan(u8, &x, &y);
        }
    }.f;
}
