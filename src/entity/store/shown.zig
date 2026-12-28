//! The index's display lines: what the overlay shows of an entry beyond installing it, its media
//! pinned by sha256, and each release's `asset` and agent `tool` lines. Every line is optional and
//! read in a fixed order; all are signed with the rest of the index. Strings borrow the text; lists
//! live in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const signed = @import("../signed/signed.zig");
const store = @import("store.zig");
const Lines = signed.Lines;

/// Most words of an `includes` or `variants` line.
pub const WORDS_MAX = 16;
/// Most `token` lines of one entry.
pub const TOKENS_MAX = 16;
/// Most `screenshot` lines of one entry.
pub const SCREENSHOTS_MAX = 6;
/// Most `image` lines (README images) of one entry.
pub const IMAGES_MAX = 16;
/// Most `tool` lines of one release.
pub const TOOLS_MAX = 32;
/// What a theme may say it restyles (`includes`).
pub const INCLUDES = [_][]const u8{ "canvas", "chrome", "waves", "docs" };
/// The variants a theme may ship (`variants`).
pub const VARIANTS = [_][]const u8{ "dark", "light", "high-contrast" };
/// A PDK's `fact` keys, in the order the lines come and the page lists them.
pub const FACT_KEYS = [_][]const u8{
    "node", "grid", "metals", "lmin", "wmin", "supply", "devices", "corners",
};

/// A remote file the index pins: shown only when its bytes hash to `sha256`.
pub const Media = struct { url: []const u8, sha256: [32]u8 };
/// A screenshot and its one-line caption.
pub const Shot = struct { media: Media, caption: []const u8 };
/// A theme colour token, `0xRRGGBB`.
pub const Token = struct { name: []const u8, rgb: u32 };
/// A PDK fact: a `FACT_KEYS` key and its one-line value with units.
pub const Fact = struct { key: []const u8, value: []const u8 };
/// A release's `asset <bytes> <YYYY-MM-DD>` line: download size (> 0) and build day.
pub const Asset = struct { bytes: u32, day: i32 };
/// A release's `tool <command> <description>` line.
pub const Tool = struct { name: []const u8, description: []const u8 };

/// An entry's display lines; all empty or zero when the index gives none.
pub const Shown = struct {
    verified: bool = false,
    /// 0 to 10^9.
    installs: u32 = 0,
    icon: ?Media = null,
    banner: ?Media = null,
    screenshots: []const Shot = &.{},
    changelog: ?[]const u8 = null,
    images: []const Media = &.{},
    includes: []const []const u8 = &.{},
    variants: []const []const u8 = &.{},
    tokens: []const Token = &.{},
    /// `FACT_KEYS` order, each key once.
    facts: []const Fact = &.{},
};

const Fail = error{ Malformed, OutOfMemory };

/// Reads the optional display lines at the cursor, in order. A refusal sets `l.bad`.
pub fn parseShown(a: Allocator, l: *Lines) Fail!Shown {
    var s: Shown = .{};
    if (l.peek("verified")) {
        if ((try l.field("verified")).len != 0) return bad(l, "verified (no value)");
        s.verified = true;
    }
    if (l.peek("installs")) {
        const v = try l.field("installs");
        const n = if (digits(v) and (std.mem.eql(u8, v, "0") or v[0] != '0'))
            std.fmt.parseInt(u32, v, 10) catch null
        else
            null;
        if (n == null or n.? > 1_000_000_000) return bad(l, "installs <0..10^9>");
        s.installs = n.?;
    }
    if (l.peek("icon")) {
        s.icon = media(try l.field("icon")) orelse return bad(l, "icon <url> <sha256>");
    }
    if (l.peek("banner")) {
        s.banner = media(try l.field("banner")) orelse return bad(l, "banner <url> <sha256>");
    }
    s.screenshots = try screenshots(a, l);
    if (l.peek("changelog")) {
        const v = try l.field("changelog");
        if (!store.url(v)) return bad(l, "changelog <url>");
        s.changelog = v;
    }
    var images: std.ArrayList(Media) = .empty;
    while (l.peek("image")) {
        const v = try l.field("image");
        if (images.items.len == IMAGES_MAX) return bad(l, "at most 16 images");
        try images.append(a, media(v) orelse return bad(l, "image <url> <sha256>"));
    }
    s.images = images.items;
    if (l.peek("includes")) {
        const v = try l.field("includes");
        s.includes = try words(a, v, &INCLUDES) orelse
            return bad(l, "includes canvas|chrome|waves|docs …");
    }
    if (l.peek("variants")) {
        const v = try l.field("variants");
        s.variants = try words(a, v, &VARIANTS) orelse
            return bad(l, "variants dark|light|high-contrast …");
    }
    s.tokens = try tokens(a, l);
    s.facts = try facts(a, l);
    assert(s.screenshots.len <= SCREENSHOTS_MAX);
    assert(s.facts.len <= FACT_KEYS.len);
    return s;
}

fn screenshots(a: Allocator, l: *Lines) Fail![]const Shot {
    var out: std.ArrayList(Shot) = .empty;
    while (l.peek("screenshot")) {
        const v = try l.field("screenshot");
        var parsed: ?Shot = null;
        if (std.mem.indexOfScalar(u8, v, ' ')) |i| {
            if (std.mem.indexOfScalarPos(u8, v, i + 1, ' ')) |j| {
                const caption = v[j + 1 ..];
                if (caption.len <= store.LINE_MAX) {
                    if (media(v[0..j])) |m| parsed = .{ .media = m, .caption = caption };
                }
            }
        }
        if (out.items.len == SCREENSHOTS_MAX) return bad(l, "at most 6 screenshots");
        try out.append(a, parsed orelse return bad(l, "screenshot <url> <sha256> <caption>"));
    }
    assert(out.items.len <= SCREENSHOTS_MAX);
    for (out.items) |x| assert(x.caption.len <= store.LINE_MAX);
    return out.items;
}

fn tokens(a: Allocator, l: *Lines) Fail![]const Token {
    var out: std.ArrayList(Token) = .empty;
    while (l.peek("token")) {
        const v = try l.field("token");
        var t: ?Token = null;
        if (std.mem.indexOfScalar(u8, v, ' ')) |i| {
            const n = v[0..i];
            const hex = v[i + 1 ..];
            const fresh = for (out.items) |x| {
                if (std.mem.eql(u8, x.name, n)) break false;
            } else true;
            const lower_hex = for (hex) |c| {
                if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) break false;
            } else true;
            if (hex.len == 6 and lower_hex and nameWord(n) and fresh) {
                var rgb: u32 = 0;
                for (hex) |c| rgb = rgb * 16 + (if (c <= '9') c - '0' else c - 'a' + 10);
                t = .{ .name = n, .rgb = rgb };
            }
        }
        if (out.items.len == TOKENS_MAX) return bad(l, "at most 16 tokens");
        try out.append(a, t orelse return bad(l, "token <name> <rrggbb>, each once"));
    }
    assert(out.items.len <= TOKENS_MAX);
    for (out.items) |x| assert(x.rgb <= 0xffffff);
    return out.items;
}

fn facts(a: Allocator, l: *Lines) Fail![]const Fact {
    var out: std.ArrayList(Fact) = .empty;
    while (l.peek("fact")) {
        const v = try l.field("fact");
        const i = std.mem.indexOfScalar(u8, v, ' ');
        const key = if (i) |k| v[0..k] else v;
        const value = if (i) |k| v[k + 1 ..] else "";
        const after = out.items.len == 0 or
            rankLess(rank(out.items[out.items.len - 1].key), rank(key));
        if (factRefusal(key, value) != null or !after) {
            return bad(l, "fact <key> <value>, keys in order, each once");
        }
        try out.append(a, .{ .key = key, .value = value });
    }
    assert(out.items.len <= FACT_KEYS.len);
    for (out.items) |f| assert(factRefusal(f.key, f.value) == null);
    return out.items;
}

/// Rust's `Option<usize>` order: None below every Some.
fn rankLess(x: ?usize, y: ?usize) bool {
    const p = x orelse return y != null;
    const q = y orelse return false;
    assert(p < FACT_KEYS.len);
    assert(q < FACT_KEYS.len);
    return p < q;
}

fn rank(k: []const u8) ?usize {
    for (FACT_KEYS, 0..) |x, i| if (std.mem.eql(u8, x, k)) return i;
    return null;
}

/// Why `key value` cannot be a `fact` line, or null: the key is one of `FACT_KEYS`; the
/// value is 1 to 512 bytes of printable ASCII and holds a digit (a number with its unit),
/// except `devices` and `corners`, which are lists of words.
pub fn factRefusal(key: []const u8, value: []const u8) ?[]const u8 {
    assert(value.len < 1 << 32);
    if (rank(key) == null) {
        return "not a fact key (node grid metals lmin wmin supply devices corners)";
    }
    const printable = for (value) |b| {
        if (b < ' ' or b > '~') break false;
    } else true;
    if (value.len < 1 or value.len > store.LINE_MAX or !printable) {
        return "a value of 1 to 512 printable ASCII bytes";
    }
    const listed = std.mem.eql(u8, key, "devices") or std.mem.eql(u8, key, "corners");
    if (!listed and std.mem.indexOfAny(u8, value, "0123456789") == null) {
        return "a value with its number and unit";
    }
    assert(key.len > 0);
    return null;
}

/// Appends the display lines of `s` as `parseShown` reads them.
/// Counts are not asserted: an authored entry (`plugin` in module `store_ops`) is written
/// before the parser checks it.
pub fn writeShown(w: *std.Io.Writer, s: *const Shown) std.Io.Writer.Error!void {
    assert(s.installs <= 1_000_000_000);
    assert(s.facts.len <= FACT_KEYS.len);
    if (s.verified) try w.writeAll("verified\n");
    if (s.installs > 0) try w.print("installs {d}\n", .{s.installs});
    if (s.icon) |m| try line(w, "icon", m);
    if (s.banner) |m| try line(w, "banner", m);
    for (s.screenshots) |x| {
        try w.print("screenshot {s} {s} {s}\n", .{
            x.media.url, &std.fmt.bytesToHex(x.media.sha256, .lower), x.caption,
        });
    }
    if (s.changelog) |u| try w.print("changelog {s}\n", .{u});
    for (s.images) |m| try line(w, "image", m);
    if (s.includes.len > 0) try list(w, "includes", s.includes);
    if (s.variants.len > 0) try list(w, "variants", s.variants);
    for (s.tokens) |t| try w.print("token {s} {x:0>6}\n", .{ t.name, t.rgb });
    for (s.facts) |f| try w.print("fact {s} {s}\n", .{ f.key, f.value });
}

fn line(w: *std.Io.Writer, name: []const u8, m: Media) std.Io.Writer.Error!void {
    try w.print("{s} {s} {s}\n", .{ name, m.url, &std.fmt.bytesToHex(m.sha256, .lower) });
}

fn list(w: *std.Io.Writer, name: []const u8, ws: []const []const u8) std.Io.Writer.Error!void {
    assert(ws.len > 0);
    assert(name.len > 0);
    try w.writeAll(name);
    for (ws) |x| try w.print(" {s}", .{x});
    try w.writeByte('\n');
}

/// Reads a release's `asset` line, if it is next.
pub fn parseAsset(l: *Lines) error{Malformed}!?Asset {
    if (!l.peek("asset")) return null;
    const v = try l.field("asset");
    const i = std.mem.indexOfScalar(u8, v, ' ') orelse return bad(l, ASSET);
    const n = v[0..i];
    if (!digits(n) or n[0] == '0') return bad(l, ASSET);
    const bytes = std.fmt.parseInt(u32, n, 10) catch return bad(l, ASSET);
    const day = signed.day(v[i + 1 ..]) orelse return bad(l, ASSET);
    assert(bytes > 0);
    assert(day >= 0);
    assert(day <= signed.day_max);
    return .{ .bytes = bytes, .day = day };
}

const ASSET = "asset <bytes> <YYYY-MM-DD>";

/// Appends release asset `x`'s line, if any.
pub fn writeAsset(w: *std.Io.Writer, x: ?Asset) std.Io.Writer.Error!void {
    const s = x orelse return;
    assert(s.bytes > 0);
    try w.print("asset {d} {s}\n", .{ s.bytes, &signed.ymd(s.day) });
}

/// Reads a release's `tool` lines (after its grants).
pub fn parseTools(a: Allocator, l: *Lines) Fail![]const Tool {
    var out: std.ArrayList(Tool) = .empty;
    while (l.peek("tool")) {
        const v = try l.field("tool");
        const what = "tool <command> <description>, each once, at most 32";
        const i = std.mem.indexOfScalar(u8, v, ' ') orelse return bad(l, what);
        const n = v[0..i];
        const d = v[i + 1 ..];
        const fresh = for (out.items) |t| {
            if (std.mem.eql(u8, t.name, n)) break false;
        } else true;
        const ok = nameWord(n) and d.len >= 1 and d.len <= store.LINE_MAX and fresh;
        if (!ok or out.items.len >= TOOLS_MAX) return bad(l, what);
        try out.append(a, .{ .name = n, .description = d });
    }
    assert(out.items.len <= TOOLS_MAX);
    for (out.items) |x| assert(nameWord(x.name));
    return out.items;
}

/// Appends a release's `tool` lines.
pub fn writeTools(w: *std.Io.Writer, ts: []const Tool) std.Io.Writer.Error!void {
    for (ts) |t| try w.print("tool {s} {s}\n", .{ t.name, t.description });
}

/// 1 to 64 of `[a-z0-9._-]`, not starting with `.`.
pub fn nameWord(w: []const u8) bool {
    if (w.len < 1 or w.len > 64 or w[0] == '.') return false;
    assert(w.len <= 64);
    for (w) |b| {
        if (!(std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '.' or b == '_' or b == '-'))
            return false;
    }
    assert(std.mem.indexOfScalar(u8, w, ' ') == null);
    return true;
}

fn bad(l: *Lines, what: []const u8) error{Malformed} {
    @branchHint(.cold);
    assert(l.line > 0);
    assert(what.len > 0);
    l.bad = .{ .line = l.line, .what = what };
    return error.Malformed;
}

fn digits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// `<url> <sha256>`.
fn media(v: []const u8) ?Media {
    const i = std.mem.indexOfScalar(u8, v, ' ') orelse return null;
    if (!store.url(v[0..i])) return null;
    const h = signed.unhex(32, v[i + 1 ..]) orelse return null;
    assert(i > "file://".len);
    assert(v.len == i + 65);
    return .{ .url = v[0..i], .sha256 = h };
}

/// 1 to `WORDS_MAX` distinct space-separated words, each one of `allowed`.
fn words(a: Allocator, v: []const u8, allowed: []const []const u8) Fail!?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, v, ' ');
    while (it.next()) |x| {
        if (out.items.len == WORDS_MAX) return null;
        for (out.items) |y| if (std.mem.eql(u8, x, y)) return null;
        for (allowed) |y| {
            if (std.mem.eql(u8, x, y)) break;
        } else return null;
        try out.append(a, x);
    }
    assert(out.items.len >= 1);
    assert(out.items.len <= WORDS_MAX);
    return out.items;
}
