//! What `web.fetch` accepts and returns: which URLs may be fetched, and a page's text. A URL is one
//! printable-ASCII word, `https://host[:port]/…`; plain `http://` only to loopback (a local server
//! has no TLS to give). The host is one the policy can match by name: letters, digits, dots and
//! dashes, so curl and the rule see the same host (no `user@`, no backslash, no brackets). An
//! address (`0x7f.1`, `2130706433`) and a name of this machine or its network (`box`, `nas.local`)
//! are refused; only `localhost` and `127.0.0.1` are reached. A redirect is followed on its own
//! host only (`hop`). ponytail: names only; a public name that resolves to a private address is not
//! caught (resolve first and pin with curl's `--resolve` if that matters). The text of an HTML page
//! is its visible words: scripts, styles and comments dropped, block tags as line breaks, entities
//! decoded, whitespace collapsed; any other page is its bytes. Both are lossy UTF-8 so the reply is
//! valid JSON. Pure: bytes in, bytes out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Bytes of a URL.
pub const URL_MAX = 2048;
/// Bytes of a host name (the policy subject buffer).
pub const HOST_MAX = 253;

/// The host of `url` when `check` accepts it, lower-cased into `buf`.
pub fn hostOf(url: []const u8, buf: *[HOST_MAX]u8) ?[]const u8 {
    if (check(url) != null) return null;
    const rest = url[std.mem.indexOf(u8, url, "://").? + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const dotted = rest[0 .. std.mem.indexOfScalar(u8, rest[0..end], ':') orelse end];
    const host = std.mem.cutSuffix(u8, dotted, ".") orelse dotted; // the root: one name, one rule
    return std.ascii.lowerString(buf[0..host.len], host);
}

/// Why a redirect from `from` (a url `check` accepted) to `to` is not followed, null when it
/// is: another host is another rule and another ask, so the caller fetches it as its own call.
pub fn hop(a: Allocator, from: []const u8, to: []const u8) Allocator.Error!?[]const u8 {
    if (check(to)) |why| return try std.fmt.allocPrint(a, "it redirects to a url that is not " ++
        "fetched: {s}", .{why});
    var b0: [HOST_MAX]u8 = undefined;
    var b1: [HOST_MAX]u8 = undefined;
    if (std.mem.eql(u8, hostOf(from, &b0).?, hostOf(to, &b1).?)) return null;
    const fmt = "it redirects to another host: call web.fetch with {s}";
    return try std.fmt.allocPrint(a, fmt, .{to});
}

/// Last parts of names that are this machine or its own network.
const PRIVATE = [_][]const u8{
    "localhost", "localdomain", "local", "internal", "intranet", "lan", "home", "corp", "arpa",
};

/// Why `host` (no trailing dot) is not one of the public web, null when it is or is the
/// loopback by its own name (a local server under development).
fn private(host: []const u8) ?[]const u8 {
    for ([_][]const u8{ "localhost", "127.0.0.1" }) |h| {
        if (std.ascii.eqlIgnoreCase(host, h)) return null;
    }
    const dot = std.mem.lastIndexOfScalar(u8, host, '.');
    const last = host[if (dot) |i| i + 1 else 0..];
    // What every URL parser takes for an address: the last part a number.
    var digits = last.len > 0;
    for (last) |c| digits = digits and std.ascii.isDigit(c);
    if (digits or std.ascii.startsWithIgnoreCase(last, "0x")) {
        return "the host is a numeric address: name the site";
    }
    const own = "the host is on this machine or its private network, which is not fetched";
    if (dot == null) return own;
    for (PRIVATE) |p| if (std.ascii.eqlIgnoreCase(p, last)) return own;
    return null;
}

/// Why `url` may not be fetched, null when it may.
pub fn check(url: []const u8) ?[]const u8 {
    if (url.len == 0 or url.len > URL_MAX) return "the url is empty or over 2048 bytes";
    for (url) |c| if (c <= 0x20 or c >= 0x7f or c == '\\') return "the url has a space, a control or a non-ASCII byte";
    const tls = std.ascii.startsWithIgnoreCase(url, "https://");
    if (!tls and !std.ascii.startsWithIgnoreCase(url, "http://")) return "only https urls are fetched";
    const rest = url[std.mem.indexOf(u8, url, "://").? + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const auth = rest[0..end];
    const colon = std.mem.indexOfScalar(u8, auth, ':');
    const dotted = auth[0 .. colon orelse auth.len];
    const host = std.mem.cutSuffix(u8, dotted, ".") orelse dotted;
    if (host.len == 0 or host.len > HOST_MAX) return "the url has no host";
    for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') {
        return "the host holds a character other than letters, digits, dots and dashes";
    };
    if (host[host.len - 1] == '.') return "the host ends in dots";
    if (private(host)) |why| return why;
    if (colon) |i| {
        const port = auth[i + 1 ..];
        if (port.len == 0 or port.len > 5) return "the port is not a number";
        for (port) |c| if (!std.ascii.isDigit(c)) return "the port is not a number";
    }
    if (!tls and !std.ascii.eqlIgnoreCase(host, "127.0.0.1") and
        !std.ascii.eqlIgnoreCase(host, "localhost")) return "only https urls are fetched";
    return null;
}

/// Whether `body` is HTML: a doctype or an `html` or `body` tag near its head.
fn isHtml(body: []const u8) bool {
    const head = body[0..@min(body.len, 2048)];
    for ([_][]const u8{ "<!doctype html", "<html", "<body", "<head" }) |m| {
        if (std.ascii.findIgnoreCase(head, m) != null) return true;
    }
    return false;
}

/// The page's text in `a`: HTML reduced to its words, else the bytes; lossy UTF-8.
pub fn text(a: Allocator, body: []const u8) Allocator.Error![]u8 {
    assert(body.len <= std.math.maxInt(u32));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.ensureTotalCapacity(a, body.len);
    if (isHtml(body)) try html(a, &out, body) else try out.appendSlice(a, body);
    return lossy(a, out.items);
}

/// Appends the visible text of `src` to `out`.
fn html(a: Allocator, out: *std.ArrayList(u8), src: []const u8) Allocator.Error!void {
    var i: usize = 0;
    // Bounded by the page: every pass moves `i` forward at least one byte.
    while (i < src.len) {
        const c = src[i];
        if (c == '<' and i + 1 < src.len) {
            i = try tag(a, out, src, i);
        } else if (c == '&') {
            i += try entity(a, out, src[i..]);
        } else {
            try space(a, out, c);
            i += 1;
        }
    }
}

/// The tag at `src[i]` (a `<`): a line break for a block tag, nothing for the rest, and the
/// body of `script`, `style` and the like and of a comment skipped. The index past it.
fn tag(a: Allocator, out: *std.ArrayList(u8), src: []const u8, i: usize) Allocator.Error!usize {
    const rest = src[i + 1 ..];
    if (std.mem.startsWith(u8, rest, "!--")) {
        const e = std.mem.indexOf(u8, rest, "-->") orelse return src.len;
        return i + 1 + e + 3;
    }
    if (rest[0] == '!' or rest[0] == '?') { // a doctype or a declaration
        return i + 1 + (std.mem.indexOfScalar(u8, rest, '>') orelse return src.len) + 1;
    }
    const closing = rest[0] == '/';
    const name_at: usize = @intFromBool(closing);
    var n: usize = name_at;
    while (n < rest.len and (std.ascii.isAlphanumeric(rest[n]))) n += 1;
    if (n == name_at) {
        try space(a, out, '<'); // `a < b`: not a tag
        return i + 1;
    }
    const name = rest[name_at..n];
    const close = std.mem.indexOfScalar(u8, rest, '>') orelse return src.len;
    const next = i + 1 + close + 1;
    if (!closing) for (SKIPPED) |skip| {
        if (std.ascii.eqlIgnoreCase(name, skip)) return skipTo(src, next, skip);
    };
    for (BLOCKS) |b| if (std.ascii.eqlIgnoreCase(name, b)) try space(a, out, '\n');
    if (!closing) for (LINES) |b| if (std.ascii.eqlIgnoreCase(name, b)) try space(a, out, '\n');
    if (std.ascii.eqlIgnoreCase(name, "td") or std.ascii.eqlIgnoreCase(name, "th")) {
        try out.append(a, ' ');
    }
    assert(next > i);
    return next;
}

/// Tags whose content is not the page's words.
const SKIPPED = [_][]const u8{ "script", "style", "noscript", "svg", "template" };
/// Tags that set their content apart: a line break before and after.
const BLOCKS = [_][]const u8{
    "p",       "div",    "ul",     "ol", "table", "pre", "title", "section",
    "article", "header", "footer", "h1", "h2",    "h3",  "h4",    "h5",
    "h6",
};
/// Tags that start a line (their end tag, if any, says nothing).
const LINES = [_][]const u8{ "br", "li", "tr", "hr" };

/// The index past the end tag of `name` found from `from` (the page's end when none).
fn skipTo(src: []const u8, from: usize, name: []const u8) usize {
    var at = from;
    // Bounded by the page: each pass moves `at` past one `</`.
    while (std.ascii.findIgnoreCase(src[at..], "</")) |e| {
        at += e + 2;
        const w = src[at..];
        if (w.len >= name.len and std.ascii.eqlIgnoreCase(w[0..name.len], name)) {
            return at + (std.mem.indexOfScalar(u8, w, '>') orelse return src.len) + 1;
        }
    }
    return src.len;
}

/// Appends `c`, collapsing runs of blanks to one space and of line breaks to a blank line.
fn space(a: Allocator, out: *std.ArrayList(u8), c: u8) Allocator.Error!void {
    if (c != ' ' and c != '\t' and c != '\n' and c != '\r' and c != 0x0c) {
        return out.append(a, c);
    }
    const tail = out.items;
    if (tail.len == 0) return;
    if (c == '\n' or c == '\r') {
        if (!std.mem.endsWith(u8, tail, "\n\n")) try out.append(a, '\n');
        return;
    }
    if (tail[tail.len - 1] != ' ' and tail[tail.len - 1] != '\n') try out.append(a, ' ');
}

/// Appends the entity at `s` (`&…;`) decoded, or the `&` alone; the bytes consumed.
fn entity(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!usize {
    assert(s[0] == '&');
    const semi = std.mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse {
        try out.append(a, '&');
        return 1;
    };
    const name = s[1..semi];
    const named = [_]struct { []const u8, []const u8 }{
        .{ "amp", "&" },   .{ "lt", "<" },   .{ "gt", ">" },
        .{ "quot", "\"" }, .{ "apos", "'" }, .{ "nbsp", " " },
    };
    for (named) |e| if (std.mem.eql(u8, name, e[0])) {
        try out.appendSlice(a, e[1]);
        return semi + 1;
    };
    if (name.len > 1 and name[0] == '#') {
        const hex = name[1] == 'x' or name[1] == 'X';
        const digits = name[@as(usize, 1) + @intFromBool(hex) ..];
        const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch 0xfffd;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch {
            try out.appendSlice(a, "\u{fffd}");
            return semi + 1;
        };
        try out.appendSlice(a, buf[0..n]);
        return semi + 1;
    }
    try out.append(a, '&');
    return 1;
}

/// `s` with each invalid UTF-8 byte replaced by U+FFFD, in `a`.
fn lossy(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(s)) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, s.len + 8);
    var i: usize = 0;
    // Bounded by `s`: each pass takes at least one byte.
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(a, s[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{fffd}");
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}
