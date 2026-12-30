//! The option schema: one `OPTIONS` row per `schemify.opt.<key>`, the single source of `Options`
//! (field `i` is row `i`), its defaults, the Lua reads and writes, the persisted view state and the
//! option table of the SDK's `config.md` (`markdown`; `tests/fixtures/config/options.md` is its
//! text).
//!
//! Invariants: `Options` has exactly one field per row, in row order (comptime-checked); every
//! field holds a value its row's kind accepts (`Options.assertInDomain`). A `.name` value borrows
//! its bytes: `set` stores the slice, so the caller keeps it alive (the config arena). Failure: a
//! text outside a kind's domain is `null`, never an error.
//!
//! Rust's `cfg!(feature = "dev-cli")` is the `Build` value the caller passes (`urlValue`,
//! `valueOf`, `Options.defaults`); the default-initialised `Options` is a release's.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");

const table = @import("table.zig");
const SimKind = table.SimKind;
const USER_LAYERS = table.USER_LAYERS;

/// Paper sizes of `export_page`, in the editor's `export::PAPER` order.
pub const PAPERS: []const []const u8 = &.{ "a4", "a3", "a5", "letter", "legal", "tabloid" };
/// Longest `theme` id, bytes.
pub const THEME_LEN_MAX = 64;
/// Longest `.url` value, bytes.
pub const URL_MAX = 512;
/// The store index a release reads unless the user or the organisation's policy names another. A
/// dev build defaults to none. The published store index (this repository's GitHub
/// Pages, `store/`).
pub const STORE_INDEX = "https://scouren.github.io/Schemify/store/index";

/// Rust's `dev-cli` feature: a dev build also takes plain-HTTP loopback URLs and defaults
/// `store_index` to "".
pub const Build = enum { release, dev };

/// What values an option takes, in Lua and in the table.
pub const OptKind = union(enum) {
    /// `true` or `false`.
    bool,
    /// A Lua number times `scale`, rounded, is the table's integer in `[min, max]`.
    number: struct { scale: u32, min: i64, max: i64 },
    /// One of `words`; the table keeps its index. `unset`: `nil` is allowed too.
    word: struct { words: []const []const u8, unset: bool = false },
    /// One word of `A–Z a–z 0–9 . _ -`, at most `THEME_LEN_MAX` bytes.
    name,
    /// `{ [layer] = "rrggbb" }`, layers `0`–`21`.
    colors,
    /// Empty, or `https://` / `file://` (a dev build: also `http://127.0.0.1:` /
    /// `http://localhost:`), at most `URL_MAX` bytes (`urlValue`).
    url,
};

/// Layer colours `0xRRGGBB`, null for the theme's.
pub const Colors = [USER_LAYERS]?u32;

/// An option's value in table units.
pub const OptValue = union(enum) {
    bool: bool,
    /// A number in table units, or a word's index.
    int: i64,
    /// No choice (a `.word` kind with `unset`).
    nil,
    /// A name or URL; borrowed bytes.
    name: []const u8,
    colors: Colors,

    /// Rust's `PartialEq`: same tag and same contents (bytes for `.name`).
    pub fn eql(a: OptValue, b: OptValue) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        const same = switch (a) {
            .bool => |x| x == b.bool,
            .int => |x| x == b.int,
            .nil => true,
            .name => |x| std.mem.eql(u8, x, b.name),
            .colors => |x| std.mem.eql(?u32, &x, &b.colors),
        };
        assert(!same or std.meta.activeTag(a) == std.meta.activeTag(b));
        return same;
    }
};

/// One `schemify.opt.<key>` row of `OPTIONS`; `Options.get`/`Options.set` read its field.
pub const OptSpec = struct {
    /// The Lua key.
    key: []const u8,
    kind: OptKind,
    /// The spec's meaning column.
    doc: []const u8,
    /// Only the user's own `init.lua` may set it (never a project file or a kept function).
    user_only: bool,
    /// The settings editor's section: rows of one group show together, groups in the order
    /// they first appear here.
    group: []const u8,
};

/// `simulator` left to detection: the PDK's pin, else the first installed simulator.
pub const SIMULATOR_AUTO = "auto";

/// Options in table units: field `i` is `OPTIONS[i]`, documented by its `doc`. Default-initialised
/// is a release build's defaults.
// tidy: allow-fn(bool-heavy-struct) one field per OPTIONS row, read whole
pub const Options = struct {
    snap: i32 = 10_000,
    grid: i32 = 20_000,
    show_grid: bool = true,
    grid_axes: bool = false,
    light: bool = false,
    theme: []const u8 = "modern",
    theme_mode: u2 = 0,
    ui_zoom: u16 = 100,
    layer_colors: [USER_LAYERS]?u32 = @splat(null),
    dim: u8 = 0,
    line_width_tenths: u8 = 10,
    variable_width: bool = false,
    layer: u5 = 4,
    hidden: u22 = 0,
    fill: bool = true,
    symbol_text: bool = true,
    show_changes: bool = true,
    show_symbols: u2 = 0,
    crosshair: bool = false,
    crosshair_px: u16 = 0,
    snap_cursor: bool = false,
    manhattan: u2 = 0,
    constrain: u2 = 0,
    orthogonal: bool = false,
    stretch: bool = false,
    persistent: bool = false,
    auto_trim: bool = false,
    auto_highlight: bool = false,
    highlight_insts: bool = false,
    only_probes: bool = false,
    incr_color: bool = false,
    highlight_plotted: bool = false,
    toolbar: bool = true,
    fullscreen: bool = false,
    flat: bool = false,
    symbol_width: i32 = 150_000,
    export_color: bool = true,
    export_transparent: bool = false,
    export_page: u3 = 0,
    export_portrait: bool = false,
    png_scale: u16 = 100,
    simulator: []const u8 = SIMULATOR_AUTO,
    store_index: []const u8 = STORE_INDEX,
    check_app_updates: bool = false,
    privacy_mode: bool = false,
    /// `ask`: sandboxed, and the person allows each script.
    agent_python: u2 = 1,

    /// The simulator the user named, null for `auto`.
    pub fn chosenSimulator(o: *const Options) ?[]const u8 {
        assert(o.simulator.len > 0);
        return if (std.mem.eql(u8, o.simulator, SIMULATOR_AUTO)) null else o.simulator;
    }

    /// The defaults of `build` (a dev build reads no store index until told).
    pub fn defaults(build: Build) Options {
        var o: Options = .{};
        if (build == .dev) o.store_index = "";
        assert(o.snap == 10_000);
        assert(build == .release or o.store_index.len == 0);
        return o;
    }

    /// Reads `OPTIONS[row]`'s field in table units (a `.name` borrows the field's bytes).
    pub fn get(o: *const Options, row: usize) OptValue {
        assert(row < OPTIONS.len);
        inline for (field_names, 0..) |name, i| {
            if (i == row) return fieldGet(@field(o, name));
        }
        unreachable;
    }

    /// Writes `OPTIONS[row]`'s field; `v` is in the row's domain (`valueOf`). A `.name`
    /// is stored as the slice given, so it must outlive `o`.
    pub fn set(o: *Options, row: usize, v: OptValue) void {
        assert(row < OPTIONS.len);
        inline for (field_names, 0..) |name, i| {
            if (i == row) {
                fieldPut(&@field(o, name), v);
                assert(o.get(row).eql(v));
                return;
            }
        }
        unreachable;
    }

    /// Rust's `PartialEq`: every row's value equal.
    pub fn eql(a: *const Options, b: *const Options) bool {
        assert(OPTIONS.len == field_names.len);
        for (0..OPTIONS.len) |row| {
            if (!a.get(row).eql(b.get(row))) return false;
        }
        return true;
    }

    /// Asserts each option lies in its row's domain. URLs are checked against a dev build's
    /// grammar, the wider one: a release table holds release URLs only.
    pub fn assertInDomain(o: *const Options) void {
        assert(OPTIONS.len == field_names.len);
        for (OPTIONS, 0..) |spec, row| {
            const v = o.get(row);
            const ok = switch (spec.kind) {
                .bool => v == .bool,
                .colors => v == .colors,
                .number => |n| v == .int and v.int >= n.min and v.int <= n.max,
                .word => |w| switch (v) {
                    .int => |i| i >= 0 and i < w.words.len,
                    .nil => w.unset,
                    else => false,
                },
                .name => v == .name and nameValue(v.name) != null,
                .url => v == .name and urlValue(v.name, .dev) != null,
            };
            assert(ok);
        }
    }
};

const field_names = @typeInfo(Options).@"struct".field_names;

/// Every option, in the spec's table order (= `Options` field order).
pub const OPTIONS = @import("option_rows.zig").OPTIONS;

comptime {
    // One bit per option in `Table.opts_set`.
    assert(OPTIONS.len <= 64);
    assert(OPTIONS.len == field_names.len);
    assert(USER_LAYERS == 22);
}

/// The row of `key` in `OPTIONS`.
pub fn find(key: []const u8) ?usize {
    for (OPTIONS, 0..) |o, i| {
        if (!std.mem.eql(u8, o.key, key)) continue;
        for (OPTIONS[i + 1 ..]) |later| assert(!std.mem.eql(u8, later.key, key));
        return i;
    }
    return null;
}

/// `s` (a number, `true`/`false`, a word, or `nil`; the persisted form of `textOf`) as a value
/// of `kind` in table units; null outside its domain and for `.colors`. A `.name` borrows `s`.
pub fn valueOf(s: []const u8, kind: OptKind, build: Build) ?OptValue {
    const v: ?OptValue = switch (kind) {
        .bool => if (std.mem.eql(u8, s, "true"))
            .{ .bool = true }
        else if (std.mem.eql(u8, s, "false")) .{ .bool = false } else null,
        .number => numberValue(rustParseF64(s) orelse return null, kind),
        .word => |w| blk: {
            if (w.unset and std.mem.eql(u8, s, "nil")) break :blk .nil;
            for (w.words, 0..) |word, i| {
                if (std.mem.eql(u8, word, s)) break :blk .{ .int = @intCast(i) };
            }
            break :blk null;
        },
        .name => nameValue(s),
        .url => urlValue(s, build),
        .colors => null,
    };
    assert(v == null or kind != .colors);
    return v;
}

/// A Lua number as a `.number` value: scaled, rounded (half away from zero) and in range.
/// Null for any other kind.
pub fn numberValue(n: f64, kind: OptKind) ?OptValue {
    const k = switch (kind) {
        .number => |k| k,
        else => return null,
    };
    assert(k.scale > 0);
    assert(k.min <= k.max);
    const v = @round(n * @as(f64, @floatFromInt(k.scale)));
    const min: f64 = @floatFromInt(k.min);
    const max: f64 = @floatFromInt(k.max);
    if (!std.math.isFinite(n) or !(v >= min and v <= max)) return null;
    return .{ .int = @intFromFloat(v) };
}

/// A name value (borrowing `s`): null unless one word of `A–Z a–z 0–9 . _ -` of 1 to
/// `THEME_LEN_MAX` bytes.
pub fn nameValue(s: []const u8) ?OptValue {
    if (s.len < 1 or s.len > THEME_LEN_MAX) return null;
    for (s) |b| {
        const ok = std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '-';
        if (!ok) return null;
    }
    assert(s.len <= THEME_LEN_MAX);
    return .{ .name = s };
}

/// A URL value (borrowing `s`): empty, or `https://…` / `file://…` (a dev build: also
/// `http://127.0.0.1:…` / `http://localhost:…`) of at most `URL_MAX` bytes with no space,
/// quote, backslash or control character.
pub fn urlValue(s: []const u8, build: Build) ?OptValue {
    if (s.len == 0) return .{ .name = s };
    const all = [_][]const u8{ "https://", "file://", "http://127.0.0.1:", "http://localhost:" };
    const schemes = if (build == .dev) all[0..] else all[0..2];
    var scheme = false;
    for (schemes) |p| scheme = scheme or (s.len > p.len and std.mem.startsWith(u8, s, p));
    if (!scheme or s.len > URL_MAX) return null;
    for (s) |b| {
        if (b < 0x21 or b > 0x7e or b == '"' or b == '\\') return null;
    }
    assert(s.len <= URL_MAX);
    return .{ .name = s };
}

/// Appends `value` of `kind` in Lua units as `valueOf` reads it back (`5`, `0.25`, `light`).
pub fn textOf(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: OptValue,
    kind: OptKind,
) error{OutOfMemory}!void {
    const start = out.items.len;
    var buf: [text.float.display_max]u8 = undefined;
    const s: []const u8 = switch (value) {
        .bool => |b| if (b) "true" else "false",
        .int => |i| switch (kind) {
            .number => |n| text.float.formatDisplay(&buf, ratio(i, n.scale)),
            .word => |w| w.words[@intCast(i)],
            else => "nil",
        },
        .name => |n| n,
        .colors => "{}",
        .nil => "nil",
    };
    try out.appendSlice(gpa, s);
    assert(out.items.len == start + s.len);
}

/// Appends the spec's option table: key, type, default and meaning per row, with a release's
/// defaults whichever build renders it.
pub fn markdown(gpa: std.mem.Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    const defaults: Options = .{};
    const start = out.items.len;
    try out.appendSlice(gpa, "| Key | Type | Default | Meaning |\n|---|---|---|---|\n");
    for (OPTIONS, 0..) |o, row| {
        try out.print(gpa, "| `{s}` | ", .{o.key});
        try typeText(gpa, out, o.kind);
        try out.appendSlice(gpa, " | ");
        const v = defaults.get(row);
        const quoted = v == .name or (v == .int and o.kind == .word);
        try out.appendSlice(gpa, if (quoted) "`\"" else "`");
        try textOf(gpa, out, v, o.kind);
        try out.appendSlice(gpa, if (quoted) "\"`" else "`");
        try out.print(gpa, " | {s} |\n", .{o.doc});
    }
    assert(std.mem.count(u8, out.items[start..], "\n") == OPTIONS.len + 2);
}

// ---- private ----

/// The markdown Type column of `kind`.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
fn typeText(gpa: std.mem.Allocator, out: *std.ArrayList(u8), kind: OptKind) !void {
    const start = out.items.len;
    switch (kind) {
        .bool => try out.appendSlice(gpa, "boolean"),
        .number => |n| {
            var a: [text.float.display_max]u8 = undefined;
            var b: [text.float.display_max]u8 = undefined;
            try out.print(gpa, "number in [{s}, {s}]", .{
                text.float.formatDisplay(&a, ratio(n.min, n.scale)),
                text.float.formatDisplay(&b, ratio(n.max, n.scale)),
            });
        },
        .word => |w| {
            for (w.words, 0..) |word, i| {
                if (i > 0) try out.appendSlice(gpa, ", ");
                try out.print(gpa, "`\"{s}\"`", .{word});
            }
            if (w.unset) try out.appendSlice(gpa, " or `nil`");
        },
        .name => try out.appendSlice(gpa, "name"),
        .url => try out.appendSlice(gpa, "URL string"),
        .colors => try out.appendSlice(gpa, "table `{ [layer] = \"rrggbb\" }`"),
    }
    assert(out.items.len > start);
}

/// Rust's `i as f64 / f64::from(scale)`.
fn ratio(i: i64, scale: u32) f64 {
    assert(scale > 0);
    const r = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(scale));
    assert(!std.math.isNan(r));
    return r;
}

/// Rust's `f64::from_str` for the texts a config holds: `std.fmt.parseFloat`, minus the
/// forms Rust refuses (hex floats, `_` separators).
fn rustParseF64(s: []const u8) ?f64 {
    if (std.mem.indexOfAny(u8, s, "_xX") != null) return null;
    const v = std.fmt.parseFloat(f64, s) catch return null;
    assert(s.len > 0);
    return v;
}

/// The table value of field type `T`.
fn fieldGet(v: anytype) OptValue {
    const T = @TypeOf(v);
    if (T == bool) return .{ .bool = v };
    if (T == []const u8) return .{ .name = v };
    if (T == Colors) return .{ .colors = v };
    comptime assert(@typeInfo(T) == .int);
    return .{ .int = v };
}

/// Writes table value `v` into the field at `p`; `v` has the field's tag and range.
fn fieldPut(p: anytype, v: OptValue) void {
    const T = @typeInfo(@TypeOf(p)).pointer.child;
    if (T == bool) {
        p.* = v.bool;
    } else if (T == []const u8) {
        p.* = v.name;
    } else if (T == Colors) {
        p.* = v.colors;
    } else {
        comptime assert(@typeInfo(T) == .int);
        p.* = std.math.cast(T, v.int).?; // in the kind's domain
    }
}
