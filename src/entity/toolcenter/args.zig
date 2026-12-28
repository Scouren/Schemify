//! Tool arguments: the model's JSON object checked once against a row's fields into typed reads, or
//! the tool error that says the fix; and the strict JSON Schema the catalogue sends. Invalid input
//! is a tool error the model corrects (written to the caller's writer), never an assert; past
//! `check`, every read is a precondition and asserts.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const json = @import("../json/json.zig");
const row = @import("row.zig");

const Tool = row.Tool;
const Field = row.Field;

/// A row's arguments after `check`: every field present with its type or null; no other key.
pub const Args = struct {
    tool: *const Tool,
    tree: *const json.Tree,
    node: json.Node,

    /// Checks `node` against `tool`'s fields. On bad input writes the message the model
    /// reads (what is wrong, the fix, `Example: …`) to `out` and returns null. A number in
    /// a `str` field becomes its text first (the gateway's XML parse turns `"42"` into 42),
    /// which is why the tree is mutable and `gpa` its allocator.
    pub fn check(
        tool: *const Tool,
        tree: *json.Tree,
        gpa: Allocator,
        node: json.Node,
        out: *Writer,
    ) (Writer.Error || Allocator.Error)!?Args {
        assert(tool.fields.len <= row.FIELDS_MAX);
        if (tree.tagOf(node) != .obj) {
            try out.print("{s}: arguments are a JSON object. Example: {s}", .{
                tool.name,
                tool.example,
            });
            return null;
        }
        const p = tree.pairs(node);
        var i: usize = 0;
        while (i < p.len) : (i += 2) {
            const k = tree.asStr(p[i]).?;
            if (fieldOf(tool, k) != null) continue;
            try out.print("{s}: no argument `{s}`; it takes ", .{ tool.name, k });
            try keysText(tool, out);
            try out.print(". Example: {s}", .{tool.example});
            return null;
        }
        try numbersToText(tool, tree, gpa, node);
        for (tool.fields) |*f| {
            if (!try checkField(tool, f, tree, tree.get(node, f.name), out)) return null;
        }
        return .{ .tool = tool, .tree = tree, .node = node };
    }

    /// Optional string field `name`.
    pub fn optStr(a: Args, name: []const u8) ?[]const u8 {
        _ = a.field(name, false);
        const n = a.tree.get(a.node, name) orelse return null;
        return a.tree.asStr(n);
    }

    /// Required string field `name`.
    pub fn str(a: Args, name: []const u8) []const u8 {
        assert(a.field(name, true).required);
        return a.optStr(name).?;
    }

    /// Optional number (or integer) field `name`.
    pub fn optNum(a: Args, name: []const u8) ?f64 {
        _ = a.field(name, false);
        const n = a.tree.get(a.node, name) orelse return null;
        return a.tree.asNum(n);
    }

    /// Required number field `name`.
    pub fn num(a: Args, name: []const u8) f64 {
        assert(a.field(name, true).required);
        return a.optNum(name).?;
    }

    /// Integer field `name`, or `default`.
    pub fn int(a: Args, name: []const u8, default: i64) i64 {
        assert(a.field(name, false).ty == .int);
        const x = a.optNum(name) orelse return default;
        assert(@floor(x) == x);
        return @intFromFloat(x);
    }

    /// String-list field `name` (empty when null): the item nodes; read each with `asStr`.
    pub fn list(a: Args, name: []const u8) []const json.Node {
        assert(a.field(name, false).ty == .str_list);
        const n = a.tree.get(a.node, name) orelse return &.{};
        const items = a.tree.items(n);
        assert(items.len <= row.LIST_MAX);
        return items;
    }

    /// Whether `response_format` is `detailed` (else concise, the default).
    pub fn detailed(a: Args) bool {
        if (fieldOf(a.tool, "response_format") == null) return false;
        const w = a.optStr("response_format") orelse return false;
        return std.mem.eql(u8, w, "detailed");
    }

    fn field(a: Args, name: []const u8, required: bool) *const Field {
        const f = fieldOf(a.tool, name).?;
        assert(!required or f.required);
        return f;
    }
};

/// Appends `tool`'s strict JSON Schema to `out`: an object, no additional properties, every field
/// under `required`, optional ones typed `T | null`.
pub fn schema(tool: *const Tool, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(tool.fields.len <= row.FIELDS_MAX);
    const before = out.items.len;
    try out.appendSlice(gpa, "{\"type\":\"object\",\"additionalProperties\":false," ++
        "\"properties\":{");
    for (tool.fields, 0..) |*f, i| {
        if (i > 0) try out.append(gpa, ',');
        try json.writeStr(f.name, gpa, out);
        try out.append(gpa, ':');
        try fieldSchema(f, gpa, out);
    }
    try out.appendSlice(gpa, "},\"required\":[");
    for (tool.fields, 0..) |f, i| {
        if (i > 0) try out.append(gpa, ',');
        try json.writeStr(f.name, gpa, out);
    }
    try out.appendSlice(gpa, "]}");
    assert(out.items.len > before);
}

/// Appends one field's schema.
pub fn fieldSchema(f: *const Field, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(f.name.len > 0);
    const before = out.items.len;
    const ty: []const u8 = switch (f.ty) {
        .str, .@"enum" => "string",
        .int => "integer",
        .num => "number",
        .str_list => "array",
        .obj => "object",
    };
    try out.appendSlice(gpa, "{\"type\":");
    if (f.required) {
        try json.writeStr(ty, gpa, out);
    } else {
        try out.append(gpa, '[');
        try json.writeStr(ty, gpa, out);
        try out.appendSlice(gpa, ",\"null\"]");
    }
    try out.appendSlice(gpa, ",\"description\":");
    try json.writeStr(f.doc, gpa, out);
    var nb: [json.number_max]u8 = undefined;
    switch (f.ty) {
        .@"enum" => |words| {
            try out.appendSlice(gpa, ",\"enum\":[");
            var it = std.mem.tokenizeScalar(u8, words, ' ');
            var first = true;
            while (it.next()) |w| : (first = false) {
                if (!first) try out.append(gpa, ',');
                try json.writeStr(w, gpa, out);
            }
            try out.appendSlice(gpa, if (f.required) "]" else ",null]");
        },
        .int => |r| {
            try out.print(gpa, ",\"minimum\":{s}", .{json.number(&nb, @floatFromInt(r.lo))});
            try out.print(gpa, ",\"maximum\":{s}", .{json.number(&nb, @floatFromInt(r.hi))});
        },
        .str_list => try out.appendSlice(gpa, ",\"items\":{\"type\":\"string\"},\"maxItems\":64"),
        .str, .num, .obj => {},
    }
    try out.append(gpa, '}');
    assert(out.items.len > before);
}

/// Points every number member of a `str` field at a string node of the number's text, and a blank
/// one that may be left out at null: a strict schema has models write `""` for nothing.
fn numbersToText(
    tool: *const Tool,
    tree: *json.Tree,
    gpa: Allocator,
    node: json.Node,
) Allocator.Error!void {
    assert(tree.tagOf(node) == .obj);
    const first = tree.rows.items(.a)[node];
    const count = tree.pairs(node).len;
    var nb: [json.number_max]u8 = undefined;
    var i: usize = 0;
    while (i < count) : (i += 2) {
        const f = fieldOf(tool, tree.asStr(tree.kids.items[first + i]).?).?;
        const v = tree.kids.items[first + i + 1];
        if (f.ty != .str) continue;
        if (tree.asStr(v)) |w| if (!f.required and blank(w)) {
            const none = try tree.nullValue(gpa);
            tree.kids.items[first + i + 1] = none;
        };
        const x = tree.asNum(v) orelse continue;
        const text = try tree.str(gpa, json.number(&nb, x));
        tree.kids.items[first + i + 1] = text;
    }
}

fn fieldOf(tool: *const Tool, name: []const u8) ?*const Field {
    for (tool.fields) |*f| {
        if (std.mem.eql(u8, f.name, name)) return f;
    }
    return null;
}

/// The `keys_text`: `` `a`, `b` `` or `no arguments ({})`.
fn keysText(tool: *const Tool, out: *Writer) Writer.Error!void {
    if (tool.fields.len == 0) return out.writeAll("no arguments ({})");
    for (tool.fields, 0..) |f, i| {
        if (i > 0) try out.writeAll(", ");
        try out.print("`{s}`", .{f.name});
    }
}

fn wordsText(words: []const u8, out: *Writer) Writer.Error!void {
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    var first = true;
    while (it.next()) |w| : (first = false) {
        if (!first) try out.writeAll(", ");
        try out.print("`{s}`", .{w});
    }
}

fn hasWord(words: []const u8, w: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |x| {
        if (std.mem.eql(u8, x, w)) return true;
    }
    return false;
}

fn blank(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r\n").len == 0;
}

/// One field's value against its type; false after writing the error.
fn checkField(
    tool: *const Tool,
    f: *const Field,
    t: *const json.Tree,
    value: ?json.Node,
    out: *Writer,
) Writer.Error!bool {
    assert(f.name.len > 0);
    const v = value orelse return missing(tool, f, out);
    if (t.tagOf(v) == .null) return missing(tool, f, out);
    switch (f.ty) {
        .str, .@"enum" => {
            const s = t.asStr(v) orelse return wrongType(tool, f, out);
            if (f.ty == .str and blank(s)) return at(tool, f, out, "is empty", .{});
            if (f.ty == .@"enum" and !hasWord(f.ty.@"enum", s)) {
                try out.print("{s} `{s}`: `{s}` is not one of ", .{ tool.name, f.name, s });
                try wordsText(f.ty.@"enum", out);
                try out.print(". Example: {s}", .{tool.example});
                return false;
            }
        },
        .num => _ = t.asNum(v) orelse return wrongType(tool, f, out),
        .int => |r| {
            const x = t.asNum(v) orelse return wrongType(tool, f, out);
            const lo: f64 = @floatFromInt(r.lo);
            const hi: f64 = @floatFromInt(r.hi);
            if (@floor(x) != x or x < lo or x > hi) {
                const why = "{d} is not a whole number in [{d}, {d}]";
                return at(tool, f, out, why, .{ x, r.lo, r.hi });
            }
        },
        .str_list => {
            if (t.tagOf(v) != .arr) return wrongType(tool, f, out);
            const items = t.items(v);
            if (items.len > row.LIST_MAX) {
                return at(tool, f, out, "{d} items, at most 64", .{items.len});
            }
            for (items) |item| {
                const s = t.asStr(item) orelse "";
                if (blank(s)) return at(tool, f, out, "takes non-empty strings", .{});
            }
        },
        .obj => if (t.tagOf(v) != .obj) return wrongType(tool, f, out),
    }
    return true;
}

fn missing(tool: *const Tool, f: *const Field, out: *Writer) Writer.Error!bool {
    if (!f.required) return true;
    return at(tool, f, out, "is required", .{});
}

fn wrongType(tool: *const Tool, f: *const Field, out: *Writer) Writer.Error!bool {
    const word: []const u8 = switch (f.ty) {
        .str => "a string",
        .int => "a whole number",
        .num => "a number",
        .@"enum" => "one of its words (a string)",
        .str_list => "an array of strings",
        .obj => "an object",
    };
    return at(tool, f, out, "expects {s}", .{word});
}

fn at(
    tool: *const Tool,
    f: *const Field,
    out: *Writer,
    comptime why: []const u8,
    args: anytype,
) Writer.Error!bool {
    try out.print("{s} `{s}`: ", .{ tool.name, f.name });
    try out.print(why, args);
    try out.print(". Example: {s}", .{tool.example});
    return false;
}
