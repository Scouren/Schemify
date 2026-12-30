//! UI-as-data tables: the edits a contribution holds and the composed tables `compose` writes from
//! them. Only `compose` and `patchLast` write; everyone else reads the columns.
//!
//! Data design: contributions (the base plus one per plugin, each a list of `Edit`s parsed
//! from line records) → `UiNodes` (SoA, depth-first pre-order, siblings sorted by
//! (order, declaration)), `UiStyles` (one row per selector, AoS values: all props of a row
//! are read together), the keymap (`entity/keymap`'s `Keymap`, commands as `Sym` handles),
//! `Panes` and the `Health` report. Widths: node index `u16` (`NO_NODE`), owner `u8`
//! (0 = base), every string a `u32` `Sym`, style values `u32` (RGBA8 or px). Lifetime:
//! session; the tables are rebuilt from scratch whenever a contribution changes.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const keymap = @import("../keymap/keymap.zig");
const kinds = @import("kinds.zig");
const strings_mod = @import("strings.zig");

const Kind = kinds.Kind;
const Prop = kinds.Prop;
const StyleProp = kinds.StyleProp;
const Dock = kinds.Dock;
const Sym = strings_mod.Sym;
const Strings = strings_mod.Strings;
const Chord = keymap.Chord;
const When = keymap.When;

/// Index of a node in `UiNodes`; valid until the next `compose`.
pub const NodeIx = u16;
/// "No node": the parent of a root (the window, dialogs).
pub const NO_NODE: NodeIx = std.math.maxInt(u16);
/// "No selector" for style rows.
pub const NO_STYLE: u16 = std.math.maxInt(u16);

/// One UI edit: the vocabulary of `contribute ui` / `contribute keymap`.
pub const Edit = union(enum) {
    /// Declares (or re-declares, resetting props) node `id`.
    node: struct { id: Sym, kind: Kind },
    /// Sets one string prop (`.none` clears it).
    set: struct { id: Sym, prop: Prop, value: Sym },
    /// Re-parents a node (`.none` makes it a root).
    parent: struct { id: Sym, parent: Sym },
    /// Sets the sibling sort key (default 0; ties keep declaration order).
    order: struct { id: Sym, order: i32 },
    /// Removes a node and, implicitly, its subtree.
    remove: struct { id: Sym },
    /// Sets one style prop on a selector (a kind word, a class, or `*`) to a parsed value.
    style: struct { selector: Sym, prop: StyleProp, value: u32 },
    /// Sets one style prop to token `token`'s value (`<prop> @<token>`), resolved by
    /// `compose` against the prop's kind.
    style_ref: struct { selector: Sym, prop: StyleProp, token: Sym },
    /// Defines a token (`color <name> <hex>`, `size <name> <px>`), its value as written.
    token: struct { name: Sym, value: Sym },
    /// Binds a chord in a context to a command; `.none` unbinds it (`key <chord> -`).
    key: struct { chord: Chord, when: When, command: Sym },
    /// Declares (or re-declares) pane `id`; `size` is the dock's first size in px.
    pane: struct { id: Sym, title: Sym, dock: Dock, size: u16 },
};

comptime {
    assert(@sizeOf(Edit) == 16);
}

/// One contribution's edits, in record order. Capacity `CAPACITY` (the parser's limit).
pub const Contribution = struct {
    edits: std.ArrayList(Edit) = .empty,

    /// Maximum edits per contribution.
    pub const CAPACITY: usize = 1 << 18;

    /// Frees the edits.
    pub fn deinit(c: *Contribution, gpa: Allocator) void {
        assert(c.edits.items.len <= CAPACITY);
        c.edits.deinit(gpa);
        c.* = undefined;
    }

    /// True when both hold the same edits in the same order.
    pub fn eql(a: *const Contribution, b: *const Contribution) bool {
        assert(a.edits.items.len <= CAPACITY);
        assert(b.edits.items.len <= CAPACITY);
        if (a.edits.items.len != b.edits.items.len) return false;
        for (a.edits.items, b.edits.items) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

/// What a health row reports.
pub const HealthKind = enum(u8) {
    /// A node declared by `over` was re-declared by `by`.
    node_replaced,
    /// A prop (or parent/order) of a node declared by `over` was set by `by`.
    prop_overridden,
    /// A node declared by `over` was removed by `by`.
    node_removed,
    /// A style prop set by `over` was set again by `by`.
    style_overridden,
    /// A chord bound by `over` (to `target`) was rebound by `by`.
    key_overridden,
    /// `by` edited a node id that does not exist (`over` = `by`).
    unknown_target,
    /// A node is unreachable from a root (missing parent or a parent cycle) and was dropped.
    orphaned,
    /// `by` referenced a token (`target`) no contribution defines, or one whose value does
    /// not fit the prop; the prop keeps its earlier value.
    unknown_token,
    /// Package `by` named a node or a style of the core layer (`target`): the record is dropped.
    core_refused,
    /// Package `by` put a command that answers for the person (`target`) on a node or a key: the
    /// record is dropped.
    command_refused,
};

/// One health row: `target` is a node id, style selector, token or overridden command.
const HealthRow = struct { target: Sym, kind: HealthKind, by: u8, over: u8 };

/// Health report: one row per overridden or rejected edit, in application order.
pub const Health = struct {
    rows: std.MultiArrayList(HealthRow) = .empty,

    /// Appends one row. Only an unknown target or token, an orphan or a refused record is
    /// reported against its own contribution.
    pub fn push(h: *Health, gpa: Allocator, row: HealthRow) Allocator.Error!void {
        const own = row.kind == .unknown_target or row.kind == .orphaned or
            row.kind == .unknown_token or row.kind == .core_refused or
            row.kind == .command_refused;
        assert(row.by != row.over or own); // an override names two contributions
        const n = h.rows.len;
        try h.rows.append(gpa, row);
        assert(h.rows.len == n + 1);
    }
};

/// One composed node; `UiNodes.rows` holds these as columns. The prop fields are named and
/// ordered as `Prop`, so `UiNodes.prop` maps a `Prop` to its column.
pub const Node = struct {
    /// Stable public id (`file.save`).
    id: Sym,
    /// Parent row (it precedes the node); `NO_NODE` for a root.
    parent: NodeIx,
    /// One past the last descendant: the subtree of `n` is `n..end[n]`.
    end: NodeIx,
    /// Style row of the `style` prop; `NO_STYLE`: none.
    class: u16,
    kind: Kind,
    /// The contribution that declared the node (0 = base).
    owner: u8,
    label: Sym,
    command: Sym,
    accel: Sym,
    style: Sym,
    checked: Sym,
    value: Sym,
    tooltip: Sym,
    disabled: Sym,
    input: Sym,
    icon: Sym,
};

/// Field index of the first prop column (`label`) in `Node`.
const PROP_FIELD0 = 6;

comptime {
    const names = @typeInfo(Node).@"struct".field_names;
    for (@typeInfo(Prop).@"enum".field_names, 0..) |p, i| {
        assert(std.mem.eql(u8, names[PROP_FIELD0 + i], p));
    }
    assert(names.len == PROP_FIELD0 + Prop.COUNT);
}

/// Composed nodes: SoA in depth-first pre-order; a parent always precedes its children.
pub const UiNodes = struct {
    rows: std.MultiArrayList(Node) = .empty,
    /// Node row by id.
    index: std.AutoHashMapUnmanaged(Sym, NodeIx) = .empty,

    /// Maximum node count (one index is the `NO_NODE` sentinel).
    pub const CAPACITY: usize = std.math.maxInt(u16);
    /// A node column, for `items`.
    pub const Field = std.MultiArrayList(Node).Field;

    /// Frees the columns.
    pub fn deinit(n: *UiNodes, gpa: Allocator) void {
        assert(n.index.count() == n.rows.len);
        n.rows.deinit(gpa);
        n.index.deinit(gpa);
        n.* = undefined;
    }

    /// Number of nodes.
    pub fn len(n: *const UiNodes) usize {
        assert(n.rows.len <= CAPACITY);
        assert(n.index.count() == n.rows.len);
        return n.rows.len;
    }

    /// One column.
    pub fn items(n: *const UiNodes, comptime f: Field) []@FieldType(Node, @tagName(f)) {
        assert(n.rows.len <= CAPACITY);
        assert(n.index.count() == n.rows.len);
        return n.rows.items(f);
    }

    /// The column of prop `p` (`.none` = unset).
    pub fn prop(n: *const UiNodes, p: Prop) []Sym {
        assert(@backingInt(p) < Prop.COUNT);
        assert(n.rows.len <= CAPACITY);
        return switch (p) {
            inline else => |t| n.rows.items(@field(Field, @tagName(t))),
        };
    }

    /// Index of the node with public id `id`.
    pub fn find(n: *const UiNodes, id: Sym) ?NodeIx {
        const i = n.index.get(id) orelse return null;
        assert(i < n.rows.len);
        assert(n.rows.items(.id)[i] == id);
        return i;
    }

    /// The node after `i`'s subtree: iterate children as `c = i + 1; while (c < end[i])
    /// c = end[c]`. Asserts `i` is a node.
    pub fn next(n: *const UiNodes, i: NodeIx) NodeIx {
        assert(i < n.rows.len);
        const e = n.rows.items(.end)[i];
        assert(e > i);
        assert(e <= n.rows.len);
        return e;
    }

    /// True when prop `p` (`checked`, `disabled`) of node `i` is set and not `"0"`.
    pub fn isTrue(n: *const UiNodes, strings: *const Strings, i: NodeIx, p: Prop) bool {
        assert(i < n.rows.len);
        assert(p == .checked or p == .disabled);
        const v = n.prop(p)[i];
        if (v == .none) return false;
        return !std.mem.eql(u8, strings.get(v), "0");
    }
};

/// One style selector row; `value[p]` is meaningful where bit `p` of `set` is set.
const StyleRow = struct {
    value: [StyleProp.COUNT]u32,
    selector: Sym,
    set: u32,
    /// A class of the core layer (`core.*`).
    core: bool,
};

/// The props a kind's records set; `value[p]` is meaningful where bit `p` of `set` is set.
pub const Look = struct {
    value: [StyleProp.COUNT]u32 = @splat(0),
    set: u32 = 0,

    /// Sets prop `p`.
    pub fn put(l: *Look, p: StyleProp, v: u32) void {
        assert(@backingInt(p) < StyleProp.COUNT);
        l.value[@backingInt(p)] = v;
        l.set |= @as(u32, 1) << @intCast(@backingInt(p));
    }

    /// Prop `p` when the look sets it.
    pub fn get(l: *const Look, p: StyleProp) ?u32 {
        assert(@backingInt(p) < StyleProp.COUNT);
        const bit = @as(u32, 1) << @intCast(@backingInt(p));
        return if (l.set & bit != 0) l.value[@backingInt(p)] else null;
    }
};

/// Composed styles: one row per selector; resolution class row → kind row → `*` row → 0. Under a
/// core class the kind and `*` are the app's own (`app`): a package's `label` or `*` cannot shrink
/// or hide what the person is asked.
pub const UiStyles = struct {
    rows: std.MultiArrayList(StyleRow) = .empty,
    /// The row styling each kind; `NO_STYLE`: none.
    kind_row: [Kind.COUNT]u16 = @splat(NO_STYLE),
    /// The `*` row; `NO_STYLE`: none.
    default_row: u16 = NO_STYLE,
    /// Each kind's look, then `*`'s, as the app's records alone leave it.
    app: [Kind.COUNT + 1]Look = @splat(.{}),

    /// Frees the rows.
    pub fn deinit(s: *UiStyles, gpa: Allocator) void {
        assert(s.rows.len < NO_STYLE);
        s.rows.deinit(gpa);
        s.* = undefined;
    }

    /// Row of `selector`, or `NO_STYLE`. O(selectors).
    pub fn row(s: *const UiStyles, selector: Sym) u16 {
        assert(s.rows.len < NO_STYLE);
        const i = std.mem.indexOfScalar(Sym, s.rows.items(.selector), selector) orelse
            return NO_STYLE;
        assert(s.rows.items(.selector)[i] == selector);
        return @intCast(i);
    }

    /// Makes every length `percent` of what its records say, for a larger or smaller interface. A
    /// line stays whole pixels and at least one.
    pub fn scale(s: *UiStyles, percent: u32) void {
        assert(percent > 0);
        if (percent == 100) return;
        for (s.rows.items(.value)) |*v| scaleLengths(v, percent);
        for (&s.app) |*l| scaleLengths(&l.value, percent);
    }

    /// Resolves `prop` for a node with class row `class` and kind `kind`; 0 when no
    /// selector sets it. Asserts `class` is `NO_STYLE` or a row.
    pub fn get(s: *const UiStyles, class: u16, kind: Kind, p: StyleProp) u32 {
        assert(class == NO_STYLE or class < s.rows.len);
        assert(s.default_row == NO_STYLE or s.default_row < s.rows.len);
        if (s.lookup(class, p)) |v| return v;
        if (class != NO_STYLE and s.rows.items(.core)[class]) {
            return s.app[@backingInt(kind)].get(p) orelse s.app[Kind.COUNT].get(p) orelse 0;
        }
        return s.lookup(s.kind_row[@backingInt(kind)], p) orelse
            s.lookup(s.default_row, p) orelse 0;
    }

    /// Every prop as `get` resolves it, in one pass over the rows that style the node: the view
    /// asks for a node's whole look several times a frame.
    pub fn all(s: *const UiStyles, class: u16, kind: Kind) [StyleProp.COUNT]u32 {
        assert(class == NO_STYLE or class < s.rows.len);
        var v: [StyleProp.COUNT]u32 = @splat(0);
        const values = s.rows.items(.value);
        const sets = s.rows.items(.set);
        if (class != NO_STYLE and s.rows.items(.core)[class]) {
            const looks = [_]*const Look{ &s.app[Kind.COUNT], &s.app[@backingInt(kind)] };
            for (looks) |l| lay(&v, &l.value, l.set);
        } else for ([_]u16{ s.default_row, s.kind_row[@backingInt(kind)] }) |r| {
            if (r != NO_STYLE) lay(&v, &values[r], sets[r]);
        }
        if (class != NO_STYLE) lay(&v, &values[class], sets[class]);
        return v;
    }

    /// Lays the props `set` names of `value` over `v`.
    fn lay(v: *[StyleProp.COUNT]u32, value: *const [StyleProp.COUNT]u32, set: u32) void {
        const V = @Vector(StyleProp.COUNT, u32);
        const bit: V = comptime blk: {
            var b: [StyleProp.COUNT]u32 = undefined;
            for (&b, 0..) |*x, k| x.* = 1 << k;
            break :blk b;
        };
        const has = @as(V, @splat(set)) & bit != @as(V, @splat(0));
        v.* = @select(u32, has, @as(V, value.*), @as(V, v.*));
    }

    /// Prop `p` of row `r` when that row sets it.
    pub fn lookup(s: *const UiStyles, r: u16, p: StyleProp) ?u32 {
        assert(@backingInt(p) < StyleProp.COUNT);
        if (r == NO_STYLE) return null;
        assert(r < s.rows.len);
        const bit = @as(u32, 1) << @intCast(@backingInt(p));
        if (s.rows.items(.set)[r] & bit == 0) return null;
        return s.rows.items(.value)[r][@backingInt(p)];
    }
};

fn scaleLengths(value: *[StyleProp.COUNT]u32, percent: u32) void {
    for (std.enums.values(StyleProp)) |p| {
        const v = &value[@backingInt(p)];
        if (!p.isLength() or v.* == 0) continue;
        const line = p == .border or p == .underline or p == .mark;
        v.* = @max(1, if (line) v.* * percent / 100 else (v.* * percent + 50) / 100);
    }
}

/// One declared pane: its content node is `<id>.pane`, hosted in the dock `dock.<side>`.
pub const Pane = struct { id: Sym, title: Sym, size: u16, dock: Dock };

/// Composed panes, in first-declaration order (a re-declaration keeps its row).
pub const Panes = struct {
    rows: std.MultiArrayList(Pane) = .empty,

    /// Most panes one composition holds; later declarations of new ids are dropped.
    pub const CAPACITY: usize = 64;

    /// Frees the rows.
    pub fn deinit(p: *Panes, gpa: Allocator) void {
        assert(p.rows.len <= CAPACITY);
        p.rows.deinit(gpa);
        p.* = undefined;
    }

    /// Row of pane `id`. O(panes).
    pub fn find(p: *const Panes, id: Sym) ?usize {
        assert(p.rows.len <= CAPACITY);
        const r = std.mem.indexOfScalar(Sym, p.rows.items(.id), id) orelse return null;
        assert(r < p.rows.len);
        return r;
    }

    /// Declares pane `row.id`, or replaces its title, dock and size. Returns false when the
    /// table is full and the id is new (the declaration is dropped).
    pub fn upsert(p: *Panes, gpa: Allocator, row: Pane) Allocator.Error!bool {
        assert(row.id != .none);
        if (p.find(row.id)) |r| {
            p.rows.set(r, row);
            return true;
        }
        if (p.rows.len == CAPACITY) return false;
        try p.rows.append(gpa, row);
        assert(p.rows.len <= CAPACITY);
        return true;
    }
};

/// Everything `compose` writes. Other modules only read it (single owner).
pub const UiTables = struct {
    nodes: UiNodes = .{},
    styles: UiStyles = .{},
    keymap: keymap.Keymap = .{},
    panes: Panes = .{},
    health: Health = .{},
    /// Contribution names: `[.none (base), plugin₁, …]`, indexed by owner.
    owners: std.ArrayList(Sym) = .empty,

    /// Frees every table.
    pub fn deinit(t: *UiTables, gpa: Allocator) void {
        assert(t.owners.items.len <= 255);
        assert(t.panes.rows.len <= Panes.CAPACITY);
        t.nodes.deinit(gpa);
        t.styles.deinit(gpa);
        t.keymap.deinit(gpa);
        t.panes.deinit(gpa);
        t.health.rows.deinit(gpa);
        t.owners.deinit(gpa);
        t.* = undefined;
    }
};
