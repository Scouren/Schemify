//! PDKs are used, never read: the text half of the tool layer's kit scrub. A tool's output in, the
//! same text out with every kit root spelling a `<kit>` reference, every model card (`.model`, its
//! `+` lines and the comments and blank lines among them) dropped, and every line whose fingerprint
//! the session learned from a kit file dropped. The file half (roots, `resolveRead`, learning) is
//! `interactor/harness/tools/kits.zig`. Pure; allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../json/json.zig");

/// Fingerprinted lines are at least this long after normalization: shorter ones (`.endl`,
/// `+ a=1`) say nothing, and the model-card filter catches the cards.
const LINE_MIN = 12;

/// Fingerprints of kit lines learned this session.
pub const Lines = std.AutoHashMapUnmanaged(u64, void);

/// `line` without what a design file writes before a line of code (`  | `) and the blanks around
/// it: the line a simulator reads.
pub fn bare(line: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, line, "| \t\r\x0b\x0c");
    return std.mem.trimEnd(u8, t, " \t\r\x0b\x0c");
}

/// The hash of `line` bare and normalized (lowercased, whitespace collapsed); null for a line too
/// short, or a `*` comment.
pub fn fingerprint(line: []const u8) ?u64 {
    var h = std.hash.Wyhash.init(0);
    var n: usize = 0;
    var first: u8 = 0;
    var it = std.mem.tokenizeAny(u8, bare(line), " \t\r\n\x0b\x0c");
    while (it.next()) |w| {
        if (n > 0) {
            h.update(" ");
            n += 1;
        } else first = w[0];
        for (w) |c| h.update(&.{std.ascii.toLower(c)});
        n += w.len;
    }
    if (n < LINE_MIN or first == '*') return null;
    return h.final();
}

/// The file word of an `.include "f"`, `.inc f` or `.lib "f" section` line, else null.
pub fn includeOf(line: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeAny(u8, bare(line), " \t\r");
    const card = words.next() orelse return null;
    const is = std.ascii.eqlIgnoreCase(card, ".include") or std.ascii.eqlIgnoreCase(card, ".inc") or
        std.ascii.eqlIgnoreCase(card, ".lib");
    if (!is) return null;
    const file = std.mem.trim(u8, words.next() orelse return null, "\"'");
    return if (file.len == 0) null else file;
}

/// Whether `line` is of a model card: its first line, or, when the line before was (`card`), a
/// `+` line, a comment or a blank line: a card goes on after those, so they end none. What shows
/// part of a text carries this from the text's start: a part that begins inside a card has only
/// its `+` lines, which by themselves say nothing.
pub fn inCard(line: []const u8, card: bool) bool {
    const t = bare(line);
    if (t.len >= 6 and std.ascii.eqlIgnoreCase(t[0..6], ".model")) return true;
    if (!card) return false;
    return t.len == 0 or std.mem.indexOfScalar(u8, "+*$;#", t[0]) != null or
        std.mem.startsWith(u8, t, "//");
}

/// The end of a text whose start is gone, from its first line that may be shown: its first line
/// may be half of one, and the lines after it may be the rest of a card.
pub fn afterCut(text: []const u8) []const u8 {
    var rest = text;
    var first = true;
    // Bounded by the text: each pass drops a line.
    while (rest.len > 0) : (first = false) {
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        if (!first and !inCard(rest[0..end], true)) return rest;
        rest = rest[@min(end + 1, rest.len)..];
    }
    return rest;
}

/// How many lines that `scrub` drops from `old` the text `new` no longer has (blank ones apart):
/// what writing `new` over `old` would lose of what its writer was not shown.
pub fn lost(
    a: Allocator,
    old: []const u8,
    new: []const u8,
    lines: *const Lines,
) Allocator.Error!u32 {
    var left: std.StringHashMapUnmanaged(u32) = .empty;
    var it = std.mem.splitScalar(u8, new, '\n');
    while (it.next()) |line| {
        const n = try left.getOrPutValue(a, bare(line), 0);
        n.value_ptr.* += 1;
    }
    var gone: u32 = 0;
    var card = false;
    it = std.mem.splitScalar(u8, old, '\n');
    while (it.next()) |line| {
        card = inCard(line, card);
        const known = if (fingerprint(line)) |h| lines.contains(h) else false;
        if (bare(line).len == 0 or !(card or known)) continue;
        const n = left.getPtr(bare(line));
        if (n != null and n.?.* > 0) n.?.* -= 1 else gone += 1;
    }
    assert(gone <= old.len);
    return gone;
}

/// What `scrub` made of a text: what the agent may see, the lines dropped, and how many of those
/// were of a model card (the rest are lines learned from a kit's files).
pub const Scrubbed = struct { text: []const u8, dropped: u32, cards: u32 };

/// `text` as the agent may see it. `spellings` are every way a kit root is written, longest first.
pub fn scrub(
    a: Allocator,
    text: []const u8,
    spellings: []const []const u8,
    lines: *const Lines,
) Allocator.Error!Scrubbed {
    var out: std.ArrayList(u8) = .empty;
    var dropped: u32 = 0;
    var cards: u32 = 0;
    var card = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        const last = it.peek() == null;
        if (last and line.len == 0) break; // a final newline ends the last line
        card = inCard(line, card);
        const known = lines.count() > 0 and if (fingerprint(line)) |h| lines.contains(h) else false;
        if (card or known) {
            dropped += 1;
            cards += @intFromBool(card);
            continue;
        }
        if (!first) try out.append(a, '\n');
        first = false;
        try redact(a, &out, line, spellings);
    }
    if (std.mem.endsWith(u8, text, "\n") and out.items.len > 0) try out.append(a, '\n');
    assert(cards <= dropped);
    return .{ .text = out.items, .dropped = dropped, .cards = cards };
}

fn redact(
    a: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
    spellings: []const []const u8,
) !void {
    const any = for (spellings) |sp| {
        if (sp.len > 0 and std.mem.indexOf(u8, line, sp) != null) break true;
    } else false;
    if (!any) return out.appendSlice(a, line); // nearly every line
    var i: usize = 0;
    // Each pass writes one byte or one `<kit>`: bounded by the line's length.
    outer: while (i < line.len) {
        for (spellings) |sp| if (sp.len > 0 and std.mem.startsWith(u8, line[i..], sp)) {
            try out.appendSlice(a, "<kit>");
            i += sp.len;
            continue :outer;
        };
        try out.append(a, line[i]);
        i += 1;
    }
}

/// `scrub` over every string value of JSON text `doc` (keys left alone); text that is not
/// JSON is scrubbed as text.
pub fn scrubJson(
    a: Allocator,
    doc: []const u8,
    spellings: []const []const u8,
    lines: *const Lines,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tree: json.Tree = .empty;
    var i: usize = 0;
    // Each pass copies one byte or one string literal: bounded by the text's length.
    while (i < doc.len) {
        if (doc[i] != '"') {
            try out.append(a, doc[i]);
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < doc.len and doc[j] != '"') : (j += 1) {
            if (doc[j] == '\\') j += 1;
        }
        if (j >= doc.len) return (try scrub(a, doc, spellings, lines)).text;
        const lit = doc[i .. j + 1];
        i = j + 1;
        var k = i;
        while (k < doc.len and (doc[k] == ' ' or doc[k] == '\n')) k += 1;
        if (k < doc.len and doc[k] == ':') {
            try out.appendSlice(a, lit); // a key
            continue;
        }
        tree.reset();
        const node = switch (try json.parse(&tree, a, lit)) {
            .ok => |n| n,
            .err => return (try scrub(a, doc, spellings, lines)).text,
        };
        const s = (try scrub(a, tree.asStr(node).?, spellings, lines)).text;
        try json.writeStr(s, a, &out);
    }
    assert(i == doc.len);
    return out.items;
}

/// `scrub` as it was written first: a byte at a time, every line's fingerprint looked up. `strict`:
/// a comment or a blank line ends no card and a record's `| ` hides none, as `scrub` has it since
/// 2026-12-01; without it, the looser rule of before, which hides less.
fn plain(
    a: Allocator,
    text: []const u8,
    spellings: []const []const u8,
    lines: *const Lines,
    strict: bool,
) ![]const u8 {
    assert(text.len < 1 << 20);
    var out: std.ArrayList(u8) = .empty;
    var card = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (it.peek() == null and line.len == 0) break;
        var t = std.mem.trim(u8, line, " \t\r");
        while (strict and t.len > 0 and t[0] == '|') t = std.mem.trim(u8, t[1..], " \t\r");
        const is_card = t.len >= 6 and std.ascii.eqlIgnoreCase(t[0..6], ".model");
        const goes_on = if (t.len == 0) strict else switch (t[0]) {
            '+' => true,
            '*', '$', ';', '#' => strict,
            '/' => strict and t.len > 1 and t[1] == '/',
            else => false,
        };
        card = is_card or (card and goes_on);
        const known = if (fingerprint(line)) |h| lines.contains(h) else false;
        if (card or known) continue;
        if (!first) try out.append(a, '\n');
        first = false;
        var i: usize = 0;
        outer: while (i < line.len) {
            for (spellings) |sp| if (sp.len > 0 and std.mem.startsWith(u8, line[i..], sp)) {
                try out.appendSlice(a, "<kit>");
                i += sp.len;
                continue :outer;
            };
            try out.append(a, line[i]);
            i += 1;
        }
    }
    if (std.mem.endsWith(u8, text, "\n") and out.items.len > 0) try out.append(a, '\n');
    return out.items;
}

test "the scrub is the obvious one, on any text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var r: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const words = [_][]const u8{
        "/opt/pdk", "/opt/pdk/sky", "/opt", "kit", ".model n nmos",     "+ toxe=1",
        "\n",       "\n",           " ",    "",    "vth0 = 0.4523 tox", "R1 a b 1k",
        "\r\n",     "* note",       "| ",   "//",  ".model",
    };
    for (0..2000) |k| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var lines: Lines = .empty;
        if (k % 2 == 0) try lines.put(a, fingerprint("vth0 = 0.4523 tox").?, {});
        const sp = [_][]const u8{ "/opt/pdk/sky", "/opt/pdk", "", "kit" };
        const spellings = sp[0..r.random().uintAtMost(usize, sp.len)];
        var text: std.ArrayList(u8) = .empty;
        for (0..r.random().uintLessThan(usize, 12)) |_| {
            try text.appendSlice(a, words[r.random().uintLessThan(usize, words.len)]);
        }
        const want = try plain(a, text.items, spellings, &lines, true);
        const got = try scrub(a, text.items, spellings, &lines);
        try std.testing.expectEqualStrings(want, got.text);
        // The strict rule shows no line the looser one hid: what it shows is in there, in order.
        var loose = std.mem.splitScalar(u8, try plain(a, text.items, spellings, &lines, false), '\n');
        var shown = std.mem.splitScalar(u8, got.text, '\n');
        while (shown.next()) |line| {
            while (loose.next()) |x| {
                if (std.mem.eql(u8, x, line)) break;
            } else try std.testing.expect(line.len == 0); // the end's newline
        }
    }
}

test "model cards and learned kit lines are dropped; kit roots become <kit>" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: Lines = .empty;
    try lines.put(a, fingerprint("vth0 = 0.4523 tox = 4.1e-9").?, {});
    const sp = [_][]const u8{ "/opt/pdk/sky130A", ".schemify/pdks" };
    const text = "M1 d g s b nfet\n.MODEL nfet nmos\n+ level=54\n+ vth0=1\n  VTH0 =  0.4523 " ++
        "TOX = 4.1e-9\n.lib /opt/pdk/sky130A/models/all.spice tt\n";
    const got = try scrub(a, text, &sp, &lines);
    const want = "M1 d g s b nfet\n.lib <kit>/models/all.spice tt\n";
    try std.testing.expectEqualStrings(want, got.text);
    try std.testing.expectEqual(@as(u32, 4), got.dropped);
    try std.testing.expectEqual(@as(u32, 3), got.cards); // the fourth is the learned kit line
    const doc = "{\"text\":\".model x nmos\\nok line\",\"/opt/pdk/sky130A\":1}";
    const j = try scrubJson(a, doc, &sp, &lines);
    try std.testing.expectEqualStrings("{\"text\":\"ok line\",\"/opt/pdk/sky130A\":1}", j);
    try std.testing.expectEqualStrings("models/x.lib", includeOf(".LIB \"models/x.lib\" tt").?);
    try std.testing.expect(includeOf("* .include x") == null);
    try std.testing.expect(fingerprint("short") == null);
}
