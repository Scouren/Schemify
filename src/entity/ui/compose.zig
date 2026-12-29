//! The single writer of `UiTables`: contributions in, composed tables out. Last contribution wins;
//! every override is a health row, nothing is rejected silently, and bad contributions never trip
//! an assert.
//!
//! Order: tokens first (the last `color`/`size` of a name wins wherever it sits; of `X.light` in a
//! light window too; a package's look for the whole window implies some), then the
//! edits in contribution order (owner 0 = base), then the `.light` variants, the style rows
//! and the pre-order tree (sibling order (order, declaration seq); explicit stack, so no
//! recursion on input depth; ancestor walks bounded by the row count). Scratch lives in an
//! arena freed on return. `error.CapacityExceeded`: more than `UiNodes.CAPACITY` nodes or
//! `NO_STYLE` selectors composed.
//!
//! Trust (`From`): this is the one place every package's records pass, plugins' sets, their live
//! projections and themes alike. `refusal` drops those that name a `core.` node or style, or that
//! put a command answering for the person on a node or a key; and a core class falls back to the
//! app's own looks of its kind (`UiStyles.app`), never a package's. What the app ships is known by
//! the `From` its caller gives, never by a name. Each drop is a health row.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const keymap = @import("../keymap/keymap.zig");
const kinds = @import("kinds.zig");
const strings_mod = @import("strings.zig");
const tables = @import("tables.zig");
const tree = @import("tree.zig");
const tokens_mod = @import("tokens.zig");
const records = @import("records.zig");

const Kind = kinds.Kind;
const Prop = kinds.Prop;
const StyleProp = kinds.StyleProp;
const Sym = strings_mod.Sym;
const Strings = strings_mod.Strings;
const Contribution = tables.Contribution;
const Edit = tables.Edit;
const UiTables = tables.UiTables;
const UiStyles = tables.UiStyles;
const NO_STYLE = tables.NO_STYLE;
const Keymap = keymap.Keymap;
const CORE_PREFIX = keymap.commands.CORE_PREFIX;

/// Allocation failure, or more nodes or style selectors than the tables index.
pub const Error = Allocator.Error || error{CapacityExceeded};

/// Where a contribution comes from, which is what its records may do: never read from a name.
pub const From = enum {
    /// An installed package or theme, the project's too.
    package,
    /// The records the app ships or writes: the default UI and its plugin, the bundled themes,
    /// the core layer, the state contribution.
    app,
};

/// A plugin's contribution and the name its health rows and `owners` carry.
pub const Plugin = struct { name: Sym, contribution: *const Contribution, from: From = .package };

/// A node as the edits leave it, before the tree is built.
pub const Row = tree.Row;

/// One style selector as the edits leave it.
const Selector = struct {
    value: [StyleProp.COUNT]u32 = @splat(0),
    /// Contribution that set each prop last.
    owner: [StyleProp.COUNT]u8 = @splat(0),
    name: Sym,
    /// Bit `p` set when prop `p` is set.
    set: u32 = 0,
};

const KeySlot = struct { command: Sym, owner: u8 };
const Tokens = tokens_mod.Tokens;
const LIGHT = tokens_mod.LIGHT;
/// A kind's place in `UiStyles.app` (`Kind.COUNT`: `*`), or its light variant's.
const LookAt = struct { light: bool, k: u8 };

/// The composition in progress.
const Composer = struct {
    gpa: Allocator,
    scratch: Allocator,
    strings: *const Strings,
    out: *UiTables,
    rows: std.ArrayList(Row) = .empty,
    by_id: std.AutoHashMapUnmanaged(Sym, u32) = .empty,
    selectors: std.ArrayList(Selector) = .empty,
    selector_row: std.AutoHashMapUnmanaged(Sym, u32) = .empty,
    keys: std.AutoHashMapUnmanaged(u40, KeySlot) = .empty,
    tokens: Tokens = .empty,
    plugins: []const Plugin,
    /// The app's own tokens, and the looks its records give the kinds and `*`; then their light
    /// variants: what `core.` classes resolve with.
    app_tokens: Tokens = .empty,
    /// The colours of the app's tokens a package's look implies.
    implied: tokens_mod.Implied = .empty,
    looks: [2][Kind.COUNT + 1]tables.Look = @splat(@splat(.{})),
    look_at: std.AutoHashMapUnmanaged(Sym, LookAt) = .empty,

    fn from(c: *const Composer, owner: u8) From {
        assert(owner <= c.plugins.len);
        return if (owner == 0) .app else c.plugins[owner - 1].from;
    }

    fn health(c: *Composer, kind: tables.HealthKind, of: Sym, by: u8, over: u8) !void {
        assert(by < c.out.owners.items.len);
        assert(over < c.out.owners.items.len);
        try c.out.health.push(c.gpa, .{ .target = of, .kind = kind, .by = by, .over = over });
    }
};

/// Composes `base ⊕ plugin₁ ⊕ … ⊕ pluginₙ` into fresh tables the caller owns. Style values written
/// `@<token>` take the last token of that name in any contribution, parsed for the prop that
/// references it. With `light`, every selector `X.light` lays its props over `X`, and a token
/// `X.light` is the next value of `X`: a later `X`, a package's over the app's, wins. Asserts fewer
/// than 255 plugins. O(E + N log N) for E edits and N nodes.
pub fn compose(
    gpa: Allocator,
    strings: *const Strings,
    base: *const Contribution,
    plugins: []const Plugin,
    light: bool,
) Error!UiTables {
    assert(plugins.len < std.math.maxInt(u8));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: UiTables = .{};
    errdefer out.deinit(gpa);
    try out.owners.ensureTotalCapacity(gpa, plugins.len + 1);
    out.owners.appendAssumeCapacity(.none);
    for (plugins) |p| out.owners.appendAssumeCapacity(p.name);
    var c: Composer = .{
        .gpa = gpa,
        .scratch = arena.allocator(),
        .strings = strings,
        .out = &out,
        .plugins = plugins,
    };
    try findLooks(&c);
    try c.rows.ensureTotalCapacity(c.scratch, base.edits.items.len / 2);
    // Tokens first: a reference resolves to the last definition, wherever it sits.
    const from = try c.scratch.alloc(tokens_mod.Source, plugins.len + 1);
    for (from, 0..) |*f, o| {
        const edits = contribution(base, plugins, o).edits.items;
        assert(edits.len <= Contribution.CAPACITY);
        f.* = .{ .edits = edits, .app = c.from(@intCast(o)) == .app };
        for (edits) |e| if (e == .token) {
            const name = tokens_mod.nameOf(strings, e.token.name, light) orelse continue;
            try c.tokens.put(c.scratch, name, e.token.value);
            if (f.app) try c.app_tokens.put(c.scratch, name, e.token.value);
        };
    }
    const any = strings.find("*");
    c.implied = try tokens_mod.implied(c.scratch, from, any, &c.tokens, &c.app_tokens);
    for (from, 0..) |f, o| for (f.edits) |e| try apply(&c, e, @intCast(o));
    if (light) try lightVariants(&c);
    try buildStyles(&c);
    try tree.build(gpa, c.scratch, c.rows.items, &c.by_id, &c.selector_row, &out);
    try buildKeymap(&c);
    assert(out.owners.items.len == plugins.len + 1);
    assert(out.nodes.len() <= c.rows.items.len);
    return out;
}

/// One contribution as record text: a plugin's `ui ++ "\n" ++ keymap` set, the theme, the user
/// keymap.
pub const Set = struct { name: []const u8, body: []const u8, from: From = .package };

/// What `composeSets` composes, in owner order.
pub const Layers = struct {
    /// The base contribution's text (owner 0).
    base: []const u8,
    /// Load order, then theme, then user keymap.
    sets: []const Set,
    /// Already parsed contributions after the sets: the core layer, then the state
    /// contribution last, so `patchLast` applies to it.
    tail: []const Plugin = &.{},
    /// Lay `X.light` selectors over `X`.
    light: bool = false,
};

/// Parses the base and each set and composes them with the tail (`Layers`). `rejects` has
/// one list per text, base first, each empty on entry; set names are interned into
/// `strings`. The parsed sets are scratch, freed on return: call again when they change.
pub fn composeSets(
    gpa: Allocator,
    strings: *Strings,
    layers: Layers,
    rejects: []std.ArrayList(records.Reject),
) Error!UiTables {
    assert(rejects.len == layers.sets.len + 1);
    assert(layers.sets.len + layers.tail.len < std.math.maxInt(u8));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try a.alloc(Contribution, layers.sets.len + 1);
    @memset(parsed, .{});
    defer for (parsed) |*c| c.edits.deinit(gpa);
    const plugins = try a.alloc(Plugin, layers.sets.len + layers.tail.len);
    for (parsed, 0..) |*c, i| {
        const text = if (i == 0) layers.base else layers.sets[i - 1].body;
        // gpa, not the arena: the interned strings outlive this call.
        try records.parse(gpa, strings, text, c, &rejects[i]);
        if (i == 0) continue;
        const name = try strings.intern(gpa, layers.sets[i - 1].name);
        plugins[i - 1] = .{ .name = name, .contribution = c, .from = layers.sets[i - 1].from };
    }
    @memcpy(plugins[layers.sets.len..], layers.tail);
    var out = try compose(gpa, strings, &parsed[0], plugins, layers.light);
    errdefer out.deinit(gpa);
    try showKeys(gpa, a, strings, &out);
    assert(out.owners.items.len == plugins.len + 1);
    return out;
}

/// Gives each menu item and button the key its command has now, whoever bound it: the records name
/// none. A button that is an icon shows it in its tooltip.
fn showKeys(gpa: Allocator, a: Allocator, strings: *Strings, t: *UiTables) Error!void {
    const k = &t.keymap;
    var keys: std.AutoHashMapUnmanaged(u32, Sym) = .empty;
    try keys.ensureTotalCapacity(a, @intCast(k.command.items.len));
    // Two passes: a chord that works everywhere goes before one of a context.
    for ([_]bool{ true, false }) |always| {
        for (k.command.items, k.when.items, k.chord.items) |c, w, chord| {
            if (c == 0 or c == keymap.Keymap.UNBOUND or (w == .always) != always) continue;
            const slot = keys.getOrPutAssumeCapacity(c);
            if (slot.found_existing) continue;
            const text = try std.fmt.allocPrint(a, "{f}", .{chord});
            slot.value_ptr.* = try strings.intern(gpa, text);
        }
    }
    const n = &t.nodes;
    for (n.items(.kind), n.items(.command), n.items(.accel)) |kind, c, *accel| {
        if (kind != .item and kind != .button) continue;
        if (keys.get(@backingInt(c))) |text| accel.* = text;
    }
}

/// Brings tables that `compose` built with `old` as the **last** contribution up to `new`
/// without composing again, when the two differ only in the values of `set` edits (the same
/// edits in the same order otherwise, `style` excepted: a node's class derives from it).
/// Returns false, changing nothing, when they differ any other way; the caller composes.
/// The result equals `compose` with `new` last. O(edits × changed props), no allocation.
pub fn patchLast(t: *UiTables, old: *const Contribution, new: *const Contribution) bool {
    assert(t.owners.items.len > 0); // tables come from `compose`
    const a = old.edits.items;
    const b = new.edits.items;
    if (a.len != b.len) return false;
    // Pass 1: every difference is a value-only `set`.
    for (a, b) |x, y| {
        if (std.meta.eql(x, y)) continue;
        if (x != .set or y != .set) return false;
        if (x.set.id != y.set.id or x.set.prop != y.set.prop or x.set.prop == .style) return false;
    }
    // Pass 2: each changed prop's deciding edit is a `set` with no re-declaration or
    // removal of its node after it (those would reset the prop: compose instead).
    for (a, b) |x, y| {
        if (!std.meta.eql(x, y) and lastSet(b, y.set.id, y.set.prop) == null) return false;
    }
    for (a, b) |x, y| {
        if (std.meta.eql(x, y)) continue;
        const value = lastSet(b, y.set.id, y.set.prop) orelse unreachable;
        // A target that did not compose (unknown, removed, orphaned) shows nothing either way.
        const ix = t.nodes.find(y.set.id) orelse continue;
        t.nodes.prop(y.set.prop)[ix] = value;
    }
    assert(t.nodes.prop(.label).len == t.nodes.len());
    return true;
}

/// Sets (`id`, `prop`) to `value` in `t` and in `c`, the contribution `t` was composed or
/// patched with last, as `patchLast` with that one value changed. False, nothing changed, when
/// no `set` of `c` decides it.
pub fn patchOne(t: *UiTables, c: *Contribution, id: Sym, prop: Prop, value: Sym) bool {
    assert(prop != .style);
    const ix = t.nodes.find(id) orelse return false;
    var i = c.edits.items.len;
    while (i > 0) {
        i -= 1;
        switch (c.edits.items[i]) {
            .set => |*s| if (s.id == id and s.prop == prop) {
                s.value = value;
                t.nodes.prop(prop)[ix] = value;
                return true;
            },
            .node => |n| if (n.id == id) return false,
            .remove => |r| if (r.id == id) return false,
            else => {},
        }
    }
    return false;
}

/// The value of the last `set` of (`id`, `prop`) in `edits`; null when a `node` or `remove`
/// of `id` comes after it.
fn lastSet(edits: []const Edit, id: Sym, prop: Prop) ?Sym {
    assert(edits.len <= Contribution.CAPACITY);
    assert(prop != .style);
    var i = edits.len;
    while (i > 0) {
        i -= 1;
        switch (edits[i]) {
            .set => |s| if (s.id == id and s.prop == prop) return s.value,
            .node => |n| if (n.id == id) return null,
            .remove => |r| if (r.id == id) return null,
            else => {},
        }
    }
    unreachable; // a changed set is in `edits`
}

fn contribution(base: *const Contribution, plugins: []const Plugin, o: usize) *const Contribution {
    assert(o <= plugins.len);
    assert(plugins.len < std.math.maxInt(u8));
    return if (o == 0) base else plugins[o - 1].contribution;
}

/// Applies one edit of contribution `owner`.
fn apply(c: *Composer, edit: Edit, owner: u8) Error!void {
    assert(owner < c.out.owners.items.len);
    assert(c.rows.items.len == c.by_id.count());
    if (c.from(owner) == .package) if (refusal(c.strings, edit)) |r| return refuse(c, r, owner);
    switch (edit) {
        .node => |n| try declare(c, n.id, n.kind, owner),
        .set, .parent, .order => {
            const id = switch (edit) {
                inline .set, .parent, .order => |e| e.id,
                else => unreachable,
            };
            const row = try target(c, id, owner) orelse return;
            if (row.owner != owner) try c.health(.prop_overridden, id, owner, row.owner);
            switch (edit) {
                .set => |s| row.props[@backingInt(s.prop)] = s.value,
                .parent => |p| row.parent = p.parent,
                .order => |o| row.order = o.order,
                else => unreachable,
            }
        },
        .remove => |r| {
            const row = try target(c, r.id, owner) orelse return;
            if (row.owner != owner) try c.health(.node_removed, r.id, owner, row.owner);
            row.live = false;
        },
        .style => |s| {
            try setStyle(c, s.selector, s.prop, s.value, owner);
            if (c.from(owner) == .app) setLook(c, s.selector, s.prop, s.value);
        },
        .style_ref => |s| {
            const app = c.from(owner) == .app;
            const ours = if (app) tokenValue(c, &c.app_tokens, s.token, s.prop) else null;
            const value = if (isCore(c.strings, s.selector))
                ours
            else
                tokenValue(c, &c.tokens, s.token, s.prop);
            if (value) |x| {
                try setStyle(c, s.selector, s.prop, x, owner);
            } else try c.health(.unknown_token, s.token, owner, owner);
            if (ours) |x| setLook(c, s.selector, s.prop, x);
        },
        .token => {},
        .key => |k| try key(c, k.chord, k.when, k.command, owner),
        .pane => |p| {
            // ponytail: a re-declared pane is no health row; add one (PaneOverridden) when themes
            // start moving panes and a user asks who moved one.
            _ = try c.out.panes.upsert(c.gpa, .{
                .id = p.id,
                .title = p.title,
                .size = p.size,
                .dock = p.dock,
            });
        },
    }
}

/// Why a package's record is dropped, and the core name or the command it named.
pub const Refusal = struct {
    kind: tables.HealthKind,
    target: Sym,

    /// One line for the person or the package's author: the name, cut and escaped (a package
    /// chose it), and why it is not theirs.
    pub fn text(r: Refusal, strings: *const Strings, buf: *[512]u8) []const u8 {
        const name = strings.get(r.target);
        const why = switch (r.kind) {
            .core_refused => "`core.` nodes and styles are the editor's",
            .command_refused => "only the editor's own buttons and keys run it",
            else => unreachable,
        };
        const args = .{ std.zig.fmtString(name[0..@min(name.len, NAME_SHOWN)]), why };
        // tidy: allow(swallowed-error) a shown byte is at most four, the rest is a fixed text
        return std.fmt.bufPrint(buf, "{f}: {s}; the record is dropped", args) catch unreachable;
    }

    const NAME_SHOWN = 80;
};

/// Why `edit` is none a package may make; null when it may.
pub fn refusal(strings: *const Strings, edit: Edit) ?Refusal {
    const named: [2]Sym = switch (edit) {
        .node => |n| .{ n.id, .none },
        .remove => |r| .{ r.id, .none },
        .order => |o| .{ o.id, .none },
        .parent => |p| .{ p.id, p.parent },
        // A node in a core class would pass for the app's own question.
        .set => |s| .{ s.id, if (s.prop == .style) s.value else .none },
        .style => |s| .{ s.selector, .none },
        .style_ref => |s| .{ s.selector, .none },
        .token, .key, .pane => .{ .none, .none },
    };
    assert(!isCore(strings, .none));
    for (named) |x| if (isCore(strings, x)) return .{ .kind = .core_refused, .target = x };
    const command: Sym = switch (edit) {
        .set => |s| if (s.prop == .command or s.prop == .input) s.value else .none,
        .key => |k| k.command,
        else => .none,
    };
    if (!keymap.commands.personOnly(strings.get(command))) return null;
    return .{ .kind = .command_refused, .target = command };
}

/// One health row for a run of records that name the same thing (a node and its attributes).
fn refuse(c: *Composer, r: Refusal, owner: u8) Allocator.Error!void {
    assert(c.from(owner) == .package);
    const rows = &c.out.health.rows;
    if (rows.len > 0) {
        const last = rows.get(rows.len - 1);
        if (last.kind == r.kind and last.target == r.target and last.by == owner) return;
    }
    try c.health(r.kind, r.target, owner, owner);
}

fn isCore(strings: *const Strings, name: Sym) bool {
    return std.mem.startsWith(u8, strings.get(name), CORE_PREFIX);
}

fn tokenValue(c: *const Composer, tokens: *const Tokens, name: Sym, prop: StyleProp) ?u32 {
    if (tokens == &c.tokens and prop.isColour()) if (c.implied.get(name)) |v| return v;
    const value = tokens.get(name) orelse return null;
    return prop.parseValue(c.strings.get(value));
}

/// Where the selectors that name a kind, `*` or a light variant of one keep the app's look.
fn findLooks(c: *Composer) Allocator.Error!void {
    var buf: [32]u8 = undefined;
    for (0..Kind.COUNT + 1) |k| {
        const star = k == Kind.COUNT;
        const name = if (star) "*" else @tagName(@as(Kind, @fromBackingInt(@intCast(k))));
        // tidy: allow(swallowed-error) a kind's name is a short word
        const lit = std.fmt.bufPrint(&buf, "{s}" ++ LIGHT, .{name}) catch unreachable;
        for ([_][]const u8{ name, lit }, [_]bool{ false, true }) |s, light| {
            const sym = c.strings.find(s) orelse continue; // no record names it
            try c.look_at.put(c.scratch, sym, .{ .light = light, .k = @intCast(k) });
        }
    }
    assert(c.look_at.count() <= 2 * (Kind.COUNT + 1));
}

/// Keeps what an app's record sets on a kind or `*`.
fn setLook(c: *Composer, selector: Sym, prop: StyleProp, value: u32) void {
    const at = c.look_at.get(selector) orelse return;
    assert(at.k <= Kind.COUNT);
    c.looks[@intFromBool(at.light)][at.k].put(prop, value);
}

/// `node` edit: a fresh row, or a reset of the existing one (keeping its declaration seq).
fn declare(c: *Composer, id: Sym, kind: Kind, owner: u8) Error!void {
    var fresh: Row = .{
        .props = @splat(.none),
        .id = id,
        .parent = .none,
        .order = 0,
        .seq = @intCast(c.rows.items.len),
        .kind = kind,
        .owner = owner,
        .live = true,
    };
    const got = try c.by_id.getOrPut(c.scratch, id);
    if (got.found_existing) {
        const old = &c.rows.items[got.value_ptr.*];
        if (old.live and old.owner != owner) try c.health(.node_replaced, id, owner, old.owner);
        fresh.seq = old.seq;
        old.* = fresh;
    } else {
        got.value_ptr.* = @intCast(c.rows.items.len);
        try c.rows.append(c.scratch, fresh);
    }
    assert(c.rows.items.len == c.by_id.count());
    assert(c.rows.items[c.by_id.get(id).?].live);
}

/// The live row an edit of `id` targets; a missing or removed one is a health row.
fn target(c: *Composer, id: Sym, owner: u8) Error!?*Row {
    assert(c.by_id.count() == c.rows.items.len);
    const r = c.by_id.get(id);
    if (r == null or !c.rows.items[r.?].live) {
        try c.health(.unknown_target, id, owner, owner);
        return null;
    }
    const row = &c.rows.items[r.?];
    assert(row.id == id);
    return row;
}

/// `style` edit: sets one prop of `selector`, creating the selector on first sight.
fn setStyle(c: *Composer, selector: Sym, prop: StyleProp, value: u32, owner: u8) Error!void {
    const p = @backingInt(prop);
    const s = &c.selectors.items[try selectorRow(c, selector)];
    assert(s.name == selector);
    const bit = @as(u32, 1) << @intCast(p);
    if (s.set & bit != 0 and s.owner[p] != owner) {
        try c.health(.style_overridden, selector, owner, s.owner[p]);
    }
    s.value[p] = value;
    s.set |= bit;
    s.owner[p] = owner;
    assert(s.set != 0);
}

fn selectorRow(c: *Composer, name: Sym) Allocator.Error!u32 {
    assert(c.selector_row.count() == c.selectors.items.len);
    const got = try c.selector_row.getOrPut(c.scratch, name);
    if (!got.found_existing) {
        got.value_ptr.* = @intCast(c.selectors.items.len);
        try c.selectors.append(c.scratch, .{ .name = name });
    }
    assert(c.selector_row.count() == c.selectors.items.len);
    return got.value_ptr.*;
}

/// `key` edit: one slot per (chord, context); an unbind is a binding to nothing, so it
/// overrides (and reports) like any other.
fn key(c: *Composer, chord: keymap.Chord, when: keymap.When, command: Sym, owner: u8) !void {
    assert(@backingInt(when) < keymap.When.COUNT);
    const k = (@as(u40, @backingInt(chord)) << 8) | @backingInt(when);
    const got = try c.keys.getOrPut(c.scratch, k);
    if (got.found_existing) {
        const old = got.value_ptr.*;
        if (old.owner != owner and old.command != .none) {
            try c.health(.key_overridden, old.command, owner, old.owner);
        }
    }
    got.value_ptr.* = .{ .command = command, .owner = owner };
    assert(c.keys.count() > 0);
}

/// Lays each `X.light` selector's set props over `X` (adding `X` when only a string names it).
fn lightVariants(c: *Composer) Allocator.Error!void {
    const before = c.selectors.items.len;
    assert(before == c.selector_row.count());
    for (0..before) |i| {
        const name = c.strings.get(c.selectors.items[i].name);
        if (!std.mem.endsWith(u8, name, LIGHT)) continue;
        const base = c.strings.find(name[0 .. name.len - LIGHT.len]) orelse continue;
        const v = c.selectors.items[i];
        const s = &c.selectors.items[try selectorRow(c, base)];
        for (0..StyleProp.COUNT) |p| {
            if (v.set & (@as(u32, 1) << @intCast(p)) == 0) continue;
            s.value[p] = v.value[p];
            s.owner[p] = v.owner[p];
        }
        s.set |= v.set;
    }
    for (&c.looks[0], &c.looks[1]) |*base, *lit| for (std.enums.values(StyleProp)) |p| {
        if (lit.get(p)) |v| base.put(p, v);
    };
    assert(c.selectors.items.len <= 2 * before);
}

/// The style table, with each kind's row and the `*` row resolved once.
fn buildStyles(c: *Composer) Error!void {
    const sel = c.selectors.items;
    if (sel.len >= NO_STYLE) return error.CapacityExceeded;
    const styles: *UiStyles = &c.out.styles;
    try styles.rows.ensureTotalCapacity(c.gpa, sel.len);
    for (sel) |s| {
        styles.rows.appendAssumeCapacity(.{
            .value = s.value,
            .selector = s.name,
            .set = s.set,
            .core = isCore(c.strings, s.name),
        });
    }
    styles.app = c.looks[0];
    for (std.enums.values(Kind)) |k| {
        styles.kind_row[@backingInt(k)] = rowOf(c, c.strings.find(@tagName(k)));
    }
    styles.default_row = rowOf(c, c.strings.find("*"));
    assert(styles.rows.len == sel.len);
    assert(styles.default_row == NO_STYLE or styles.default_row < sel.len);
}

fn rowOf(c: *const Composer, name: ?Sym) u16 {
    assert(c.selector_row.count() == c.out.styles.rows.len);
    const r = c.selector_row.get(name orelse return NO_STYLE) orelse return NO_STYLE;
    assert(r < NO_STYLE);
    return @intCast(r);
}

/// The keymap rows sorted by (chord, context); a context-free unbind is the same as no row.
fn buildKeymap(c: *Composer) Allocator.Error!void {
    var rows: std.ArrayList(Keymap.Row) = .empty;
    try rows.ensureTotalCapacity(c.scratch, c.keys.count());
    var it = c.keys.iterator();
    while (it.next()) |kv| {
        const when: keymap.When = @fromBackingInt(@as(u8, @truncate(kv.key_ptr.*)));
        const command = kv.value_ptr.command;
        if (when == .always and command == .none) continue;
        assert(command.raw() != Keymap.UNBOUND);
        rows.appendAssumeCapacity(.{
            .chord = @fromBackingInt(@as(u32, @intCast(kv.key_ptr.* >> 8))),
            .when = when,
            .command = if (command == .none) Keymap.UNBOUND else command.raw(),
        });
    }
    std.mem.sortUnstable(Keymap.Row, rows.items, {}, rowBefore);
    try c.out.keymap.set(c.gpa, rows.items);
    assert(c.out.keymap.chord.items.len == rows.items.len);
}

fn rowBefore(_: void, a: Keymap.Row, b: Keymap.Row) bool {
    assert(@backingInt(a.when) < keymap.When.COUNT);
    const ka = (@as(u40, @backingInt(a.chord)) << 8) | @backingInt(a.when);
    const kb = (@as(u40, @backingInt(b.chord)) << 8) | @backingInt(b.when);
    assert(ka != kb); // one slot per (chord, context)
    return ka < kb;
}
