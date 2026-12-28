//! The app's store door (`Ports.store`): what the agent's `store.list`, `store.info`,
//! `packages.list` and `pdk.list` rows read, filled from the tables the person's Store overlay
//! already holds (`Editor.store.items`, the last index the overlay's session built) and the
//! project's PDK state on disk (`pdk.status`: a few small files, read on the frame). The frame
//! never fetches: a cold `store.list`/`store.info` asks the store's worker for the index and
//! answers when it lands. An install, update or removal goes through the Store's own consent (its
//! grants dialog, the person's Allow) and its worker (`store_jobs.zig`): `start` queues it, `poll`
//! answers it over the following frames.
//!
//! Pinned: the door points at the value. Everything is allocated in the caller's arena.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, arena-backed, one call's rows

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const platform = @import("../platform/platform.zig");
const store = @import("../../entity/store/store.zig");
const packages = @import("../packages/packages.zig");
const pdk = @import("../pdk/pdk.zig");
const store_jobs = @import("store_jobs.zig");

const Editor = editor.Editor;
const Item = store.items.Item;
const Res = platform.Res([]const u8);

/// What a store row says when the overlay has not listed anything yet.
const NOT_LOADED = "the Store has not listed packages this session: store.list loads the index " ++
    "(or the person opens View > Store)";

/// The store door over an editor.
pub const StoreDoor = struct {
    e: *Editor,
    ctx: *const platform.Context,
    /// The project directory and the state directory ("" = none), absolute.
    root: []const u8,
    state: []const u8,
    /// The loaded packages and their tool rows (`Ports.plugins`, `Ports.dyn`): what one adds.
    plugins: @FieldType(harness.Ports, "plugins") = null,
    dyn: @FieldType(harness.Ports, "dyn") = null,
    /// The agent's install, update, removal and cold-read requests in flight.
    jobs: store_jobs.Jobs = .{},

    pub fn port(s: *StoreDoor) harness.ports.Store {
        assert(std.fs.path.isAbsolute(s.root));
        return .{
            .ctx = s,
            .start = startIt,
            .poll = pollIt,
            .loaded = loadedIt,
            .run = runIt,
            .list = listIt,
            .info = infoIt,
            .installed = installedIt,
            .outdated = outdatedIt,
            .kits = kitsIt,
        };
    }
};

const wordOf = store_jobs.wordOf;
const kindIs = store_jobs.kindIs;

fn json(a: Allocator, value: anytype) Allocator.Error!Res {
    const text = std.json.Stringify.valueAlloc(a, value, .{}) catch return error.OutOfMemory;
    return .{ .ok = text };
}

fn runIt(
    _: *anyopaque,
    _: Allocator,
    _: harness.ports.Store.Verb,
    kind: []const u8,
    name: []const u8,
    _: []const u8,
) Allocator.Error!Res {
    assert(kind.len < 1 << 10);
    assert(name.len < 1 << 10);
    return .{ .err = "the store answers installs over frames: this door is called through " ++
        "`start` and `poll`" };
}

fn startIt(
    ctx: *anyopaque,
    _: Allocator,
    verb: harness.ports.Store.Verb,
    kind: []const u8,
    name: []const u8,
    arg: []const u8,
) Allocator.Error!platform.Res(u32) {
    const s: *StoreDoor = @ptrCast(@alignCast(ctx));
    return s.jobs.start(s.e, verb, kind, name, arg);
}

fn pollIt(ctx: *anyopaque, a: Allocator, ticket: u32) Allocator.Error!?Res {
    const s: *StoreDoor = @ptrCast(@alignCast(ctx));
    const row = s.jobs.take(ticket) orelse return null;
    assert(row.phase == .done);
    defer store_jobs.free(s.e.gpa, row);
    if (row.failed) return .{ .err = try a.dupe(u8, row.said) };
    switch (row.verb) {
        .list => return try listIt(ctx, a),
        .info => return try infoIt(ctx, a, row.kind, row.name),
        else => {},
    }
    const reply = .{ .name = row.name, .status = row.said };
    return try json(a, reply);
}

fn loadedIt(ctx: *anyopaque) bool {
    const s: *StoreDoor = @ptrCast(@alignCast(ctx));
    return store_jobs.Jobs.loaded(s.e);
}

fn version(it: *const Item) ?[]const u8 {
    return it.latest orelse switch (it.have) {
        .store => |v| v,
        else => null,
    };
}

fn listIt(ctx: *anyopaque, a: Allocator) Allocator.Error!Res {
    const s: *StoreDoor = @ptrCast(@alignCast(ctx));
    assert(s.e.store.items.len <= store.items.ITEMS_MAX);
    const Row = struct {
        kind: []const u8,
        name: []const u8,
        version: ?[]const u8,
        summary: []const u8,
        installed: bool,
    };
    const items = s.e.store.items;
    const rows = try a.alloc(Row, items.len);
    for (rows, items) |*r, *it| r.* = .{
        .kind = wordOf(it),
        .name = it.name,
        .version = version(it),
        .summary = it.summary,
        .installed = it.have.installed(),
    };
    const note: ?[]const u8 = if (items.len == 0) NOT_LOADED else if (s.e.store.list != .index)
        "what this computer has: the store index is not loaded"
    else
        null;
    return json(a, .{ .rows = rows, .note = note });
}

fn infoIt(ctx: *anyopaque, a: Allocator, kind: []const u8, name: []const u8) Allocator.Error!Res {
    const s: *StoreDoor = @ptrCast(@alignCast(ctx));
    assert(name.len < 1 << 10);
    const it = store.items.byNameIn(s.e.store.items, name) orelse
        return gone(s, a, kind, name);
    if (!kindIs(kind, it)) return gone(s, a, kind, name);
    const entry = it.entry;
    const releases: []const store.Release = if (entry) |e| e.releases else &.{};
    const versions = try a.alloc([]const u8, releases.len);
    for (versions, releases) |*v, r| {
        const x = r.version;
        v.* = try std.fmt.allocPrint(a, "{d}.{d}.{d}", .{ x.major, x.minor, x.patch });
    }
    const newest: ?*const store.Release = if (releases.len > 0) &releases[0] else null;
    return json(a, .{
        .kind = wordOf(it),
        .name = it.name,
        .publisher = it.publisher,
        .summary = it.summary,
        .license = it.license,
        .categories = it.categories,
        .latest = it.latest,
        .versions = versions,
        .installed = it.have.installed(),
        .update = it.update,
        .grants = if (newest) |r| r.grants else &[_]store.Grant{},
        .adds = try addsOf(s, a, it),
    });
}

/// What a package adds.
const Adds = struct { tools: []const store.Tool = &.{}, commands: []const []const u8 = &.{} };

/// What `it` adds: a loaded package's tools the agent may call and its commands, as they are
/// now; another's as its newest release lists its tools.
fn addsOf(s: *const StoreDoor, a: Allocator, it: *const Item) Allocator.Error!Adds {
    assert(it.name.len > 0);
    const id = try loaded(s, a, it.name) orelse {
        const e = it.entry orelse return .{};
        return .{ .tools = if (e.releases.len > 0) e.releases[0].tools else &.{} };
    };
    var tools: std.ArrayList(store.Tool) = .empty;
    if (s.dyn) |d| for (0..d.rows.len) |i| {
        const row = d.rows.get(i);
        if (row.source != .package or row.source.package != id) continue;
        // A tool that provides a capability is called by its core tool alone.
        if (!harness.callable(&row)) continue;
        try tools.append(a, .{ .name = row.name, .description = row.line() });
    };
    var cmds: std.ArrayList([]const u8) = .empty;
    const c = &s.e.commands;
    for (c.owner.items, 0..) |owner, i| if (owner == id) try cmds.append(a, c.plugin.get(i));
    return .{ .tools = tools.items, .commands = cmds.items };
}

/// The id the loaded package `name` has in the tool rows; null when it is not loaded or adds
/// none. A part of the app loads under its directory's name (`spicerack` as `sprack`).
fn loaded(s: *const StoreDoor, a: Allocator, name: []const u8) Allocator.Error!?u32 {
    const p = s.plugins orelse return null;
    const own = for (packages.builtin.PARTS) |x| {
        if (std.mem.eql(u8, x.name, name)) break std.mem.cutSuffix(u8, x.shipped, "_plugin").?;
    } else name;
    for (try p.list(p.ctx, a)) |x| {
        if (std.mem.eql(u8, x.name, name) or std.mem.eql(u8, x.name, own)) return x.tools;
    }
    return null;
}

/// The grants `it` asks for (its built-in row's, else its newest release's) and does not hold.
fn refusedOf(a: Allocator, it: *const Item) Allocator.Error![]const []const u8 {
    assert(it.name.len > 0);
    var out: std.ArrayList([]const u8) = .empty;
    if (it.have == .builtin) {
        const b = packages.builtin.byName(it.name) orelse return out.items;
        for (b.requested) |g| if (!holds(it, g)) try out.append(a, g);
    } else if (it.entry) |e| if (e.releases.len > 0) {
        for (e.releases[0].grants) |g| if (!holds(it, g.word)) try out.append(a, g.word);
    };
    return out.items;
}

fn holds(it: *const Item, grant: []const u8) bool {
    for (it.granted) |g| if (std.mem.eql(u8, g, grant)) return true;
    return false;
}

fn gone(s: *const StoreDoor, a: Allocator, kind: []const u8, name: []const u8) Allocator.Error!Res {
    const why = if (s.e.store.items.len == 0) " (" ++ NOT_LOADED ++ ")" else "";
    const fmt = "no {s} `{s}` in the store{s}";
    return .{ .err = try std.fmt.allocPrint(a, fmt, .{ kind, name, why }) };
}

fn installedIt(ctx: *anyopaque, a: Allocator, kind: []const u8) Allocator.Error!Res {
    const s: *StoreDoor = @ptrCast(@alignCast(ctx));
    assert(s.e.store.items.len <= store.items.ITEMS_MAX);
    const Row = struct {
        kind: []const u8,
        name: []const u8,
        version: ?[]const u8,
        source: []const u8,
        on: bool,
        grants: []const []const u8,
        refused: []const []const u8,
        adds: Adds,
    };
    var rows: std.ArrayList(Row) = .empty;
    for (s.e.store.items) |*it| {
        if (it.have == .no or !kindIs(kind, it)) continue;
        // ponytail: no lock row or health: they need the lock file and the plugin host.
        try rows.append(a, .{
            .kind = wordOf(it),
            .name = it.name,
            .version = version(it),
            .source = switch (it.have) {
                .store => "store",
                .hand => |w| w,
                else => "builtin",
            },
            .on = it.have.installed(),
            .grants = it.granted,
            .refused = try refusedOf(a, it),
            .adds = try addsOf(s, a, it),
        });
    }
    const note: ?[]const u8 = if (s.e.store.items.len == 0) NOT_LOADED else null;
    return json(a, .{ .packages = rows.items, .note = note });
}

/// `store.outdated`: the store-installed packages whose index has a newer release (the
/// items' own `update`, set when the index loaded): a local comparison, no fetch.
fn outdatedIt(ctx: *anyopaque, a: Allocator) Allocator.Error!Res {
    const s: *StoreDoor = @ptrCast(@alignCast(ctx));
    assert(s.e.store.items.len <= store.items.ITEMS_MAX);
    const Row = struct {
        kind: []const u8,
        name: []const u8,
        version: []const u8,
        latest: []const u8,
    };
    var rows: std.ArrayList(Row) = .empty;
    for (s.e.store.items) |*it| {
        const latest = it.update orelse continue;
        const have = switch (it.have) {
            .store => |v| v,
            else => continue,
        };
        try rows.append(a, .{
            .kind = wordOf(it),
            .name = it.name,
            .version = have,
            .latest = latest,
        });
    }
    const note: ?[]const u8 = if (s.e.store.items.len == 0) NOT_LOADED else null;
    return json(a, .{ .outdated = rows.items, .note = note });
}

fn kitsIt(ctx: *anyopaque, a: Allocator) Allocator.Error!Res {
    const s: *StoreDoor = @ptrCast(@alignCast(ctx));
    assert(std.fs.path.isAbsolute(s.root));
    const st = try pdk.status(s.ctx, a, s.root, if (s.state.len > 0) s.state else null);
    const Kit = struct {
        family: []const u8,
        version: []const u8,
        active: bool,
        locked: bool,
        state: []const u8,
    };
    const kits = try a.alloc(Kit, st.installs.len);
    for (kits, st.installs) |*k, fv| k.* = .{
        .family = fv.family,
        .version = fv.version,
        .active = pdk.store.indexOf(st.active, fv) != null,
        .locked = pdk.store.indexOf(st.locked, fv) != null,
        .state = if (st.isComplete(fv)) "ok" else "incomplete",
    };
    const families = try a.alloc([]const u8, pdk.recipe.RECIPES.len);
    for (families, &pdk.recipe.RECIPES) |*f, r| f.* = r.family;
    return json(a, .{ .kits = kits, .families = families, .problem = st.problem });
}
