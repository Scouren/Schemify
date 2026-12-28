//! A store README made inert: every image and `plot` fence becomes one muted line, so a store page
//! reads nothing from the project and fetches nothing the signed index did not pin. A README image
//! shows only when its exact URL (resolved against the README's) is listed. Whitespace trimming is
//! ASCII.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const Media = store.Media;

/// Rust's `str::lines`: split at `\n`, a trailing `\r` dropped, no last empty line.
pub fn lines(s: []const u8) Lines {
    return .{ .rest = s };
}

pub const Lines = struct {
    rest: []const u8,

    pub fn next(it: *Lines) ?[]const u8 {
        if (it.rest.len == 0) return null;
        const before = it.rest.len;
        const i = std.mem.indexOfScalar(u8, it.rest, '\n');
        var line = if (i) |k| it.rest[0..k] else it.rest;
        it.rest = if (i) |k| it.rest[k + 1 ..] else it.rest[it.rest.len..];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        assert(std.mem.indexOfScalar(u8, line, '\n') == null);
        assert(it.rest.len < before);
        return line;
    }
};

const ws = " \t\r\n\x0b\x0c";

/// Markdown with every image and `plot` fence replaced by one muted line: an image alone on
/// its line and a plot fence become `IMAGE_NOTE` / `PLOT_NOTE`, an inline image its alt
/// text as a plain link. Every line of the result ends with `\n`.
pub fn inert(a: Allocator, text: []const u8) Allocator.Error![]u8 {
    assert(text.len <= std.math.maxInt(u32));
    var out: std.ArrayList(u8) = try .initCapacity(a, text.len + 1);
    var in_plot = false;
    var it = lines(text);
    while (it.next()) |line| {
        const t = std.mem.trimStart(u8, line, ws);
        if (in_plot) {
            in_plot = !std.mem.startsWith(u8, t, "```");
            continue;
        }
        if (std.mem.startsWith(u8, t, "```plot")) {
            in_plot = true;
            try out.appendSlice(a, store.PLOT_NOTE);
        } else if (std.mem.startsWith(u8, t, "![") and std.mem.endsWith(u8, t, ")")) {
            try out.appendSlice(a, store.IMAGE_NOTE);
        } else {
            var rest = line;
            while (std.mem.indexOf(u8, rest, "![")) |i| {
                try out.appendSlice(a, rest[0..i]);
                rest = rest[i + 1 ..];
            }
            try out.appendSlice(a, rest);
        }
        try out.append(a, '\n');
    }
    // `!![` leaves one (Rust's `replace` is one pass too), and a README is untrusted input, so it
    // is no assert here.
    assert(out.items.len == 0 or out.items[out.items.len - 1] == '\n');
    return out.toOwnedSlice(a);
}

/// `link` as an absolute URL: itself when it has a scheme, else the directory of `base`
/// plus `link` (a leading `./` dropped); null for a rooted (`/…`) or climbing (`..`) path.
pub fn resolve(a: Allocator, base: []const u8, link: []const u8) Allocator.Error!?[]u8 {
    if (std.mem.indexOf(u8, link, "://") != null) return try a.dupe(u8, link);
    const rel = if (std.mem.startsWith(u8, link, "./")) link[2..] else link;
    if (rel.len == 0 or rel[0] == '/') return null;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return null;
    const slash = std.mem.lastIndexOfScalar(u8, base, '/') orelse return null;
    const out = try std.mem.concat(a, u8, &.{ base[0 .. slash + 1], rel });
    assert(out.len > rel.len);
    assert(std.mem.endsWith(u8, out, rel));
    return out;
}

/// The UI image name `m` is shown under once fetched.
pub fn mediaKey(m: *const Media) [store.MEDIA_KEY.len + 64]u8 {
    var k: [store.MEDIA_KEY.len + 64]u8 = undefined;
    @memcpy(k[0..store.MEDIA_KEY.len], store.MEDIA_KEY);
    k[store.MEDIA_KEY.len..].* = std.fmt.bytesToHex(m.sha256, .lower);
    assert(std.mem.startsWith(u8, &k, store.MEDIA_KEY));
    assert(std.mem.indexOfScalar(u8, &k, ' ') == null);
    return k;
}

/// What `listed` gives: the inert text and the listed images it names, in text order.
pub const Listed = struct { text: []u8, used: []const Media };

/// `text` made inert, keeping each image alone on its line whose URL (resolved against
/// `base`, the README's own URL) is one of `images`: it points at that image's media key.
pub fn listed(
    a: Allocator,
    text: []const u8,
    base: []const u8,
    images: []const Media,
) Allocator.Error!Listed {
    assert(text.len <= std.math.maxInt(u32));
    var used: std.ArrayList(Media) = .empty;
    var joined: std.ArrayList(u8) = .empty;
    var it = lines(text);
    var first = true;
    while (it.next()) |line| : (first = false) {
        if (!first) try joined.append(a, '\n');
        if (try hit(a, line, base, images)) |h| {
            // A placeholder no markdown writes, swapped in after `inert`.
            try joined.print(a, "\x01{d}\x01{s}", .{ used.items.len, h.alt });
            try used.append(a, h.media);
        } else try joined.appendSlice(a, line);
    }
    var out: std.ArrayList(u8) = .fromOwnedSlice(try inert(a, joined.items));
    var i = used.items.len;
    while (i > 0) {
        i -= 1;
        const at = try std.fmt.allocPrint(a, "\x01{d}\x01", .{i});
        const start = std.mem.indexOf(u8, out.items, at) orelse continue;
        const end = std.mem.indexOfScalarPos(u8, out.items, start, '\n') orelse out.items.len;
        var alt: std.ArrayList(u8) = .empty;
        for (out.items[start + at.len .. end]) |c| if (c != '[' and c != ']') try alt.append(a, c);
        const k = mediaKey(&used.items[i]);
        const img = try std.fmt.allocPrint(a, "![{s}]({s})", .{ alt.items, &k });
        try out.replaceRange(a, start, end - start, img);
    }
    assert(std.mem.indexOfScalar(u8, out.items, 1) == null);
    return .{ .text = out.items, .used = used.items };
}

const Hit = struct { alt: []const u8, media: Media };

/// The listed image an image line names, if any.
fn hit(a: Allocator, line: []const u8, base: []const u8, images: []const Media) !?Hit {
    const t = std.mem.trim(u8, line, ws);
    if (!std.mem.startsWith(u8, t, "![") or !std.mem.endsWith(u8, t, ")")) return null;
    const cut = std.mem.lastIndexOf(u8, t, "](") orelse return null;
    assert(cut >= 2);
    const alt = t[2..cut];
    const u = t[cut + 2 .. t.len - 1];
    assert(alt.len + u.len + 5 == t.len);
    const full = try resolve(a, base, u) orelse return null;
    for (images) |m| if (std.mem.eql(u8, m.url, full)) return .{ .alt = alt, .media = m };
    return null;
}
