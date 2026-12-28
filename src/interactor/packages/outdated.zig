//! Which locked git packages have something newer upstream: `git ls-remote` per package, at most
//! `ASKS_AT_ONCE` at a time on lent `Io.concurrent` tasks (sequential when the `Io` has no
//! concurrency), answers kept in ask order. A spec with no rev or a branch follows its head
//! (`applies`); a tag or commit pin reports the newest same-prefix version tag (`applies = false`,
//! the user's dialog moves the pin).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pk = @import("packages.zig");
const PackSpec = pk.PackSpec;
const Res = pk.Res;

/// Most `ls-remote` children at once.
const ASKS_AT_ONCE = 8;

/// A commit and the newest version tag naming it.
pub const Release = struct {
    commit: []const u8,
    tag: ?[]const u8 = null,

    /// `<tag> (<commit12>)`, or `<commit12>`.
    pub fn text(r: Release, a: Allocator) Allocator.Error![]const u8 {
        assert(r.commit.len > 0);
        if (r.tag) |t| return std.fmt.allocPrint(a, "{s} ({s})", .{ t, pk.short(r.commit) });
        return pk.short(r.commit);
    }
};

/// A package with a newer upstream; `from.commit != to.commit`.
pub const Outdated = struct {
    name: []const u8,
    url: []const u8,
    from: Release,
    to: Release,
    applies: bool,
};

/// One remote's refs; tags sorted by name.
const Refs = struct {
    head: ?[]const u8 = null,
    branches: std.ArrayList([2][]const u8) = .empty,
    tags: std.ArrayList([2][]const u8) = .empty,

    fn get(list: []const [2][]const u8, name: []const u8) ?[]const u8 {
        assert(name.len > 0);
        for (list) |kv| if (std.mem.eql(u8, kv[0], name)) return kv[1];
        return null;
    }
};

const Ask = struct { spec: *const PackSpec, url: []const u8, rev: ?[]const u8, locked: []const u8 };

/// The outdated packages among `specs` (non-built-in `git` specs with a lock row) and
/// one note per remote that could not be asked.
pub fn outdated(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const pk.Paths,
    found: *std.ArrayList(Outdated),
    notes: *std.ArrayList([]const u8),
) Allocator.Error!void {
    assert(specs.len <= pk.PACKS_MAX);
    const l = switch (try pk.lock.read(ctx, a, paths.lock)) {
        .ok => |l| l,
        .err => |e| return notes.append(a, e),
    };
    var asks: std.ArrayList(Ask) = .empty;
    for (specs) |*spec| {
        if (pk.builtinOf(spec) != null or spec.source != .git) continue;
        const r = pk.lock.findPackage(&l, spec.name) orelse continue;
        const g = spec.source.git;
        try asks.append(
            a,
            .{ .spec = spec, .url = g.url, .rev = g.rev, .locked = l.rows.items(.resolved)[r] },
        );
    }
    const answers = try a.alloc(Res([]const u8), asks.items.len);
    var i: usize = 0;
    while (i < asks.items.len) : (i += ASKS_AT_ONCE) {
        const end = @min(i + ASKS_AT_ONCE, asks.items.len);
        try batch(ctx, a, paths.git, asks.items[i..end], answers[i..end]);
    }
    const before = found.items.len;
    for (asks.items, answers) |ask, ans| switch (ans) {
        .ok => |out| {
            const refs = try parseRefs(a, out);
            if (try compare(a, ask, &refs)) |o| {
                assert(!std.mem.eql(u8, o.from.commit, o.to.commit));
                try found.append(a, o);
            }
        },
        .err => |e| try notes.append(a, try std.fmt.allocPrint(
            a,
            "{s}: cannot check for updates: {s}",
            .{ ask.spec.name, e },
        )),
    };
    assert(found.items.len - before <= specs.len);
}

/// Asks every remote of `asks` at once; each task has its own arena on `ctx.gpa`.
fn batch(
    ctx: *const pk.Context,
    a: Allocator,
    git: []const u8,
    asks: []const Ask,
    out: []Res([]const u8),
) Allocator.Error!void {
    assert(asks.len == out.len);
    assert(asks.len <= ASKS_AT_ONCE);
    var arenas: [ASKS_AT_ONCE]std.heap.ArenaAllocator = undefined;
    for (arenas[0..asks.len]) |*ar| ar.* = .init(ctx.gpa);
    defer for (arenas[0..asks.len]) |*ar| ar.deinit();
    var tasks: [ASKS_AT_ONCE]?std.Io.Future(Allocator.Error!Res([]const u8)) = @splat(null);
    for (asks, 0..) |ask, k| {
        tasks[k] = ctx.io.concurrent(
            pk.git.lsRemote,
            .{ ctx, arenas[k].allocator(), git, ask.url },
        ) catch null;
    }
    for (asks, 0..) |ask, k| {
        const r = if (tasks[k]) |*t| t.await(ctx.io) else pk.git.lsRemote(
            ctx,
            arenas[k].allocator(),
            git,
            ask.url,
        );
        out[k] = switch (try r) {
            .ok => |s| .{ .ok = try a.dupe(u8, s) },
            .err => |e| .{ .err = try a.dupe(u8, e) },
        };
    }
}

fn parseRefs(a: Allocator, out: []const u8) Allocator.Error!Refs {
    assert(out.len < 1 << 32);
    var refs: Refs = .{};
    var lines = pk.file.rustLines(out);
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const commit = line[0..tab];
        const name = line[tab + 1 ..];
        if (std.mem.eql(u8, name, "HEAD")) {
            refs.head = commit;
        } else if (std.mem.startsWith(u8, name, "refs/heads/")) {
            try put(a, &refs.branches, name["refs/heads/".len..], commit, true);
        } else if (std.mem.startsWith(u8, name, "refs/tags/")) {
            const t = name["refs/tags/".len..];
            if (std.mem.endsWith(u8, t, "^{}")) {
                try put(a, &refs.tags, t[0 .. t.len - 3], commit, true);
            } else try put(a, &refs.tags, t, commit, false);
        }
    }
    std.mem.sortUnstable([2][]const u8, refs.tags.items, {}, byName);
    assert(refs.tags.items.len <= out.len);
    return refs;
}

fn byName(_: void, x: [2][]const u8, y: [2][]const u8) bool {
    assert(x[0].len > 0);
    assert(y[0].len > 0);
    return std.mem.lessThan(u8, x[0], y[0]);
}

/// Sets `key` (`overwrite`) or adds it when missing.
fn put(
    a: Allocator,
    list: *std.ArrayList([2][]const u8),
    key: []const u8,
    v: []const u8,
    overwrite: bool,
) Allocator.Error!void {
    for (list.items) |*kv| if (std.mem.eql(u8, kv[0], key)) {
        if (overwrite) kv[1] = v;
        return;
    };
    try list.append(a, .{ key, v });
    assert(list.items.len > 0);
}

fn compare(a: Allocator, ask: Ask, refs: *const Refs) Allocator.Error!?Outdated {
    assert(ask.url.len > 0);
    assert(ask.spec.name.len > 0);
    const tags = refs.tags.items;
    var to: []const u8 = undefined;
    if (ask.rev) |r| {
        if (Refs.get(refs.branches.items, r)) |c| to = c else {
            const pinned = if (Refs.get(tags, r) != null) r else tagOf(
                tags,
                ask.locked,
            ) orelse return null;
            const newest = try newest_(a, tags, pinned) orelse return null;
            const o: Outdated = .{
                .name = ask.spec.name,
                .url = ask.url,
                .from = .{ .commit = ask.locked, .tag = pinned },
                .to = .{ .commit = Refs.get(tags, newest).?, .tag = newest },
                .applies = false,
            };
            return if (std.mem.eql(u8, o.from.commit, o.to.commit)) null else o;
        }
    } else to = refs.head orelse return null;
    if (std.mem.eql(u8, to, ask.locked)) return null;
    assert(to.len > 0);
    return .{
        .name = ask.spec.name,
        .url = ask.url,
        .from = .{ .commit = ask.locked, .tag = tagOf(tags, ask.locked) },
        .to = .{ .commit = to, .tag = tagOf(tags, to) },
        .applies = true,
    };
}

fn newest_(
    a: Allocator,
    tags: []const [2][]const u8,
    pinned: []const u8,
) Allocator.Error!?[]const u8 {
    assert(pinned.len > 0);
    const newer = try newerVersions(a, tags, pinned);
    return if (newer.len == 0) null else newer[newer.len - 1];
}

/// The tags with `pinned`'s prefix and a greater version, ascending.
pub fn newerVersions(
    a: Allocator,
    tags: []const [2][]const u8,
    pinned: []const u8,
) Allocator.Error![]const []const u8 {
    assert(pinned.len > 0);
    const base = try version(a, pinned) orelse return &.{};
    const Tagged = struct { v: []const u64, name: []const u8 };
    var out: std.ArrayList(Tagged) = .empty;
    for (tags) |kv| {
        if (!std.mem.eql(u8, prefix(kv[0]), prefix(pinned))) continue;
        const v = try version(a, kv[0]) orelse continue;
        if (order(v, base) == .gt) try out.append(a, .{ .v = v, .name = kv[0] });
    }
    const by = struct {
        fn less(_: void, x: Tagged, y: Tagged) bool {
            assert(x.v.len > 0);
            assert(y.v.len > 0);
            const o = order(x.v, y.v);
            return o == .lt or (o == .eq and std.mem.lessThan(u8, x.name, y.name));
        }
    };
    std.mem.sort(Tagged, out.items, {}, by.less);
    const names = try a.alloc([]const u8, out.items.len);
    for (out.items, names) |t, *n| n.* = t.name;
    assert(names.len <= tags.len);
    return names;
}

fn prefix(t: []const u8) []const u8 {
    assert(t.len > 0);
    const i = std.mem.indexOfAny(u8, t, "0123456789") orelse t.len;
    return t[0..i];
}

/// A tag's version: from its first digit, digits and dots only, each part a u64.
pub fn version(a: Allocator, tag: []const u8) Allocator.Error!?[]const u64 {
    const start = std.mem.indexOfAny(u8, tag, "0123456789") orelse return null;
    const rest = tag[start..];
    for (rest) |c| if (!std.ascii.isDigit(c) and c != '.') return null;
    var parts: std.ArrayList(u64) = .empty;
    var it = std.mem.splitScalar(u8, rest, '.');
    while (it.next()) |p| try parts.append(a, std.fmt.parseUnsigned(u64, p, 10) catch return null);
    assert(parts.items.len >= 1);
    return parts.items;
}

fn order(x: []const u64, y: []const u64) std.math.Order {
    assert(x.len > 0);
    assert(y.len > 0);
    return std.mem.order(u64, x, y);
}

/// The newest version tag naming `commit` (non-version tags sort first).
fn tagOf(tags: []const [2][]const u8, commit: []const u8) ?[]const u8 {
    assert(commit.len > 0);
    var best: ?[]const u8 = null;
    var best_v: ?[]const u64 = null;
    var buf: [2][64]u64 = undefined;
    var which: u1 = 0;
    for (tags) |kv| {
        if (!std.mem.eql(u8, kv[1], commit)) continue;
        var fba = std.heap.FixedBufferAllocator.init(std.mem.sliceAsBytes(&buf[which]));
        const v = version(fba.allocator(), kv[0]) catch null;
        // Ascending by version (none first), the later tag winning a tie: the stable sort.
        const newer = if (best == null or best_v == null)
            true
        else if (v == null)
            false
        else
            order(v.?, best_v.?) != .lt;
        if (newer) {
            best = kv[0];
            best_v = v;
            which +%= 1;
        }
    }
    return best;
}
