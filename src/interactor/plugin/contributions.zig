//! Contribution sets and record text: a plugin's `contribute` body in -> a validated, keyed set
//! row; a `spawn` argv line in -> its values. Sets and argv are lexed by the format reader (`lex`),
//! so a set the host accepts is what the format accepts. A record is keyed by
//! `<word> <first value>`; `set` adds its property and `remove X` shares `node X`'s key.
//! Invariants: one row per (plugin, kind, scope); an empty set has no row; at most
//! `contributions_max` rows; `epoch` moves on every change.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const format = @import("../../entity/format/format.zig");
const options = @import("options.zig");

/// Every plugin's current set per (kind, scope), columns in insertion order; strings owned.
pub const Contributions = struct {
    plugin_ids: std.ArrayList(u32) = .empty,
    kinds: std.ArrayList(abi.Kind) = .empty,
    scopes: std.ArrayList([]const u8) = .empty,
    bodies: std.ArrayList([]const u8) = .empty,
    epoch_value: u32 = 0,

    /// Frees every row.
    pub fn deinit(c: *Contributions, gpa: Allocator) void {
        assert(c.plugin_ids.items.len == c.bodies.items.len);
        for (c.scopes.items, c.bodies.items) |s, b| {
            gpa.free(s);
            gpa.free(b);
        }
        c.plugin_ids.deinit(gpa);
        c.kinds.deinit(gpa);
        c.scopes.deinit(gpa);
        c.bodies.deinit(gpa);
        c.* = .{};
    }

    /// A deep copy.
    // tidy: allow-fn(allocation-in-loop) a deep copy owns one string pair per row
    pub fn clone(c: *const Contributions, gpa: Allocator) Allocator.Error!Contributions {
        var copy: Contributions = .{ .epoch_value = c.epoch_value };
        errdefer copy.deinit(gpa);
        for (0..c.len()) |i| {
            const r = c.row(i);
            try copy.append(gpa, r.plugin, r.kind, r.scope, r.body);
        }
        assert(copy.len() == c.len());
        return copy;
    }

    /// Number of non-empty sets.
    pub fn len(c: *const Contributions) usize {
        assert(c.plugin_ids.items.len == c.kinds.items.len);
        assert(c.plugin_ids.items.len == c.scopes.items.len);
        return c.plugin_ids.items.len;
    }

    /// A value that changes (wrapping) whenever any set changes.
    pub fn epoch(c: *const Contributions) u32 {
        assert(c.len() <= plugin.contributions_max);
        return c.epoch_value;
    }

    /// Row `i`, borrowed from the table.
    pub fn row(c: *const Contributions, i: usize) Row {
        assert(i < c.len());
        return .{
            .plugin = c.plugin_ids.items[i],
            .kind = c.kinds.items[i],
            .scope = c.scopes.items[i],
            .body = c.bodies.items[i],
        };
    }

    /// The current set of `id` for (`kind`, `scope`), or null when empty.
    pub fn get(c: *const Contributions, id: u32, kind: abi.Kind, scope: []const u8) ?[]const u8 {
        const i = c.find(id, kind, scope) orelse return null;
        assert(c.bodies.items[i].len > 0);
        return c.bodies.items[i];
    }

    /// Drops every set of `id`; advances the epoch if it had any.
    pub fn removePlugin(c: *Contributions, gpa: Allocator, id: u32) void {
        const before = c.len();
        var i: usize = 0;
        while (i < c.len()) {
            if (c.plugin_ids.items[i] == id) c.remove(gpa, i) else i += 1;
        }
        if (c.len() != before) c.epoch_value +%= 1;
        assert(std.mem.indexOfScalar(u32, c.plugin_ids.items, id) == null);
    }

    /// Replaces a set (an identical body is no change); an empty `body` removes the row.
    /// The caller validated `body` with `setRecords`. `error.Space` (table unchanged) for a
    /// new row at `contributions_max`.
    pub fn set(
        c: *Contributions,
        gpa: Allocator,
        id: u32,
        kind: abi.Kind,
        scope: []const u8,
        body: []const u8,
    ) (error{Space} || Allocator.Error)!void {
        assert(kind.scoped() or scope.len == 0);
        if (c.find(id, kind, scope)) |i| {
            if (body.len == 0) {
                c.remove(gpa, i);
            } else if (std.mem.eql(u8, c.bodies.items[i], body)) {
                return;
            } else {
                const owned = try gpa.dupe(u8, body);
                gpa.free(c.bodies.items[i]);
                c.bodies.items[i] = owned;
            }
        } else {
            if (body.len == 0) return;
            if (c.len() >= plugin.contributions_max) return error.Space;
            try c.append(gpa, id, kind, scope, body);
        }
        c.epoch_value +%= 1;
        assert(c.len() <= plugin.contributions_max);
    }

    fn append(
        c: *Contributions,
        gpa: Allocator,
        id: u32,
        kind: abi.Kind,
        scope: []const u8,
        body: []const u8,
    ) !void {
        try c.plugin_ids.ensureUnusedCapacity(gpa, 1);
        try c.kinds.ensureUnusedCapacity(gpa, 1);
        try c.scopes.ensureUnusedCapacity(gpa, 1);
        try c.bodies.ensureUnusedCapacity(gpa, 1);
        const s = try gpa.dupe(u8, scope);
        errdefer gpa.free(s);
        const b = try gpa.dupe(u8, body);
        c.plugin_ids.appendAssumeCapacity(id);
        c.kinds.appendAssumeCapacity(kind);
        c.scopes.appendAssumeCapacity(s);
        c.bodies.appendAssumeCapacity(b);
        assert(c.plugin_ids.items.len == c.bodies.items.len);
    }

    fn remove(c: *Contributions, gpa: Allocator, i: usize) void {
        assert(i < c.len());
        gpa.free(c.scopes.items[i]);
        gpa.free(c.bodies.items[i]);
        _ = c.plugin_ids.orderedRemove(i);
        _ = c.kinds.orderedRemove(i);
        _ = c.scopes.orderedRemove(i);
        _ = c.bodies.orderedRemove(i);
        assert(c.plugin_ids.items.len == c.bodies.items.len);
    }

    /// The row of (`id`, `kind`, `scope`). ponytail: linear scan over <= 4096 rows, one per
    /// changed set; index by (plugin, kind) if a profile shows thousands of changed scopes.
    fn find(c: *const Contributions, id: u32, kind: abi.Kind, scope: []const u8) ?usize {
        for (c.plugin_ids.items, c.kinds.items, c.scopes.items, 0..) |p, k, s, i| {
            if (p == id and k == kind and std.mem.eql(u8, s, scope)) return i;
        }
        return null;
    }
};

/// One row of `Contributions`.
pub const Row = struct { plugin: u32, kind: abi.Kind, scope: []const u8, body: []const u8 };

/// One top-level record of a set: its composition key and its full text.
const SetRecord = struct { key: []const u8, text: []const u8 };

/// The values of a `function <name: word> <fn_id: u32> <arity: u8>` record.
pub const FunctionRow = struct { name: []const u8, fn_id: u32, arity: u8 };

/// Splits a set body into keyed records after validating it against `kind`: legal record
/// words only, well-formed values and lines, the exact `function` and `option` forms.
/// `error.Parse` on the first violation. Keys and lexed values live in `arena`; texts
/// borrow `body`.
pub fn setRecords(
    arena: Allocator,
    kind: abi.Kind,
    body: []const u8,
) (error{Parse} || Allocator.Error)![]SetRecord {
    var texts: std.ArrayList([]const u8) = .empty;
    var it = abi.text.chunks(body);
    while (it.next()) |chunk| try texts.append(arena, chunk);
    const doc = try lex(arena, body);
    // An indented line before the first record attaches to the header: an orphan.
    const orphan = doc.attrs(0).len() > 0 or doc.verbatimTexts(0).len() > 0;
    if (orphan or doc.recordCount() != texts.items.len + 1) return error.Parse;
    const out = try arena.alloc(SetRecord, texts.items.len);
    for (out, texts.items, 1..) |*r, text, record| {
        r.* = .{ .key = try recordKey(arena, kind, &doc, @intCast(record)), .text = text };
    }
    assert(out.len + 1 == doc.recordCount());
    return out;
}

fn recordKey(arena: Allocator, kind: abi.Kind, doc: *const format.Document, r: u32) ![]const u8 {
    assert(r > 0);
    const word = doc.recordWord(r);
    for (kind.words()) |w| {
        if (std.mem.eql(u8, w, word)) break;
    } else return error.Parse;
    // `remove X` shares `node X`'s key.
    const base = if (std.mem.eql(u8, word, "remove")) "node" else word;
    const first = doc.field(r, 0) orelse return error.Parse;
    const key = if (std.mem.eql(u8, word, "set")) key: {
        // `set <node> <prop> <value>` is keyed by two values.
        const property = doc.field(r, 1) orelse return error.Parse;
        break :key try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ base, first, property });
    } else try std.fmt.allocPrint(arena, "{s} {s}", .{ base, first });
    if (kind == .functions) _ = try functionRow(doc, r);
    if (kind == .options) _ = try options.optionRow(arena, doc, r);
    assert(std.mem.startsWith(u8, key, base));
    assert(key.len > base.len);
    return key;
}

/// The values of record `r`, a `function <name: word> <fn_id: u32> <arity: u8>`.
pub fn functionRow(doc: *const format.Document, r: u32) error{Parse}!FunctionRow {
    assert(r > 0);
    assert(r < doc.recordCount());
    const name = doc.field(r, 0) orelse return error.Parse;
    if (!abi.text.isWord(name)) return error.Parse;
    const fn_id = abi.text.parseRustInt(u32, doc.field(r, 1) orelse return error.Parse) orelse
        return error.Parse;
    const arity = abi.text.parseRustInt(u8, doc.field(r, 2) orelse return error.Parse) orelse
        return error.Parse;
    if (doc.field(r, 3) != null) return error.Parse;
    return .{ .name = name, .fn_id = fn_id, .arity = arity };
}

/// The values of one line (a `spawn` argv), lexed by the format rules. `error.Parse` for a
/// malformed value or a line break.
pub fn lineValues(
    arena: Allocator,
    line: []const u8,
) (error{Parse} || Allocator.Error)![]const []const u8 {
    if (std.mem.indexOfAny(u8, line, "\r\n") != null) return error.Parse;
    const source = try std.fmt.allocPrint(arena, "argv {s}", .{line});
    const doc = try lex(arena, source);
    if (doc.recordCount() != 2) return error.Parse;
    const values = try textsAlloc(arena, doc.fieldTexts(1));
    assert(line.len > 0 or values.len == 0);
    return values;
}

/// Header of a newer-version lockfile: every record after it is an unknown record whose fields the
/// format reader unescapes, with no shape check.
const lex_header = "schemify 65535 lock\n";

/// Lexes `body` with the format reader as the body of a forward-compatible lockfile; record
/// 0 is that header (lines before the first record attach to it). `error.Parse` on any
/// lexical error. The document and its texts live in `arena`; never `deinit` it.
pub fn lex(arena: Allocator, body: []const u8) (error{Parse} || Allocator.Error)!format.Document {
    const source = try std.mem.concat(arena, u8, &.{ lex_header, body });
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const doc = format.parse(arena, source, &diags) catch |e| switch (e) {
        error.Invalid => return error.Parse,
        error.OutOfMemory => return error.OutOfMemory,
    };
    assert(doc.getVersion() > format.VERSION); // forward-compatible mode
    assert(doc.recordCount() >= 1);
    return doc;
}

/// `texts` as a slice in `arena`.
pub fn textsAlloc(arena: Allocator, texts: format.Texts) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, texts.len());
    for (out, 0..) |*t, i| t.* = texts.get(i);
    assert(out.len == texts.len());
    return out;
}

const testing = std.testing;

test "set records key and validate" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "node a item\n  parent menu\nremove b\nset c label \"x y\"\nstyle s\n  color red";
    const records = try setRecords(a, .ui, body);
    try testing.expectEqual(@as(usize, 4), records.len);
    for (records, [_][]const u8{ "node a", "node b", "set c label", "style s" }) |r, k| {
        try testing.expectEqualStrings(k, r.key);
    }
    try testing.expectEqualStrings("node a item\n  parent menu", records[0].text);
    try testing.expectError(error.Parse, setRecords(a, .ui, "command x y"));
    try testing.expectError(error.Parse, setRecords(a, .ui, "node"));
    try testing.expectError(error.Parse, setRecords(a, .ui, "  orphan x"));
    try testing.expectError(error.Parse, setRecords(a, .ui, "node a\n  attr \"open"));
    const marks = try setRecords(a, .annotations, "mark a info x\n  badge b\nmark \"c d\" warn y");
    try testing.expectEqualStrings("mark c d", marks[1].key);
    _ = try setRecords(a, .functions, "function gmid.width 0 3");
    _ = try setRecords(a, .functions, "function \"g.w\" 1 2\n  doc x");
    for ([_][]const u8{
        "function f",           "function f x 3",       "function f 0 300",
        "function f 0 3 extra", "function \"a b\" 0 1",
    }) |bad| try testing.expectError(error.Parse, setRecords(a, .functions, bad));
    try testing.expectEqual(@as(usize, 0), (try setRecords(a, .commands, "")).len);
    const blank = try setRecords(a, .ui, "node a x\n\n# c\nnode b y\n");
    try testing.expectEqual(@as(usize, 2), blank.len);
    try testing.expectError(error.Parse, setRecords(a, .ui, "| x"));
}

test "spawn argv lexes one line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try lineValues(a, "ngspice -b \"a b.cir\"");
    try testing.expectEqual(@as(usize, 3), argv.len);
    try testing.expectEqualStrings("a b.cir", argv[2]);
    try testing.expectEqual(@as(usize, 0), (try lineValues(a, "")).len);
    for ([_][]const u8{ "a\nb", "a\r", "\"open", "#x", "a\"b" }) |bad| {
        try testing.expectError(error.Parse, lineValues(a, bad));
    }
}

test "abi and format lexers agree" {
    // The proptest over `[ a-z0-9"\\#|:.{}u\-]{0,24}`, as a seeded loop.
    const alphabet = " abcz09\"\\#|:.{}u-";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var seed: u64 = 0x9e37_79b9_7f4a_7c15;
    var line: [24]u8 = undefined;
    for (0..10_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        const n: usize = @intCast(seed % 25);
        for (line[0..n], 0..) |*c, i| c.* = alphabet[@intCast((seed >> @intCast(i % 60)) % alphabet.len)];
        const got = lineValues(a, line[0..n]);
        var values = abi.text.values(line[0..n]);
        var want: std.ArrayList([]const u8) = .empty;
        const ok = blk: {
            while (values.next(a) catch break :blk false) |v| try want.append(a, v.bytes);
            break :blk true;
        };
        if (!ok) {
            try testing.expectError(error.Parse, got);
            continue;
        }
        const g = try got;
        try testing.expectEqual(want.items.len, g.len);
        for (want.items, g) |w, x| try testing.expectEqualStrings(w, x);
    }
}

test "contributions replace and clear" {
    const gpa = testing.allocator;
    var t: Contributions = .{};
    defer t.deinit(gpa);
    try t.set(gpa, 1, .ui, "", "node a x");
    const epoch = t.epoch();
    try t.set(gpa, 1, .ui, "", "node a x");
    try testing.expectEqual(epoch, t.epoch());
    try t.set(gpa, 1, .ui, "", "node b x");
    try testing.expectEqualStrings("node b x", t.get(1, .ui, "").?);
    try t.set(gpa, 1, .annotations, "erc", "mark a info b");
    try testing.expectEqual(@as(usize, 2), t.len());
    try t.set(gpa, 1, .ui, "", "");
    try testing.expectEqual(@as(?[]const u8, null), t.get(1, .ui, ""));
    const e2 = t.epoch();
    t.removePlugin(gpa, 2);
    try testing.expectEqual(e2, t.epoch());
    t.removePlugin(gpa, 1);
    try testing.expectEqual(@as(usize, 0), t.len());
    try testing.expect(t.epoch() != e2);
}

test "contributions are bounded" {
    const gpa = testing.allocator;
    var t: Contributions = .{};
    defer t.deinit(gpa);
    var buf: [16]u8 = undefined;
    for (0..plugin.contributions_max) |i| {
        const scope = try std.fmt.bufPrint(&buf, "s{d}", .{i});
        try t.set(gpa, 1, .annotations, scope, "mark a info b");
    }
    try testing.expectError(error.Space, t.set(gpa, 1, .annotations, "over", "mark a info b"));
    try testing.expectEqual(plugin.contributions_max, t.len());
    try testing.expectEqual(@as(?[]const u8, null), t.get(1, .annotations, "over"));
}
