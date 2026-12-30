//! The pure half of `schemify.pack.add`: the checks a package spec passes and the rows it becomes.
//! The Lua-facing readers (`pack_add`, `off_of`, `pack_spec`) live in the config's Lua layer and
//! call these.
//!
//! Memory: every row string, list and refusal text is allocated from the `arena` the caller passes;
//! nothing is freed here. Failure: a refusal is `table.Res(T).err`; only `error.OutOfMemory` is a
//! Zig error. No I/O: `$HOME` is a parameter.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const text = @import("../text/text.zig");
const table = @import("table.zig");

const PackSpec = table.PackSpec;
const Source = table.Source;
const Event = table.Event;
const Res = table.Res;

/// Longest package name, bytes.
pub const NAME_MAX = 64;
/// Longest grant or lazy command word, bytes.
pub const WORD_MAX = 128;
/// The fields a spec table may have.
const SPEC_FIELDS = [_][]const u8{
    "src",   "url",  "sha256", "path",  "builtin", "name", "rev",    "version",
    "grant", "fuel", "lazy",   "index", "enabled", "file", "bundle", "cmd",
    "event", "keys", "opts",
};
/// Smallest per-event fuel override.
pub const FUEL_MIN: i64 = 1_000_000;
/// Largest per-event fuel override.
pub const FUEL_MAX: i64 = 100_000_000_000;

/// When a spec's plugin loads: at one of these, or at its first use when it names none.
pub const Lazy = struct {
    cmd: []const []const u8 = &.{},
    event: []const Event = &.{},
    /// `lazy = false`: right after the window is up.
    eager: bool = false,
};

/// The string fields of an `index` spec. `sha256` counts only with `url`.
pub const IndexFields = struct {
    version: ?[]const u8 = null,
    rev: ?[]const u8 = null,
    src: ?[]const u8 = null,
    url: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

/// Non-empty, at most `max` bytes, no Unicode whitespace. `s` is valid UTF-8.
pub fn isWord(s: []const u8, max: usize) bool {
    assert(max > 0);
    const ok = s.len != 0 and s.len <= max and !text.unicode.hasWhitespace(s);
    assert(!ok or s.len <= max);
    return ok;
}

/// Whether `s` is 64 lowercase hex digits.
pub fn isSha256(s: []const u8) bool {
    return isHex(s, 64);
}

/// Whether `s` is `n` lowercase hex digits.
pub fn isHex(s: []const u8, n: usize) bool {
    assert(n > 0);
    if (s.len != n) return false;
    for (s) |b| if (!std.ascii.isDigit(b) and !(b >= 'a' and b <= 'f')) return false;
    return true;
}

/// Whether `v` is `x.y.z`: three non-empty runs of ASCII digits.
pub fn isVersion(v: []const u8) bool {
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, v, '.');
    while (it.next()) |p| {
        parts += 1;
        if (p.len == 0 or parts > 3) return false;
        for (p) |b| if (!std.ascii.isDigit(b)) return false;
    }
    assert(parts >= 1);
    return parts == 3;
}

/// Whether `k` is one of `SPEC_FIELDS`.
pub fn isSpecField(k: []const u8) bool {
    for (SPEC_FIELDS) |f| if (std.mem.eql(u8, f, k)) return true;
    return false;
}

/// The first grant that is not a word `bad grant `{g}`` refusal; null when all are.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn grantRefusal(arena: Allocator, grant: []const []const u8) !?[]const u8 {
    for (grant) |g| {
        if (!isWord(g, WORD_MAX)) return try std.fmt.allocPrint(arena, "bad grant `{s}`", .{g});
    }
    return null;
}

/// A Lua integer `fuel` as the row's value; null outside `[FUEL_MIN, FUEL_MAX]` (the caller's
/// refusal is "`fuel` must be a whole number in [10^6, 10^11]").
pub fn fuelOf(n: i64) ?u64 {
    if (n < FUEL_MIN or n > FUEL_MAX) return null;
    const f: u64 = @intCast(n);
    assert(f >= FUEL_MIN);
    return f;
}

pub fn badWords(arena: Allocator, key: []const u8) ![]const u8 {
    assert(std.mem.eql(u8, key, "cmd") or std.mem.eql(u8, key, "event"));
    return std.fmt.allocPrint(arena, "`{s}` must be a word or a list of words", .{key});
}

/// When a plugin loads, from its `cmd` and `event` strings (already read as strings by the Lua
/// layer): every one a word, events known. The event `load` is the start itself: with it the
/// package does not wait.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn lazyFrom(arena: Allocator, cmd: []const []const u8, events: []const []const u8) !Res(Lazy) {
    for (cmd) |w| if (!isWord(w, WORD_MAX)) return .{ .err = try badWords(arena, "cmd") };
    for (events) |w| if (!isWord(w, WORD_MAX)) return .{ .err = try badWords(arena, "event") };
    const event = try arena.alloc(Event, events.len);
    for (events, event) |w, *e| {
        e.* = Event.parse(w) orelse
            return .{ .err = try std.fmt.allocPrint(arena, "unknown event `{s}`", .{w}) };
    }
    if (std.mem.indexOfScalar(Event, event, .load) != null) return .{ .ok = .{ .eager = true } };
    return .{ .ok = .{ .cmd = cmd, .event = event } };
}

/// A `src` spec's git URL: a local repository path (`~/`, `./`, `../`) is expanded against
/// the config root (`expand`), any other URL is kept as written.
pub fn gitUrl(arena: Allocator, url: []const u8, root: ?[]const u8, home: ?[]const u8) ![]const u8 {
    const local = std.mem.startsWith(u8, url, "~/") or std.mem.startsWith(u8, url, "./") or
        std.mem.startsWith(u8, url, "../");
    if (!local) return url;
    const out = try expand(arena, url, root, home);
    assert(out.len != 0);
    return out;
}

/// The spec of index entry `name` at `f.version`, pinned by `src` + `rev` or `url` +
/// `sha256`, with `grant` (the store file's reader): the checks `schemify.pack.add` makes.
/// `f.path` must be null.
pub fn indexSpec(
    arena: Allocator,
    name: []const u8,
    f: IndexFields,
    grant: []const []const u8,
) !Res(PackSpec) {
    assert(f.path == null);
    if (try grantRefusal(arena, grant)) |e| return .{ .err = e };
    const source = switch (try indexSource(arena, f)) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    const spec = try named(arena, source, name, grant, null, .{});
    if (spec == .ok) assert(spec.ok.source == .index);
    return spec;
}

/// An `index` spec's source: `version` and the pin the index lists, `url` + `sha256` or `src` + a
/// commit `rev`.
pub fn indexSource(arena: Allocator, f: IndexFields) !Res(Source) {
    const version = f.version orelse return .{ .err = "an `index` spec needs `version`" };
    if (!isVersion(version)) return .{ .err = "`version` of an `index` spec is x.y.z" };
    const pins = "an `index` spec pins `url` + `sha256` or `src` + `rev`";
    var fetch: Source = undefined;
    if (f.src != null and f.url == null and f.path == null) {
        const commit = f.rev orelse "";
        if (f.rev == null or !isHex(commit, 40)) {
            return .{ .err = "an `index` spec's `src` needs a 40-hex commit `rev`" };
        }
        fetch = .{ .git = .{ .url = f.src.?, .rev = commit } };
    } else if (f.src == null and f.url != null and f.path == null) {
        const sha = f.sha256 orelse return .{ .err = pins };
        if (f.rev != null or !isHex(sha, 64)) return .{ .err = pins };
        fetch = .{ .url = .{ .url = f.url.?, .sha256 = sha } };
    } else return .{ .err = pins };
    assert(fetch == .git or fetch == .url);
    const boxed = try arena.create(Source);
    boxed.* = fetch;
    return .{ .ok = .{ .index = .{ .version = version, .fetch = boxed } } };
}

/// `~/x` against `home`, a relative path against the config `root`; `.` segments are dropped
/// lexically (the lockfile and `pack status` print the result), `..` is kept because only the
/// filesystem can resolve it past a symlink.
pub fn expand(arena: Allocator, p: []const u8, root: ?[]const u8, home: ?[]const u8) ![]const u8 {
    var joined = p;
    if (std.mem.startsWith(u8, p, "~/") and home != null) {
        joined = try join(arena, home.?, p[2..]);
    } else if (root) |r| {
        if (!std.mem.startsWith(u8, p, "/")) joined = try join(arena, r, p);
    }
    const clean = try components(arena, joined);
    assert(std.mem.indexOf(u8, clean, "/./") == null);
    assert(!std.mem.endsWith(u8, clean, "/."));
    return clean;
}

/// The spec with its name: `name`, else the source's last segment without `.git`/`.wasm`.
pub fn named(
    arena: Allocator,
    source: Source,
    name: ?[]const u8,
    grant: []const []const u8,
    fuel: ?u64,
    lazy: Lazy,
) !Res(PackSpec) {
    const n = name orelse defaultName(source);
    var ok = n.len != 0 and n.len <= NAME_MAX and !std.mem.eql(u8, n, ".") and
        !std.mem.eql(u8, n, "..");
    for (n) |b| ok = ok and (std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '-');
    if (!ok) {
        return .{
            .err = try std.fmt.allocPrint(arena, "bad package name `{s}` (give `name`)", .{n}),
        };
    }
    const spec: PackSpec = .{
        .name = n,
        .source = source,
        .grant = grant,
        .fuel = fuel,
        .lazy_command = lazy.cmd,
        .lazy_event = lazy.event,
        .eager = lazy.eager,
    };
    if (spec.fuel) |f| {
        assert(f >= FUEL_MIN);
        assert(f <= FUEL_MAX);
    }
    for (spec.grant) |g| assert(isWord(g, WORD_MAX));
    for (spec.lazy_command) |c| assert(isWord(c, WORD_MAX));
    return .{ .ok = spec };
}

// ---- private ----

/// `PathBuf::join`: an absolute `b` replaces `a`.
fn join(arena: Allocator, a: []const u8, b: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, b, "/") or a.len == 0) return b;
    if (std.mem.endsWith(u8, a, "/")) return std.mem.concat(arena, u8, &.{ a, b });
    const out = try std.mem.concat(arena, u8, &.{ a, "/", b });
    assert(out.len == a.len + b.len + 1);
    return out;
}

/// `Path::components().collect()`: repeated and trailing `/` and every `.` but a leading one
/// dropped.
fn components(arena: Allocator, p: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const absolute = std.mem.startsWith(u8, p, "/");
    if (absolute) try out.append(arena, '/');
    var it = std.mem.splitScalar(u8, p, '/');
    var first = true;
    while (it.next()) |seg| {
        defer first = false;
        if (seg.len == 0) continue;
        if (std.mem.eql(u8, seg, ".") and !(first and !absolute)) continue;
        if (out.items.len != 0 and out.items[out.items.len - 1] != '/') try out.append(arena, '/');
        try out.appendSlice(arena, seg);
    }
    assert(out.items.len <= p.len);
    return out.items;
}

/// The name a spec gets without `name`: the source's last `/`, `\` or `:` segment, without
/// `.git`/`.wasm`; a `file` is `<name>-<version>.schemify-plugin`.
fn defaultName(source: Source) []const u8 {
    const from: []const u8 = switch (source) {
        .git => |g| g.url,
        .url => |u| u.url,
        .path => |p| p,
        .index => "",
        .builtin => |b| b,
        .file => |f| fileStem(f.path),
    };
    const trimmed = std.mem.trimEnd(u8, from, "/\\");
    const at = std.mem.lastIndexOfAny(u8, trimmed, "/\\:");
    const last = if (at) |i| trimmed[i + 1 ..] else trimmed;
    const out = if (std.mem.endsWith(u8, last, ".git"))
        last[0 .. last.len - 4]
    else if (std.mem.endsWith(u8, last, ".wasm")) last[0 .. last.len - 5] else last;
    assert(out.len <= from.len);
    return out;
}

/// `<name>-<version>.schemify-plugin` → `<name>` (the file name's stem otherwise).
fn fileStem(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const f = if (slash) |i| path[i + 1 ..] else path;
    // `Path::file_name` is none for a `..` (or `.`) last component.
    if (std.mem.eql(u8, f, "..") or std.mem.eql(u8, f, ".")) return "";
    const suffix = ".schemify-plugin";
    const stem = if (std.mem.endsWith(u8, f, suffix)) f[0 .. f.len - suffix.len] else f;
    const dash = std.mem.lastIndexOfScalar(u8, stem, '-') orelse return stem;
    const v = stem[dash + 1 ..];
    if (v.len != 0 and std.ascii.isDigit(v[0])) return stem[0..dash];
    assert(stem.len <= f.len);
    return stem;
}

test "expand drops dot segments and joins home and root" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    try std.testing.expectEqualStrings("/h/x/y", try expand(ar, "~/x/./y/", null, "/h"));
    try std.testing.expectEqualStrings("~/x", try expand(ar, "~/x", null, null));
    try std.testing.expectEqualStrings("/cfg/a/../b", try expand(ar, "./a/../b", "/cfg", null));
    try std.testing.expectEqualStrings("./a", try expand(ar, "./a/.", null, null));
    try std.testing.expectEqualStrings("/abs", try expand(ar, "//abs", "/cfg", null));
}

test "names and index specs" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const git: Source = .{ .git = .{ .url = "https://e.org/x/paper.git/" } };
    try std.testing.expectEqualStrings(
        "paper",
        (try named(ar, git, null, &.{}, null, .{})).ok.name,
    );
    const file: Source = .{ .file = .{ .path = "/s/opamp-1.2.0.schemify-plugin", .sha256 = "" } };
    try std.testing.expectEqualStrings(
        "opamp",
        (try named(ar, file, null, &.{}, null, .{})).ok.name,
    );
    try std.testing.expectEqualStrings(
        "bad package name `` (give `name`)",
        (try named(ar, .{ .path = "/" }, null, &.{}, null, .{})).err,
    );
    const commit = "0123456789abcdef0123456789abcdef01234567";
    const ok = try indexSpec(ar, "t", .{ .version = "1.0.0", .src = "s", .rev = commit }, &.{});
    try std.testing.expectEqualStrings(commit, ok.ok.source.index.fetch.git.rev.?);
    const bad = try indexSpec(ar, "t", .{ .version = "1.0", .src = "s", .rev = commit }, &.{});
    try std.testing.expectEqualStrings("`version` of an `index` spec is x.y.z", bad.err);
    try std.testing.expect(isWord("read:project", WORD_MAX));
    try std.testing.expect(!isWord("a b", WORD_MAX));
    try std.testing.expectEqual(@as(?u64, null), fuelOf(999_999));
}
