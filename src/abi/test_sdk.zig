//! The public SDKs under `deps/plugin-sdk/sdk/` carry the ABI's numbers (version, codes, table and
//! column ids, levels, kinds) between a `BEGIN GENERATED` and an `END GENERATED` line. This test
//! renders each region from `vocab.zig`/`schema.zig` and fails on a difference; `SCHEMIFY_BLESS=1`
//! rewrites the files (paths relative to the build root). Every region carries `abi_version`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("abi.zig");
const schema = @import("schema.zig");
const vocab = @import("vocab.zig");
const Table = schema.Table;

const List = std.ArrayList(u8);
const W = struct {
    list: *List,
    gpa: Allocator,
    fn p(w: W, comptime fmt: []const u8, args: anytype) !void {
        try w.list.print(w.gpa, fmt, args);
    }
};

const version = abi.abi_version;
const code_count = 11;
const level_count = 4;

fn code(i: usize) vocab.Code {
    return @fromBackingInt(@intCast(i + 1));
}
fn table(i: usize) Table {
    return @fromBackingInt(@intCast(i));
}
fn level(i: usize) vocab.Level {
    return @fromBackingInt(@intCast(i));
}
fn kind(i: usize) vocab.Kind {
    return @fromBackingInt(@intCast(i));
}

/// `E_DENIED` -> `denied`.
fn codeSnake(buf: []u8, c: vocab.Code) []const u8 {
    const wire = c.wireName()[2..];
    for (wire, 0..) |b, i| buf[i] = std.ascii.toLower(b);
    return buf[0..wire.len];
}

/// `inst_params` -> `InstParams` (`sep` "_": `Inst_Params`, Odin's Ada_Case).
fn camel(buf: []u8, snake: []const u8, sep: []const u8) []const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, snake, '_');
    var first = true;
    while (it.next()) |part| {
        if (!first) {
            @memcpy(buf[n..][0..sep.len], sep);
            n += sep.len;
        }
        first = false;
        if (part.len == 0) continue;
        buf[n] = std.ascii.toUpper(part[0]);
        @memcpy(buf[n + 1 ..][0 .. part.len - 1], part[1..]);
        n += part.len;
    }
    assert(n <= buf.len);
    return buf[0..n];
}

fn upper(buf: []u8, s: []const u8) []const u8 {
    return std.ascii.upperString(buf[0..s.len], s);
}

fn renderC(w: W) !void {
    var b: [64]u8 = undefined;
    try w.p("#define SCH_ABI_VERSION {d}u\n\n/* Error codes (ABI §8); imports return them " ++
        "negated. */\nenum sch_code {{\n", .{version});
    for (0..code_count) |i| try w.p("    SCH_{s} = {d},\n", .{ code(i).wireName(), i + 1 });
    try w.p("}};\nstatic const char *const sch_code_names[] = {{\n    0,\n", .{});
    for (0..code_count) |i| try w.p("    \"{s}\",\n", .{code(i).wireName()});
    try w.p("}};\n\n/* Snapshot tables (ABI §4). */\nenum sch_table {{\n", .{});
    for (0..Table.count) |i| try w.p("    SCH_{s} = {d},\n", .{ upper(&b, @tagName(table(i))), i });
    try w.p("}};\n\n/* Column ids, SCH_<TABLE>_<COLUMN>, with their element types. */\n" ++
        "enum sch_column {{\n", .{});
    for (0..Table.count) |i| for (schema.columns(table(i)), 0..) |c, j| {
        var b2: [64]u8 = undefined;
        try w.p("    SCH_{s}_{s} = {d}, /* {s} */\n", .{
            upper(&b, @tagName(table(i))), upper(&b2, c.name), j, c.ty.wireName(),
        });
    };
    try w.p("}};\n\n/* Log levels. */\nenum sch_level {{\n", .{});
    for (0..level_count) |i| try w.p(
        "    SCH_{s} = {d},\n",
        .{ upper(&b, level(i).wireName()), i },
    );
    try w.p("}};\n\n/* Contribution kinds (ABI §1). */\n", .{});
    for (0..vocab.Kind.sdk_count) |i| {
        const k = kind(i).wireName();
        try w.p("#define SCH_KIND_{s} \"{s}\"\n", .{ upper(&b, k), k });
    }
}

fn renderZig(w: W) !void {
    var b: [64]u8 = undefined;
    try w.p("pub const abi_version: u32 = {d};\n\n/// Error codes (ABI §8); imports return them " ++
        "negated.\npub const Code = enum(u32) {{\n", .{version});
    for (0..code_count) |i| try w.p("    {s} = {d},\n", .{ codeSnake(&b, code(i)), i + 1 });
    try w.p("}};\n/// Wire names of `Code`, indexed by `code - 1`.\n" ++
        "pub const code_names = [_][]const u8{{\n", .{});
    for (0..code_count) |i| try w.p("    \"{s}\",\n", .{code(i).wireName()});
    try w.p("}};\n\n/// Snapshot tables (ABI §4).\npub const Table = enum(u32) {{\n", .{});
    for (0..Table.count) |i| try w.p("    {s},\n", .{@tagName(table(i))});
    try w.p(
        "}};\n\n/// Column ids per table: `col.nets.pin_count`.\npub const col = struct {{\n",
        .{},
    );
    for (0..Table.count) |i| {
        try w.p("    pub const {s} = struct {{\n", .{@tagName(table(i))});
        for (schema.columns(table(i)), 0..) |c, j| {
            try w.p("        pub const {s}: u32 = {d}; // {s}\n", .{ c.name, j, c.ty.wireName() });
        }
        try w.p("    }};\n", .{});
    }
    try w.p("}};\n\n/// Log levels.\npub const Level = enum(u32) {{\n", .{});
    for (0..level_count) |i| {
        const n = level(i).wireName();
        try w.p("    {s},\n", .{if (std.mem.eql(u8, n, "error")) "@\"error\"" else n});
    }
    try w.p("}};\n\n/// Contribution kinds (ABI §1); `@tagName` is the wire name.\n" ++
        "pub const Kind = enum {{\n", .{});
    for (0..vocab.Kind.sdk_count) |i| try w.p("    {s},\n", .{kind(i).wireName()});
    try w.p("}};\n", .{});
}

fn renderOdin(w: W) !void {
    var b: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    try w.p("ABI_VERSION :: {d}\n\n// Error codes (ABI §8); imports return them negated.\n" ++
        "Code :: enum u32 {{\n", .{version});
    for (0..code_count) |i| try w.p(
        "\t{s} = {d},\n",
        .{ camel(&b, codeSnake(&b2, code(i)), "_"), i + 1 },
    );
    try w.p("}}\n// Wire names of `Code`.\nCODE_NAMES :: [Code]string {{\n", .{});
    for (0..code_count) |i| {
        try w.p(
            "\t.{s} = \"{s}\",\n",
            .{ camel(&b, codeSnake(&b2, code(i)), "_"), code(i).wireName() },
        );
    }
    try w.p("}}\n\n// Snapshot tables (ABI §4).\nTable :: enum u32 {{\n", .{});
    for (0..Table.count) |i| try w.p("\t{s},\n", .{camel(&b, @tagName(table(i)), "_")});
    try w.p("}}\n\n// Column ids per table: `u32(Nets_Col.Pin_Count)`.\n", .{});
    for (0..Table.count) |i| {
        try w.p("{s}_Col :: enum u32 {{\n", .{camel(&b, @tagName(table(i)), "_")});
        for (schema.columns(table(i))) |c| {
            try w.p("\t{s}, // {s}\n", .{ camel(&b, c.name, "_"), c.ty.wireName() });
        }
        try w.p("}}\n", .{});
    }
    try w.p("\n// Log levels.\nLevel :: enum u32 {{\n", .{});
    for (0..level_count) |i| try w.p("\t{s},\n", .{camel(&b, level(i).wireName(), "_")});
    try w.p("}}\n\n// Contribution kinds (ABI §1).\nKind :: enum {{\n", .{});
    for (0..vocab.Kind.sdk_count) |i| try w.p("\t{s},\n", .{camel(&b, kind(i).wireName(), "_")});
    try w.p("}}\n// Wire names of `Kind`.\nKIND_NAMES :: [Kind]string {{\n", .{});
    for (0..vocab.Kind.sdk_count) |i| {
        try w.p("\t.{s} = \"{s}\",\n", .{ camel(&b, kind(i).wireName(), "_"), kind(i).wireName() });
    }
    try w.p("}}\n", .{});
}

fn renderGo(w: W) !void {
    var b: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    try w.p(
        "// AbiVersion is what schemify_abi returns.\nconst AbiVersion = {d}\n\n// Code is " ++
            "an error code (ABI §8); imports return them negated.\ntype Code uint32\n\nconst (\n",
        .{version},
    );
    for (0..code_count) |i| try w.p(
        "\tE{s} Code = {d}\n",
        .{ camel(&b, codeSnake(&b2, code(i)), ""), i + 1 },
    );
    try w.p(")\n\nvar codeNames = [...]string{{\"\"", .{});
    for (0..code_count) |i| try w.p(", \"{s}\"", .{code(i).wireName()});
    try w.p("}}\n\n// Table is a snapshot table id (ABI §4).\ntype Table uint32\n\nconst (\n", .{});
    for (0..Table.count) |i| try w.p(
        "\t{s} Table = {d}\n",
        .{ camel(&b, @tagName(table(i)), ""), i },
    );
    try w.p(")\n\n// Column ids, <Table><Column>.\nconst (\n", .{});
    for (0..Table.count) |i| for (schema.columns(table(i)), 0..) |c, j| {
        try w.p("\t{s}{s} uint32 = {d} // {s}\n", .{
            camel(&b, @tagName(table(i)), ""), camel(&b2, c.name, ""), j, c.ty.wireName(),
        });
    };
    try w.p(")\n\n// Level is a log level.\ntype Level uint32\n\nconst (\n", .{});
    for (0..level_count) |i| try w.p(
        "\tLevel{s} Level = {d}\n",
        .{ camel(&b, level(i).wireName(), ""), i },
    );
    try w.p(")\n\n// Kind is a contribution kind (ABI §1).\ntype Kind string\n\nconst (\n", .{});
    for (0..vocab.Kind.sdk_count) |i| {
        try w.p(
            "\tKind{s} Kind = \"{s}\"\n",
            .{ camel(&b, kind(i).wireName(), ""), kind(i).wireName() },
        );
    }
    try w.p(")\n", .{});
}

fn renderAs(w: W) !void {
    var b: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    try w.p("export const ABI_VERSION: u32 = {d};\n\n/** Error codes (ABI §8); imports return " ++
        "them negated. */\nexport enum Code {{\n", .{version});
    for (0..code_count) |i| try w.p(
        "  {s} = {d},\n",
        .{ camel(&b, codeSnake(&b2, code(i)), ""), i + 1 },
    );
    try w.p("}}\n/** Wire names of `Code`, indexed by the code. */\n" ++
        "export const CODE_NAMES: StaticArray<string> = [\"\"", .{});
    for (0..code_count) |i| try w.p(", \"{s}\"", .{code(i).wireName()});
    try w.p("];\n\n/** Snapshot tables (ABI §4). */\nexport enum Table {{\n", .{});
    for (0..Table.count) |i| try w.p("  {s} = {d},\n", .{ camel(&b, @tagName(table(i)), ""), i });
    try w.p("}}\n\n/** Column ids, <TABLE>_<COLUMN>. */\n", .{});
    for (0..Table.count) |i| for (schema.columns(table(i)), 0..) |c, j| {
        try w.p("export const {s}_{s}: u32 = {d}; // {s}\n", .{
            upper(&b, @tagName(table(i))), upper(&b2, c.name), j, c.ty.wireName(),
        });
    };
    try w.p("\n/** Log levels. */\nexport enum Level {{\n", .{});
    for (0..level_count) |i| try w.p("  {s} = {d},\n", .{ camel(&b, level(i).wireName(), ""), i });
    try w.p("}}\n\n/** Contribution kinds (ABI §1). */\n", .{});
    for (0..vocab.Kind.sdk_count) |i| {
        const k = kind(i).wireName();
        try w.p("export const KIND_{s} = \"{s}\";\n", .{ upper(&b, k), k });
    }
}

const rust_types = [_][]const u8{ "U8", "U16", "U32", "I32", "Str" };

/// The body of the Rust SDK's `tables!` invocation: docs, then columns wrapped at 100.
fn renderRust(w: W) !void {
    var b: [64]u8 = undefined;
    for (0..Table.count) |i| {
        const t = table(i);
        var docs = std.mem.splitScalar(u8, schema.doc(t), '\n');
        while (docs.next()) |line| try w.p("    /// {s}\n", .{line});
        try w.p(
            "    {s} = \"{s}\", {s} {{\n",
            .{ camel(&b, @tagName(t), ""), @tagName(t), @tagName(t) },
        );
        var line_len: usize = 0;
        for (schema.columns(t)) |c| {
            var item_buf: [96]u8 = undefined;
            const item = try std.fmt.bufPrint(&item_buf, "{s} \"{s}\" {s},", .{
                upper(&b, c.name), c.name, rust_types[@backingInt(c.ty)],
            });
            if (line_len > 0 and line_len + 1 + item.len > 100) {
                try w.p("\n", .{});
                line_len = 0;
            }
            if (line_len == 0) {
                try w.p("        {s}", .{item});
                line_len = 8 + item.len;
            } else {
                try w.p(" {s}", .{item});
                line_len += 1 + item.len;
            }
        }
        try w.p("\n    }}\n", .{});
    }
}

/// The public SDK's checkout: its tables are generated from this host's.
const ROOT = "deps/plugin-sdk/sdk/";

const Lib = struct { path: []const u8, render: *const fn (W) anyerror!void };

const libs = [_]Lib{
    .{ .path = "c/schemify.h", .render = renderC },
    .{
        .path = "zig/schemify/numbers.zig",
        .render = renderZig,
    },
    .{
        .path = "odin/schemify/schemify.odin",
        .render = renderOdin,
    },
    .{ .path = "go/schemify.go", .render = renderGo },
    .{
        .path = "assemblyscript/schemify.ts",
        .render = renderAs,
    },
    .{
        .path = "rust/src/schema.rs",
        .render = renderRust,
    },
};

const Region = struct { begin: usize, end: usize };

fn region(file: []const u8) Region {
    const marker = std.mem.indexOf(u8, file, "BEGIN GENERATED").?;
    const begin = marker + std.mem.indexOfScalar(u8, file[marker..], '\n').? + 1;
    const end_marker = begin + std.mem.indexOf(u8, file[begin..], "END GENERATED").?;
    const nl = std.mem.lastIndexOfScalar(u8, file[0..end_marker], '\n');
    const end = if (nl) |i| i + 1 else end_marker;
    assert(begin <= end);
    assert(end <= file.len);
    return .{ .begin = begin, .end = end };
}

/// Equal but for runs of spaces and tabs and the last blank line: gofmt lays out the Go region.
fn sameText(x: []const u8, y: []const u8) bool {
    var i = std.mem.tokenizeAny(u8, std.mem.trimEnd(u8, x, "\n"), " \t");
    var j = std.mem.tokenizeAny(u8, std.mem.trimEnd(u8, y, "\n"), " \t");
    while (i.next()) |a| if (!std.mem.eql(u8, a, j.next() orelse return false)) return false;
    return j.next() == null;
}

fn bless(gpa: Allocator, lib: Lib, file: []const u8, r: Region, want: []const u8) !void {
    var path: [128]u8 = undefined;
    const full = try std.fmt.bufPrint(&path, ROOT ++ "{s}", .{lib.path});
    const new = try std.mem.concat(gpa, u8, &.{ file[0..r.begin], want, file[r.end..] });
    defer gpa.free(new);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = full, .data = new });
}

test "generated regions match the schema" {
    const gpa = std.testing.allocator;
    const blessing = try std.testing.environ.contains(gpa, "SCHEMIFY_BLESS");
    var stale: usize = 0;
    for (libs) |lib| {
        var list: List = .empty;
        defer list.deinit(gpa);
        try lib.render(.{ .list = &list, .gpa = gpa });
        var path: [128]u8 = undefined;
        const full = try std.fmt.bufPrint(&path, ROOT ++ "{s}", .{lib.path});
        const file = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, gpa, .limited(1 << 20));
        defer gpa.free(file);
        const r = region(file);
        if (sameText(file[r.begin..r.end], list.items)) continue;
        if (blessing) {
            try bless(gpa, lib, file, r, list.items);
        } else {
            std.debug.print(
                "stale generated region: sdk/{s} (SCHEMIFY_BLESS=1 rewrites)\n",
                .{lib.path},
            );
            stale += 1;
        }
    }
    try std.testing.expectEqual(0, stale);
}
