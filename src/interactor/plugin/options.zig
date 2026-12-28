//! Plugin options: one `option` record -> a `PluginOption` row the settings editor draws a control
//! for. Validated at intake, so a composed record always parses. Numbers follow Rust's `f64`
//! grammar.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const format = @import("../../entity/format/format.zig");
const contributions = @import("contributions.zig");

/// Longest `text` default or `doc`, bytes.
const option_text_max: usize = 4096;
/// Most `words` of an `enum` option.
const option_words_max: usize = 64;
/// Longest option key, bytes.
const option_key_max: usize = 128;

/// The values an option takes and the control drawn for it.
pub const OptionKind = union(enum) {
    bool,
    number: struct { min: f64, max: f64 },
    @"enum": []const []const u8,
    text,
    color,
};

/// One `option <key> <type> <default>` record; slices live in the arena it was parsed into.
const PluginOption = struct {
    key: []const u8,
    kind: OptionKind,
    /// The Options-table spelling (`0`/`1`, a decimal, the word, the text, `rrggbb`).
    default: []const u8,
    /// The `doc` line, empty when absent.
    doc: []const u8,
};

/// Parses one composed `option` record (its whole text). `error.Parse` for any other shape.
pub fn parseOption(
    arena: Allocator,
    text: []const u8,
) (error{Parse} || Allocator.Error)!PluginOption {
    const doc = try contributions.lex(arena, text);
    if (doc.recordCount() != 2) return error.Parse;
    const row = try optionRow(arena, &doc, 1);
    assert(std.mem.indexOfScalar(u8, row.key, '.') != null);
    return row;
}

const Attrs = struct {
    min: ?format.Texts = null,
    max: ?format.Texts = null,
    words: ?format.Texts = null,
    doc: ?format.Texts = null,
};

/// The option of record `r` with attributes `min`, `max` (numbers), `words` (enums,
/// required) and `doc`, each at most once. `error.Parse` for a bad key, type, default,
/// attribute or range. An enum's word list is copied into `arena`.
pub fn optionRow(
    arena: Allocator,
    doc: *const format.Document,
    r: u32,
) (error{Parse} || Allocator.Error)!PluginOption {
    assert(r > 0);
    assert(r < doc.recordCount());
    const key = doc.field(r, 0) orelse return error.Parse;
    const ty = doc.field(r, 1) orelse return error.Parse;
    const default = doc.field(r, 2) orelse return error.Parse;
    if (!optionKey(key) or doc.field(r, 3) != null) return error.Parse;
    var a: Attrs = .{};
    const range = doc.attrs(r);
    var i = range.start;
    while (i < range.end) : (i += 1) {
        const values = doc.attrValues(i);
        const n = values.len();
        const k = doc.attrKey(i);
        const slot = if (std.mem.eql(u8, k, "min") and n == 1)
            &a.min
        else if (std.mem.eql(u8, k, "max") and n == 1)
            &a.max
        else if (std.mem.eql(u8, k, "doc") and n == 1)
            &a.doc
        else if (std.mem.eql(u8, k, "words") and n >= 1 and n <= option_words_max)
            &a.words
        else
            return error.Parse;
        if (slot.* != null) return error.Parse;
        slot.* = values;
    }
    const kind = try kindOf(arena, ty, default, &a);
    if (!fits(kind, default)) return error.Parse;
    if (a.min != null or a.max != null or a.words != null) return error.Parse;
    const doc_text = if (a.doc) |d| d.get(0) else "";
    if (doc_text.len > option_text_max) return error.Parse;
    const spelled = if (std.mem.eql(u8, default, "true"))
        "1"
    else if (std.mem.eql(u8, default, "false"))
        "0"
    else
        default;
    return .{ .key = key, .kind = kind, .default = spelled, .doc = doc_text };
}

/// The kind named `ty`, taking the attributes it uses out of `a`.
fn kindOf(
    arena: Allocator,
    ty: []const u8,
    default: []const u8,
    a: *Attrs,
) (error{Parse} || Allocator.Error)!OptionKind {
    assert(ty.len > 0);
    if (std.mem.eql(u8, ty, "bool")) {
        for ([_][]const u8{ "0", "1", "true", "false" }) |ok| {
            if (std.mem.eql(u8, default, ok)) return .bool;
        }
        return error.Parse;
    }
    if (std.mem.eql(u8, ty, "number")) {
        const lo = try number(a.min, -std.math.floatMax(f64));
        const hi = try number(a.max, std.math.floatMax(f64));
        a.min = null;
        a.max = null;
        return .{ .number = .{ .min = lo, .max = hi } };
    }
    if (std.mem.eql(u8, ty, "enum")) {
        const words = a.words orelse return error.Parse;
        a.words = null;
        return .{ .@"enum" = try contributions.textsAlloc(arena, words) };
    }
    if (std.mem.eql(u8, ty, "text") and default.len <= option_text_max) return .text;
    if (std.mem.eql(u8, ty, "color") and default.len == 6) {
        for (default) |c| if (!std.ascii.isHex(c)) return error.Parse;
        return .color;
    }
    return error.Parse;
}

fn number(v: ?format.Texts, none: f64) error{Parse}!f64 {
    const values = v orelse return none;
    assert(values.len() == 1);
    const n = abi.text.parseRustFloat(values.get(0)) orelse return error.Parse;
    if (!std.math.isFinite(n)) return error.Parse;
    return n;
}

/// A default inside the kind's domain.
fn fits(kind: OptionKind, default: []const u8) bool {
    switch (kind) {
        .number => |n| {
            const d = abi.text.parseRustFloat(default) orelse return false;
            return std.math.isFinite(d) and n.min <= d and d <= n.max;
        },
        .@"enum" => |words| {
            var found = false;
            for (words) |w| {
                if (std.mem.eql(u8, w, default)) found = true;
                if (hasControl(w)) return false;
            }
            assert(words.len > 0);
            return found;
        },
        else => return true,
    }
}

/// Rust `char::is_control` (general category Cc: U+0000-001F, U+007F-009F) anywhere in `w`.
fn hasControl(w: []const u8) bool {
    assert(std.unicode.utf8ValidateSlice(w));
    for (w, 0..) |c, i| {
        if (c < 0x20 or c == 0x7f) return true;
        // U+0080-009F encode as C2 80..C2 9F.
        if (c == 0xc2 and i + 1 < w.len and w[i + 1] <= 0x9f) return true;
    }
    return false;
}

/// A plugin option key: <= 128 bytes, contains `.`, not `core.`, every `.`-segment a
/// non-empty run of `[A-Za-z0-9_-]`.
fn optionKey(key: []const u8) bool {
    if (key.len > option_key_max) return false;
    if (std.mem.indexOfScalar(u8, key, '.') == null) return false;
    if (std.mem.startsWith(u8, key, "core.")) return false;
    var segments = std.mem.splitScalar(u8, key, '.');
    while (segments.next()) |s| {
        if (s.len == 0) return false;
        for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    assert(key.len >= 3);
    return true;
}

const testing = std.testing;

test "option records parse exactly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try parseOption(a, "option g.n number 50\n  min 10\n  max 500\n  doc \"Points\"");
    try testing.expectEqual(@as(f64, 10), n.kind.number.min);
    try testing.expectEqual(@as(f64, 500), n.kind.number.max);
    try testing.expectEqualStrings("50", n.default);
    try testing.expectEqualStrings("Points", n.doc);
    const e = try parseOption(a, "option g.m enum b\n  words a b");
    try testing.expectEqual(@as(usize, 2), e.kind.@"enum".len);
    try testing.expectEqualStrings("b", e.kind.@"enum"[1]);
    try testing.expectEqualStrings("1", (try parseOption(a, "option g.on bool true")).default);
    try testing.expect((try parseOption(a, "option g.c color 3080ff")).kind == .color);
    try testing.expectEqualStrings("", (try parseOption(a, "option g.t text \"\"")).default);
    for ([_][]const u8{
        "option snap number 1",
        "option core.x bool 0",
        "option g.n number 5\n  min 10",
        "option g.n number x",
        "option g.m enum c\n  words a b",
        "option g.m enum a",
        "option g.b bool yes",
        "option g.c color red",
        "option g.t text x\n  min 1",
        "option g.n number 1\n  min 0\n  min 0",
        "option g.n number 1 extra",
        "option g.t text x\n  colour 1",
    }) |bad| try testing.expectError(error.Parse, parseOption(a, bad));
}
