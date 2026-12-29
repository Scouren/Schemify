//! The store pages of what ships with the app: each built-in's directory beside the app's Python
//! (`share/schemify/python/<shipped>`) holds its `icon.png`, `README.md` and `CHANGELOG.md`, read
//! once when the session starts. The index lists none of these, so they are the only source of a
//! built-in's logo, page and version. A file that is missing or too large is left out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const packages = @import("../packages/packages.zig");
const store_ops = @import("store_ops.zig");
const platform = @import("../platform/platform.zig");

/// One built-in's page, texts and bytes in the caller's arena.
pub const Page = struct {
    name: []const u8,
    summary: []const u8,
    /// Part of the app: never turned off here.
    always: bool,
    categories: []const []const u8,
    /// What it asks for, and why.
    asks: []const store.Grant = &.{},
    /// Its CHANGELOG's first version ("" none).
    version: []const u8 = "",
    icon: ?store.Media = null,
    png: []const u8 = "",
    readme: []const u8 = "",
    changelog: []const u8 = "",
};

/// The pages of every built-in, from the first of `pydirs` that holds its directory.
pub fn read(ctx: *const platform.Context, a: Allocator, pydirs: []const []const u8) Allocator.Error![]const Page {
    const out = try a.alloc(Page, packages.builtin.TABLE.len + packages.builtin.PARTS.len);
    for (out[0..packages.builtin.TABLE.len], &packages.builtin.TABLE) |*p, *b| {
        const asks = try a.alloc(store.Grant, b.requested.len);
        for (asks, b.requested, b.why) |*g, word, why| g.* = .{ .word = word, .reason = why };
        p.* = .{
            .name = b.name,
            .summary = b.summary,
            .always = false,
            .categories = b.categories,
            .asks = asks,
        };
        try fill(ctx, a, pydirs, b.shipped, p);
    }
    for (out[packages.builtin.TABLE.len..], &packages.builtin.PARTS) |*p, *b| {
        p.* = .{
            .name = b.name,
            .summary = b.summary,
            .always = true,
            .categories = b.categories,
        };
        try fill(ctx, a, pydirs, b.shipped, p);
    }
    return out;
}

/// The page of built-in `name`.
pub fn find(pages: []const Page, name: []const u8) ?*const Page {
    for (pages) |*p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// The pages' icons as the presenter and the view look them up.
pub fn icons(a: Allocator, pages: []const Page) Allocator.Error![]const store.Fetched {
    var out: std.ArrayList(store.Fetched) = .empty;
    for (pages) |*p| if (p.icon) |*m| {
        const key = store.mediaKey(m);
        try out.append(a, .{ .key = try a.dupe(u8, &key), .bytes = p.png });
    };
    assert(out.items.len <= pages.len);
    return out.items;
}

fn fill(
    ctx: *const platform.Context,
    a: Allocator,
    pydirs: []const []const u8,
    shipped: []const u8,
    p: *Page,
) Allocator.Error!void {
    assert(p.name.len > 0);
    if (shipped.len == 0) return;
    const dir = for (pydirs) |py| {
        const d = try std.fs.path.join(a, &.{ py, shipped });
        if (platform.fs.isDir(ctx.io, d)) break d;
    } else return;
    const png = try text(ctx, a, dir, "icon.png", store.ICON_MAX);
    if (std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n")) {
        p.png = png;
        p.icon = .{ .url = "", .sha256 = store_ops.sha256(png) };
    }
    const readme = try text(ctx, a, dir, "README.md", store.README_MAX);
    if (std.unicode.utf8ValidateSlice(readme)) p.readme = try store.inert(a, readme);
    const log = try text(ctx, a, dir, "CHANGELOG.md", 4 * store.README_MAX);
    if (!std.unicode.utf8ValidateSlice(log)) return;
    if (packages.file.version(log)) |v| p.version = try std.fmt.allocPrint(a, "{f}", .{v});
    p.changelog = store_ops.media_mod.newest(log);
}

fn text(ctx: *const platform.Context, a: Allocator, dir: []const u8, name: []const u8, max: usize) Allocator.Error![]const u8 {
    const path = try std.fs.path.join(a, &.{ dir, name });
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .limited(max)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
}
