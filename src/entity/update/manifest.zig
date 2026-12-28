//! The signed update manifest: manifest text to a verified `Manifest`, and whether to offer it.
//! Notify only: nothing is downloaded or installed. Pure: the caller fetches the text, supplies the
//! time and keeps the rollback mark (`<state>/update.mark`). No allocation: a `Manifest` borrows
//! its strings from the text. Every expected refusal is `error.Refused` with the reason in the
//! caller's `*Error`.

const std = @import("std");
const assert = std.debug.assert;
const signed = @import("../signed/signed.zig");

/// A public key a verifier trusts.
pub const Key = signed.Key;

/// The format version on line 1 (`schemify-update 1`).
pub const version = 1;
/// `asset` lines one manifest may hold (one per platform).
pub const assets_max = 16;
/// Longest URL an `asset` or `notes` line may name, in bytes.
pub const url_max = 512;
/// Longest manifest text the app reads, in bytes (16 assets fit in a quarter of it).
pub const text_max = 64 * 1024;
/// The release manifest's public keys; the owner holds the private half. Separate from the
/// licence keys, so a leaked update key mints no licences.
pub const keys: []const Key = &.{.{
    .id = 1,
    .public = keyOf("9d454d6947bdb9778aafe144e7e14c0a8b9049b20437709103c56070c9d03f02"),
}};

fn keyOf(comptime text: *const [64]u8) [32]u8 {
    comptime {
        @setEvalBranchQuota(10_000);
        return signed.unhex(32, text).?;
    }
}

/// Where the app fetches the stable channel's manifest: the release repository, beside the
/// binaries. The Zig line has its own channel (a rolling `zig-channel` release), so a 0.x build is
/// never offered the 1.x through `releases/latest`.
pub const stable_url =
    "https://github.com/Scouren/Schemify-Releases/releases/download/zig-channel/update-stable.txt";
// ponytail: build.zig.zon's `.version` by hand; manifest_test.zig fails when the two differ.
/// The version of this build.
pub const running = "0.1.0";

comptime {
    assert(Version.parse(running) != null);
    assert(assets_max * (url_max + 128) <= text_max);
}

/// A release channel.
pub const Channel = enum(u1) {
    stable,
    beta,

    /// The word in the file.
    pub fn name(c: Channel) []const u8 {
        const word = @tagName(c);
        assert(word.len >= 4);
        assert(word.len <= 6);
        return word;
    }
};

/// `MAJOR.MINOR.PATCH`, compared numerically in that order.
// ponytail: no pre-release or build parts; a beta takes the next patch number.
pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    /// Parses `x.y.z`: decimal digits, no sign, no leading zero but `0`, each at most
    /// `maxInt(u32)`, nothing more; else null.
    pub fn parse(s: []const u8) ?Version {
        var parts = std.mem.splitScalar(u8, s, '.');
        var v: [3]u32 = undefined;
        for (&v) |*n| n.* = part(parts.next() orelse return null) orelse return null;
        if (parts.next() != null) return null;
        assert(s.len >= 5);
        assert(parts.index == null);
        return .{ .major = v[0], .minor = v[1], .patch = v[2] };
    }

    /// Numeric tuple order.
    pub fn order(a: Version, b: Version) std.math.Order {
        const x = [3]u32{ a.major, a.minor, a.patch };
        const y = [3]u32{ b.major, b.minor, b.patch };
        assert(x.len == y.len);
        for (x, y) |p, q| {
            if (p != q) return std.math.order(p, q);
        }
        assert(std.meta.eql(a, b));
        return .eq;
    }

    /// `x.y.z`.
    pub fn format(v: Version, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}.{d}", .{ v.major, v.minor, v.patch });
    }

    fn part(p: []const u8) ?u32 {
        if (p.len == 0 or (p[0] == '0' and p.len > 1)) return null;
        for (p) |c| {
            if (!std.ascii.isDigit(c)) return null;
        }
        assert(p.len > 0);
        if (p[0] == '0') assert(p.len == 1);
        return std.fmt.parseInt(u32, p, 10) catch null;
    }
};

/// One platform's download.
pub const Asset = struct {
    /// `[a-z0-9_-]`, 1 to 32 bytes (`linux-x86_64`, `macos-aarch64`, `windows-x86_64`).
    platform: []const u8,
    /// `https://`, at most `url_max` bytes.
    url: []const u8,
    sha256: [32]u8,

    /// The unused slot of `Manifest.assets`.
    pub const empty: Asset = .{ .platform = "", .url = "", .sha256 = @splat(0) };
};

/// A manifest whose signature, key, channel and expiry checked out.
pub const Manifest = struct {
    channel: Channel,
    /// The release it announces.
    version: Version,
    /// The day it was signed, days since 1970-01-01 UTC.
    published_day: i32,
    /// The last day it may be believed, inclusive (freeze protection).
    expires_day: i32,
    /// Downloads, platforms strictly ascending; slots past `assets_len` are `Asset.empty`.
    assets: [assets_max]Asset,
    assets_len: std.math.IntFittingRange(1, assets_max),
    /// The release notes page, `https://`.
    notes: []const u8,
    /// The signing key's id.
    key: u8,

    /// The downloads.
    pub fn assetSlice(m: *const Manifest) []const Asset {
        assert(m.assets_len >= 1);
        assert(m.assets_len <= assets_max);
        return m.assets[0..m.assets_len];
    }

    /// The signing day as `YYYY-MM-DD`.
    pub fn published(m: Manifest) [10]u8 {
        assert(m.published_day <= m.expires_day);
        assert(m.published_day >= 0);
        return signed.ymd(m.published_day);
    }

    /// The last valid day as `YYYY-MM-DD`.
    pub fn expires(m: Manifest) [10]u8 {
        assert(m.published_day <= m.expires_day);
        assert(m.expires_day <= signed.day_max);
        return signed.ymd(m.expires_day);
    }

    /// The signed body (every line before `signature`) as the signer writes it.
    pub fn body(m: Manifest, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(m.assets_len >= 1);
        assert(m.published_day <= m.expires_day);
        try w.print("schemify-update {d}\nchannel {s}\nversion {f}\n", .{
            version, m.channel.name(), m.version,
        });
        try w.print("published {s}\nexpires {s}\n", .{ m.published(), m.expires() });
        for (m.assetSlice()) |a| {
            var hex: [64]u8 = undefined;
            try w.print("asset {s} {s} {s}\n", .{ a.platform, a.url, signed.hex(&a.sha256, &hex) });
        }
        try w.print("notes {s}\nkey {d}\n", .{ m.notes, m.key });
    }
};

/// What to do with a verified manifest.
pub const Decision = struct {
    /// Tell the user: the manifest's version is newer than the running one.
    offer: bool,
    /// The rollback mark to keep: the highest manifest version seen.
    mark: Version,
};

/// Why a manifest was refused.
pub const Error = union(enum) {
    malformed: signed.Malformed,
    unknown_key: u8,
    bad_signature,
    /// A manifest for another channel (a beta one served to a stable build).
    wrong_channel,
    /// Past its last valid day: someone may be holding this machine on an old manifest.
    expired: i32,
    /// Older than the highest version this machine already saw: a rollback attempt.
    rollback: Version,

    /// The `Display` text, verbatim.
    pub fn format(e: Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (e) {
            .malformed => |m| {
                assert(m.line > 0);
                assert(m.what.len > 0);
                try w.print("line {d}: expected {s}", .{ m.line, m.what });
            },
            .unknown_key => |id| try w.print(
                "signed with key {d}, which this build does not trust",
                .{id},
            ),
            .bad_signature => try w.writeAll(
                "the signature does not match: the manifest was changed or is not genuine",
            ),
            .wrong_channel => try w.writeAll("the manifest is for another channel"),
            .expired => |d| try w.print(
                "the manifest expired on {s} (a stale or held-back copy)",
                .{signed.ymd(d)},
            ),
            .rollback => |v| try w.print(
                "the manifest is older than {f}, which this machine already saw",
                .{v},
            ),
        }
    }
};

/// Verifies manifest `text` against `trusted` for `channel` at `now` (seconds since 1970
/// UTC): too long, malformed, untrusted key, bad signature, other channel, or expired.
pub fn verify(
    text: []const u8,
    trusted: []const Key,
    channel: Channel,
    now: i64,
    out: *Error,
) error{Refused}!Manifest {
    if (text.len > text_max) return bad(out, 1, "a manifest of at most 64 KiB");
    const m, const tail = try parse(text, out);
    signed.check(trusted, tail.key, tail.body, &tail.signature) catch |e| {
        return fail(out, switch (e) {
            error.UnknownKey => .{ .unknown_key = tail.key },
            error.BadSignature => .bad_signature,
        });
    };
    if (m.channel != channel) return fail(out, .wrong_channel);
    if (signed.today(now) > m.expires_day) return fail(out, .{ .expired = m.expires_day });
    assert(m.published_day <= m.expires_day);
    assert(m.channel == channel);
    return m;
}

/// Rollback and offer: a manifest older than `mark` (the highest version this machine saw)
/// is refused; one not newer than `running_version` is not offered. Returns the new mark.
pub fn decide(
    m: Manifest,
    running_version: Version,
    mark: ?Version,
    out: *Error,
) error{Refused}!Decision {
    if (mark) |seen| {
        if (m.version.order(seen) == .lt) return fail(out, .{ .rollback = seen });
    }
    const seen = mark orelse m.version;
    const next = if (seen.order(m.version) == .lt) m.version else seen;
    const d: Decision = .{ .offer = m.version.order(running_version) == .gt, .mark = next };
    assert(d.mark.order(m.version) != .lt);
    assert(d.mark.order(seen) != .lt);
    return d;
}

fn fail(out: *Error, e: Error) error{Refused} {
    @branchHint(.cold);
    assert(@intFromPtr(out) != 0);
    out.* = e;
    assert(std.meta.activeTag(out.*) == std.meta.activeTag(e));
    return error.Refused;
}

fn bad(out: *Error, line: u32, what: []const u8) error{Refused} {
    assert(line > 0);
    assert(what.len > 0);
    return fail(out, .{ .malformed = .{ .line = line, .what = what } });
}

fn field(l: *signed.Lines, name: []const u8, out: *Error) error{Refused}![]const u8 {
    assert(name.len > 0);
    assert(l.at <= l.text.len);
    return l.field(name) catch return fail(out, .{ .malformed = l.bad });
}

/// Each line is checked as it is read (unlike the licence, which reads all lines first).
fn parse(text: []const u8, out: *Error) error{Refused}!struct { Manifest, signed.Tail } {
    var l: signed.Lines = .init(text);
    if (!std.mem.eql(u8, try field(&l, "schemify-update", out), "1")) {
        return bad(out, 1, "schemify-update 1");
    }
    const ch = try field(&l, "channel", out);
    const channel = std.meta.stringToEnum(Channel, ch) orelse
        return bad(out, 2, "channel stable|beta");
    const release = Version.parse(try field(&l, "version", out)) orelse
        return bad(out, 3, "version x.y.z");
    const published_day = signed.day(try field(&l, "published", out)) orelse
        return bad(out, 4, "published YYYY-MM-DD");
    const before = "expires YYYY-MM-DD, not before published";
    const expires_day = signed.day(try field(&l, "expires", out)) orelse return bad(out, 5, before);
    if (expires_day < published_day) return bad(out, 5, before);
    var m: Manifest = .{
        .channel = channel,
        .version = release,
        .published_day = published_day,
        .expires_day = expires_day,
        .assets = @splat(Asset.empty),
        .assets_len = 1,
        .notes = "",
        .key = 0,
    };
    const n = try parseAssets(&l, &m.assets, out);
    if (n == 0) return bad(out, 6, "asset");
    m.assets_len = @intCast(n);
    m.notes = try field(&l, "notes", out);
    if (!url(m.notes)) return bad(out, l.line, "notes https://…");
    const tail = l.signedTail() catch return fail(out, .{ .malformed = l.bad });
    m.key = tail.key;
    assert(m.assets_len <= assets_max);
    assert(m.assets_len >= 1);
    return .{ m, tail };
}

/// The `asset` lines, at most `assets_max` (a 17th is then read as `notes` and refused).
fn parseAssets(l: *signed.Lines, assets: *[assets_max]Asset, out: *Error) error{Refused}!u32 {
    var n: u32 = 0;
    while (l.peek("asset") and n < assets_max) : (n += 1) {
        const value = try field(l, "asset", out);
        const what = "asset <platform> <url> <sha256>";
        const a = parseAsset(value) orelse return bad(out, l.line, what);
        if (n > 0 and std.mem.order(u8, assets[n - 1].platform, a.platform) != .lt) {
            return bad(out, l.line, "asset platforms in ascending order, once each");
        }
        assets[n] = a;
    }
    assert(n <= assets_max);
    return n;
}

/// `<platform> <url> <sha256>`, single spaces.
fn parseAsset(value: []const u8) ?Asset {
    var words = std.mem.splitScalar(u8, value, ' ');
    const platform = words.next().?;
    const link = words.next() orelse return null;
    const sha = words.next() orelse return null;
    if (words.next() != null or platform.len < 1 or platform.len > 32 or !url(link)) return null;
    for (platform) |b| {
        const ok = std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '_' or b == '-';
        if (!ok) return null;
    }
    const sha256 = signed.unhex(32, sha) orelse return null;
    assert(platform.len <= 32);
    assert(link.len > 8);
    return .{ .platform = platform, .url = link, .sha256 = sha256 };
}

/// `https://` and more, at most `url_max` bytes, no space (the line already holds only
/// printable ASCII).
fn url(s: []const u8) bool {
    if (s.len > url_max or s.len <= "https://".len) return false;
    assert(s.len > 8);
    assert(s.len <= url_max);
    return std.mem.startsWith(u8, s, "https://") and std.mem.indexOfScalar(u8, s, ' ') == null;
}
