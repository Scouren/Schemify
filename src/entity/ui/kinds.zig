//! The closed vocabularies of the UI tables: widget `Kind`s, node `Prop`s, `StyleProp`s and the
//! pane `Dock` side, each a `u8` enum whose tag name is its record spelling, so `@tagName` prints
//! it and `parse` reads it back (exact, case-sensitive). Also `StyleProp.parseValue`, the one place
//! a style value is checked, and `parseInt`, Rust's `str::parse` for integers (no `_`, no `-` on
//! unsigned).

const std = @import("std");
const assert = std.debug.assert;

/// Longest length a style value holds, in px.
pub const LENGTH_MAX: u32 = 1 << 14;
/// Most bytes of text a field edits (`view/gui/field.zig`). A longer value is read only: what a
/// field cannot hold it never gives back.
pub const FIELD_MAX: u32 = 1 << 15;

/// The `face` spellings, by value.
const FACES = [_][]const u8{ "regular", "bold", "italic", "mono" };

/// Widget kind: the closed set of node types. A new widget is a new tag plus its layout,
/// paint and accessibility arms.
pub const Kind = enum(u8) {
    window,
    menubar,
    menu,
    item,
    separator,
    toolbar,
    button,
    tabs,
    tab,
    panel,
    split,
    label,
    text_input,
    checkbox,
    dropdown,
    list,
    tree,
    scroll,
    canvas,
    graph,
    math,
    prose,
    text_area,
    dialog,
    status,

    /// Number of kinds; sizes per-kind arrays.
    pub const COUNT = @typeInfo(Kind).@"enum".field_names.len;

    /// Parses the record spelling; null for any other word.
    pub fn parse(s: []const u8) ?Kind {
        assert(s.len < 1 << 30);
        return word(Kind, s);
    }
};

/// Node property with a string value (`set <id> <prop> <value>`). `parent` and `order` are
/// structural and have their own edits.
pub const Prop = enum(u8) {
    label,
    command,
    accel,
    style,
    checked,
    value,
    tooltip,
    disabled,
    input,
    icon,

    /// Number of props; sizes per-prop arrays.
    pub const COUNT = @typeInfo(Prop).@"enum".field_names.len;

    /// Parses the record spelling; null for any other word.
    pub fn parse(s: []const u8) ?Prop {
        assert(s.len < 1 << 30);
        return word(Prop, s);
    }

    /// True for the free-text props a live parse interns into the live region.
    pub fn isText(p: Prop) bool {
        assert(@backingInt(p) < COUNT);
        const text = p == .label or p == .value or p == .tooltip or p == .accel;
        assert(!text or p != .command);
        return text;
    }
};

/// Style property. Colours are `rrggbb[aa]` hex (optionally `#…`), lengths logical px,
/// `dir` is `row|column`, `face` `regular|bold|italic|mono`, `align` `start|center`.
/// Declaration order matters: every prop up to `border-color` is a colour.
pub const StyleProp = enum(u8) {
    bg,
    fg,
    @"hover-bg",
    @"hover-fg",
    @"active-bg",
    @"active-fg",
    @"accel-fg",
    @"border-color",
    border,
    radius,
    font,
    pad,
    @"pad-y",
    gap,
    width,
    @"min-width",
    height,
    grow,
    dir,
    stretch,
    face,
    mark,
    underline,
    @"align",
    /// Most of its parent's width a container takes, percent (0: no cap).
    @"max-share",
    /// 1: a container is seen only while the pointer or the keyboard is in its parent; its room
    /// stays.
    reveal,
    /// A `dir row` container in a parent narrower than this lays its children in a column (0:
    /// never).
    stack,
    /// 1: a `dir row` container whose children have no room beside each other lays them in lines.
    wrap,

    /// Number of style props; one bit each in a `u32` set mask.
    pub const COUNT = @typeInfo(StyleProp).@"enum".field_names.len;

    /// Whether its value is a colour.
    pub fn isColour(p: StyleProp) bool {
        return @backingInt(p) <= @backingInt(StyleProp.@"border-color");
    }

    /// Whether its value is a length, px, which grows with the interface.
    pub fn isLength(p: StyleProp) bool {
        return switch (p) {
            .border, .radius, .font, .pad, .@"pad-y", .gap => true,
            .width, .@"min-width", .height, .mark, .underline => true,
            else => false,
        };
    }

    /// Parses the record spelling; null for any other word.
    pub fn parse(s: []const u8) ?StyleProp {
        assert(s.len < 1 << 30);
        return word(StyleProp, s);
    }

    /// Parses a style value for this prop: a colour as RGBA8 (red in the top byte, six
    /// digits get alpha `ff`), a `face`/`align` index, `dir` 1 = row, else a length
    /// ≤ `LENGTH_MAX` (`max-share` ≤ 100, `reveal` and `wrap` ≤ 1). Null when malformed.
    pub fn parseValue(p: StyleProp, s: []const u8) ?u32 {
        assert(@backingInt(p) < COUNT);
        assert(s.len < 1 << 30);
        if (p.isColour()) return colour(s);
        switch (p) {
            .face => return index(&FACES, s),
            .@"align" => return index(&.{ "start", "center" }, s),
            .dir => return index(&.{ "column", "row" }, s),
            else => {},
        }
        const max: u32 = switch (p) {
            .@"max-share" => 100,
            .reveal, .wrap => 1,
            else => LENGTH_MAX,
        };
        const length = parseInt(u32, s) orelse return null;
        return if (length <= max) length else null;
    }
};

/// Window side a pane docks to (`pane <id> <title> dock <side> size <n>`).
pub const Dock = enum(u8) {
    left,
    right,
    bottom,

    /// Parses the record spelling; null for any other word.
    pub fn parse(s: []const u8) ?Dock {
        assert(s.len < 1 << 30);
        return word(Dock, s);
    }
};

comptime {
    assert(StyleProp.COUNT <= 32); // `UiStyles.set` holds one bit per prop
    assert(@backingInt(StyleProp.dir) > @backingInt(StyleProp.@"border-color"));
    assert(@backingInt(StyleProp.border) > @backingInt(StyleProp.@"border-color"));
    assert(StyleProp.COUNT == 28);
    assert(Kind.COUNT == 25);
    assert(Prop.COUNT == 10);
}

/// Rust's `str::parse::<T>()` for an integer: an optional `+` (or `-` for a signed `T`),
/// then one or more ASCII digits, in range. Null otherwise.
pub fn parseInt(comptime T: type, s: []const u8) ?T {
    assert(@typeInfo(T).int.bits <= 32);
    assert(s.len < 1 << 30);
    const signed = @typeInfo(T).int.signedness == .signed;
    var rest = s;
    var negative = false;
    if (rest.len > 0 and rest[0] == '+') {
        rest = rest[1..];
    } else if (signed and rest.len > 0 and rest[0] == '-') {
        rest = rest[1..];
        negative = true;
    }
    if (rest.len == 0) return null;
    var v: i64 = 0;
    for (rest) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
        if (v > 1 << 40) return null; // past every 32-bit range: leading zeros stay small
    }
    assert(!negative or signed);
    if (negative) v = -v;
    return std.math.cast(T, v);
}

fn word(comptime E: type, s: []const u8) ?E {
    assert(@typeInfo(E).@"enum".field_names.len <= 32);
    const e = std.meta.stringToEnum(E, s) orelse return null;
    assert(std.mem.eql(u8, @tagName(e), s));
    return e;
}

fn index(comptime names: []const []const u8, s: []const u8) ?u32 {
    assert(names.len > 0);
    assert(names.len < 8);
    for (names, 0..) |n, i| {
        if (std.mem.eql(u8, n, s)) return @intCast(i);
    }
    return null;
}

/// `rrggbb` → `rrggbbff`, `rrggbbaa` as is; one `#` prefix allowed (a bare value may not
/// start with `#`, so `"#rrggbb"` arrives quoted).
fn colour(s: []const u8) ?u32 {
    const hex = if (s.len > 0 and s[0] == '#') s[1..] else s;
    assert(hex.len + 1 >= s.len);
    if (hex.len != 6 and hex.len != 8) return null;
    var v: u32 = 0;
    for (hex) |c| v = (v << 4) | (std.fmt.charToDigit(c, 16) catch return null);
    assert(hex.len == 8 or v <= 0xff_ffff);
    const rgba = if (hex.len == 6) (v << 8) | 0xff else v;
    assert(hex.len == 8 or rgba & 0xff == 0xff); // six digits are opaque
    return rgba;
}
