//! The store index: a signed line file (`signed.Lines`) → a verified `Index` of the packages a
//! store lists, each with its releases, the grants each release requests with a reason, and the
//! revoked module hashes.
//!
//! Pure: the caller fetches the text, supplies the time and keeps the rollback mark. Every string
//! of a parsed row borrows the text; the lists live in the caller's arena `a`. Every expected
//! refusal is `error.Refused` with the reason in the caller's `*Error`; a bug is an assert. Rows
//! are read whole by the store overlay, so they are AoS: ≤ `ENTRIES_MAX` entries sorted by name, ≤
//! `RELEASES_MAX` releases each (newest first), ≤ `GRANTS_MAX` grants per release, ≤ `REVOKED_MAX`
//! hashes.

const std = @import("std");
const assert = std.debug.assert;
const signed = @import("../signed/signed.zig");
pub const update = @import("../update/manifest.zig");

pub const Version = update.Version;
pub const Key = signed.Key;

pub const shown = @import("shown.zig");
pub const parse_mod = @import("parse.zig");
pub const write = @import("write.zig");
pub const listing = @import("listing.zig");
pub const inert_mod = @import("inert.zig");
pub const items = @import("items.zig");
pub const view = @import("view.zig");
pub const programs = @import("programs.zig");
pub const pylock = @import("pylock.zig");
pub const condalock = @import("condalock.zig");
/// A program's output as plain lines.
pub const term = @import("term.zig");
pub const tab = @import("tab.zig");

pub const Shown = shown.Shown;
pub const Media = shown.Media;
pub const Shot = shown.Shot;
pub const Token = shown.Token;
pub const Fact = shown.Fact;
pub const Asset = shown.Asset;
pub const Tool = shown.Tool;
pub const FACT_KEYS = shown.FACT_KEYS;
pub const factRefusal = shown.factRefusal;
pub const WORDS_MAX = shown.WORDS_MAX;
pub const TOKENS_MAX = shown.TOKENS_MAX;
pub const SCREENSHOTS_MAX = shown.SCREENSHOTS_MAX;
pub const IMAGES_MAX = shown.IMAGES_MAX;
pub const TOOLS_MAX = shown.TOOLS_MAX;
pub const INCLUDES = shown.INCLUDES;
pub const VARIANTS = shown.VARIANTS;
pub const parse = parse_mod.parse;
pub const url = parse_mod.url;
pub const verify = write.verify;
pub const decide = write.decide;
pub const body = write.body;
pub const entryText = write.entryText;
pub const entryTextAlloc = write.entryTextAlloc;
pub const PREVIEW_KEY = listing.PREVIEW_KEY;
pub const entryFile = listing.entryFile;
pub const previewText = listing.previewText;
pub const readPreview = listing.readPreview;
pub const inert = inert_mod.inert;
pub const resolve = inert_mod.resolve;
pub const listed = inert_mod.listed;
pub const mediaKey = inert_mod.mediaKey;
pub const Fetched = view.Fetched;
pub const lines = inert_mod.lines;

/// The format version on line 1 (`schemify-index 1`).
pub const VERSION = 1;
/// Longest index text the app reads, bytes.
pub const TEXT_MAX: usize = 4 << 20;
/// Most entries of one index.
pub const ENTRIES_MAX = 1024;
/// Most releases one entry lists (rollback reaches the next older one).
pub const RELEASES_MAX = 8;
/// Most grants one release requests.
pub const GRANTS_MAX = 32;
/// Most revoked hashes, and most revoked commits.
pub const REVOKED_MAX = 4096;
/// Longest URL, summary, grant reason, caption or description, bytes.
pub const LINE_MAX = 512;
/// The fixed categories, in this order.
pub const CATEGORIES = [_][]const u8{
    "sizing", "simulation",    "layout", "interop",         "verification",
    "docs",   "agent",         "pdk",    "version-control", "dark",
    "light",  "high-contrast", "vscode",
};
/// The store index's public keys. Key 1 was made offline on 2026-11-30 with `store_sign keygen`
/// (the private half stays with the owner, never in a repository).
pub const KEYS: []const Key = &.{
    .{ .id = 1, .public = keyOf("8289e39a8a4d7fcf2e194149cdc23e5269a13c19bac861ad6c526b5be0591ce8") },
};

fn keyOf(comptime text: []const u8) [32]u8 {
    comptime {
        assert(text.len == 64);
        var out: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, text) catch unreachable;
        return out;
    }
}
/// The store's directory inside the state directory.
pub const DIR = "store";
/// The rollback mark inside `DIR`: the highest index serial accepted.
pub const MARK_FILE = "index.mark";
/// What the last index revoked, inside `DIR`: a module's 64 hex digits or a commit's 40 a line.
pub const REVOKED_FILE = "revoked";
/// What an image of a store README shows instead (markdown, muted).
pub const IMAGE_NOTE = "*Image not shown in the store*";
/// What a `plot` fence of a store README shows instead.
pub const PLOT_NOTE = "*Plot not shown in the store*";
/// Longest README the overlay renders, bytes.
pub const README_MAX: usize = 64 << 10;
/// The UI image name of a media file: this prefix and its sha256 in hex.
pub const MEDIA_KEY = "store:media:";
/// Largest icon, bytes.
pub const ICON_MAX: usize = 64 << 10;
/// An icon's side, px.
pub const ICON_PX: u32 = 256;
/// Largest banner, bytes.
pub const BANNER_MAX: usize = 512 << 10;
/// Largest screenshot or README image, bytes.
pub const SHOT_MAX: usize = 1 << 20;

/// What a package is; the loader enforces it.
pub const Kind = enum(u8) {
    plugin,
    theme,
    tool,
    pdk,

    /// The word in the file.
    pub fn name(k: Kind) []const u8 {
        const w = @tagName(k);
        assert(w.len >= 3);
        return w;
    }

    /// The kind a `kind` line's word names.
    pub fn fromWord(w: []const u8) ?Kind {
        const k = std.meta.stringToEnum(Kind, w) orelse return null;
        assert(std.mem.eql(u8, k.name(), w));
        return k;
    }
};

/// Where a release's bytes come from, pinned.
pub const Fetch = union(enum) {
    /// One release asset (`https://` or `file://`) and its sha256.
    url: struct { url: []const u8, sha256: [32]u8 },
    /// A repository at a commit (40 lowercase hex digits).
    git: struct { url: []const u8, commit: []const u8 },
};

/// One capability a release requests, and the publisher's one-line reason.
pub const Grant = struct { word: []const u8, reason: []const u8 };

/// One platform's archive of a program (`kind tool` entries that install a program): the
/// installer unpacks it into `<data>/tools/<name>-<version>/` and puts its `bin/` on `PATH`.
pub const Build = struct {
    os: []const u8,
    arch: []const u8,
    url: []const u8,
    sha256: [32]u8,
};
/// Most builds one release lists.
pub const BUILDS_MAX = 16;
/// Most programs a `source` build needs.
pub const NEEDS_MAX = 16;
/// The `os` words of a `build` line (`std.Target.Os.Tag` names), and its `arch` words.
pub const BUILD_OS = [_][]const u8{ "linux", "macos", "windows" };
/// `x86_64_v3` needs AVX2 and FMA, `x86_64_v4` AVX-512 (the psABI levels).
pub const BUILD_ARCH = [_][]const u8{ "x86_64", "x86_64_v3", "x86_64_v4", "aarch64" };

/// A program's source: an archive whose `schemify-build` builds it on this computer for this
/// CPU, and the programs that must be on PATH for it to try.
pub const SourceBuild = struct { url: []const u8, sha256: [32]u8, needs: []const []const u8 };

/// One version of an entry: its bytes, its requests in request order, its optional `asset`
/// line and the agent tools it exposes. `builds`: a program's per-platform archives; empty
/// for every other package (a `tool` entry with builds installs a program, without it a
/// wrapper).
pub const Release = struct {
    version: Version,
    fetch: Fetch,
    builds: []const Build = &.{},
    source: ?SourceBuild = null,
    grants: []const Grant = &.{},
    asset: ?Asset = null,
    tools: []const Tool = &.{},

    /// Whether it is a program: something installs from it (a wrapper's release lists neither).
    pub fn isProgram(r: *const Release) bool {
        return r.builds.len > 0 or r.source != null;
    }

    /// The build for platform (`os`, `arch`), if the release lists one.
    pub fn buildFor(r: *const Release, os: []const u8, arch: []const u8) ?*const Build {
        assert(r.builds.len <= BUILDS_MAX);
        for (r.builds) |*b| {
            if (std.mem.eql(u8, b.os, os) and std.mem.eql(u8, b.arch, arch)) return b;
        }
        return null;
    }
};

/// One package the index lists. `categories` are 1 to 4 of `CATEGORIES`; `releases` 1 to
/// `RELEASES_MAX`, versions strictly descending.
pub const Entry = struct {
    name: []const u8,
    publisher: []const u8,
    kind: Kind,
    license: []const u8,
    categories: []const []const u8,
    summary: []const u8,
    readme: ?[]const u8 = null,
    shown: Shown = .{},
    releases: []const Release,

    /// The release of `version`; a non-canonical `version` (`01.0.0`) names none.
    pub fn release(e: *const Entry, version: []const u8) ?*const Release {
        assert(e.releases.len <= RELEASES_MAX);
        const v = Version.parse(version) orelse return null;
        assert(version.len >= 5);
        for (e.releases) |*r| if (r.version.order(v) == .eq) return r;
        return null;
    }

    /// The newest release older than `version` (rollback's target).
    pub fn before(e: *const Entry, version: []const u8) ?*const Release {
        assert(e.releases.len <= RELEASES_MAX);
        const v = Version.parse(version) orelse return null;
        assert(version.len >= 5);
        for (e.releases) |*r| if (r.version.order(v) == .lt) return r;
        return null;
    }
};

/// An index whose signature and expiry checked out (or a preview's, unchecked). Days are
/// days since 1970-01-01 UTC; `expires_day` is the last valid one, inclusive.
pub const Index = struct {
    serial: u64,
    published_day: i32,
    expires_day: i32,
    /// Names strictly ascending.
    entries: []const Entry,
    /// Module sha256s that must not load, strictly ascending.
    revoked: []const [32]u8,
    /// Commits of git releases that must not load, strictly ascending: a package that ships no
    /// module of its own has no other identity.
    revoked_commits: []const [20]u8 = &.{},
    key: u8,

    /// The entry named `name` (binary search).
    pub fn entry(x: *const Index, name: []const u8) ?*const Entry {
        assert(x.entries.len <= ENTRIES_MAX);
        var lo: usize = 0;
        var hi: usize = x.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            assert(mid < x.entries.len);
            switch (std.mem.order(u8, x.entries[mid].name, name)) {
                .eq => return &x.entries[mid],
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }

    /// The last valid day as `YYYY-MM-DD`.
    pub fn expires(x: *const Index) [10]u8 {
        assert(x.published_day <= x.expires_day);
        return signed.ymd(x.expires_day);
    }
};

/// Why an index was refused.
pub const Error = union(enum) {
    /// Line `line` (1-based) is not what the format says: `what` names the field.
    malformed: signed.Malformed,
    /// Signed with a key this build does not trust.
    unknown_key: u8,
    /// The signature does not match: edited, or not genuine.
    bad_signature,
    /// Past its last valid day (the day, printed `YYYY-MM-DD`).
    expired: i32,
    /// Older than an index this machine already accepted (the highest serial seen).
    rollback: u64,

    /// The `Display` text, verbatim.
    pub fn format(e: Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (e) {
            .malformed => |m| {
                assert(m.line > 0);
                assert(m.what.len > 0);
                try w.print("index line {d}: expected {s}", .{ m.line, m.what });
            },
            .unknown_key => |id| try w.print(
                "the index is signed with key {d}, which this build does not trust",
                .{id},
            ),
            .bad_signature => try w.writeAll(
                "the index signature does not match: changed or not genuine",
            ),
            .expired => |d| try w.print(
                "the index expired on {s} (a stale or held-back copy)",
                .{&signed.ymd(d)},
            ),
            .rollback => |seen| try w.print(
                "the index is older than serial {d}, which this machine already saw",
                .{seen},
            ),
        }
    }
};

/// A refusal (reason in the caller's `*Error`) or no memory.
pub const Refused = error{ Refused, OutOfMemory };

/// Stores `e` in `out` and refuses.
pub fn fail(out: *Error, e: Error) error{Refused} {
    @branchHint(.cold);
    assert(e != .malformed or e.malformed.line > 0);
    out.* = e;
    assert(std.meta.activeTag(out.*) == std.meta.activeTag(e));
    return error.Refused;
}

/// Refuses line `line`, naming `what`.
pub fn bad(out: *Error, line: u32, what: []const u8) error{Refused} {
    assert(line > 0);
    assert(what.len > 0);
    return fail(out, .{ .malformed = .{ .line = line, .what = what } });
}
