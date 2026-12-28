//! The store on this machine and plugin authoring: the signed index fetched with curl
//! (`platform.http`, the path `pack` uses), verified by module `store`, checked against the
//! rollback mark in `<state>/store/index.mark`; its revoked hashes kept in `<state>/store/revoked`
//! so the next start disables matching installs; a release → the `index` spec the store file holds,
//! which `packages` installs. Never runs at startup: the editor asks when its store overlay opens.
//!
//! Memory: every call takes `a`, an arena for one command; every text and row lives in it. Failure:
//! an expected failure is a text; only `error.OutOfMemory` is a Zig error. Best-effort writes (the
//! mark, the cache) are ignored.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
pub const store = @import("../../entity/store/store.zig");
pub const platform = @import("../platform/platform.zig");
pub const packages = @import("../packages/packages.zig");
pub const config = @import("../../entity/config/config.zig");
const signed = @import("../../entity/signed/signed.zig");

pub const Context = platform.Context;
pub const Res = platform.Res;
pub const PackSpec = config.table.PackSpec;
const Source = config.table.Source;
const Key = store.Key;
const fs = platform.fs;

const mirror_mod = @import("mirror.zig");
pub const author = @import("author.zig");
pub const check_mod = @import("check.zig");
pub const scaffold_mod = @import("scaffold.zig");
pub const media_mod = @import("media.zig");
pub const program = @import("program.zig");
pub const program_steps = @import("program_steps.zig");
pub const shell = @import("shell.zig");
pub const publish_mod = @import("publish.zig");

pub const mirror = mirror_mod.mirror;
pub const media = media_mod.media;
pub const readme = media_mod.readme;
pub const readmeWith = media_mod.readmeWith;

/// `"{e}"` for a refusal of module `store`, or no memory.
pub fn refusal(a: Allocator, r: store.Refused, e: store.Error) Allocator.Error![]const u8 {
    if (r == error.OutOfMemory) return error.OutOfMemory;
    assert(r == error.Refused);
    const t = try std.fmt.allocPrint(a, "{f}", .{e});
    assert(t.len > 0);
    return t;
}

/// `<state>/store/<name>`.
pub fn statePath(a: Allocator, state: []const u8, name: []const u8) Allocator.Error![]u8 {
    assert(state.len > 0);
    return std.fs.path.join(a, &.{ state, store.DIR, name });
}

/// Fetches the index at `url`, verifies it against `keys` at `now` (seconds since 1970),
/// refuses one older than the mark in `<state>/store`, and keeps the new mark and the
/// revoked list there. Without a state directory there is no mark.
pub fn fetch(
    ctx: *const Context,
    a: Allocator,
    url: []const u8,
    keys: []const Key,
    state: ?[]const u8,
    now: i64,
) Allocator.Error!Res(store.Index) {
    assert(url.len > 0);
    const bytes = switch (try platform.http.get(ctx, a, url, null)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    if (bytes.len > store.TEXT_MAX) return .{ .err = "the index is over 4194304 bytes" };
    if (!std.unicode.utf8ValidateSlice(bytes)) return .{ .err = "the index is not UTF-8" };
    var e: store.Error = undefined;
    const index = store.verify(a, bytes, keys, now, &e) catch |r|
        return .{ .err = try refusal(a, r, e) };
    var mark: ?u64 = null;
    if (state) |s| switch (try fs.read(ctx.io, a, try statePath(a, s, store.MARK_FILE))) {
        .ok => |b| mark = signed.parseDec(u64, std.mem.trim(u8, b, &std.ascii.whitespace)),
        .err => {},
    };
    const next = store.decide(&index, mark, &e) catch |r| return .{ .err = try refusal(a, r, e) };
    if (state) |s| {
        // A mark that cannot be written only weakens the next rollback check.
        const m = try std.fmt.allocPrint(a, "{d}\n", .{next});
        _ = try fs.writeAtomic(ctx.io, a, try statePath(a, s, store.MARK_FILE), m);
        var list: std.ArrayList(u8) = .empty;
        for (index.revoked) |h| try list.print(a, "{s}\n", .{&std.fmt.bytesToHex(h, .lower)});
        for (index.revoked_commits) |h| {
            try list.print(a, "{s}\n", .{&std.fmt.bytesToHex(h, .lower)});
        }
        _ = try fs.writeAtomic(ctx.io, a, try statePath(a, s, store.REVOKED_FILE), list.items);
    }
    assert(mark == null or next >= mark.?);
    return .{ .ok = index };
}

/// What the last accepted index revoked (`<state>/store/revoked`): 64-hex module hashes and
/// 40-hex commits, sorted and de-duplicated (what `disableRevoked` searches).
pub fn revoked(
    ctx: *const Context,
    a: Allocator,
    state: []const u8,
) Allocator.Error![]const []const u8 {
    const text = switch (try fs.read(ctx.io, a, try statePath(a, state, store.REVOKED_FILE))) {
        .ok => |b| b,
        .err => "",
    };
    var list: std.ArrayList([]const u8) = .empty;
    var it = store.lines(text);
    while (it.next()) |l| {
        if (list.items.len == 2 * store.REVOKED_MAX) break;
        if (l.len != 64 and l.len != 40) continue;
        for (l) |c| {
            if (!std.ascii.isHex(c)) break;
        } else try list.append(a, l);
    }
    // The index writes them ascending already; a hand-edited file is sorted here.
    std.mem.sortUnstable([]const u8, list.items, {}, less);
    var n: usize = 0;
    for (list.items) |h| {
        if (n > 0 and std.mem.eql(u8, list.items[n - 1], h)) continue;
        list.items[n] = h;
        n += 1;
    }
    assert(n <= 2 * store.REVOKED_MAX);
    for (list.items[0..n]) |h| assert(h.len == 64 or h.len == 40);
    return list.items[0..n];
}

/// Byte order, for `std.mem.sort`.
pub fn less(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// The SHA-256 of `bytes`.
pub fn sha256(bytes: []const u8) [32]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return d;
}

/// Drops from `found` every package whose module (or theme records) hashes to a `revoked` entry, or
/// whose checkout is at a revoked commit; returns one note per dropped package. `revoked` is
/// strictly ascending. A built-in row (`Installed.builtin`) is the app's own pin and is never
/// dropped.
pub fn disableRevoked(
    ctx: *const Context,
    a: Allocator,
    found: *std.ArrayList(packages.Installed),
    revoked_list: []const []const u8,
) Allocator.Error![]const []const u8 {
    const before = found.items.len;
    var notes: std.ArrayList([]const u8) = .empty;
    if (revoked_list.len == 0) return notes.items;
    for (revoked_list[1..], 0..) |h, i| assert(less({}, revoked_list[i], h));
    var kept: usize = 0;
    for (found.items) |p| {
        if (p.builtin == null) if (try revokedBy(ctx, a, &p, revoked_list)) |what| {
            const f = "{s}: disabled: the store index revoked this build ({s})";
            try notes.append(a, try std.fmt.allocPrint(a, f, .{ p.name, what }));
            continue;
        };
        found.items[kept] = p;
        kept += 1;
    }
    found.shrinkRetainingCapacity(kept);
    assert(found.items.len + notes.items.len == before);
    return notes.items;
}

/// The entry of `list` (strictly ascending) that revokes `p`, as a note names it, or null.
fn revokedBy(
    ctx: *const Context,
    a: Allocator,
    p: *const packages.Installed,
    list: []const []const u8,
) Allocator.Error!?[]const u8 {
    const find = std.sort.binarySearch;
    if (p.commit.len > 0 and find([]const u8, list, p.commit, order) != null) {
        return try std.fmt.allocPrint(a, "commit {s}", .{p.commit[0..12]});
    }
    if (p.module.file.len == 0) return null;
    const bytes = switch (try fs.read(ctx.io, a, p.module.file)) {
        .ok => |b| b,
        .err => return null,
    };
    const hash = packages.sha256Hex(bytes);
    if (find([]const u8, list, @as([]const u8, &hash), order) == null) return null;
    return try std.fmt.allocPrint(a, "sha256 {s}", .{hash[0..12]});
}

fn order(key: []const u8, x: []const u8) std.math.Order {
    return std.mem.order(u8, key, x);
}

/// The store file spec installing `release` of `entry` with grants `grant`.
pub fn spec(
    a: Allocator,
    entry: *const store.Entry,
    release: *const store.Release,
    grant: []const []const u8,
) Allocator.Error!PackSpec {
    assert(entry.releases.len > 0);
    const f = try a.create(Source);
    f.* = switch (release.fetch) {
        .url => |u| .{ .url = .{
            .url = u.url,
            .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(u.sha256, .lower)),
        } },
        .git => |g| .{ .git = .{ .url = g.url, .rev = g.commit } },
    };
    const s: PackSpec = .{
        .name = entry.name,
        .source = .{ .index = .{
            .version = try std.fmt.allocPrint(a, "{f}", .{release.version}),
            .fetch = f,
        } },
        .grant = grant,
    };
    assert(s.grant.len <= store.GRANTS_MAX + 64);
    return s;
}

/// The grants `release` requests that `granted` lacks: what an update would gain, which it
/// gets only after the user approves them.
pub fn newGrants(
    a: Allocator,
    granted: []const []const u8,
    release: *const store.Release,
) Allocator.Error![]const store.Grant {
    assert(release.grants.len <= store.GRANTS_MAX);
    var out: std.ArrayList(store.Grant) = .empty;
    for (release.grants) |g| {
        for (granted) |w| {
            if (std.mem.eql(u8, w, g.word)) break;
        } else try out.append(a, g);
    }
    assert(out.items.len <= release.grants.len);
    return out.items;
}

/// The installed version of an `index` spec; null for every other source.
pub fn versionOf(s: *const PackSpec) ?[]const u8 {
    assert(s.name.len > 0);
    const v: ?[]const u8 = switch (s.source) {
        .index => |x| x.version,
        else => null,
    };
    assert(v == null or v.?.len > 0);
    return v;
}

/// The version a spec the store wrote shows: an `index` spec's, a package file's
/// (`<name>-<version>.schemify-plugin`), a git pin's first 12 characters; else null.
pub fn shownVersion(s: *const PackSpec) ?[]const u8 {
    const v: ?[]const u8 = switch (s.source) {
        .index => |x| x.version,
        .file => |f| blk: {
            const base = std.fs.path.basename(f.path);
            if (!std.mem.endsWith(u8, base, ".schemify-plugin")) break :blk null;
            const stem = base[0 .. base.len - ".schemify-plugin".len];
            const dash = std.mem.lastIndexOfScalar(u8, stem, '-') orelse break :blk null;
            break :blk stem[dash + 1 ..];
        },
        .git => |g| if (g.rev) |r| r[0..@min(r.len, 12)] else null,
        else => null,
    };
    assert(s.name.len > 0);
    assert(s.source != .index or v != null);
    return v;
}

/// Writes `file` as the store file of the config root `root` (`lua/store.lua`); an empty
/// one deletes it. Null, or the error text.
pub fn saveSpecs(
    ctx: *const Context,
    a: Allocator,
    root: []const u8,
    file: *const config.store.StoreFile,
) !?[]const u8 {
    assert(root.len > 0);
    const path = try std.fs.path.join(a, &.{ root, config.store.FILE });
    if (file.specs.items.len == 0 and file.off.items.len == 0 and file.bundles.items.len == 0) {
        return if (fs.exists(ctx.io, path)) try fs.remove(ctx.io, a, path) else null;
    }
    var text: std.ArrayList(u8) = .empty;
    try config.store.write(a, file, &text);
    assert(text.items.len > 0);
    return fs.writeAtomic(ctx.io, a, path, text.items);
}

test {
    // Importing `config` links its C Lua, whose callbacks live in `Config.load`'s files.
    _ = &config.Config.load;
    _ = @import("test_store.zig");
    _ = @import("test_mirror.zig");
    _ = @import("test_plugin.zig");
    _ = @import("test_listing_vc.zig");
    _ = @import("test_program.zig");
    _ = @import("test_program_rows.zig");
    _ = @import("test_publish.zig");
}
