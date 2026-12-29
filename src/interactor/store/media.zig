//! A listing's README and media: the index pins each icon, banner, screenshot and README image by
//! URL and sha256 → its bytes, fetched once with curl and kept in a cache by hash, refused unless
//! they hash to the pin and fit their cap. Only PNG is shown (the app decodes no JPEG yet).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ops = @import("store_ops.zig");
const store = ops.store;
const platform = ops.platform;
const Res = ops.Res;

const PNG = "\x89PNG\r\n\x1a\n";

/// The bytes of `m`, at most `cap`: from `cache/<sha256>` when it holds them, else fetched,
/// checked and kept there (`cache` null: not kept).
pub fn media(
    ctx: *const ops.Context,
    a: Allocator,
    m: *const store.Media,
    cap: usize,
    cache: ?[]const u8,
) Allocator.Error!Res([]u8) {
    assert(cap > 0);
    const name = std.fmt.bytesToHex(m.sha256, .lower);
    const kept = if (cache) |c| try std.fs.path.join(a, &.{ c, &name }) else null;
    if (kept) |p| switch (try platform.fs.read(ctx.io, a, p)) {
        .ok => |b| if (b.len <= cap and std.mem.eql(u8, &ops.sha256(b), &m.sha256)) {
            return .{ .ok = b };
        },
        .err => {},
    };
    const bytes = switch (try platform.http.get(ctx, a, m.url, null)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    const why: ?[]const u8 = if (bytes.len > cap)
        try std.fmt.allocPrint(a, "over {d} KiB", .{cap >> 10})
    else if (!std.mem.eql(u8, &ops.sha256(bytes), &m.sha256))
        "sha256 is not the index's"
    else if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff"))
        "JPEG is not shown yet (PNG only)"
    else if (!std.mem.startsWith(u8, bytes, PNG))
        "not a PNG"
    else
        null;
    if (why) |w| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ m.url, w }) };
    // A cache that cannot be written only costs a refetch.
    if (kept) |p| _ = try platform.fs.writeAtomic(ctx.io, a, p, bytes);
    assert(bytes.len <= cap);
    return .{ .ok = bytes };
}

/// The README at `url`: at most `README_MAX` bytes of UTF-8.
fn fetchText(ctx: *const ops.Context, a: Allocator, url: []const u8) Allocator.Error!Res([]u8) {
    assert(url.len > 0);
    const bytes = switch (try platform.http.get(ctx, a, url, null)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    if (bytes.len > store.README_MAX) return .{ .err = "the README is over 65536 bytes" };
    if (!std.unicode.utf8ValidateSlice(bytes)) return .{ .err = "the README is not UTF-8" };
    assert(bytes.len <= store.README_MAX);
    return .{ .ok = bytes };
}

/// The README at `url` for the overlay, with its images and plot fences replaced by one
/// muted line each (`store.inert`).
pub fn readme(ctx: *const ops.Context, a: Allocator, url: []const u8) Allocator.Error!Res([]u8) {
    const text = switch (try fetchText(ctx, a, url)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    assert(text.len <= store.README_MAX);
    const out = try store.inert(a, text);
    assert(out.len == 0 or out[out.len - 1] == '\n');
    return .{ .ok = out };
}

/// The README at `url` as `readme` gives it, except that an image alone on its line whose
/// URL is one of `images` points at that image's media key; also the images to fetch.
pub fn readmeWith(
    ctx: *const ops.Context,
    a: Allocator,
    url: []const u8,
    images: []const store.Media,
) Allocator.Error!Res(store.inert_mod.Listed) {
    const text = switch (try fetchText(ctx, a, url)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    assert(text.len <= store.README_MAX);
    const l = try store.listed(a, text, url, images);
    assert(l.used.len <= std.mem.count(u8, text, "\n") + 1);
    return .{ .ok = l };
}

/// What a store page shows (`page`): its README and changelog ("": none) and the images it fetched.
pub const Page = struct { md: []const u8, log: []const u8 = "", media: []const store.Fetched };

/// The store page of `shown` (its README at `url`, none: null): the README as `readmeWith`
/// gives it, its changelog, and its icon, banner, screenshots and listed README images fetched
/// through `media` (one that fails is left out: its line shows the alt text). In `a`; `shown` must
/// stay valid while this runs (`ownShown`).
pub fn page(
    ctx: *const ops.Context,
    a: Allocator,
    url: ?[]const u8,
    shown: *const store.Shown,
    cache: ?[]const u8,
) Allocator.Error!Page {
    var md: []const u8 = "";
    var used: []const store.Media = &.{};
    if (url) |u| switch (try readmeWith(ctx, a, u, shown.images)) {
        .ok => |l| {
            md = l.text;
            used = l.used;
        },
        .err => |why| md = try std.fmt.allocPrint(a, "*The README did not load: {s}*", .{why}),
    };
    var out: std.ArrayList(store.Fetched) = .empty;
    if (shown.icon) |*m| try fetchInto(ctx, a, &out, m, store.ICON_MAX, cache);
    if (shown.banner) |*m| try fetchInto(ctx, a, &out, m, store.BANNER_MAX, cache);
    for (shown.screenshots) |*x| try fetchInto(ctx, a, &out, &x.media, store.SHOT_MAX, cache);
    for (used) |*m| try fetchInto(ctx, a, &out, m, store.SHOT_MAX, cache);
    assert(out.items.len <= 2 + shown.screenshots.len + used.len);
    // One that does not load is not there: the page lists the releases then.
    const log = if (shown.changelog) |u| switch (try readme(ctx, a, u)) {
        .ok => |t| t,
        .err => "",
    } else "";
    return .{ .md = md, .log = newest(log), .media = out.items };
}

/// The newest entries of a changelog: a long history is cut at a line.
pub fn newest(log: []const u8) []const u8 {
    const most = store.README_MAX / 4;
    if (log.len <= most) return log;
    return log[0 .. std.mem.lastIndexOfScalar(u8, log[0..most], '\n') orelse 0];
}

/// The listed `icons` fetched through `media` (one that fails is left out), in `a`.
pub fn icons(
    ctx: *const ops.Context,
    a: Allocator,
    list: []const store.Media,
    cache: ?[]const u8,
) Allocator.Error![]const store.Fetched {
    var out: std.ArrayList(store.Fetched) = .empty;
    for (list) |*m| try fetchInto(ctx, a, &out, m, store.ICON_MAX, cache);
    assert(out.items.len <= list.len);
    return out.items;
}

fn fetchInto(
    ctx: *const ops.Context,
    a: Allocator,
    out: *std.ArrayList(store.Fetched),
    m: *const store.Media,
    cap: usize,
    cache: ?[]const u8,
) Allocator.Error!void {
    const bytes = switch (try media(ctx, a, m, cap, cache)) {
        .ok => |b| b,
        .err => return,
    };
    const key = store.mediaKey(m);
    try out.append(a, .{ .key = try a.dupe(u8, &key), .bytes = bytes });
}

/// `s`'s media rows copied into `a`, for a task that outlives the index they borrow.
pub fn ownShown(a: Allocator, s: *const store.Shown) Allocator.Error!store.Shown {
    var out: store.Shown = .{};
    if (s.icon) |m| out.icon = try ownMedia(a, m);
    if (s.banner) |m| out.banner = try ownMedia(a, m);
    if (s.changelog) |u| out.changelog = try a.dupe(u8, u);
    const shots = try a.alloc(store.Shot, s.screenshots.len);
    for (shots, s.screenshots) |*d, x| d.* = .{ .media = try ownMedia(a, x.media), .caption = "" };
    out.screenshots = shots;
    const images = try a.alloc(store.Media, s.images.len);
    for (images, s.images) |*d, m| d.* = try ownMedia(a, m);
    out.images = images;
    assert(out.images.len == s.images.len);
    return out;
}

/// `m` with its URL copied into `a`.
pub fn ownMedia(a: Allocator, m: store.Media) Allocator.Error!store.Media {
    return .{ .url = try a.dupe(u8, m.url), .sha256 = m.sha256 };
}

/// The largest docs-page picture read, bytes.
const PICTURE_MAX = 16 << 20;

/// The bytes of docs-page picture `rel` in project `root`, at most `PICTURE_MAX`; null when
/// `rel` breaks the plugin ABI's path rule (so a page cannot read outside its project) or the
/// file cannot be read.
pub fn picture(
    ctx: *const ops.Context,
    a: Allocator,
    root: []const u8,
    rel: []const u8,
) Allocator.Error!?[]u8 {
    if (!projectRelative(rel) or root.len == 0) return null;
    const path = try std.fs.path.join(a, &.{ root, rel });
    assert(std.mem.startsWith(u8, path, root));
    const cwd = std.Io.Dir.cwd();
    return cwd.readFileAlloc(ctx.io, path, a, .limited(PICTURE_MAX)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null, // missing, unreadable or too large: the alt text shows
    };
}

/// A project-relative path: no leading `/`, no `\`, `:` or NUL, no empty, `.` or `..`
/// segment.
fn projectRelative(rel: []const u8) bool {
    if (rel.len == 0 or rel.len > 4096) return false;
    if (std.mem.indexOfAny(u8, rel, "\\:\x00") != null) return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    assert(rel[0] != '/');
    return true;
}

test "pictures stay inside the project" {
    for ([_][]const u8{ "/etc/passwd", "../x.png", "a/../../b", "a//b", "./a", "c:\\x", "" }) |p| {
        try std.testing.expect(!projectRelative(p));
    }
    try std.testing.expect(projectRelative("docs/img/a.png"));
}
