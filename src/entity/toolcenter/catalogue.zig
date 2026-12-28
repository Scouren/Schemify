//! The frozen catalogue and search: the essential core rows as the gateway's tools array,
//! `{name, description, schema, risk}` with the example inside the description, in `tools.records`
//! order; its FNV-1a hash (the prompt-cache key); and `search`, which finds commands, tools and
//! package rows by words. Pure; the caller owns every buffer; allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../commands/cmd.zig");
const json = @import("../json/json.zig");
const row = @import("row.zig");
const table = @import("table.zig");
const args = @import("args.zig");
const Dynamic = @import("dynamic.zig").Dynamic;

const Tool = row.Tool;

/// Appends the catalogue's JSON array to `out`: every essential core row.
pub fn catalogue(gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    const before = out.items.len;
    try out.append(gpa, '[');
    var n: usize = 0;
    for (table.FILE_ORDER) |i| {
        const t = &table.CORE[i];
        if (t.tier != .essential) continue;
        if (n > 0) try out.append(gpa, ',');
        n += 1;
        try out.appendSlice(gpa, "{\"name\":");
        try json.writeStr(t.name, gpa, out);
        try out.appendSlice(gpa, ",\"description\":");
        const desc = try std.mem.concat(gpa, u8, &.{ t.doc, " Example: ", t.example });
        defer gpa.free(desc);
        try json.writeStr(desc, gpa, out);
        try out.appendSlice(gpa, ",\"schema\":");
        try args.schema(t, gpa, out);
        try out.appendSlice(gpa, ",\"risk\":");
        try json.writeStr(t.effect.risk(), gpa, out);
        try out.append(gpa, '}');
    }
    try out.append(gpa, ']');
    assert(n == table.essentialCount());
    assert(out.items.len > before + 2 * n);
}

/// The catalogue's hash: FNV-1a 64 over its bytes.
pub fn hash(bytes: []const u8) u64 {
    assert(bytes.len > 0);
    return std.hash.Fnv1a_64.hash(bytes);
}

/// One search hit.
pub const Hit = struct { name: []const u8, source: row.Source };

/// Rows whose name or doc holds every word of `query` (case-insensitive), at most
/// `out.len`: deferred core tools first, then package rows, then commands (a tool does what
/// several commands do, and a broad word matches hundreds of commands). When no row holds
/// every word, those that hold most of them. Returns the hits written.
pub fn search(query: []const u8, dyn: ?*const Dynamic, out: []Hit) []Hit {
    assert(out.len > 0);
    var words: usize = 0;
    var it = std.mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |_| words += 1;
    // Each pass asks for one word fewer, bounded by the query's words.
    var need = words;
    while (need > 0) : (need -= 1) {
        const got = holding(query, need, dyn, out);
        if (got.len > 0) return got;
    }
    return out[0..0];
}

/// The rows that hold at least `need` words of `query`.
fn holding(query: []const u8, need: usize, dyn: ?*const Dynamic, out: []Hit) []Hit {
    var n: usize = 0;
    for (table.CORE) |t| {
        if (n == out.len) return out;
        if (t.tier != .deferred or held(query, t.name, t.doc) < need) continue;
        out[n] = .{ .name = t.name, .source = .core };
        n += 1;
    }
    if (dyn) |d| for (0..d.rows.len) |i| {
        if (n == out.len) return out;
        const t = d.rows.get(i);
        // A row that provides a capability is called by the core tool of that capability.
        if (t.provides.len > 0 and !std.mem.eql(u8, t.provides, "script.run")) continue;
        if (held(query, t.name, t.doc) < need) continue;
        out[n] = .{ .name = t.name, .source = t.source };
        n += 1;
    };
    for (commands.ROWS) |c| {
        if (n == out.len) return out;
        if (held(query, c.name, c.doc) < need) continue;
        out[n] = .{ .name = c.name, .source = .command };
        n += 1;
    }
    assert(n <= out.len);
    return out[0..n];
}

/// How many words of `query` are in the row's name or doc.
fn held(query: []const u8, name: []const u8, doc: []const u8) usize {
    var it = std.mem.tokenizeAny(u8, query, " \t");
    var n: usize = 0;
    while (it.next()) |w| {
        n += @intFromBool(std.ascii.findIgnoreCase(name, w) != null or
            std.ascii.findIgnoreCase(doc, w) != null);
    }
    return n;
}

test "the catalogue holds the 60 essential rows and parses as JSON" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try catalogue(gpa, &out);
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    const root = (try json.parse(&t, gpa, out.items)).ok;
    try std.testing.expectEqual(@as(usize, 60), t.items(root).len);
    const first = t.items(root)[0];
    try std.testing.expectEqualStrings("commands.search", t.asStr(t.get(first, "name").?).?);
    try std.testing.expect(hash(out.items) != 0);
}

test "search finds commands and deferred tools by every word" {
    var buf: [16]Hit = undefined;
    const hits = search("waves vectors", null, &buf);
    var tool_hits: usize = 0;
    for (hits) |h| tool_hits += @intFromBool(h.source == .core);
    try std.testing.expect(tool_hits >= 1);
    try std.testing.expectEqual(@as(usize, 0), search("   ", null, &buf).len);
    try std.testing.expectEqual(@as(usize, 1), search("export png", null, buf[0..1]).len);
    // No row holds every word: the ones that hold most of them, never nothing.
    const some = search("waves vectors zzyzx", null, &buf);
    try std.testing.expect(some.len > 0 and some[0].source == .core);
    try std.testing.expectEqual(@as(usize, 0), search("zzyzx", null, &buf).len);
}
