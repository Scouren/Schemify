//! The index text → `Index` rows: the strict line reader of `signed`, one pass, every field checked
//! at the line that holds it. The signature is `write.verify`'s; this file only reads.
//!
//! Cost: O(bytes), bounded by `TEXT_MAX`; the order checks compare with the previous row
//! only. The grant de-duplication is a linear scan per grant, O(G²) with G ≤ 16.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const signed = @import("../signed/signed.zig");
const store = @import("store.zig");
const shown = @import("shown.zig");
const Lines = signed.Lines;
const Error = store.Error;
const Refused = store.Refused;
const bad = store.bad;

/// A parsed index, its signed body (every byte before `signature`) and the signature.
pub const Parsed = struct { index: store.Index, body: []const u8, signature: [64]u8 };

/// The fields, the signed body and the signature bytes of `text`.
pub fn parse(a: Allocator, text: []const u8, out: *Error) Refused!Parsed {
    var l: Lines = .init(text);
    if (!std.mem.eql(u8, try field(&l, out, "schemify-index"), "1")) {
        return bad(out, 1, "schemify-index 1");
    }
    const serial_text = try field(&l, out, "serial");
    const serial = number(u64, serial_text) orelse return bad(out, 2, "serial <1..>");
    const published_day = signed.day(try field(&l, out, "published")) orelse
        return bad(out, 3, "published YYYY-MM-DD");
    const expires_day = signed.day(try field(&l, out, "expires")) orelse
        return bad(out, 4, "expires YYYY-MM-DD, not before published");
    if (expires_day < published_day) return bad(out, 4, "expires YYYY-MM-DD, not before published");
    var entries: std.ArrayList(store.Entry) = .empty;
    while (l.peek("entry")) {
        if (entries.items.len == store.ENTRIES_MAX) {
            return bad(out, l.line + 1, "at most 1024 entries");
        }
        const e = try parseEntry(a, &l, out);
        const n = entries.items.len;
        if (n > 0 and std.mem.order(u8, entries.items[n - 1].name, e.name) != .lt) {
            return bad(out, l.line, "entries in ascending name order, once each");
        }
        try entries.append(a, e);
    }
    var revoked: std.ArrayList([32]u8) = .empty;
    while (l.peek("revoked")) {
        const v = try field(&l, out, "revoked");
        const h = signed.unhex(32, v) orelse return bad(out, l.line, "revoked <sha256>");
        const n = revoked.items.len;
        const rising = n == 0 or std.mem.order(u8, &revoked.items[n - 1], &h) == .lt;
        if (n == store.REVOKED_MAX or !rising) {
            return bad(out, l.line, "revoked hashes ascending, at most 4096");
        }
        try revoked.append(a, h);
    }
    var commits: std.ArrayList([20]u8) = .empty;
    while (l.peek("revoked_commit")) {
        const v = try field(&l, out, "revoked_commit");
        const h = signed.unhex(20, v) orelse return bad(out, l.line, "revoked_commit <commit>");
        const n = commits.items.len;
        const rising = n == 0 or std.mem.order(u8, &commits.items[n - 1], &h) == .lt;
        if (n == store.REVOKED_MAX or !rising) {
            return bad(out, l.line, "revoked commits ascending, at most 4096");
        }
        try commits.append(a, h);
    }
    const tail = l.signedTail() catch return store.fail(out, .{ .malformed = l.bad });
    const index: store.Index = .{
        .serial = serial,
        .published_day = published_day,
        .expires_day = expires_day,
        .entries = entries.items,
        .revoked = revoked.items,
        .revoked_commits = commits.items,
        .key = tail.key,
    };
    // Paired with `write.body`'s asserts: what the writer requires, the reader guarantees.
    assert(index.entries.len <= store.ENTRIES_MAX);
    assert(index.revoked.len <= store.REVOKED_MAX);
    assert(tail.body.len < text.len);
    return .{ .index = index, .body = tail.body, .signature = tail.signature };
}

/// `https://…` or `file://…`, longer than its scheme, at most 512 bytes, no space.
pub fn url(s: []const u8) bool {
    const scheme: usize = if (std.mem.startsWith(u8, s, "https://"))
        "https://".len
    else if (std.mem.startsWith(u8, s, "file://"))
        "file://".len
    else
        return false;
    const ok = s.len > scheme and s.len <= store.LINE_MAX and
        std.mem.indexOfScalar(u8, s, ' ') == null;
    if (ok) assert(s.len > "file://".len);
    assert(!ok or s.len <= store.LINE_MAX);
    return ok;
}

fn field(l: *Lines, out: *Error, name: []const u8) error{Refused}![]const u8 {
    return l.field(name) catch store.fail(out, .{ .malformed = l.bad });
}

/// Digits only, no leading `0`, fitting `T` (so not empty and not 0).
fn number(comptime T: type, s: []const u8) ?T {
    if (s.len == 0 or s[0] == '0') return null;
    assert(s.len >= 1);
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(T, s, 10) catch return null;
    assert(n > 0);
    return n;
}

/// Lifts a `shown` refusal (`l.bad`) into `out`.
fn lift(comptime T: type, l: *Lines, out: *Error, r: error{ Malformed, OutOfMemory }!T) Refused!T {
    return r catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Malformed => {
            assert(l.bad.line > 0);
            assert(l.bad.line <= l.line + 1);
            return store.fail(out, .{ .malformed = l.bad });
        },
    };
}

/// One `entry` block: its fixed lines, then its releases and their grants.
fn parseEntry(a: Allocator, l: *Lines, out: *Error) Refused!store.Entry {
    const start = l.line;
    const name = try field(l, out, "entry");
    if (!shown.nameWord(name)) return bad(out, l.line, "entry <name: a-z 0-9 . _ ->");
    const publisher = try field(l, out, "publisher");
    if (!word(publisher, 39, okPublisher)) return bad(out, l.line, "publisher <github org>");
    const kind = store.Kind.fromWord(try field(l, out, "kind")) orelse
        return bad(out, l.line, "kind plugin|theme|tool|pdk");
    const license = try field(l, out, "license");
    if (!word(license, 64, okLicense)) return bad(out, l.line, "license <SPDX id>");
    const categories = try parseCategories(a, try field(l, out, "categories")) orelse
        return bad(out, l.line, "categories: 1 to 4 of the fixed list");
    const summary = try field(l, out, "summary");
    if (summary.len == 0 or summary.len > store.LINE_MAX) {
        return bad(out, l.line, "summary <one line>");
    }
    const readme = try field(l, out, "readme");
    if (readme.len != 0 and !url(readme)) {
        return bad(out, l.line, "readme [https:// or file:// url]");
    }
    const sh = try lift(shown.Shown, l, out, shown.parseShown(a, l));
    const releases = try parseReleases(a, l, out);
    assert(releases.len >= 1);
    assert(releases.len <= store.RELEASES_MAX);
    assert(l.line >= start + 8);
    return .{
        .name = name,
        .publisher = publisher,
        .kind = kind,
        .license = license,
        .categories = categories,
        .summary = summary,
        .readme = if (readme.len == 0) null else readme,
        .shown = sh,
        .releases = releases,
    };
}

fn parseCategories(a: Allocator, v: []const u8) Allocator.Error!?[]const []const u8 {
    var cats: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, v, ' ');
    while (it.next()) |c| {
        if (cats.items.len == 4) return null;
        for (store.CATEGORIES) |x| {
            if (std.mem.eql(u8, x, c)) break;
        } else return null;
        try cats.append(a, c);
    }
    assert(cats.items.len >= 1);
    assert(cats.items.len <= 4);
    assert(it.next() == null);
    return cats.items;
}

fn parseReleases(a: Allocator, l: *Lines, out: *Error) Refused![]const store.Release {
    var releases: std.ArrayList(store.Release) = .empty;
    while (l.peek("release")) {
        const v = try field(l, out, "release");
        var r = parseRelease(v) orelse
            return bad(out, l.line, "release <x.y.z> url <url> <sha256> | git <url> <commit>");
        const n = releases.items.len;
        const falling = n == 0 or releases.items[n - 1].version.order(r.version) == .gt;
        if (n == store.RELEASES_MAX or !falling) {
            return bad(out, l.line, "releases newest first, at most 8");
        }
        r.builds = try parseBuilds(a, l, out);
        r.source = try parseSource(a, l, out);
        r.asset = try lift(?shown.Asset, l, out, shown.parseAsset(l));
        r.grants = try parseGrants(a, l, out);
        r.tools = try lift([]const shown.Tool, l, out, shown.parseTools(a, l));
        try releases.append(a, r);
    }
    if (releases.items.len == 0) return bad(out, l.line + 1, "release");
    const newest = releases.items[0].version;
    assert(newest.order(releases.items[releases.items.len - 1].version) != .lt);
    // Paired with `write.entryText`'s asserts: a parsed entry is one the writer accepts.
    assert(releases.items.len <= store.RELEASES_MAX);
    return releases.items;
}

/// A release's `build <os>-<arch> <url> <sha256>` lines: each platform once, at most 16.
fn parseBuilds(a: Allocator, l: *Lines, out: *Error) Refused![]const store.Build {
    const what = "build <os>-<arch> <url> <sha256>, each platform once, at most 16";
    var builds: std.ArrayList(store.Build) = .empty;
    while (l.peek("build")) {
        const v = try field(l, out, "build");
        var w: [3][]const u8 = undefined;
        const full = builds.items.len == store.BUILDS_MAX;
        if (!splitExact(v, &w) or full) return bad(out, l.line, what);
        const dash = std.mem.indexOfScalar(u8, w[0], '-') orelse return bad(out, l.line, what);
        const os = oneOf(&store.BUILD_OS, w[0][0..dash]) orelse return bad(out, l.line, what);
        const arch = oneOf(&store.BUILD_ARCH, w[0][dash + 1 ..]) orelse
            return bad(out, l.line, what);
        const sum = signed.unhex(32, w[2]) orelse return bad(out, l.line, what);
        if (!url(w[1])) return bad(out, l.line, what);
        for (builds.items) |b| {
            if (std.mem.eql(u8, b.os, os) and std.mem.eql(u8, b.arch, arch)) {
                return bad(out, l.line, what);
            }
        }
        try builds.append(a, .{ .os = os, .arch = arch, .url = w[1], .sha256 = sum });
    }
    assert(builds.items.len <= store.BUILDS_MAX);
    return builds.items;
}

/// A release's optional `source <url> <sha256> [<program>...]` line.
fn parseSource(a: Allocator, l: *Lines, out: *Error) Refused!?store.SourceBuild {
    if (!l.peek("source")) return null;
    const what = "source <url> <sha256> [<program>...], at most 16 programs";
    const v = try field(l, out, "source");
    var it = std.mem.splitScalar(u8, v, ' ');
    const at = it.next() orelse return bad(out, l.line, what);
    const sum = signed.unhex(32, it.next() orelse "") orelse return bad(out, l.line, what);
    if (!url(at)) return bad(out, l.line, what);
    var needs: std.ArrayList([]const u8) = .empty;
    while (it.next()) |n| {
        // A program's bare name: never a path, so nothing outside PATH is probed.
        if (needs.items.len == store.NEEDS_MAX or !word(n, 64, okNeed)) return bad(out, l.line, what);
        try needs.append(a, n);
    }
    return .{ .url = at, .sha256 = sum, .needs = needs.items };
}

fn okNeed(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '+' or c == '.';
}

/// The static word of `list` equal to `w`, or null.
fn oneOf(list: []const []const u8, w: []const u8) ?[]const u8 {
    for (list) |x| if (std.mem.eql(u8, x, w)) return x;
    return null;
}

fn parseGrants(a: Allocator, l: *Lines, out: *Error) Refused![]const store.Grant {
    var grants: std.ArrayList(store.Grant) = .empty;
    while (l.peek("grant")) {
        const g = try field(l, out, "grant");
        const i = std.mem.indexOfScalar(u8, g, ' ') orelse
            return bad(out, l.line, "grant <capability> <reason>");
        const w = g[0..i];
        const reason = g[i + 1 ..];
        const fresh = for (grants.items) |x| {
            if (std.mem.eql(u8, x.word, w)) break false;
        } else true;
        // `w` holds no space, so printable is Rust's `is_ascii_graphic`.
        const full = grants.items.len == store.GRANTS_MAX;
        if (!word(w, 128, std.ascii.isPrint) or reason.len > store.LINE_MAX or !fresh or full) {
            return bad(out, l.line, "grant <capability> <reason>, each once, at most 32");
        }
        try grants.append(a, .{ .word = w, .reason = reason });
    }
    assert(grants.items.len <= store.GRANTS_MAX);
    for (grants.items) |g| assert(g.word.len <= 128);
    return grants.items;
}

/// `<x.y.z> url <url> <sha256>` or `<x.y.z> git <url> <commit>`.
fn parseRelease(v: []const u8) ?store.Release {
    var w: [4][]const u8 = undefined;
    if (!splitExact(v, &w)) return null;
    const fetch: store.Fetch = if (std.mem.eql(u8, w[1], "url"))
        .{ .url = .{ .url = w[2], .sha256 = signed.unhex(32, w[3]) orelse return null } }
    else if (std.mem.eql(u8, w[1], "git") and signed.unhex(20, w[3]) != null)
        .{ .git = .{ .url = w[2], .commit = w[3] } }
    else
        return null;
    if (!url(w[2])) return null;
    const version = store.Version.parse(w[0]) orelse return null;
    assert(w[2].len > 0);
    assert(url(w[2]));
    return .{ .version = version, .fetch = fetch };
}

/// `v` split at every space into exactly `out.len` parts.
fn splitExact(v: []const u8, out: [][]const u8) bool {
    assert(out.len > 1);
    var it = std.mem.splitScalar(u8, v, ' ');
    for (out) |*o| o.* = it.next() orelse return false;
    const exact = it.next() == null;
    assert(!exact or std.mem.count(u8, v, " ") == out.len - 1);
    return exact;
}

/// 1 to `max` bytes, each passing `ok`.
fn word(s: []const u8, max: usize, ok: fn (u8) bool) bool {
    assert(max > 0);
    if (s.len < 1 or s.len > max) return false;
    for (s) |b| if (!ok(b)) return false;
    assert(s.len >= 1);
    assert(s.len <= max);
    return true;
}

fn okPublisher(b: u8) bool {
    return std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '-';
}

fn okLicense(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '.' or b == '+' or b == '-';
}
