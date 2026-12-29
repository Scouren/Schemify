//! The store overlay's media jobs: a picked page's README and changelog with its icon, banner,
//! screenshots and listed README images, and the icons of every listed item, each fetched on a lent
//! task through `media.zig` (sha-checked, kept in the state directory's `store-media` cache) and
//! handed to the editor's store rows (`page_md`, `page_media`, `icons`) when done. A task copies
//! the index rows it reads, so a refresh that drops the index under it is safe. Allocation failure
//! is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const store_ops = @import("store_ops.zig");
const platform = @import("../platform/platform.zig");
const editor = @import("../commands/editor.zig");
const overlay = @import("overlay.zig");
const shipped = @import("shipped.zig");

const media = store_ops.media_mod;
const Session = overlay.Session;
const Job = overlay.Job;
const Editor = editor.Editor;

/// A page job's result: the item, its README and changelog and its fetched images.
pub const Paged = struct {
    name: []const u8,
    md: []const u8,
    log: []const u8 = "",
    media: []const store.Fetched = &.{},
};
/// An icons job's result.
pub const Icons = []const store.Fetched;

/// Fetches the page of listed item `name` (README and images), replacing any page job.
pub fn startPage(s: *Session, e: *Editor, name: []const u8) Allocator.Error!void {
    const it = store.items.byNameIn(e.store.items, name) orelse return;
    if (it.have == .builtin) return shippedPage(s, e, it.name);
    const entry = it.entry orelse return;
    if (s.page) |old| s.drop(old);
    const j = try s.job_(Paged);
    const a = j.arena.allocator();
    j.out = .{ .name = try a.dupe(u8, name), .md = "" };
    s.page = j;
    const url = if (entry.readme) |u| try a.dupe(u8, try s.setup.policy.rewrite(a, u)) else null;
    var shown = try media.ownShown(a, &entry.shown);
    if (shown.icon) |*m| m.url = try s.setup.policy.rewrite(a, m.url);
    if (shown.changelog) |u| shown.changelog = try s.setup.policy.rewrite(a, u);
    if (shown.banner) |*m| m.url = try s.setup.policy.rewrite(a, m.url);
    for (@constCast(shown.screenshots)) |*x| x.media.url = try s.setup.policy.rewrite(a, x.media.url);
    for (@constCast(shown.images)) |*m| m.url = try s.setup.policy.rewrite(a, m.url);
    assert(shown.screenshots.len == entry.shown.screenshots.len);
    s.spawn(j, pageTask, .{ j, &s.ctx, url, shown, try cacheDir(s, a) });
}

/// Fetches the icons of catalogue `x`'s entries, replacing any icons job.
pub fn startIcons(s: *Session, x: *const store.Index) Allocator.Error!void {
    if (s.icons) |old| s.drop(old);
    s.icons_of = x;
    const j = try s.job_(Icons);
    const a = j.arena.allocator();
    var list: std.ArrayList(store.Media) = .empty;
    for (x.entries) |en| if (en.shown.icon) |m| {
        var own = try media.ownMedia(a, m);
        own.url = try s.setup.policy.rewrite(a, own.url);
        try list.append(a, own);
    };
    assert(list.items.len <= x.entries.len);
    j.out = &.{};
    s.icons = j;
    s.spawn(j, iconsTask, .{ j, &s.ctx, list.items, try cacheDir(s, a) });
}

/// Hands a finished page or icons job's rows to the editor (the previous job's arena goes).
pub fn poll(s: *Session, e: *Editor) Allocator.Error!void {
    if (s.page) |j| if (j.done.load(.acquire)) {
        s.finish(j);
        s.page = null;
        if (s.shown_page) |old| s.drop(old);
        s.shown_page = j;
        e.store.page_name = j.out.name;
        e.store.page_md = j.out.md;
        e.store.page_log = j.out.log;
        e.store.page_media = j.out.media;
        e.flags.ui_stale = true;
    };
    if (s.icons) |j| if (j.done.load(.acquire)) {
        s.finish(j);
        s.icons = null;
        if (s.shown_icons) |old| s.drop(old);
        s.shown_icons = j;
        e.store.icons = try std.mem.concat(
            j.arena.allocator(),
            store.Fetched,
            &.{ s.page_icons, j.out },
        );
        e.flags.ui_stale = true;
    };
    assert(s.page == null or s.page != s.shown_page);
}

/// Shows the shipped page of built-in `name`: already read, so nothing is fetched.
fn shippedPage(s: *Session, e: *Editor, name: []const u8) void {
    const p = shipped.find(s.pages, name) orelse return;
    if (s.page) |old| s.drop(old);
    s.page = null;
    e.store.page_name = p.name;
    e.store.page_md = p.readme;
    e.store.page_log = p.changelog;
    e.store.page_media = &.{};
    e.flags.ui_stale = true;
}

/// Where fetched store media is kept by hash; null without a state directory.
fn cacheDir(s: *const Session, a: Allocator) Allocator.Error!?[]const u8 {
    if (s.setup.state.len == 0) return null;
    return try std.fs.path.join(a, &.{ s.setup.state, "store-media" });
}

fn pageTask(
    j: *Job(Paged),
    ctx: *const platform.Context,
    url: ?[]const u8,
    shown: store.Shown,
    cache: ?[]const u8,
) void {
    defer j.done.store(true, .release);
    const oom: media.Page = .{ .md = "*The README did not load: out of memory*", .media = &.{} };
    // tidy: allow(swallowed-error) out of memory is the page's text, as a failed fetch is
    const p = media.page(ctx, j.arena.allocator(), url, &shown, cache) catch oom;
    j.out.md = p.md;
    j.out.log = p.log;
    j.out.media = p.media;
}

fn iconsTask(
    j: *Job(Icons),
    ctx: *const platform.Context,
    list: []const store.Media,
    cache: ?[]const u8,
) void {
    defer j.done.store(true, .release);
    // tidy: allow(swallowed-error) out of memory shows the letters, as a failed fetch does
    j.out = media.icons(ctx, j.arena.allocator(), list, cache) catch &.{};
}
