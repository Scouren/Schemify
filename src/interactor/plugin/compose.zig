//! Contribution composition: every plugin's sets and the plugin order in ->
//! `plugin_1 +... + plugin_n` per (kind, scope), last wins, plus every override and the
//! expression-function registry out. Deterministic: same inputs, same output. Records come out
//! grouped by kind (declaration order), then scope (byte order), then first appearance; a key keeps
//! the position where it first appeared. A `node X` or `remove X` record (a full redefinition) also
//! drops every `set X...` composed before it, as the UI composition does; a later `set X...`
//! appears again, at its new position. Every replaced or dropped record is one `Override`.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const contributions = @import("contributions.zig");
const Contributions = contributions.Contributions;

/// One record that survived composition.
pub const ComposedRecord = struct {
    kind: abi.Kind,
    scope: []const u8,
    /// Record word and first value (`node tools.x`, `command x.run`; `set` adds the
    /// property; `remove X` shares `node X`'s key).
    key: []const u8,
    owner: u32,
    /// The record line plus its indented lines.
    text: []const u8,
};

/// A record replaced by a later record with the same key (`loser == winner` for a
/// duplicate within one set).
const Override = struct {
    kind: abi.Kind,
    scope: []const u8,
    key: []const u8,
    loser: u32,
    winner: u32,
};

/// The function registry: one row per composed `function` record, sorted by name.
pub const Functions = struct {
    name: []const []const u8 = &.{},
    plugin: []const u32 = &.{},
    fn_id: []const u32 = &.{},
    arity: []const u8 = &.{},

    /// The row of `name`, if registered. O(log rows).
    pub fn find(f: *const Functions, name: []const u8) ?usize {
        assert(f.name.len == f.plugin.len);
        assert(f.name.len == f.arity.len);
        var lo: usize = 0;
        var hi: usize = f.name.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, f.name[mid], name)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return mid,
            }
        }
        return null;
    }
};

/// The composition; every slice lives in `arena`.
pub const Composed = struct {
    arena: std.heap.ArenaAllocator,
    records: []const ComposedRecord = &.{},
    overrides: []const Override = &.{},
    functions: Functions = .{},

    /// An empty composition.
    pub fn init(gpa: Allocator) Composed {
        const c: Composed = .{ .arena = .init(gpa) };
        assert(c.records.len == 0);
        assert(c.overrides.len == 0);
        return c;
    }

    /// Frees the composition.
    pub fn deinit(c: *Composed) void {
        assert(c.functions.name.len <= c.records.len);
        c.arena.deinit();
        c.* = undefined;
    }

    /// The records of `kind` (all scopes). O(log records).
    pub fn of(c: *const Composed, kind: abi.Kind) []const ComposedRecord {
        const start = lowerBound(c.records, @backingInt(kind));
        const end = lowerBound(c.records, @as(u16, @backingInt(kind)) + 1);
        assert(start <= end);
        return c.records[start..end];
    }

    /// The surviving record of (`kind`, `key`) in any scope.
    pub fn find(c: *const Composed, kind: abi.Kind, key: []const u8) ?*const ComposedRecord {
        for (c.of(kind)) |*r| {
            if (std.mem.eql(u8, r.key, key)) return r;
        }
        return null;
    }
};

fn lowerBound(records: []const ComposedRecord, kind: u16) usize {
    var lo: usize = 0;
    var hi: usize = records.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (@backingInt(records[mid].kind) < kind) lo = mid + 1 else hi = mid;
    }
    assert(lo <= records.len);
    return lo;
}

const Set = struct { kind: abi.Kind, scope: []const u8, place: usize, row: usize };

fn setLess(_: void, a: Set, b: Set) bool {
    if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
    switch (std.mem.order(u8, a.scope, b.scope)) {
        .lt => return true,
        .gt => return false,
        .eq => return a.place < b.place,
    }
}

/// Composes every set of the plugins in `order` (others are ignored). Asserts that every
/// set validates, which intake guarantees.
pub fn compose(
    gpa: Allocator,
    c: *const Contributions,
    order: []const u32,
) Allocator.Error!Composed {
    var out: Composed = .init(gpa);
    errdefer out.deinit();
    const arena = out.arena.allocator();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var sets: std.ArrayList(Set) = .empty;
    try sets.ensureTotalCapacity(scratch.allocator(), c.len());
    for (0..c.len()) |i| {
        const r = c.row(i);
        // ponytail: linear place lookup, order <= 255 plugins.
        const place = std.mem.indexOfScalar(u32, order, r.plugin) orelse continue;
        sets.appendAssumeCapacity(.{ .kind = r.kind, .scope = r.scope, .place = place, .row = i });
    }
    std.mem.sort(Set, sets.items, {}, setLess);
    var records: std.ArrayList(ComposedRecord) = .empty;
    var overrides: std.ArrayList(Override) = .empty;
    var start: usize = 0;
    while (start < sets.items.len) {
        var end = start + 1;
        while (end < sets.items.len and sets.items[end].kind == sets.items[start].kind and
            std.mem.eql(u8, sets.items[end].scope, sets.items[start].scope)) end += 1;
        try composeGroup(
            arena,
            scratch.allocator(),
            c,
            sets.items[start..end],
            &records,
            &overrides,
        );
        start = end;
    }
    out.records = records.items;
    out.overrides = overrides.items;
    out.functions = try functions(arena, scratch.allocator(), out.of(.functions));
    assert(out.functions.name.len == out.of(.functions).len);
    return out;
}

/// Composes one (kind, scope) group, its sets in plugin order, onto `records`.
fn composeGroup(
    arena: Allocator,
    scratch: Allocator,
    c: *const Contributions,
    group: []const Set,
    records: *std.ArrayList(ComposedRecord),
    overrides: *std.ArrayList(Override),
) Allocator.Error!void {
    assert(group.len > 0);
    const first = records.items.len;
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    var dropped: std.ArrayList(bool) = .empty;
    const scope = try arena.dupe(u8, group[0].scope);
    for (group) |set| {
        const row = c.row(set.row);
        const keyed = contributions.setRecords(scratch, row.kind, row.body) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => unreachable, // validated at intake
        };
        try dropped.ensureUnusedCapacity(scratch, keyed.len);
        for (keyed) |rec| {
            const text = try arena.dupe(u8, rec.text);
            if (std.mem.startsWith(u8, rec.key, "node ")) {
                const redefined: Redefined = .{ .row = row, .scope = scope, .first = first };
                try dropSets(scratch, arena, rec.key["node ".len..], redefined, .{
                    .index = &index,
                    .dropped = dropped.items,
                    .records = records.items,
                    .overrides = overrides,
                });
            }
            if (index.get(rec.key)) |i| {
                const won = &records.items[i];
                try overrides.append(arena, .{
                    .kind = row.kind,
                    .scope = scope,
                    .key = won.key,
                    .loser = won.owner,
                    .winner = row.plugin,
                });
                won.owner = row.plugin;
                won.text = text;
                continue;
            }
            const key = try arena.dupe(u8, rec.key);
            try index.put(scratch, key, records.items.len);
            dropped.appendAssumeCapacity(false);
            try records.append(arena, .{
                .kind = row.kind,
                .scope = scope,
                .key = key,
                .owner = row.plugin,
                .text = text,
            });
        }
    }
    assert(records.items.len - first == dropped.items.len);
    var kept = first;
    for (records.items[first..], dropped.items) |r, gone| {
        if (gone) continue;
        records.items[kept] = r;
        kept += 1;
    }
    records.shrinkRetainingCapacity(kept);
    assert(records.items.len - first == index.count());
}

/// Which `node X` record is redefining: its set's row, scope and group start.
const Redefined = struct {
    row: contributions.Row,
    scope: []const u8,
    first: usize,
};

/// The group state `dropSets` edits.
const Group = struct {
    index: *std.StringHashMapUnmanaged(usize),
    dropped: []bool,
    records: []const ComposedRecord,
    overrides: *std.ArrayList(Override),
};

/// Drops every composed `set <node>...` of the group, one override each.
// tidy: allow-fn(allocation-in-loop) stale keys of unknown count
fn dropSets(
    scratch: Allocator,
    arena: Allocator,
    node: []const u8,
    x: Redefined,
    g: Group,
) Allocator.Error!void {
    const prefix = try std.mem.concat(scratch, u8, &.{ "set ", node, " " });
    var stale: std.ArrayList([]const u8) = .empty;
    // ponytail: a scan of the group's keys per `node` record; an ordered index if a group's records
    // x redefinitions gets large.
    var it = g.index.keyIterator();
    while (it.next()) |k| {
        if (std.mem.startsWith(u8, k.*, prefix)) try stale.append(scratch, k.*);
    }
    std.mem.sort([]const u8, stale.items, {}, keyLess);
    for (stale.items) |key| {
        const i = g.index.fetchRemove(key).?.value;
        g.dropped[i - x.first] = true;
        try g.overrides.append(arena, .{
            .kind = x.row.kind,
            .scope = x.scope,
            .key = key,
            .loser = g.records[i].owner,
            .winner = x.row.plugin,
        });
    }
    assert(stale.items.len <= g.records.len);
}

fn keyLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const Indexed = struct { name: []const u8, at: usize };

fn nameLess(_: void, a: Indexed, b: Indexed) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The registry of the composed `function` records, sorted by name.
fn functions(
    arena: Allocator,
    scratch: Allocator,
    records: []const ComposedRecord,
) Allocator.Error!Functions {
    const rows = try scratch.alloc(contributions.FunctionRow, records.len);
    const order = try scratch.alloc(Indexed, records.len);
    for (records, rows, order, 0..) |r, *row, *o, i| {
        assert(r.kind == .functions);
        const doc = contributions.lex(scratch, r.text) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => unreachable, // validated at intake
        };
        row.* = contributions.functionRow(&doc, 1) catch |e| switch (e) {
            error.Parse => unreachable, // validated at intake
        };
        o.* = .{ .name = row.name, .at = i };
    }
    std.mem.sort(Indexed, order, {}, nameLess);
    const name = try arena.alloc([]const u8, records.len);
    const plugin = try arena.alloc(u32, records.len);
    const fn_id = try arena.alloc(u32, records.len);
    const arity = try arena.alloc(u8, records.len);
    for (order, 0..) |o, i| {
        name[i] = try arena.dupe(u8, o.name);
        plugin[i] = records[o.at].owner;
        fn_id[i] = rows[o.at].fn_id;
        arity[i] = rows[o.at].arity;
    }
    for (1..@max(name.len, 1)) |i| assert(std.mem.lessThan(u8, name[i - 1], name[i]));
    return .{ .name = name, .plugin = plugin, .fn_id = fn_id, .arity = arity };
}

const testing = std.testing;

test "last plugin wins and keeps first position; functions are sorted" {
    const gpa = testing.allocator;
    var c: Contributions = .{};
    defer c.deinit(gpa);
    try c.set(gpa, 1, .commands, "", "command a \"A1\"\ncommand b \"B1\"");
    try c.set(gpa, 2, .commands, "", "command b \"B2\"\ncommand c \"C2\"");
    try c.set(gpa, 2, .functions, "", "function z.f 1 2\nfunction a.g 0 1");
    try c.set(gpa, 3, .annotations, "lvs", "mark x info y");
    try c.set(gpa, 3, .annotations, "erc", "mark x info y");
    var composed = try compose(gpa, &c, &.{ 1, 2, 3 });
    defer composed.deinit();
    const cmds = composed.of(.commands);
    try testing.expectEqual(@as(usize, 3), cmds.len);
    try testing.expectEqualStrings("command b", cmds[1].key);
    try testing.expectEqual(@as(u32, 2), cmds[1].owner);
    try testing.expectEqual(@as(usize, 1), composed.overrides.len);
    try testing.expectEqual(@as(u32, 1), composed.overrides[0].loser);
    try testing.expectEqualStrings("erc", composed.of(.annotations)[0].scope);
    try testing.expectEqual(@as(?usize, 0), composed.functions.find("a.g"));
    try testing.expectEqual(@as(u32, 1), composed.functions.fn_id[1]);
    try testing.expect(composed.find(.commands, "command c") != null);
    var reversed = try compose(gpa, &c, &.{ 2, 1 });
    defer reversed.deinit();
    try testing.expectEqual(@as(u32, 1), reversed.find(.commands, "command b").?.owner);
    try testing.expectEqual(@as(usize, 0), reversed.of(.annotations).len);
}
