//! Keys, chords, contexts and the composed keymap.
//!
//! A key event or a `key` record becomes one normalized packed `Chord` (`mods << 24 | key`),
//! so the keymap is a sorted `u32` column searched once per key press. `Keymap` holds one
//! row per (chord, context), sorted by chord then context; a row whose command is
//! `UNBOUND` is a contextual unbind. Composition (which layer wins) is the UI composer's;
//! this module only stores and looks up its result. Parse failures are `null`; misuse is an
//! assert. Also the module root of `entity/keymap` (the command rows are `commands.zig`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../text/text.zig");
const unicode = text.unicode;

/// The command table's session rows (plugin and user commands, renames).
pub const commands = @import("commands.zig");

/// Keyboard modifier bits.
pub const Mods = struct {
    pub const CTRL: u8 = 1;
    pub const SHIFT: u8 = 2;
    pub const ALT: u8 = 4;
    pub const SUPER: u8 = 8;
};

/// A key: a Unicode scalar for a printable key, else `NAMED + n` (`NAMED_KEYS[n]`), else a
/// function key at `NAMED + F_KEYS + n`. Fits 24 bits.
pub const Key = struct {
    /// The first named-key code, above the Unicode range.
    pub const NAMED: u32 = 0x11_0000;
    /// Offset of the function keys from `NAMED`, past every named key.
    pub const F_KEYS: u32 = 0x100;
    pub const ESCAPE: u32 = NAMED;
    pub const ENTER: u32 = NAMED + 1;
    pub const TAB: u32 = NAMED + 2;
    pub const BACKSPACE: u32 = NAMED + 3;
    pub const DELETE: u32 = NAMED + 4;
    pub const INSERT: u32 = NAMED + 5;
    pub const HOME: u32 = NAMED + 6;
    pub const END: u32 = NAMED + 7;
    pub const PAGE_UP: u32 = NAMED + 8;
    pub const PAGE_DOWN: u32 = NAMED + 9;
    pub const LEFT: u32 = NAMED + 10;
    pub const RIGHT: u32 = NAMED + 11;
    pub const UP: u32 = NAMED + 12;
    pub const DOWN: u32 = NAMED + 13;
    pub const PRINT: u32 = NAMED + 14;
    /// The middle mouse button on the canvas (bound by `key MouseMiddle <command>`).
    pub const MOUSE_MIDDLE: u32 = NAMED + 15;
    /// The right mouse button on the canvas.
    pub const MOUSE_RIGHT: u32 = NAMED + 16;
    /// The mouse wheel over the canvas.
    pub const WHEEL: u32 = NAMED + 17;

    /// Function key `F<n>`; asserts `n` in 1..=24.
    pub fn f(n: u8) u32 {
        assert(n >= 1);
        assert(n <= 24);
        const key = NAMED + F_KEYS + n;
        assert(key < 1 << 24);
        return key;
    }

    /// Parses a key name: one character, a named key (case-insensitive, aliases `Escape`,
    /// `Return`, `Delete`, `Insert`, `Space`), or `F1`..`F24`. Null for anything else.
    pub fn parse(s: []const u8) ?u32 {
        assert(s.len < 1 << 20);
        assert(NAMED_KEYS.len == 18);
        if (s.len > 0 and s.len <= 4) {
            const cp, const n = unicode.decode(s, 0);
            if (n == s.len) return cp;
        }
        const aliases = [_][2][]const u8{
            .{ "escape", "Esc" }, .{ "return", "Enter" },
            .{ "delete", "Del" }, .{ "insert", "Ins" },
        };
        if (std.ascii.eqlIgnoreCase(s, "space")) return ' ';
        var name = s;
        for (aliases) |a| {
            if (std.ascii.eqlIgnoreCase(s, a[0])) name = a[1];
        }
        for (NAMED_KEYS, 0..) |n, i| {
            if (std.ascii.eqlIgnoreCase(n, name)) return NAMED + @as(u32, @intCast(i));
        }
        if (s.len < 2 or (s[0] != 'F' and s[0] != 'f')) return null;
        const n = std.fmt.parseInt(u8, s[1..], 10) catch return null;
        if (n < 1 or n > 24) return null;
        return f(n);
    }
};

/// Record spellings of the named keys, in code order from `Key.NAMED`. New names append, so
/// a packed chord keeps its value.
const NAMED_KEYS = [_][]const u8{
    "Esc",  "Enter", "Tab",    "BackSpace",   "Del",        "Ins",
    "Home", "End",   "PageUp", "PageDown",    "Left",       "Right",
    "Up",   "Down",  "Print",  "MouseMiddle", "MouseRight", "Wheel",
};

comptime {
    assert(NAMED_KEYS.len < Key.F_KEYS);
    assert(Key.NAMED + Key.F_KEYS + 24 < 1 << 24);
}

/// A key plus modifiers, normalized so the same physical chord always packs the same way:
/// letters are lowercased and keep Shift; other printable characters drop Shift (the
/// character already encodes it: `%` is Shift+5 on a US layout).
pub const Chord = enum(u32) {
    _,

    /// Builds a normalized chord; asserts `key` fits 24 bits.
    pub fn init(modifiers: u8, code: u32) Chord {
        assert(code < 1 << 24);
        var m = modifiers;
        var k = code;
        if (k < Key.NAMED) {
            if (letterLower(k)) |lower| {
                k = lower;
            } else if (k != ' ') {
                m &= ~Mods.SHIFT;
            }
        }
        const chord: Chord = @fromBackingInt(@intCast((@as(u32, m) << 24) | k));
        assert(chord.mods() & ~Mods.SHIFT == modifiers & ~Mods.SHIFT);
        assert((chord.key() >= Key.NAMED) == (code >= Key.NAMED));
        return chord;
    }

    /// The modifier bits.
    pub fn mods(c: Chord) u8 {
        assert(@sizeOf(Chord) == 4);
        assert(@backingInt(c) >> 28 == 0);
        return @intCast(@backingInt(c) >> 24);
    }

    /// The key code.
    pub fn key(c: Chord) u32 {
        assert(@sizeOf(Chord) == 4);
        assert(@backingInt(c) & 0xff_ffff < 1 << 24);
        return @backingInt(c) & 0xff_ffff;
    }

    /// Parses `Ctrl+Shift+S`, `Shift-Ins`, `Alt+-`, `%`: modifiers (`Ctrl`/`Control`,
    /// `Shift`, `Alt`, `Super`/`Cmd`, case-insensitive) each followed by `+` or `-`, then a
    /// key name (`Key.parse`). Null when the key does not parse.
    pub fn parse(s: []const u8) ?Chord {
        assert(s.len < 1 << 20);
        const names = [_]struct { []const u8, u8 }{
            .{ "ctrl", Mods.CTRL }, .{ "control", Mods.CTRL }, .{ "shift", Mods.SHIFT },
            .{ "alt", Mods.ALT },   .{ "super", Mods.SUPER },  .{ "cmd", Mods.SUPER },
        };
        var m: u8 = 0;
        var rest = s;
        // Bounded: each pass consumes one modifier word.
        words: for (0..8) |_| {
            const hit = for (names) |n| {
                const w = n[0];
                if (rest.len > w.len and std.ascii.eqlIgnoreCase(rest[0..w.len], w) and
                    (rest[w.len] == '+' or rest[w.len] == '-')) break n;
            } else break :words;
            m |= hit[1];
            rest = rest[hit[0].len + 1 ..];
        }
        assert(m & ~@as(u8, 0x0f) == 0);
        return init(m, Key.parse(rest) orelse return null);
    }

    /// Writes the record spelling `parse` reads back (`Ctrl+Shift+S`, `F1`, `%`): modifiers
    /// in Ctrl, Shift, Alt, Super order, a letter uppercase.
    pub fn format(c: Chord, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(c.key() < 1 << 24);
        const m = c.mods();
        const words = [_]struct { u8, []const u8 }{
            .{ Mods.CTRL, "Ctrl+" }, .{ Mods.SHIFT, "Shift+" },
            .{ Mods.ALT, "Alt+" },   .{ Mods.SUPER, "Super+" },
        };
        for (words) |p| if (m & p[0] != 0) try w.writeAll(p[1]);
        const k = c.key();
        const f_key = k -% (Key.NAMED + Key.F_KEYS);
        if (f_key >= 1 and f_key <= 24) return w.print("F{d}", .{f_key});
        if (k >= Key.NAMED) return w.writeAll(NAMED_KEYS[k - Key.NAMED]);
        if (k == ' ') return w.writeAll("Space");
        const cp: u21 = std.math.cast(u21, letterUpper(k)) orelse '?';
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return w.writeByte('?');
        try w.writeAll(buf[0..n]);
    }
};

/// The context a key binding applies in: `0` always, `k` = `NAMES[k - 1]`. Ordered from
/// least to most specific: when several active contexts bind one chord, the highest wins.
pub const When = enum(u8) {
    always = 0,
    canvas,
    @"tool.select",
    @"tool.move",
    @"tool.wire",
    @"tool.shape",
    @"tool.place",
    @"tool.vertex",
    @"tool.zoom",
    @"tool.plugin",
    dialog,
    @"text-input",

    /// The number of codes, `always` included.
    pub const COUNT = @typeInfo(When).@"enum".field_names.len;

    /// This context's bit in an active-context mask.
    pub fn bit(w: When) u32 {
        assert(@sizeOf(When) == 1);
        assert(@backingInt(w) < COUNT);
        return @as(u32, 1) << @intCast(@backingInt(w));
    }

    /// Parses a context name (exact, case-sensitive); `always` is no record's word.
    pub fn parse(s: []const u8) ?When {
        assert(s.len < 1 << 20);
        const w = std.meta.stringToEnum(When, s) orelse return null;
        return if (w == .always) null else w;
    }
};

comptime {
    assert(When.COUNT <= 32);
}

/// Where the keyboard is: a text field has it, a dialog is open, or the canvas has it.
pub const Focus = enum(u8) { canvas, dialog, typing };

/// The contexts active for a key press, as a mask of `When.bit`s: only `text-input` while a
/// text field has the keyboard (typing stays typing); `dialog` and the context-free rows
/// while a dialog is open; otherwise the context-free rows, `canvas` and the tool's context.
pub fn activeContexts(focus: Focus, tool: When) u32 {
    const mask = switch (focus) {
        .typing => When.@"text-input".bit(),
        .dialog => When.always.bit() | When.dialog.bit(),
        .canvas => When.always.bit() | When.canvas.bit() | tool.bit(),
    };
    assert(mask != 0);
    assert((focus == .typing) == (mask & When.always.bit() == 0));
    return mask;
}

/// The composed keymap: columns sorted by (chord, context), one row per pair.
pub const Keymap = struct {
    chord: std.ArrayList(Chord) = .empty,
    when: std.ArrayList(When) = .empty,
    /// The command's symbol in the UI string table; `UNBOUND`: a contextual unbind.
    command: std.ArrayList(u32) = .empty,
    /// Bumped on every `set`.
    epoch: u32 = 0,

    /// A row that unbinds its chord in its context.
    pub const UNBOUND = std.math.maxInt(u32);

    /// One binding, as the composer hands it over.
    pub const Row = struct { chord: Chord, when: When, command: u32 };

    /// Frees the columns.
    pub fn deinit(k: *Keymap, gpa: Allocator) void {
        k.chord.deinit(gpa);
        k.when.deinit(gpa);
        k.command.deinit(gpa);
        k.* = undefined;
    }

    /// Replaces the rows; asserts they are sorted by (chord, context) and distinct.
    pub fn set(k: *Keymap, gpa: Allocator, rows: []const Row) Allocator.Error!void {
        try k.chord.resize(gpa, rows.len);
        try k.when.resize(gpa, rows.len);
        try k.command.resize(gpa, rows.len);
        for (rows, 0..) |r, i| {
            if (i > 0) assert(rowKey(rows[i - 1]) < rowKey(r));
            k.chord.items[i] = r.chord;
            k.when.items[i] = r.when;
            k.command.items[i] = r.command;
        }
        k.epoch +%= 1;
        assert(k.chord.items.len == k.command.items.len);
    }

    /// The command bound to `chord` with no context.
    pub fn lookup(k: *const Keymap, chord: Chord) ?u32 {
        assert(k.chord.items.len == k.when.items.len);
        assert(k.chord.items.len == k.command.items.len);
        return k.lookupIn(chord, When.always.bit());
    }

    /// The command bound to `chord` in the most specific context of `active` (a mask of
    /// `When.bit`s). Null when no active context binds it or the winning row unbinds it.
    /// O(log rows + contexts).
    pub fn lookupIn(k: *const Keymap, chord: Chord, active: u32) ?u32 {
        const chords = k.chord.items;
        assert(chords.len == k.when.items.len);
        assert(chords.len == k.command.items.len);
        const start = std.sort.partitionPoint(Chord, chords, chord, struct {
            fn below(c: Chord, x: Chord) bool {
                return @backingInt(x) < @backingInt(c);
            }
        }.below);
        var best: ?usize = null;
        // Rows of one chord are contiguous and ascend by context: the last active one wins.
        for (start..chords.len) |i| {
            if (chords[i] != chord) break;
            if (active & k.when.items[i].bit() != 0) best = i;
        }
        const i = best orelse return null;
        assert(i - start < When.COUNT);
        const command = k.command.items[i];
        return if (command == UNBOUND) null else command;
    }
};

fn rowKey(r: Keymap.Row) u40 {
    assert(@sizeOf(Chord) == 4);
    assert(@backingInt(r.when) < When.COUNT);
    return (@as(u40, @backingInt(r.chord)) << 8) | @backingInt(r.when);
}

/// The lowercase of a letter key, or null for a key that is no letter (its Shift drops).
// ponytail: ASCII and Latin-1 case mapping only (std has no Unicode tables); another
// script's letter keeps Shift but stays as typed. Add the table when such a layout binds keys.
fn letterLower(k: u32) ?u32 {
    assert(k < 1 << 24);
    assert(k < Key.NAMED);
    if (k < 0x80) {
        const c: u8 = @intCast(k);
        return if (std.ascii.isAlphabetic(c)) std.ascii.toLower(c) else null;
    }
    if (k >= 0xc0 and k <= 0xde and k != 0xd7) return k + 0x20;
    const cp = std.math.cast(u21, k) orelse return null;
    if (k == 0xaa or k == 0xb5 or k == 0xba or (k >= 0xdf and k != 0xf7)) return k;
    return if (k > 0xff and unicode.isAlphanumeric(cp)) k else null;
}

fn letterUpper(k: u32) u32 {
    assert(k < 1 << 24);
    assert(k < Key.NAMED);
    if (k < 0x80) return std.ascii.toUpper(@intCast(k));
    if (k >= 0xe0 and k <= 0xfe and k != 0xf7) return k - 0x20;
    return k;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("keymap_test.zig");
}
