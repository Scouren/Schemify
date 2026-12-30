//! The store overlay's model: the verified index, the user's package specs and the update check →
//! one `Item` per package, and the client-side ranking of a search over them. Pure: the overlay's
//! session fetches, the store presenter draws.
//!
//! Data: ≤ `ENTRIES_MAX` + `PACKS_MAX` + the built-ins and bundled themes, rebuilt whole when the
//! index, the specs or the update check changes (never per frame) and read whole per composed frame
//! while the overlay is open, so AoS. Ranks are indices into the item list. Every string borrows
//! the inputs; the lists live in the caller's arena. Case folding is ASCII.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");

/// Who publishes the first-party packages (the built-in plugins and bundled themes).
pub const FIRST_PARTY = "scouren";
/// Most items one list holds: every index entry, every spec, the built-ins, the themes.
pub const ITEMS_MAX = store.ENTRIES_MAX + 128 + 16 + 16;

/// The category every theme is in, whatever the index says it is about.
pub const THEMES = "theme";

/// How a package is installed.
pub const Have = union(enum) {
    /// Not installed.
    no,
    /// By the store: the version its `lua/store.lua` spec pins.
    store: []const u8,
    /// By a hand-written `schemify.pack.add` spec in init.lua: its source word. It wins
    /// over the store's, so the store leaves it alone.
    hand: []const u8,
    /// A first-party built-in or a bundled theme: on or off. Listed as installed either
    /// way; the index never installs a copy over it by name.
    builtin: bool,

    /// Whether it loads: installed by any source, or an enabled built-in.
    pub fn installed(h: Have) bool {
        return switch (h) {
            .no => false,
            .builtin => |on| on,
            .store, .hand => true,
        };
    }
};

/// The overlay's five lists (marketplace mockups 4–7).
pub const Tab = enum(u8) {
    plugin,
    sim,
    pdk,
    layout,
    theme,
    /// An installed package's own tab (`View.pack` says whose).
    pack,

    /// The word of `store.tab.<word>`.
    pub fn word(t: Tab) []const u8 {
        return @tagName(t);
    }

    /// The tab a `store.tab.<word>` names.
    pub fn of(w: []const u8) ?Tab {
        return std.meta.stringToEnum(Tab, w);
    }

    /// The tab that lists index entries of `kind`.
    pub fn ofKind(kind: store.Kind) Tab {
        return switch (kind) {
            .plugin => .plugin,
            .tool => .sim,
            .pdk => .pdk,
            .theme => .theme,
        };
    }
};

/// One package as the overlay lists it.
pub const Item = struct {
    name: []const u8,
    /// Empty for a package the index does not list.
    publisher: []const u8 = "",
    kind: store.Kind = .plugin,
    summary: []const u8 = "",
    /// SPDX id; empty when unknown.
    license: []const u8 = "",
    categories: []const []const u8 = &.{},
    /// The index's newest version.
    latest: ?[]const u8 = null,
    have: Have = .no,
    /// What an update moves it to.
    update: ?[]const u8 = null,
    /// The theme id an installed theme package contributes.
    theme: ?[]const u8 = null,
    shown: store.Shown = .{},
    /// The index entry (null: the index does not list it).
    entry: ?*const store.Entry = null,
    /// The grants its installed spec holds, and what a built-in asks for and why (the index says
    /// it of the others).
    granted: []const []const u8 = &.{},
    asks: []const store.Grant = &.{},
    /// Installed from outside the index: where from (its strip's note lines); else empty.
    private: []const u8 = "",
    /// A private git package's repository, or a bundle's location: what Update reads again.
    from: []const u8 = "",
    /// A bundle: its members fold into it.
    bundle: bool = false,
    /// An installed plugin's switch: an `off` line turns it off and its spec stays.
    power: enum { on, off } = .on,
    /// A part of the app, and a built-in's shipped version ("" unknown).
    always: bool = false,
    builtin_version: []const u8 = "",

    /// Whether the lists show it as installed: a built-in that is turned off too.
    pub fn here(it: *const Item) bool {
        return it.have != .no;
    }

    /// Whether category `c` of the lists holds it. A plugin listed as dark, light or high-contrast
    /// brings themes.
    pub fn in(it: *const Item, c: []const u8) bool {
        if (!eql(c, THEMES)) return listed(it.categories, c);
        if (it.kind == .theme) return true;
        return for (store.shown.VARIANTS) |look| {
            if (listed(it.categories, look)) break true;
        } else false;
    }

    /// Whether tab `t` lists it.
    pub fn on(it: *const Item, t: Tab) bool {
        return Tab.ofKind(it.kind) == t or switch (t) {
            .plugin => it.kind == .theme, // among the plugins: themes have no tab on the strip
            .theme => it.in(THEMES),
            else => false,
        };
    }

    /// What it asks for, as the index or the app's own table says it.
    pub fn grants(it: *const Item) []const store.Grant {
        return if (it.entry) |en| en.releases[0].grants else it.asks;
    }

    /// Whether it is an installed plugin, which an `off` line turns off and on.
    pub fn canDisable(it: *const Item) bool {
        const mine = it.have == .store or it.have == .hand;
        return mine and it.kind == .plugin and !it.bundle;
    }
};

/// One user or project spec as the caller resolved it.
pub const Pack = struct {
    name: []const u8,
    /// `.store`, `.hand` or `.builtin(true)` (never `.no`).
    have: Have,
    /// The built-in it names, if any.
    builtin: ?[]const u8 = null,
    /// The theme id it contributes, if it is a theme package.
    theme: ?[]const u8 = null,
    granted: []const []const u8 = &.{},
    /// A project's spec: it only turns its built-in on.
    project: bool = false,
    /// See `Item.private`, `Item.from`.
    private: []const u8 = "",
    from: []const u8 = "",
    /// The bundle it came in (it folds into the bundle's item).
    bundle: ?[]const u8 = null,
};

/// An installed bundle: its members fold into one item; `note` lists them.
pub const Bundle = struct {
    name: []const u8,
    version: []const u8,
    from: []const u8,
    summary: []const u8,
    note: []const u8,
};

/// One first-party built-in (`packages.builtins`).
pub const Builtin = struct {
    name: []const u8,
    summary: []const u8,
    /// Its shipped version and icon ("" and null: none shipped).
    version: []const u8 = "",
    icon: ?store.Media = null,
    /// Part of the app: on, whatever a spec or an off line says.
    always: bool = false,
    categories: []const []const u8 = &.{},
    asks: []const store.Grant = &.{},
};

/// A package whose source moved: `(name, the state it moves to)`.
pub const Update = struct { name: []const u8, to: []const u8 };

/// What `items` lists from.
pub const Input = struct {
    index: ?*const store.Index = null,
    packs: []const Pack = &.{},
    updates: []const Update = &.{},
    /// Bundled theme ids.
    bundled: []const []const u8 = &.{},
    /// Built-ins and bundled themes the user turned off.
    off: []const []const u8 = &.{},
    builtins: []const Builtin = &.{},
    bundles: []const Bundle = &.{},
    /// A bundled theme's version (the editor's `major.minor`).
    version: []const u8 = "",
};

/// Every package the overlay lists, by name.
pub fn items(a: Allocator, in: Input) Allocator.Error![]Item {
    var out: std.ArrayList(Item) = .empty;
    if (in.index) |x| {
        try out.ensureTotalCapacity(a, x.entries.len + in.packs.len + in.builtins.len);
        for (x.entries) |*e| out.appendAssumeCapacity(try ofEntry(a, e));
    }
    for (in.packs) |p| {
        if (p.project) continue;
        assert(p.have != .no);
        if (p.bundle != null) {
            if (find(out.items, p.name)) |at| _ = out.orderedRemove(at);
            continue;
        }
        const at = find(out.items, p.name) orelse blk: {
            try out.append(a, .{
                .name = p.name,
                .kind = if (p.theme != null) .theme else .plugin,
                .summary = try std.fmt.allocPrint(a, "Installed from a `{s}` spec", .{
                    sourceWord(p),
                }),
            });
            break :blk out.items.len - 1;
        };
        const it = &out.items[at];
        // A private package never moves to the index's package of the same name.
        if (p.private.len > 0) it.* = .{ .name = p.name, .summary = it.summary };
        it.update = updateOf(p.have, it.latest) orelse for (in.updates) |u| {
            if (std.mem.eql(u8, u.name, p.name)) break u.to;
        } else null;
        it.have = p.have;
        it.power = if (listed(in.off, p.name)) .off else .on;
        it.theme = p.theme;
        it.granted = p.granted;
        if (p.private.len > 0) asPrivate(it, &p);
    }
    for (in.bundles) |b| {
        if (find(out.items, b.name)) |at| _ = out.orderedRemove(at);
        try out.append(a, .{
            .name = b.name,
            .summary = b.summary,
            .have = .{ .store = b.version },
            .private = b.note,
            .from = b.from,
            .bundle = true,
        });
    }
    for (in.builtins) |b| try builtinItem(a, &out, in, b);
    for (in.bundled) |id| {
        const taken = for (out.items) |i| {
            if (std.mem.eql(u8, i.name, id) or (i.theme != null and eql(i.theme.?, id))) break true;
        } else false;
        if (taken) continue;
        try out.append(a, .{
            .name = id,
            .publisher = FIRST_PARTY,
            .kind = .theme,
            .summary = bundledSummary(id),
            .latest = in.version,
            .have = .{ .builtin = !listed(in.off, id) },
            .theme = id,
        });
    }
    std.mem.sortUnstable(Item, out.items, {}, byName);
    for (out.items, 0..) |it, i| {
        if (i > 0) assert(std.mem.order(u8, out.items[i - 1].name, it.name) == .lt);
        assert(it.have.installed() or it.update == null);
    }
    assert(out.items.len <= ITEMS_MAX);
    return out.items;
}

/// The items `tab` shows that match category `category` and every word of `query`, best
/// first: a word scores 4 for the whole name, 3 for a name prefix, 2 inside the name, 1 in
/// the summary, publisher or a category; ties keep name order. Case is ignored.
pub fn rank(
    a: Allocator,
    list: []const Item,
    tab: Tab,
    category: ?[]const u8,
    query: []const u8,
) Allocator.Error![]u32 {
    assert(list.len <= ITEMS_MAX);
    const q = try std.ascii.allocLowerString(a, query);
    var scored: std.ArrayList(struct { score: u32, i: u32 }) = .empty;
    for (list, 0..) |it, i| {
        if (!it.on(tab)) continue;
        if (category) |c| if (!it.in(c)) continue;
        const name = try std.ascii.allocLowerString(a, it.name);
        const shown = if (it.theme) |id| bundledTitle(id) orelse "" else "";
        const rest = try std.ascii.allocLowerString(a, try std.mem.join(a, " ", &.{
            shown, it.summary, it.publisher, try std.mem.join(a, " ", it.categories),
        }));
        var sum: u32 = 0;
        var words = std.mem.tokenizeAny(u8, q, &std.ascii.whitespace);
        const all = while (words.next()) |w| {
            const s: u32 = if (eql(name, w)) 4 else if (std.mem.startsWith(u8, name, w))
                3
            else if (std.mem.indexOf(u8, name, w) != null)
                2
            else
                @intFromBool(std.mem.indexOf(u8, rest, w) != null);
            if (s == 0) break false;
            sum += s;
        } else true;
        if (all) try scored.append(a, .{ .score = sum, .i = @intCast(i) });
    }
    const S = @TypeOf(scored.items[0]);
    std.mem.sort(S, scored.items, {}, struct {
        fn lt(_: void, x: S, y: S) bool {
            return x.score > y.score or (x.score == y.score and x.i < y.i);
        }
    }.lt);
    const out = try a.alloc(u32, scored.items.len);
    for (out, scored.items) |*o, s| o.* = s.i;
    assert(out.len <= list.len);
    return out;
}

/// Whether version `x` is above `y` (both `x.y.z`; an unparsable one never is).
pub fn newer(x: []const u8, y: []const u8) bool {
    const vx = store.Version.parse(x) orelse return false;
    const vy = store.Version.parse(y) orelse return false;
    return vx.order(vy) == .gt;
}

/// The item named `name` (binary search over the sorted list).
pub fn byNameIn(list: []const Item, name: []const u8) ?*const Item {
    var lo: usize = 0;
    var hi: usize = list.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, list[mid].name, name)) {
            .eq => return &list[mid],
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    assert(lo <= list.len);
    return null;
}

// ---- private ----

/// `it` as a package from outside the index: where from, in place of what the index would say.
fn asPrivate(it: *Item, p: *const Pack) void {
    assert(p.private.len > 0);
    it.summary = p.private;
    it.private = p.private;
    it.from = p.from;
}

fn builtinItem(a: Allocator, out: *std.ArrayList(Item), in: Input, b: Builtin) !void {
    assert(b.name.len > 0);
    var named = false;
    for (in.packs) |p| named = named or (p.builtin != null and eql(p.builtin.?, b.name));
    const on = b.always or (named and !listed(in.off, b.name));
    const at = find(out.items, b.name) orelse blk: {
        try out.append(a, .{ .name = b.name });
        break :blk out.items.len - 1;
    };
    const it = &out.items[at];
    if (it.have == .store or it.have == .hand) return;
    it.have = .{ .builtin = on };
    it.update = null;
    it.summary = b.summary;
    it.publisher = FIRST_PARTY;
    it.always = b.always;
    it.asks = b.asks;
    if (it.categories.len == 0) it.categories = b.categories;
    if (b.icon != null) it.shown.icon = b.icon;
    if (b.version.len > 0) it.builtin_version = b.version;
    assert(it.have == .builtin);
}

fn ofEntry(a: Allocator, e: *const store.Entry) Allocator.Error!Item {
    assert(e.releases.len > 0); // the index lists a release
    return .{
        .name = e.name,
        .publisher = e.publisher,
        .kind = e.kind,
        .summary = e.summary,
        .license = e.license,
        .categories = e.categories,
        .latest = try std.fmt.allocPrint(a, "{f}", .{e.releases[0].version}),
        .shown = e.shown,
        .entry = e,
    };
}

fn updateOf(have: Have, latest: ?[]const u8) ?[]const u8 {
    const v = switch (have) {
        .store => |v| v,
        else => return null,
    };
    const l = latest orelse return null;
    return if (newer(l, v)) l else null;
}

fn sourceWord(p: Pack) []const u8 {
    return switch (p.have) {
        .hand => |w| w,
        .store => "index",
        .builtin, .no => "builtin",
    };
}

fn find(list: []const Item, name: []const u8) ?usize {
    for (list, 0..) |it, i| if (eql(it.name, name)) return i;
    return null;
}

fn listed(words: []const []const u8, w: []const u8) bool {
    for (words) |x| if (eql(x, w)) return true;
    return false;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn byName(_: void, x: Item, y: Item) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

/// What a bundled theme is called; null: it is none.
pub fn bundledTitle(id: []const u8) ?[]const u8 {
    if (eql(id, "modern")) return "Modern";
    return if (eql(id, "xschem") or eql(id, "default")) "xschem Classic" else null;
}

/// A bundled theme's one line.
fn bundledSummary(id: []const u8) []const u8 {
    if (eql(id, "modern")) return "The default dark theme";
    if (eql(id, "xschem") or eql(id, "default")) return "Black canvas, xschem's colours";
    return "Bundled with Schemify";
}
