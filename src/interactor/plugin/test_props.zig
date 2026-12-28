//! Properties of the host's pure transforms, no wasm involved: a stateful fuzz of output records
//! against a naive model (malformed streams, stale documents, conflicting contributions, full
//! queues) and composition laws (last wins, unload == compose without, idempotence, fixed point, a
//! full redefinition).
const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const Contributions = plugin.Contributions;
const Kind = abi.Kind;

const model_ = @import("test_props_model.zig");
const plugins = model_.plugins;
const kinds = model_.kinds;
const scopes = model_.scopes;
const live_doc = model_.live_doc;
const near_misses = model_.near_misses;
const Member = model_.Member;
const Pair = model_.Pair;
const SetSpec = model_.SetSpec;
const Record = model_.Record;
const member = model_.member;
const scopeOf = model_.scopeOf;
const render = model_.render;
const SetKey = model_.SetKey;
const Set = model_.Set;
const sameKey = model_.sameKey;
const setLess = model_.setLess;
const Row = model_.Row;
const Model = model_.Model;
const addScope = model_.addScope;
const Rng = model_.Rng;
const genPairs = model_.genPairs;
const genText = model_.genText;
const genSet = model_.genSet;
const genRecord = model_.genRecord;
const snapshots = model_.snapshots;
const Tables = model_.Tables;
const feed = model_.feed;
const expectRows = model_.expectRows;
const Output = model_.Output;
const Step = model_.Step;
const lineKey = model_.lineKey;
fn checkSteps(gpa: Allocator, a: Allocator, steps: []const Step) !void {
    var snap = try snapshots(gpa);
    defer snap.deinit(gpa);
    var c: Contributions = .{};
    defer c.deinit(gpa);
    var q: plugin.RequestQueues = .init(gpa);
    defer q.deinit();
    const tables: Tables = .{ .snap = &snap, .c = &c, .q = &q };
    var model: Model = .{};
    var live: std.ArrayList(u32) = .empty;
    try live.appendSlice(a, &plugins);
    for (steps) |step| {
        switch (step) {
            .unload => |i| {
                c.removePlugin(gpa, plugins[i]);
                var k: usize = 0;
                while (k < model.sets.items.len) {
                    if (model.sets.items[k].key.plugin == plugins[i]) {
                        _ = model.sets.orderedRemove(k);
                    } else k += 1;
                }
                const at = std.mem.indexOfScalar(u32, live.items, plugins[i]);
                if (at) |x| _ = live.orderedRemove(x);
            },
            .output => |o| {
                const id = plugins[o.plugin];
                if (std.mem.indexOfScalar(u32, live.items, id) == null) continue;
                const got = try feed(gpa, a, id, o.records, tables);
                var want: std.ArrayList(abi.Code) = .empty;
                for (o.records) |r| if (try model.apply(a, id, r)) |code| try want.append(a, code);
                try testing.expectEqualSlices(abi.Code, want.items, got);
            },
        }
        try checkState(gpa, a, &model, &c, &q, live.items);
    }
}

fn checkState(
    gpa: Allocator,
    a: Allocator,
    model: *Model,
    c: *const Contributions,
    q: *const plugin.RequestQueues,
    live: []const u32,
) !void {
    try testing.expectEqual(model.sets.items.len, c.len());
    for (model.sets.items) |s| {
        var body: std.ArrayList(u8) = .empty;
        for (s.members, 0..) |m, i| {
            if (i > 0) try body.append(a, '\n');
            try body.appendSlice(a, m.text);
        }
        try testing.expectEqualStrings(body.items, c.get(s.key.plugin, s.key.kind, s.key.scope).?);
    }
    try testing.expectEqual(model.edits, q.edits.items.len);
    try testing.expectEqual(model.runs, q.runs.items.len);
    try testing.expectEqual(model.timers, q.timers.items.len);
    try testing.expectEqual(model.logs, q.logs.items.len);
    var composed = try plugin.compose(gpa, c, live);
    defer composed.deinit();
    const reference = try model.compose(a, live);
    try expectRows(reference, composed.records);
    var total: usize = 0;
    for (model.sets.items) |s| {
        if (std.mem.indexOfScalar(u32, live, s.key.plugin) != null) total += s.members.len;
    }
    try testing.expectEqual(total - reference.len, composed.overrides.len);
    var names: std.ArrayList([]const u8) = .empty;
    for (reference) |row| {
        if (row.kind == .functions) try names.append(a, row.key["function ".len..]);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    try testing.expectEqual(names.items.len, composed.functions.name.len);
    for (names.items, composed.functions.name) |w, g| try testing.expectEqualStrings(w, g);
}

test "intake and compose match the model" {
    const gpa = testing.allocator;
    var prng: Rng = .init(0x5eed_0001);
    const r = prng.random();
    for (0..256) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const steps = try a.alloc(Step, 1 + r.uintLessThan(usize, 15));
        for (steps) |*s| {
            if (r.uintLessThan(u8, 9) == 0) {
                s.* = .{ .unload = r.uintLessThan(usize, 3) };
                continue;
            }
            const records = try a.alloc(Record, r.uintLessThan(usize, 10));
            for (records) |*x| x.* = try genRecord(a, r);
            s.* = .{ .output = .{ .plugin = r.uintLessThan(usize, 3), .records = records } };
        }
        try checkSteps(gpa, a, steps);
    }
}

test "regression: two members of one commands set" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const members = [_]Pair{ .{ .name = 0, .variant = 0 }, .{ .name = 0, .variant = 1 } };
    const set: SetSpec = .{ .kind = .commands, .scope = 0, .members = &members };
    const records = [_]Record{.{ .contribute = set }};
    const steps = [_]Step{.{ .output = .{ .plugin = 0, .records = &records } }};
    try checkSteps(testing.allocator, arena.allocator(), &steps);
}

fn lastWins(gpa: Allocator, a: Allocator, sets: [3][]const Pair, order: []const u32) !void {
    var snap = try snapshots(gpa);
    defer snap.deinit(gpa);
    var c: Contributions = .{};
    defer c.deinit(gpa);
    var q: plugin.RequestQueues = .init(gpa);
    defer q.deinit();
    const tables: Tables = .{ .snap = &snap, .c = &c, .q = &q };
    var model: Model = .{};
    for (plugins, sets) |id, members| {
        const rec: Record = .{ .contribute = .{
            .kind = .ui,
            .scope = 0,
            .members = members,
        } };
        _ = try model.apply(a, id, rec);
        try testing.expectEqual(@as(usize, 0), (try feed(gpa, a, id, &.{rec}, tables)).len);
    }
    var composed = try plugin.compose(gpa, &c, order);
    defer composed.deinit();
    try expectRows(try model.compose(a, order), composed.records);
    for (composed.records) |rec| {
        var last: ?u32 = null;
        for (order) |id| {
            const body = c.get(id, .ui, "") orelse continue;
            var lines = std.mem.splitScalar(u8, body, '\n');
            while (lines.next()) |line| {
                if (line.len == 0 or line[0] == ' ') continue;
                if (std.mem.eql(u8, try lineKey(a, line), rec.key)) last = id;
            }
        }
        try testing.expectEqual(last, rec.owner);
    }
    for (composed.overrides) |o| {
        const lo = std.mem.indexOfScalar(u32, order, o.loser).?;
        const hi = std.mem.indexOfScalar(u32, order, o.winner).?;
        try testing.expect(lo <= hi);
    }
}

test "last plugin in order wins" {
    const gpa = testing.allocator;
    var prng: Rng = .init(0x5eed_0002);
    const r = prng.random();
    for (0..256) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var sets: [3][]const Pair = undefined;
        for (&sets) |*s| {
            const p = try genPairs(a, r, 4);
            s.* = if (p.len == 0) &.{.{ .name = 0, .variant = 0 }} else p;
        }
        var order = plugins;
        r.shuffle(u32, &order);
        try lastWins(gpa, a, sets, &order);
    }
    // The regression seed: three plugins with the same member, in id order.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const one: []const Pair = &.{.{ .name = 0, .variant = 0 }};
    try lastWins(gpa, arena.allocator(), .{ one, one, one }, &plugins);
}

fn genSets(a: Allocator, r: std.Random) ![]SetSpec {
    const sets = try a.alloc(SetSpec, r.uintLessThan(usize, 9));
    for (sets) |*s| s.* = try genSet(a, r);
    return sets;
}

test "unload equals composing without" {
    const gpa = testing.allocator;
    var prng: Rng = .init(0x5eed_0003);
    const r = prng.random();
    for (0..256) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var snap = try snapshots(gpa);
        defer snap.deinit(gpa);
        var c: Contributions = .{};
        defer c.deinit(gpa);
        var q: plugin.RequestQueues = .init(gpa);
        defer q.deinit();
        const tables: Tables = .{ .snap = &snap, .c = &c, .q = &q };
        for (try genSets(a, r), 0..) |s, i| {
            const rec: Record = .{ .contribute = s };
            _ = try feed(gpa, a, plugins[i % 3], &.{rec}, tables);
        }
        const gone = r.uintLessThan(usize, 3);
        var without: std.ArrayList(u32) = .empty;
        for (plugins) |id| if (id != plugins[gone]) try without.append(a, id);
        var expected = try plugin.compose(gpa, &c, without.items);
        defer expected.deinit();
        var unloaded = try c.clone(gpa);
        defer unloaded.deinit(gpa);
        unloaded.removePlugin(gpa, plugins[gone]);
        for ([_][]const u32{ without.items, &plugins }) |order| {
            var got = try plugin.compose(gpa, &unloaded, order);
            defer got.deinit();
            try expectSameComposition(&expected, &got);
        }
    }
}

fn expectSameComposition(x: *const plugin.Composed, y: *const plugin.Composed) !void {
    try testing.expectEqual(x.records.len, y.records.len);
    for (x.records, y.records) |p, r| {
        try testing.expectEqual(p.kind, r.kind);
        try testing.expectEqual(p.owner, r.owner);
        try testing.expectEqualStrings(p.key, r.key);
        try testing.expectEqualStrings(p.text, r.text);
        try testing.expectEqualStrings(p.scope, r.scope);
    }
    try testing.expectEqual(x.overrides.len, y.overrides.len);
    try testing.expectEqual(x.functions.name.len, y.functions.name.len);
}

test "composition is idempotent" {
    const gpa = testing.allocator;
    var prng: Rng = .init(0x5eed_0004);
    const r = prng.random();
    for (0..256) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try idempotent(gpa, arena.allocator(), try genSets(arena.allocator(), r));
    }
}

fn idempotent(gpa: Allocator, a: Allocator, sets: []const SetSpec) !void {
    var snap = try snapshots(gpa);
    defer snap.deinit(gpa);
    var c: Contributions = .{};
    defer c.deinit(gpa);
    var q: plugin.RequestQueues = .init(gpa);
    defer q.deinit();
    const tables: Tables = .{ .snap = &snap, .c = &c, .q = &q };
    for (sets, 0..) |s, i| {
        const rec: Record = .{ .contribute = s };
        _ = try feed(gpa, a, plugins[i % 3], &.{rec}, tables);
    }
    var once = try plugin.compose(gpa, &c, &plugins);
    defer once.deinit();
    var twice = try plugin.compose(gpa, &c, &plugins);
    defer twice.deinit();
    try expectSameComposition(&once, &twice);
    // Re-declaring the current sets (immediate mode) changes nothing.
    const epoch = c.epoch();
    var before = try c.clone(gpa);
    defer before.deinit(gpa);
    for (0..before.len()) |i| {
        try redeclare(gpa, a, before.row(i).plugin, before.row(i), tables);
    }
    try testing.expectEqual(epoch, c.epoch());
    // Composing the composition (as one plugin's sets) is a fixed point.
    var again: Contributions = .{};
    defer again.deinit(gpa);
    const solo: u32 = 9;
    var start: usize = 0;
    while (start < once.records.len) {
        var end = start + 1;
        while (end < once.records.len and once.records[end].kind == once.records[start].kind and
            std.mem.eql(u8, once.records[end].scope, once.records[start].scope)) end += 1;
        var body: std.ArrayList(u8) = .empty;
        for (once.records[start..end], 0..) |rec, i| {
            if (i > 0) try body.append(a, '\n');
            try body.appendSlice(a, rec.text);
        }
        const first = once.records[start];
        const row: plugin.contributions.Row = .{
            .plugin = solo,
            .kind = first.kind,
            .scope = first.scope,
            .body = body.items,
        };
        try redeclare(gpa, a, solo, row, .{ .snap = &snap, .c = &again, .q = &q });
        start = end;
    }
    var fixed = try plugin.compose(gpa, &again, &.{solo});
    defer fixed.deinit();
    try testing.expectEqual(@as(usize, 0), fixed.overrides.len);
    try testing.expectEqual(once.records.len, fixed.records.len);
    for (once.records, fixed.records) |x, y| {
        try testing.expectEqualStrings(x.key, y.key);
        try testing.expectEqualStrings(x.text, y.text);
        try testing.expectEqual(solo, y.owner);
    }
}

fn redeclare(gpa: Allocator, a: Allocator, id: u32, row: Row_, t: Tables) !void {
    var out: abi.Out = .{};
    if (row.kind.scoped()) {
        try out.contributeScoped(a, row.kind, row.scope, row.body);
    } else try out.contribute(a, row.kind, row.body);
    var rej: std.ArrayList(plugin.Rejection) = .empty;
    defer rej.deinit(gpa);
    _ = try plugin.intake(gpa, id, out.bytes(), t.snap, t.sinks(&rej));
    try testing.expectEqual(@as(usize, 0), rej.items.len);
}

fn onlyDeclared(gpa: Allocator, bytes: []const u8) !void {
    var snap = try snapshots(gpa);
    defer snap.deinit(gpa);
    var c: Contributions = .{};
    defer c.deinit(gpa);
    var q: plugin.RequestQueues = .init(gpa);
    defer q.deinit();
    var rej: std.ArrayList(plugin.Rejection) = .empty;
    defer rej.deinit(gpa);
    const sinks: plugin.intake_.Sinks = .{ .contributions = &c, .queues = &q, .rejections = &rej };
    const accepted = try plugin.intake(gpa, plugins[0], bytes, &snap, sinks);
    var chunks: usize = 0;
    var it = abi.text.chunks(bytes);
    while (it.next()) |_| chunks += 1;
    try testing.expectEqual(chunks, accepted + rej.items.len);
    for (rej.items) |x| {
        const declared = x.code == .parse or x.code == .gone or x.code == .range;
        try testing.expect(declared or x.code == .space);
    }
    var composed = try plugin.compose(gpa, &c, &plugins);
    composed.deinit();
}

test "random output bytes only declared errors" {
    var prng: Rng = .init(0x5eed_0005);
    const r = prng.random();
    var buf: [512]u8 = undefined;
    for (0..256) |_| {
        const n = r.uintLessThan(usize, buf.len);
        r.bytes(buf[0..n]);
        try onlyDeclared(testing.allocator, buf[0..n]);
    }
}

test "random record text only declared errors" {
    // The regex `([a-z_]{1,10}( [a-z0-9"|#:.\\-]{0,6}){0,4}\n( [|a-z "]{0,10}\n){0,3}){1,6}`.
    const gpa = testing.allocator;
    var prng: Rng = .init(0x5eed_0006);
    const r = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..256) |_| {
        text.clearRetainingCapacity();
        for (0..1 + r.uintLessThan(usize, 6)) |_| {
            try runOf(gpa, r, &text, "abcxyz_", .{ .min = 1, .max = 10 });
            for (0..r.uintLessThan(usize, 5)) |_| {
                try text.append(gpa, ' ');
                try runOf(gpa, r, &text, "az09\"|#:.\\-", .{ .min = 0, .max = 6 });
            }
            try text.append(gpa, '\n');
            for (0..r.uintLessThan(usize, 4)) |_| {
                try text.appendSlice(gpa, "  ");
                try runOf(gpa, r, &text, "|az \"", .{ .min = 0, .max = 10 });
                try text.append(gpa, '\n');
            }
        }
        try onlyDeclared(gpa, text.items);
    }
}

const Bytes = std.ArrayList(u8);
const Row_ = plugin.contributions.Row;

/// How many bytes `runOf` draws: `min` to `max`.
const Span = struct { min: usize, max: usize };

fn runOf(gpa: Allocator, r: std.Random, out: *Bytes, set: []const u8, span: Span) !void {
    const min = span.min;
    const max = span.max;
    assert(min <= max);
    for (0..min + r.uintLessThan(usize, max - min + 1)) |_| {
        try out.append(gpa, set[r.uintLessThan(usize, set.len)]);
    }
}

/// Takes `body` in as `id`'s `ui` set.
fn uiSet(gpa: Allocator, id: u32, body: []const u8, t: Tables) !void {
    var out: abi.Out = .{};
    defer out.deinit(gpa);
    try out.contribute(gpa, .ui, body);
    var rej: std.ArrayList(plugin.Rejection) = .empty;
    defer rej.deinit(gpa);
    _ = try plugin.intake(gpa, id, out.bytes(), t.snap, t.sinks(&rej));
    try testing.expectEqual(@as(usize, 0), rej.items.len);
}

fn expectKeys(composed: *const plugin.Composed, want: []const []const u8) !void {
    try testing.expectEqual(want.len, composed.records.len);
    for (want, composed.records) |w, r| try testing.expectEqualStrings(w, r.key);
}

test "a full redefinition drops earlier sets" {
    const gpa = testing.allocator;
    var snap = try snapshots(gpa);
    defer snap.deinit(gpa);
    var c: Contributions = .{};
    defer c.deinit(gpa);
    var q: plugin.RequestQueues = .init(gpa);
    defer q.deinit();
    const t: Tables = .{ .snap = &snap, .c = &c, .q = &q };
    const a, const b, const cc = plugins;
    try uiSet(gpa, a, "node x item\n  label one\nset x label two\nset y label keep", t);
    try uiSet(gpa, b, "node x item\n  label three", t);
    var two = try plugin.compose(gpa, &c, plugins[0..2]);
    defer two.deinit();
    try expectKeys(&two, &.{ "node x", "set y label" });
    try testing.expectEqual(b, two.records[0].owner);
    var dropped: usize = 0;
    for (two.overrides) |o| if (std.mem.eql(u8, o.key, "set x label")) {
        try testing.expectEqual(a, o.loser);
        try testing.expectEqual(b, o.winner);
        dropped += 1;
    };
    try testing.expectEqual(@as(usize, 1), dropped);
    try uiSet(gpa, cc, "set x label four", t);
    var three = try plugin.compose(gpa, &c, &plugins);
    defer three.deinit();
    try expectKeys(&three, &.{ "node x", "set y label", "set x label" });
    try testing.expectEqual(cc, three.records[2].owner);
    // `remove` is a redefinition too, and it drops the same plugin's earlier set.
    try uiSet(gpa, cc, "set x label four\nremove x", t);
    var removed = try plugin.compose(gpa, &c, &plugins);
    defer removed.deinit();
    try expectKeys(&removed, &.{ "node x", "set y label" });
    try testing.expectEqualStrings("remove x", removed.records[0].text);
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1 << 14]u8 = undefined;
    try onlyDeclared(testing.allocator, buf[0..smith.slice(&buf)]);
}

test "fuzz: output records and contributions only declared errors" {
    try testing.fuzz({}, fuzzOne, .{});
}
