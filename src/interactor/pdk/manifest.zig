//! The manifest rewrites the PDK commands own: `pdk.use` points the project at an install, a remote
//! refresh at a remote kit's cell cache, and `pdk.remote.forget` drops it again.
//!
//! The split is lexical (record words and fields through `abi.text`), not the format
//! reader: every record these commands do not own keeps its exact bytes and order,
//! comments included, and a canonical manifest stays canonical. Texts live in the caller's
//! arena; an expected failure is `Res.err`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../../abi/abi.zig").text;
const Res = @import("../platform/platform.zig").Res;
const recipe_mod = @import("recipe.zig");
const remote = @import("remote.zig");
const Recipe = recipe_mod.Recipe;

/// The corner library a `files` install writes, relative to the version directory.
pub const CORNERS_LIB = "models/corners.lib";
/// Most records a manifest or lockfile may hold here.
pub const BLOCKS_MAX = 1 << 12;

/// One record: its word, its unescaped fields, its text lines as written (leading
/// comments, the record line, its indented lines).
pub const Block = struct {
    word: []const u8,
    fields: []const []const u8,
    lines: []const []const u8,

    /// Field `i`, or "".
    pub fn field(b: *const Block, i: usize) []const u8 {
        return if (i < b.fields.len) b.fields[i] else "";
    }
};

/// A split file: its header lines and its records.
pub const Blocks = struct { header: []const []const u8, blocks: []const Block };

/// Splits a line-record file of header kind `kind` into its header lines and its records.
pub fn blocks(a: Allocator, src: []const u8, kind: []const u8) Allocator.Error!Res(Blocks) {
    var it = text.RustLines{ .rest = src };
    const first = it.next() orelse "";
    if (!isHeader(first, kind)) return .{
        .err = try std.fmt.allocPrint(a, "not a `{s}` file", .{kind}),
    };
    var header: std.ArrayList([]const u8) = .empty;
    try header.append(a, first);
    var out: std.ArrayList(Block) = .empty;
    var comments: std.ArrayList([]const u8) = .empty;
    var tail: std.ArrayList([]const u8) = .empty; // lines of the last record
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t\r\x0b\x0c");
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '#') {
            try comments.append(a, trimmed);
            continue;
        }
        if (line[0] == ' ' or line[0] == '\t') {
            if (out.items.len > 0) {
                try tail.append(a, line);
            } else if (comments.items.len == 0) {
                try header.append(a, line);
            } else return .{ .err = "an indented line after a comment" };
            continue;
        }
        if (out.items.len > 0) out.items[out.items.len - 1].lines = try tail.toOwnedSlice(a);
        const r = try recordOf(a, line);
        const b = switch (r) {
            .ok => |b| b,
            .err => |e| return .{ .err = e },
        };
        if (out.items.len >= BLOCKS_MAX) return .{ .err = "more than 4096 records" };
        try comments.append(a, line);
        tail = .fromOwnedSlice(try comments.toOwnedSlice(a));
        try out.append(a, b);
    }
    if (out.items.len > 0) out.items[out.items.len - 1].lines = tail.items;
    assert(header.items.len > 0);
    return .{ .ok = .{ .header = header.items, .blocks = out.items } };
}

fn isHeader(first: []const u8, kind: []const u8) bool {
    var w = std.mem.tokenizeAny(u8, first, " \t\r\x0b\x0c");
    const ok = std.mem.eql(u8, w.next() orelse "", "schemify") and
        std.mem.eql(u8, w.next() orelse "", "1") and
        std.mem.eql(u8, w.next() orelse "", kind) and w.next() == null;
    return ok;
}

/// A record line's word and fields (lines are filled by the caller).
fn recordOf(a: Allocator, line: []const u8) Allocator.Error!Res(Block) {
    const split = text.splitWord(line) catch
        return .{ .err = try std.fmt.allocPrint(a, "not a record: `{s}`", .{line}) };
    var fields: std.ArrayList([]const u8) = .empty;
    var vals = text.values(split.rest);
    while (true) { // until the values end: each turn consumes one

        const v = vals.next(a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => return .{
                .err = try std.fmt.allocPrint(a, "bad value in `{s}`", .{line}),
            },
        };
        try fields.append(a, (v orelse break).bytes);
    }
    assert(split.word.len > 0);
    return .{ .ok = .{ .word = split.word, .fields = fields.items, .lines = &.{} } };
}

/// Header lines and records in the canonical layout: one blank line after the header and
/// between consecutive records with different words.
fn writeBlocks(
    a: Allocator,
    header: []const []const u8,
    bs: []const Block,
) Allocator.Error![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    for (header) |l| {
        try t.appendSlice(a, l);
        try t.append(a, '\n');
    }
    for (bs, 0..) |b, i| {
        if (i == 0 or !std.mem.eql(u8, bs[i - 1].word, b.word)) try t.append(a, '\n');
        for (b.lines) |l| {
            try t.appendSlice(a, l);
            try t.append(a, '\n');
        }
    }
    assert(t.items[t.items.len - 1] == '\n');
    return t.items;
}

/// A new one-line record `word field…`, values quoted as needed.
pub fn record(a: Allocator, word: []const u8, fields: []const []const u8) Allocator.Error!Block {
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(a, word);
    for (fields) |f| {
        try line.append(a, ' ');
        try text.pushValue(&line, a, f);
    }
    const lines = try a.dupe([]const u8, &.{line.items});
    const b: Block = .{ .word = word, .fields = try a.dupe([]const u8, fields), .lines = lines };
    assert(b.lines.len == 1);
    return b;
}

/// The manifest after `pdk.use F V`, canonical: drops what the PDK commands own, then appends the
/// install's libraries (from `import`, the install's `lib/schemify.project`),
/// `lib tech map <dir>/tech.map`, `set PDK_ROOT <root>`, `set PDK <variant>` (ciel),
/// `set PDK_MODELS` and the import's other `set`s.
pub fn useManifest(
    a: Allocator,
    manifest: []const u8,
    import: []const u8,
    r: *const Recipe,
    dir: []const u8,
    root: []const u8,
) Allocator.Error!Res([]const u8) {
    assert(root.len > 0);
    const m = switch (try manifestBlocks(a, manifest)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    const where = try std.fmt.allocPrint(a, "{s}/lib/schemify.project", .{dir});
    if (!std.unicode.utf8ValidateSlice(import))
        return .{ .err = try std.fmt.allocPrint(a, "{s}: not UTF-8", .{where}) };
    const imp = switch (try blocks(a, import, "project")) {
        .ok => |b| b.blocks,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ where, e }) },
    };
    var out = try kept(a, m.blocks, null);
    const before = out.items.len;
    for (imp) |*b| if (std.mem.eql(u8, b.word, "lib") and std.mem.eql(u8, b.field(1), "path")) {
        const p = try std.fmt.allocPrint(a, "{s}/lib/{s}", .{ dir, b.field(2) });
        try out.append(a, try record(a, "lib", &.{ b.field(0), "path", p }));
    };
    const map = try std.fmt.allocPrint(a, "{s}/tech.map", .{dir});
    try out.append(a, try record(a, "lib", &.{ "tech", "map", map }));
    try out.append(a, try record(a, "set", &.{ "PDK_ROOT", root }));
    const models = switch (r.source) {
        .ciel => |c| blk: {
            try out.append(a, try record(a, "set", &.{ "PDK", c.variant }));
            break :blk try std.fmt.allocPrint(
                a,
                "${{PDK_ROOT}}/{s}/{s}",
                .{ c.variant, r.models.sections.file },
            );
        },
        else => try std.fmt.allocPrint(a, "{s}/" ++ CORNERS_LIB, .{dir}),
    };
    try out.append(a, try record(a, "set", &.{ "PDK_MODELS", models }));
    for (imp) |*b| if (std.mem.eql(u8, b.word, "set") and !ownedName(b.field(0))) {
        try out.append(a, try record(a, "set", &.{ b.field(0), b.field(1) }));
    };
    assert(out.items.len > before);
    return .{ .ok = try writeBlocks(a, m.header, out.items) };
}

/// The manifest after a remote refresh of `family`: as with `pdk.use`, minus a user's
/// `lib tech` outside `.schemify/`, plus `lib <family> path <cache>` and
/// `set PDK_MODELS <models>` (the corner library's path on the host).
pub fn remoteManifest(
    a: Allocator,
    manifest: []const u8,
    family: []const u8,
    models: []const u8,
) Allocator.Error!Res([]const u8) {
    const m = switch (try manifestBlocks(a, manifest)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    var out = try kept(a, m.blocks, .users_map);
    const n = out.items.len;
    try out.append(a, try record(a, "lib", &.{ family, "path", try remote.cacheDir(a, family) }));
    try out.append(a, try record(a, "set", &.{ "PDK_MODELS", models }));
    assert(out.items.len == n + 2);
    return .{ .ok = try writeBlocks(a, m.header, out.items) };
}

/// The manifest after `pdk.remote.forget <family>`: without its `lib` row and, when that
/// row was there, without `set PDK_MODELS`; null when the manifest has no such row.
pub fn forgetManifest(
    a: Allocator,
    manifest: []const u8,
    family: []const u8,
) Allocator.Error!Res(?[]const u8) {
    const m = switch (try manifestBlocks(a, manifest)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    const dir = try remote.cacheDir(a, family);
    var found = false;
    var out: std.ArrayList(Block) = .empty;
    for (m.blocks) |*b| {
        const ours = std.mem.eql(u8, b.word, "lib") and std.mem.eql(u8, b.field(2), dir);
        found = found or ours;
        const models = std.mem.eql(u8, b.word, "set") and std.mem.eql(u8, b.field(0), "PDK_MODELS");
        if (!ours and !models) try out.append(a, b.*);
    }
    if (!found) return .{ .ok = null };
    assert(out.items.len < m.blocks.len);
    return .{ .ok = try writeBlocks(a, m.header, out.items) };
}

/// The records not owned by the PDK commands (and, with `.users_map`, a user's own
/// `lib tech` outside `.schemify/`).
fn kept(
    a: Allocator,
    old: []const Block,
    keep: ?enum { users_map },
) Allocator.Error!std.ArrayList(Block) {
    var out: std.ArrayList(Block) = .empty;
    for (old) |*b| {
        const users_map = keep != null and std.mem.eql(u8, b.word, "lib") and
            std.mem.eql(u8, b.field(0), "tech") and !std.mem.startsWith(
            u8,
            b.field(2),
            ".schemify/",
        );
        if (!pdkOwned(b) or users_map) try out.append(a, b.*);
    }
    assert(out.items.len <= old.len);
    return out;
}

fn manifestBlocks(a: Allocator, manifest: []const u8) Allocator.Error!Res(Blocks) {
    if (!std.unicode.utf8ValidateSlice(manifest)) return .{ .err = "schemify.project: not UTF-8" };
    return switch (try blocks(a, manifest, "project")) {
        .ok => |b| .{ .ok = b },
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "schemify.project: {s}", .{e}) },
    };
}

fn ownedName(n: []const u8) bool {
    return std.mem.eql(u8, n, "PDK_ROOT") or std.mem.eql(u8, n, "PDK") or
        std.mem.eql(u8, n, "PDK_MODELS");
}

/// The records the PDK commands own: every `lib` in the store or the remote cache,
/// `lib tech`, `set PDK_ROOT|PDK|PDK_MODELS`, and every `set` naming `PDK_ROOT` or the
/// store.
fn pdkOwned(b: *const Block) bool {
    if (std.mem.eql(u8, b.word, "lib")) {
        return std.mem.eql(u8, b.field(0), "tech") or
            std.mem.startsWith(u8, b.field(2), ".schemify/pdks/") or
            std.mem.startsWith(u8, b.field(2), remote.CACHE);
    }
    if (std.mem.eql(u8, b.word, "set")) {
        return ownedName(b.field(0)) or
            std.mem.indexOf(u8, b.field(1), "PDK_ROOT") != null or
            std.mem.indexOf(u8, b.field(1), ".schemify/pdks/") != null;
    }
    return false;
}
