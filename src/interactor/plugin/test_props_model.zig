//! The reference model and generators of test_props.zig: generated output records in -> the sets,
//! queue lengths and composition a naive, host-independent model expects out.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const Contributions = plugin.Contributions;
const Kind = abi.Kind;
pub const plugins = [_]u32{ 1, 2, 3 };
pub const kinds = [_]Kind{ .ui, .commands, .keymap, .annotations, .functions };
pub const scopes = [_][]const u8{ "erc", "lvs pass" };
pub const live_doc: u32 = 1;
pub const near_misses = [_][]const u8{
    "frob 1",              "timer 1",                              "log loud x",
    "contribute nonsense", "edit x commit l\n  | op",              "contribute ui\n  attr x",
    "log info \"open",     "contribute commands\n  | node x item",
};

pub const Member = struct { text: []const u8, key: []const u8 };
pub const Pair = struct { name: u8, variant: u8 };

pub const SetSpec = struct { kind: Kind, scope: usize, members: []const Pair };

pub const Record = union(enum) {
    contribute: SetSpec,
    edit: u32,
    run,
    timer: u32,
    log: []const u8,
    garbage: []const u8,
    near_miss: usize,
};

pub fn member(a: Allocator, kind: Kind, p: Pair) !Member {
    const word = ([_][]const u8{ "a", "b", "c", "d" })[p.name % 4];
    const v = p.variant;
    const p_ = std.fmt.allocPrint;
    return switch (kind) {
        .ui => switch (v % 3) {
            0 => .{
                .text = try p_(a, "node {s} item\n  label \"{s}\"", .{ word, word }),
                .key = try p_(a, "node {s}", .{word}),
            },
            1 => .{
                .text = try p_(a, "remove {s}", .{word}),
                .key = try p_(a, "node {s}", .{word}),
            },
            else => .{
                .text = try p_(a, "set {s} label x{d}", .{ word, v }),
                .key = try p_(a, "set {s} label", .{word}),
            },
        },
        .commands => .{
            .text = try p_(a, "command cmd.{s} \"L{d}\"", .{ word, v }),
            .key = try p_(a, "command cmd.{s}", .{word}),
        },
        .keymap => .{
            .text = try p_(a, "key ctrl+{s} cmd.{s}{d}", .{ word, word, v }),
            .key = try p_(a, "key ctrl+{s}", .{word}),
        },
        .annotations => .{
            .text = try p_(a, "mark {s} warn \"m{d}\"", .{ word, v }),
            .key = try p_(a, "mark {s}", .{word}),
        },
        .functions => .{
            .text = try p_(a, "function ns.{s} {d} 2", .{ word, v }),
            .key = try p_(a, "function ns.{s}", .{word}),
        },
        else => unreachable, // not generated
    };
}

pub fn scopeOf(kind: Kind, scope: usize) []const u8 {
    return if (kind.scoped()) scopes[scope % 2] else "";
}

pub fn render(a: Allocator, r: Record, bytes: *std.ArrayList(u8)) !void {
    var out: abi.Out = .{};
    switch (r) {
        .contribute => |c| {
            var body: std.ArrayList(u8) = .empty;
            for (c.members, 0..) |p, i| {
                if (i > 0) try body.append(a, '\n');
                try body.appendSlice(a, (try member(a, c.kind, p)).text);
            }
            if (c.kind.scoped()) {
                try out.contributeScoped(a, c.kind, scopeOf(c.kind, c.scope), body.items);
            } else try out.contribute(a, c.kind, body.items);
        },
        .edit => |doc| try out.edit(a, doc, .stage, "size", "set_attr M1 w 2u"),
        .run => try out.run(a, "lib:tb", "default", "tt", &.{.{ .name = "vdd", .value = "1.8" }}),
        .timer => |ms| try out.timer(a, 7, ms),
        .log => |text| try out.log(a, text),
        .garbage => |g| {
            try bytes.append(a, 0xff);
            for (g) |b| if (b != '\n') try bytes.append(a, b);
            try bytes.append(a, '\n');
        },
        .near_miss => |i| {
            try bytes.appendSlice(a, near_misses[i]);
            try bytes.append(a, '\n');
        },
    }
    try bytes.appendSlice(a, out.bytes());
}

pub const SetKey = struct { plugin: u32, kind: Kind, scope: []const u8 };
pub const Set = struct { key: SetKey, members: []const Member };

pub fn sameKey(x: SetKey, y: SetKey) bool {
    return x.plugin == y.plugin and x.kind == y.kind and std.mem.eql(u8, x.scope, y.scope);
}

pub fn setLess(_: void, x: Set, y: Set) bool {
    if (x.key.plugin != y.key.plugin) return x.key.plugin < y.key.plugin;
    if (x.key.kind != y.key.kind) return @backingInt(x.key.kind) < @backingInt(y.key.kind);
    return std.mem.lessThan(u8, x.key.scope, y.key.scope);
}

pub const Row = struct {
    kind: Kind,
    scope: []const u8,
    key: []const u8,
    owner: u32,
    text: []const u8,
};

/// The naive model: current sets as member lists, and queue lengths.
pub const Model = struct {
    sets: std.ArrayList(Set) = .empty,
    edits: usize = 0,
    runs: usize = 0,
    timers: usize = 0,
    logs: usize = 0,

    pub fn find(m: *Model, k: SetKey) ?usize {
        for (m.sets.items, 0..) |s, i| {
            if (sameKey(s.key, k)) return i;
        }
        return null;
    }

    /// Applies one record; returns the code the host must reject it with, if any.
    pub fn apply(m: *Model, a: Allocator, id: u32, r: Record) !?abi.Code {
        switch (r) {
            .contribute => |c| {
                const scope = scopeOf(c.kind, c.scope);
                const k: SetKey = .{ .plugin = id, .kind = c.kind, .scope = scope };
                const members = try a.alloc(Member, c.members.len);
                for (members, c.members) |*x, p| x.* = try member(a, c.kind, p);
                const at = m.find(k);
                if (members.len == 0) {
                    if (at) |i| _ = m.sets.orderedRemove(i);
                } else if (at) |i| {
                    m.sets.items[i].members = members;
                } else try m.sets.append(a, .{ .key = k, .members = members });
                return null;
            },
            .edit => |doc| {
                if (doc != live_doc) return .gone;
                return bounded(&m.edits, plugin.edits_max);
            },
            .run => return bounded(&m.runs, plugin.runs_max),
            .timer => |ms| {
                if (ms > plugin.timer_ms_max) return .range;
                return bounded(&m.timers, plugin.timers_max);
            },
            .log => return bounded(&m.logs, plugin.logs_max),
            .garbage, .near_miss => return .parse,
        }
    }

    pub fn bounded(n: *usize, max: usize) ?abi.Code {
        if (n.* >= max) return .space;
        n.* += 1;
        return null;
    }

    /// Reference composition: for every key the last plugin in `order` wins; keys keep
    /// their first-appearance order per (kind, scope); groups in (kind, scope) order; a
    /// `node X` / `remove X` drops every `set X ...` before it (a later one appears again).
    pub fn compose(m: *Model, a: Allocator, order: []const u32) ![]Row {
        std.mem.sort(Set, m.sets.items, {}, setLess);
        var rows: std.ArrayList(Row) = .empty;
        for (kinds) |kind| {
            var group_scopes: std.ArrayList([]const u8) = .empty;
            for (m.sets.items) |s| {
                if (s.key.kind == kind) try addScope(a, &group_scopes, s.key.scope);
            }
            std.mem.sort([]const u8, group_scopes.items, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.less);
            for (group_scopes.items) |scope| {
                const start = rows.items.len;
                for (order) |id| for (m.sets.items) |s| {
                    if (!sameKey(s.key, .{ .plugin = id, .kind = kind, .scope = scope })) continue;
                    for (s.members) |mem| {
                        if (std.mem.startsWith(u8, mem.key, "node ")) {
                            const prefix = try std.mem.concat(a, u8, &.{
                                "set ", mem.key["node ".len..], " ",
                            });
                            var kept = start;
                            for (rows.items[start..]) |row| {
                                if (std.mem.startsWith(u8, row.key, prefix)) continue;
                                rows.items[kept] = row;
                                kept += 1;
                            }
                            rows.shrinkRetainingCapacity(kept);
                        }
                        for (rows.items[start..]) |*row| {
                            if (std.mem.eql(u8, row.key, mem.key)) {
                                row.owner = id;
                                row.text = mem.text;
                                break;
                            }
                        } else try rows.append(a, .{
                            .kind = kind,
                            .scope = scope,
                            .key = mem.key,
                            .owner = id,
                            .text = mem.text,
                        });
                    }
                };
            }
        }
        return rows.items;
    }
};

pub fn addScope(a: Allocator, list: *std.ArrayList([]const u8), scope: []const u8) !void {
    for (list.items) |s| if (std.mem.eql(u8, s, scope)) return;
    try list.append(a, scope);
}

pub const Rng = std.Random.DefaultPrng;

pub fn genPairs(a: Allocator, r: std.Random, max: usize) ![]Pair {
    const n = r.uintLessThan(usize, max);
    const out = try a.alloc(Pair, n);
    for (out) |*p| p.* = .{ .name = r.uintLessThan(u8, 4), .variant = r.uintLessThan(u8, 6) };
    return out;
}

pub fn genText(a: Allocator, r: std.Random, max: usize) ![]const u8 {
    const alphabet = [_][]const u8{
        "a",        "Z",         "9",  " ", "\"", "\\", "#", "|",
        "é",
        "ü",
        "\u{3000}", "\u{1f600}", "\t", ".", "-",
    };
    var out: std.ArrayList(u8) = .empty;
    for (0..r.uintLessThan(usize, max + 1)) |_| {
        try out.appendSlice(a, alphabet[r.uintLessThan(usize, alphabet.len)]);
    }
    return out.items;
}

pub fn genSet(a: Allocator, r: std.Random) !SetSpec {
    return .{
        .kind = kinds[r.uintLessThan(usize, kinds.len)],
        .scope = r.uintLessThan(usize, 2),
        .members = try genPairs(a, r, 4),
    };
}

pub fn genRecord(a: Allocator, r: std.Random) !Record {
    const pick = r.uintLessThan(u8, 10);
    return switch (pick) {
        0...3 => .{ .contribute = try genSet(a, r) },
        4 => .{ .edit = switch (r.uintLessThan(u8, 3)) {
            0 => live_doc,
            1 => 2,
            else => r.int(u32),
        } },
        5 => .run,
        6 => .{ .timer = switch (r.uintLessThan(u8, 3)) {
            0 => r.uintAtMost(u32, plugin.timer_ms_max),
            1 => plugin.timer_ms_max + 1,
            else => r.int(u32),
        } },
        7 => .{ .log = try genText(a, r, 12) },
        8 => blk: {
            const g = try a.alloc(u8, r.uintLessThan(usize, 16));
            r.bytes(g);
            break :blk .{ .garbage = g };
        },
        else => .{ .near_miss = r.uintLessThan(usize, near_misses.len) },
    };
}

pub fn snapshots(gpa: Allocator) !abi.Snapshots {
    var t = try abi.Snapshots.init(gpa);
    errdefer t.deinit(gpa);
    try t.fill(gpa, .docs, abi.col.docs.handle, u32, &.{live_doc});
    try t.fill(gpa, .docs, abi.col.docs.kind, u8, &.{1});
    try t.fill(gpa, .docs, abi.col.docs.dirty, u8, &.{0});
    try t.fillStrings(gpa, .docs, abi.col.docs.path, &.{"top.shcomp"});
    try t.fillStrings(gpa, .docs, abi.col.docs.cell, &.{"top"});
    return t;
}

/// The tables an intake reads and writes.
pub const Tables = struct {
    snap: *const abi.Snapshots,
    c: *Contributions,
    q: *plugin.RequestQueues,

    pub fn sinks(t: Tables, rej: *std.ArrayList(plugin.Rejection)) plugin.intake_.Sinks {
        return .{ .contributions = t.c, .queues = t.q, .rejections = rej };
    }
};

/// Feeds `records` as one output of `id`; returns the rejection codes.
pub fn feed(gpa: Allocator, a: Allocator, id: u32, records: []const Record, t: Tables) ![]abi.Code {
    var bytes: std.ArrayList(u8) = .empty;
    for (records) |r| try render(a, r, &bytes);
    var rej: std.ArrayList(plugin.Rejection) = .empty;
    defer rej.deinit(gpa);
    const accepted = try plugin.intake(gpa, id, bytes.items, t.snap, t.sinks(&rej));
    try testing.expectEqual(records.len, accepted + rej.items.len);
    const codes = try a.alloc(abi.Code, rej.items.len);
    for (codes, rej.items) |*code, x| {
        try testing.expectEqual(id, x.plugin);
        try testing.expect(x.record.len <= plugin.reject_echo_bytes);
        code.* = x.code;
    }
    return codes;
}

pub fn expectRows(want: []const Row, got: []const plugin.compose_.ComposedRecord) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(w.kind, g.kind);
        try testing.expectEqualStrings(w.scope, g.scope);
        try testing.expectEqualStrings(w.key, g.key);
        try testing.expectEqual(w.owner, g.owner);
        try testing.expectEqualStrings(w.text, g.text);
    }
}

pub const Output = struct { plugin: usize, records: []const Record };
pub const Step = union(enum) { output: Output, unload: usize };

/// Composition key of a set member's first line, computed as the spec says (word and first value;
/// `remove` shares `node`; `set` adds the property): the `line_key`.
pub fn lineKey(a: Allocator, line: []const u8) ![]const u8 {
    const split = try abi.text.splitWord(line);
    var values = abi.text.values(split.rest);
    const first = (try values.next(a)).?.bytes;
    if (std.mem.eql(u8, split.word, "remove")) return std.fmt.allocPrint(a, "node {s}", .{first});
    if (std.mem.eql(u8, split.word, "set")) {
        const property = (try values.next(a)).?.bytes;
        return std.fmt.allocPrint(a, "set {s} {s}", .{ first, property });
    }
    return std.fmt.allocPrint(a, "{s} {s}", .{ split.word, first });
}
