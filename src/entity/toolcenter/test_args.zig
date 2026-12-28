//! Arguments and schemas: the `every_example_passes_its_own_schema` and
//! `bad_input_is_a_tool_error_with_the_fix`, over every row of the table; each schema parses and
//! fits the gateway's 8192-byte cap.

const std = @import("std");
const json = @import("../json/json.zig");
const row = @import("row.zig");
const table = @import("table.zig");
const args = @import("args.zig");

const gpa = std.testing.allocator;

fn checkText(t: *const row.Tool, text: []const u8, tree: *json.Tree, buf: []u8) !?args.Args {
    tree.reset();
    const root = switch (try json.parse(tree, gpa, text)) {
        .ok => |n| n,
        .err => return error.BadJson,
    };
    var w: std.Io.Writer = .fixed(buf);
    const a = try args.Args.check(t, tree, gpa, root, &w);
    if (a == null) {
        std.debug.print("{s}\n", .{w.buffered()});
        return null;
    }
    return a;
}

test "every example passes its own schema; every schema parses and fits" {
    var tree: json.Tree = .empty;
    defer tree.deinit(gpa);
    var buf: [1024]u8 = undefined;
    var schema: std.ArrayList(u8) = .empty;
    defer schema.deinit(gpa);
    var st: json.Tree = .empty;
    defer st.deinit(gpa);
    for (0..table.len()) |i| {
        const t = table.at(i);
        errdefer std.debug.print("{s}\n", .{t.name});
        try std.testing.expect((try checkText(&t, t.example, &tree, &buf)) != null);
        schema.clearRetainingCapacity();
        try args.schema(&t, gpa, &schema);
        try std.testing.expect(schema.items.len <= row.SCHEMA_MAX);
        st.reset();
        try std.testing.expect(try json.parse(&st, gpa, schema.items) == .ok);
    }
}

test "bad input is a tool error with the fix" {
    const t = table.find("doc.read").?;
    const cases = [_][2][]const u8{
        .{ "{\"path\":\"a\",\"nope\":1}", "no argument `nope`; it takes `path`" },
        .{ "{\"offset\":3}", "`path`: is required" },
        .{ "{\"path\":true}", "expects a string" },
        .{ "{\"path\":\"a\",\"limit\":\"7\"}", "expects a whole number" },
        .{
            "{\"path\":\"a\",\"response_format\":\"verbose\"}",
            "is not one of `concise`, `detailed`",
        },
        .{ "{\"path\":\"a\",\"limit\":0}", "not a whole number in [1, 4000]" },
        .{ "{\"path\":\"a\",\"limit\":2.5}", "not a whole number" },
        .{ "[1]", "arguments are a JSON object" },
        .{ "{\"path\":\"  \"}", "is empty" },
    };
    var tree: json.Tree = .empty;
    defer tree.deinit(gpa);
    var buf: [512]u8 = undefined;
    for (cases) |c| {
        tree.reset();
        const root = (try json.parse(&tree, gpa, c[0])).ok;
        var w: std.Io.Writer = .fixed(&buf);
        try std.testing.expect(try args.Args.check(t, &tree, gpa, root, &w) == null);
        const e = w.buffered();
        try std.testing.expect(std.mem.indexOf(u8, e, c[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, e, "Example: {") != null);
    }
    tree.reset();
    const ok = "{\"path\":\"a\",\"offset\":null,\"limit\":7,\"response_format\":\"detailed\"}";
    const root = (try json.parse(&tree, gpa, ok)).ok;
    var w: std.Io.Writer = .fixed(&buf);
    const a = (try args.Args.check(t, &tree, gpa, root, &w)).?;
    try std.testing.expectEqualStrings("a", a.str("path"));
    try std.testing.expectEqual(@as(i64, 0), a.int("offset", 0));
    try std.testing.expectEqual(@as(i64, 7), a.int("limit", 400));
    try std.testing.expect(a.detailed());
}

test "a number in a string field is its text; elsewhere it stays refused" {
    const t = table.find("doc.read").?;
    var tree: json.Tree = .empty;
    defer tree.deinit(gpa);
    var buf: [512]u8 = undefined;
    const root = (try json.parse(&tree, gpa, "{\"path\":42,\"limit\":7}")).ok;
    var w: std.Io.Writer = .fixed(&buf);
    const a = (try args.Args.check(t, &tree, gpa, root, &w)).?;
    try std.testing.expectEqualStrings("42", a.str("path"));
    try std.testing.expectEqual(@as(i64, 7), a.int("limit", 400));
    const enum_root = (try json.parse(&tree, gpa, "{\"path\":\"a\",\"response_format\":1}")).ok;
    w = .fixed(&buf);
    try std.testing.expect(try args.Args.check(t, &tree, gpa, enum_root, &w) == null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "response_format") != null);
}

test "the schema is the strict form" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try args.schema(table.find("commands.search").?, gpa, &out);
    try std.testing.expectEqualStrings(
        "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"query\":" ++
            "{\"type\":\"string\",\"description\":\"Words to match.\"},\"limit\":{\"type\":" ++
            "[\"integer\",\"null\"],\"description\":\"Most names (20).\",\"minimum\":1," ++
            "\"maximum\":50}},\"required\":[\"query\",\"limit\"]}",
        out.items,
    );
}
