//! The colours a style names: a token `X`, its value in a light window `X.light`, and what a
//! package's look for the whole window says of the app's tokens without naming them. Pure tables in
//! and out, for the composer (`compose.zig`); allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const strings_mod = @import("strings.zig");
const kinds = @import("kinds.zig");
const Edit = @import("tables.zig").Edit;

const Sym = strings_mod.Sym;
const Strings = strings_mod.Strings;
const StyleProp = kinds.StyleProp;

/// Token name to its value's spelling.
pub const Tokens = std.AutoHashMapUnmanaged(Sym, Sym);
/// Token name to a colour, RGBA8.
pub const Implied = std.AutoHashMapUnmanaged(Sym, u32);
/// What ends the name of a light window's value, and of a selector's light variant.
pub const LIGHT = ".light";

/// The token a definition of `name` sets: `X` for the light value `X.light` in a light window, null
/// in a dark one, and for one nothing refers to.
pub fn nameOf(strings: *const Strings, name: Sym, light: bool) ?Sym {
    const text = strings.get(name);
    if (!std.mem.endsWith(u8, text, LIGHT)) return name;
    return if (light) strings.find(text[0 .. text.len - LIGHT.len]) else null;
}

/// Tokens followed from one to the next at most: a circle of them is no colour.
const ALIASES = 4;

/// The spelling of token `name`'s value. A token may stand for another (`color surface @chrome`).
/// Null: nothing defines it, or it stands for one nothing does.
pub fn valueOf(strings: *const Strings, tokens: *const Tokens, name: Sym) ?[]const u8 {
    var at = name;
    for (0..ALIASES) |_| {
        const value = strings.get(tokens.get(at) orelse return null);
        if (value.len < 2 or value[0] != '@') return value;
        at = strings.find(value[1..]) orelse return null;
    }
    return null;
}

/// One contribution's edits, and whether the app made them.
pub const Source = struct { edits: []const Edit, app: bool };

/// A package that restyles `*` (`any`) brings a look for the whole window, but may name classes
/// only: where it gives one a colour the app takes from a token, that token has it, for the classes
/// the package does not know. The first class says it; a token a package sets itself (`tokens`
/// against the app's own) keeps that value. The map is `a`'s.
pub fn implied(
    a: Allocator,
    from: []const Source,
    any: ?Sym,
    tokens: *const Tokens,
    app_tokens: *const Tokens,
) Allocator.Error!Implied {
    const star = any orelse return .empty; // nothing restyles it
    const Place = struct { selector: Sym, prop: StyleProp };
    var places: std.AutoHashMapUnmanaged(Place, Sym) = .empty;
    defer places.deinit(a);
    var out: Implied = .empty;
    errdefer out.deinit(a);
    for (from) |x| {
        if (x.app) for (x.edits) |e| if (e == .style_ref) {
            const s = e.style_ref;
            try places.put(a, .{ .selector = s.selector, .prop = s.prop }, s.token);
        };
        if (x.app or !restyles(x.edits, star)) continue;
        for (x.edits) |e| if (e == .style and e.style.prop.isColour()) {
            const s = e.style;
            const token = places.get(.{ .selector = s.selector, .prop = s.prop }) orelse continue;
            const own = app_tokens.get(token) orelse continue;
            if (tokens.get(token) != own) continue;
            const got = try out.getOrPut(a, token);
            if (!got.found_existing) got.value_ptr.* = s.value;
        };
    }
    assert(out.count() <= app_tokens.count());
    return out;
}

fn restyles(edits: []const Edit, selector: Sym) bool {
    for (edits) |e| if (e == .style and e.style.selector == selector) return true;
    return false;
}
