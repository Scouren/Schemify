//! The organisation's policy: the admin's file (`PATH`, read by the interactor; fail closed on a
//! bad file) parsed into `Policy`, the checks the editor and the store make (`allows*`,
//! `lockReason`, `checkOpt`, `rewrite`) and `impose`, which lays it over a config table. Lists are
//! allowlists: empty allows everything. Strings live in the arena given to `parse`.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");

const options = @import("options.zig");
const settings = @import("settings.zig");
const table = @import("table.zig");

const Allocator = std.mem.Allocator;
const OPTIONS = options.OPTIONS;
const OptValue = options.OptValue;
const List = std.ArrayList([]const u8);

/// Where the app reads the policy on Linux and the BSDs (the admin's, never the user's).
pub const PATH_UNIX = "/etc/schemify/policy";
/// Where the app reads the policy on macOS.
pub const PATH_MACOS = "/Library/Application Support/Schemify/policy";
/// Where the app reads the policy on Windows.
pub const PATH_WINDOWS = "C:\\ProgramData\\Schemify\\policy";
/// The format version on the first line (`schemify-policy 1`).
pub const VERSION = 1;
/// Lines one policy file may hold.
pub const LINES_MAX = 4096;
const ORG_REASON = "set by your organisation's policy";
const KINDS = [_][]const u8{ "plugin", "theme", "tool", "pdk" };
const SOURCES = [_][]const u8{ "builtin", "index", "git", "url", "path", "file", "bundle" };

/// A forced user-only option.
const Forced = struct { row: usize, value: OptValue };
/// A URL prefix rewrite.
const Mirror = struct { from: []const u8, to: []const u8 };

/// An organisation's policy. Default-initialised allows everything (no file).
pub const Policy = struct {
    publishers: List = .empty,
    kinds: List = .empty,
    grants: List = .empty,
    sources: List = .empty,
    agent: bool = true,
    forced: std.ArrayList(Forced) = .empty,
    mirrors: std.ArrayList(Mirror) = .empty,
    bundles: List = .empty,

    /// Reads a policy file: the policy, or `line N: …` for the first bad line.
    // tidy: allow-fn(allocation-in-loop) error path: one message, then return
    pub fn parse(arena: Allocator, src: []const u8, build: options.Build) !table.Res(Policy) {
        var p: Policy = .{};
        var it = text.lines.lines(src);
        const first = if (it.next()) |l| text.unicode.trim(l) else null;
        if (first == null or !std.mem.eql(u8, first.?, "schemify-policy 1")) {
            return .{ .err = "line 1: expected `schemify-policy 1`" };
        }
        var n: usize = 1;
        while (it.next()) |raw| {
            n += 1;
            if (n > LINES_MAX) return .{
                .err = try std.fmt.allocPrint(
                    arena,
                    "line {d}: more than {d} lines",
                    .{ n, LINES_MAX },
                ),
            };
            const cut = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
            const ln = text.unicode.trim(cut);
            if (ln.len == 0) continue;
            const sp = std.mem.indexOfScalar(u8, ln, ' ');
            const word = if (sp) |i| ln[0..i] else ln;
            const rest = if (sp) |i| text.unicode.trim(ln[i + 1 ..]) else "";
            if (try p.line(arena, word, rest, build)) |e| {
                return .{ .err = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ n, e }) };
            }
        }
        for (p.forced.items) |f| assert(OPTIONS[f.row].user_only);
        return .{ .ok = p };
    }

    /// Whether a store package of `publisher` and `kind` requesting `grants` may install;
    /// null, or the organisation's reason.
    pub fn allowsPackage(
        p: *const Policy,
        arena: Allocator,
        publisher: []const u8,
        kind: []const u8,
        grants: []const []const u8,
    ) !?[]const u8 {
        assert(p.forced.items.len <= OPTIONS.len);
        if (!allowed(p.publishers.items, publisher)) {
            return try std.fmt.allocPrint(
                arena,
                "your organisation's policy does not allow packages from {s}",
                .{publisher},
            );
        }
        if (!allowed(p.kinds.items, kind)) {
            return try std.fmt.allocPrint(
                arena,
                "your organisation's policy does not allow {s} packages",
                .{kind},
            );
        }
        var denied: std.ArrayList(u8) = .empty;
        for (grants) |g| {
            if (p.allowsGrant(g)) continue;
            if (denied.items.len != 0) try denied.appendSlice(arena, ", ");
            try denied.appendSlice(arena, g);
        }
        if (denied.items.len == 0) return null;
        return try std.fmt.allocPrint(
            arena,
            "your organisation's policy does not allow the permission {s}",
            .{denied.items},
        );
    }

    /// Whether capability `g` may be granted.
    pub fn allowsGrant(p: *const Policy, g: []const u8) bool {
        return allowed(p.grants.items, g);
    }

    /// Whether packages of source `word` may load.
    pub fn allowsSource(p: *const Policy, word: []const u8) bool {
        return allowed(p.sources.items, word);
    }

    /// Whether a bundle read from `from` may install its members (a `#<rev>` is ignored).
    pub fn allowsBundle(p: *const Policy, from: []const u8) bool {
        const bare = from[0 .. std.mem.indexOfScalar(u8, from, '#') orelse from.len];
        var listed = p.bundles.items.len == 0;
        for (p.bundles.items) |b| listed = listed or std.mem.eql(
            u8,
            b,
            from,
        ) or std.mem.eql(u8, b, bare);
        return p.allowsSource("bundle") and listed;
    }

    /// Whether a package of source `word` may load: its source is allowed, or it came in a
    /// bundle read from an approved location.
    pub fn allowsFrom(p: *const Policy, word: []const u8, bundle: ?[]const u8) bool {
        if (p.allowsSource(word)) return true;
        return if (bundle) |b| p.allowsBundle(b) else false;
    }

    /// Whether the policy fixes option `row`.
    pub fn locks(p: *const Policy, row: usize) bool {
        return p.lockReason(row) != null;
    }

    /// Why option `row` is fixed, as the settings overlay shows it.
    pub fn lockReason(p: *const Policy, row: usize) ?[]const u8 {
        assert(row < OPTIONS.len);
        return if (p.forcedValue(row) != null) ORG_REASON else null;
    }

    /// Whether option `row` may take `value`: null, or `"{key}: {why}"`.
    pub fn checkOpt(p: *const Policy, arena: Allocator, row: usize, value: OptValue) !?[]const u8 {
        assert(row < OPTIONS.len);
        const forced = p.forcedValue(row) orelse return null;
        if (forced.eql(value)) return null;
        return try std.fmt.allocPrint(arena, "{s}: {s}", .{ OPTIONS[row].key, ORG_REASON });
    }

    /// `url` with the first `mirror` prefix it starts with replaced.
    pub fn rewrite(p: *const Policy, arena: Allocator, u: []const u8) ![]const u8 {
        for (p.mirrors.items) |m| {
            if (std.mem.startsWith(u8, u, m.from)) return try std.mem.concat(
                arena,
                u8,
                &.{ m.to, u[m.from.len..] },
            );
        }
        return u;
    }

    /// `spec`'s download URL (an `index` spec's fetch) through `rewrite`.
    pub fn rewriteSpec(p: *const Policy, arena: Allocator, spec: *table.PackSpec) !void {
        const idx = switch (spec.source) {
            .index => |i| i,
            else => return,
        };
        const fetch = try arena.create(table.Source);
        fetch.* = idx.fetch.*;
        switch (fetch.*) {
            .url => |*u| u.url = try p.rewrite(arena, u.url),
            .git => |*g| g.url = try p.rewrite(arena, g.url),
            else => {},
        }
        spec.source.index.fetch = fetch;
    }

    /// Lays the policy over `t`; appends one note per change to the user's config.
    // tidy: allow-fn(allocation-in-loop) error path: one message, then return
    pub fn impose(p: *const Policy, arena: Allocator, t: *table.Table, notes: *List) !void {
        assert(p.forced.items.len <= OPTIONS.len);
        for (0..OPTIONS.len) |row| {
            const v = p.forcedValue(row) orelse continue;
            if (!t.opts.get(row).eql(v)) t.opts.set(row, v);
        }
        const before = t.packs.items.len;
        try p.filterPacks(arena, &t.packs, t.bundles.items, notes);
        t.opts.assertInDomain();
        assert(t.packs.items.len <= before);
    }

    /// Drops from `packs` every package whose source the policy does not allow (a member of
    /// an approved bundle of `bundles` stays) and withholds the grants it does not allow; one
    /// note per change.
    // tidy: allow-fn(allocation-in-loop) error path: one message, then return
    pub fn filterPacks(
        p: *const Policy,
        arena: Allocator,
        packs: *std.ArrayList(table.PackSpec),
        bundles: []const table.BundleRow,
        notes: *List,
    ) !void {
        const before = packs.items.len;
        var kept: usize = 0;
        for (packs.items) |pk| {
            var from: ?[]const u8 = null;
            if (pk.bundle) |b| for (bundles) |x| {
                if (from == null and std.mem.eql(u8, x.name, b)) from = x.location;
            };
            if (p.allowsFrom(pk.source.word(), from)) {
                packs.items[kept] = pk;
                kept += 1;
            } else {
                try notes.append(
                    arena,
                    try std.fmt.allocPrint(
                        arena,
                        "{s}: not loaded: your organisation's policy does not allow {s} packages",
                        .{ pk.name, pk.source.word() },
                    ),
                );
            }
        }
        packs.shrinkRetainingCapacity(kept);
        for (packs.items) |*pk| try p.stripGrants(arena, pk, notes);
        assert(packs.items.len <= before);
    }

    const Word = enum {
        publisher,
        kind,
        grant,
        source,
        agent,
        force,
        mirror,
        bundle,
    };

    fn line(
        p: *Policy,
        arena: Allocator,
        word: []const u8,
        rest: []const u8,
        build: options.Build,
    ) !?[]const u8 {
        assert(word.len != 0);
        const w = std.meta.stringToEnum(Word, word) orelse {
            return try std.fmt.allocPrint(arena, "unknown word `{s}`", .{word});
        };
        const one_ok = rest.len != 0 and !text.unicode.hasWhitespace(rest);
        const what: []const u8 = switch (w) {
            .publisher => "publisher",
            .kind => "kind",
            .grant => "capability",
            .source => "source",
            .bundle => "bundle location",
            else => "",
        };
        if (what.len != 0 and !one_ok) {
            return try std.fmt.allocPrint(arena, "{s}: one {s}", .{ word, what });
        }
        switch (w) {
            .publisher => try p.publishers.append(arena, rest),
            .grant => try p.grants.append(arena, rest),
            .bundle => try p.bundles.append(arena, rest),
            .kind => return p.inList(arena, &p.kinds, rest, &KINDS),
            .source => return p.inList(arena, &p.sources, rest, &SOURCES),
            .agent => {
                // `agent deny|ask <pattern>`: a tool rule, read by the harness.
                const rule = std.mem.startsWith(u8, rest, "deny ") or
                    std.mem.startsWith(u8, rest, "ask ");
                if (rule) return null;
                const on = std.mem.eql(u8, rest, "on");
                if (!on and !std.mem.eql(u8, rest, "off")) return "agent: on or off";
                p.agent = on;
            },
            .force => return p.force(arena, rest, build),
            .mirror => return p.mirror(arena, rest, build),
        }
        return null;
    }

    /// `kind` / `source` lines: one word of `words`.
    fn inList(
        p: *Policy,
        arena: Allocator,
        list: *List,
        v: []const u8,
        words: []const []const u8,
    ) !?[]const u8 {
        assert(words.len != 0);
        assert(p.forced.items.len <= OPTIONS.len);
        for (words) |k| if (std.mem.eql(u8, k, v)) {
            try list.append(arena, v);
            return null;
        };
        const joined = try std.mem.join(arena, " ", words);
        return try std.fmt.allocPrint(arena, "{s}: one of {s}", .{ v, joined });
    }

    /// `mirror <from> <to>`.
    fn mirror(p: *Policy, arena: Allocator, rest: []const u8, build: options.Build) !?[]const u8 {
        const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse {
            return "mirror: <from-prefix> <to-prefix>";
        };
        const from = text.unicode.trim(rest[0..sp]);
        const to = text.unicode.trim(rest[sp + 1 ..]);
        const f = url(from, build) orelse return try notUrl(arena, from);
        const t = url(to, build) orelse return try notUrl(arena, to);
        try p.mirrors.append(arena, .{ .from = f, .to = t });
        assert(p.mirrors.items.len != 0);
        return null;
    }

    fn force(p: *Policy, arena: Allocator, rest: []const u8, build: options.Build) !?[]const u8 {
        const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return "force: <option> <value>";
        const key = rest[0..sp];
        const row = options.find(key) orelse return try std.fmt.allocPrint(
            arena,
            "force: no option {s}",
            .{key},
        );
        const spec = OPTIONS[row];
        if (!spec.user_only) return try std.fmt.allocPrint(
            arena,
            "force: {s} is not a user-only option",
            .{key},
        );
        const v = settings.value(text.unicode.trim(rest[sp + 1 ..]), spec.kind, build) orelse
            return try std.fmt.allocPrint(arena, "force: {s}: a bad value", .{key});
        var i: usize = 0;
        while (i < p.forced.items.len) {
            if (p.forced.items[i].row == row) _ = p.forced.orderedRemove(i) else i += 1;
        }
        try p.forced.append(arena, .{ .row = row, .value = v });
        assert(OPTIONS[row].user_only);
        return null;
    }

    /// The value the file's `force` gives option `row`.
    fn forcedValue(p: *const Policy, row: usize) ?OptValue {
        for (p.forced.items) |f| if (f.row == row) {
            assert(OPTIONS[row].user_only);
            return f.value;
        };
        return null;
    }

    /// Withholds from `pk` every grant the policy does not allow, with a note.
    fn stripGrants(p: *const Policy, arena: Allocator, pk: *table.PackSpec, notes: *List) !void {
        const before = pk.grant.len;
        var keep: List = .empty;
        var drop: List = .empty;
        for (pk.grant) |g| try (if (p.allowsGrant(g)) &keep else &drop).append(arena, g);
        if (drop.items.len != 0) {
            const joined = try std.mem.join(arena, ", ", drop.items);
            try notes.append(
                arena,
                try std.fmt.allocPrint(
                    arena,
                    "{s}: withheld by your organisation's policy: {s}",
                    .{ pk.name, joined },
                ),
            );
            pk.grant = keep.items;
        }
        assert(keep.items.len + drop.items.len == before);
    }
};

fn notUrl(arena: Allocator, u: []const u8) ![]const u8 {
    assert(u.len < std.math.maxInt(usize));
    return std.fmt.allocPrint(arena, "{s}: an https:// or file:// URL", .{u});
}

/// Whether `v` is in the allowlist `list` (empty: everything).
fn allowed(list: []const []const u8, v: []const u8) bool {
    if (list.len == 0) return true;
    for (list) |x| if (std.mem.eql(u8, x, v)) return true;
    return false;
}

/// `u` when it is a non-empty option URL.
fn url(u: []const u8, build: options.Build) ?[]const u8 {
    const v = options.urlValue(u, build) orelse return null;
    if (v.name.len == 0) return null;
    assert(v == .name);
    return v.name;
}
