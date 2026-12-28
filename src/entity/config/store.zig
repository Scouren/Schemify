//! The store file `lua/store.lua`: the specs the store installed, the built-ins turned off and the
//! bundles, one strict line each, read without running Lua and written back whole. Strings live in
//! the caller's arena; a bad line is one warning (`lua/store.lua:N: …`) and is skipped alone.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");

const pack = @import("pack.zig");
const settings = @import("settings.zig");
const table = @import("table.zig");

const Allocator = std.mem.Allocator;
const PackSpec = table.PackSpec;
const Source = table.Source;
const PACKS_MAX = table.PACKS_MAX;
const Res = table.Res;

/// The store file, relative to the config directory.
pub const FILE = "lua/store.lua";

/// One installed bundle: `-- bundle <name> <version> <location>`.
pub const Bundled = struct { name: []const u8, version: []const u8, from: []const u8 };

/// What the store file holds: names unique, at most `PACKS_MAX` of each; no `off` name is
/// also in `specs`.
pub const StoreFile = struct {
    specs: std.ArrayList(PackSpec) = .empty,
    off: std.ArrayList([]const u8) = .empty,
    bundles: std.ArrayList(Bundled) = .empty,
};

/// The writer's two header lines.
const HEADER = "-- Written by Schemify's store (Options -> Store). A spec of the same name in " ++
    "init.lua\n-- wins; this file is rewritten whole on every install.\n";
const OPEN = "schemify.pack.add{ { ";
const CLOSE = " } }";
const BUNDLE = "-- bundle ";
const SHAPE = "not `schemify.pack.add{ { index = …, version = …, … } }`";

const Line = union(enum) { spec: PackSpec, off: []const u8 };

const Fields = struct {
    index: ?[]const u8 = null,
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
    rev: ?[]const u8 = null,
    src: ?[]const u8 = null,
    url: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    builtin: ?[]const u8 = null,
    file: ?[]const u8 = null,
    path: ?[]const u8 = null,
    bundle: ?[]const u8 = null,
};

/// Reads a store file; a later line of a name replaces an earlier (spec and off included).
pub fn parse(arena: Allocator, src: []const u8, warnings: *std.ArrayList([]const u8)) !StoreFile {
    var f: StoreFile = .{};
    var it = text.lines.lines(src);
    var n: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        const line = text.unicode.trim(raw);
        if (std.mem.startsWith(u8, line, BUNDLE)) {
            switch (try bundleRow(arena, line[BUNDLE.len..])) {
                .ok => |b| if (!try putBundle(arena, &f, b)) try full(arena, warnings, n),
                .err => |e| try warn(arena, warnings, n, e),
            }
            continue;
        }
        if (line.len == 0 or std.mem.startsWith(u8, line, "--")) continue;
        switch (try specLine(arena, line)) {
            .ok => |l| if (!try put(arena, &f, l)) try full(arena, warnings, n),
            .err => |e| try warn(arena, warnings, n, e),
        }
    }
    assert(f.specs.items.len <= PACKS_MAX);
    assert(f.off.items.len <= PACKS_MAX);
    return f;
}

fn warn(arena: Allocator, w: *std.ArrayList([]const u8), n: usize, e: []const u8) !void {
    try w.append(arena, try std.fmt.allocPrint(arena, FILE ++ ":{d}: {s}", .{ n, e }));
}

fn full(arena: Allocator, w: *std.ArrayList([]const u8), n: usize) !void {
    try w.append(
        arena,
        try std.fmt.allocPrint(arena, FILE ++ ":{d}: more than {d} packages", .{ n, PACKS_MAX }),
    );
}

fn putBundle(arena: Allocator, f: *StoreFile, b: Bundled) !bool {
    for (f.bundles.items) |*x| if (std.mem.eql(u8, x.name, b.name)) {
        x.* = b;
        return true;
    };
    if (f.bundles.items.len >= PACKS_MAX) return false;
    try f.bundles.append(arena, b);
    return true;
}

/// Lays one line into `f`; false when the list is full.
fn put(arena: Allocator, f: *StoreFile, l: Line) !bool {
    assert(f.specs.items.len <= PACKS_MAX);
    switch (l) {
        .spec => |spec| {
            removeName([]const u8, &f.off, spec.name);
            for (f.specs.items) |*s| if (std.mem.eql(u8, s.name, spec.name)) {
                s.* = spec;
                return true;
            };
            if (f.specs.items.len >= PACKS_MAX) return false;
            try f.specs.append(arena, spec);
        },
        .off => |name| {
            removeName(PackSpec, &f.specs, name);
            for (f.off.items) |o| if (std.mem.eql(u8, o, name)) return true;
            if (f.off.items.len >= PACKS_MAX) return false;
            try f.off.append(arena, name);
        },
    }
    return true;
}

fn removeName(comptime T: type, list: *std.ArrayList(T), name: []const u8) void {
    var i: usize = 0;
    while (i < list.items.len) {
        const n = if (T == PackSpec) list.items[i].name else list.items[i];
        if (std.mem.eql(u8, n, name)) _ = list.orderedRemove(i) else i += 1;
    }
}

/// The file text: a header, the bundle rows sorted by name, then specs and offs merged and
/// sorted by name. Only the store writes it: a `url` spec or an unpinned git spec is a bug.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
pub fn write(gpa: Allocator, f: *const StoreFile, out: *std.ArrayList(u8)) !void {
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const start = out.items.len;
    try out.appendSlice(gpa, HEADER);
    const bundles = try scratch.dupe(Bundled, f.bundles.items);
    std.mem.sort(Bundled, bundles, {}, struct {
        fn lt(_: void, a: Bundled, b: Bundled) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    for (bundles) |b| {
        for ([_][]const u8{ b.name, b.version, b.from }) |x| assert(
            x.len != 0,
        );
        for ([_][]const u8{ b.name, b.version, b.from }) |x| assert(
            !text.unicode.hasWhitespace(x),
        );
        try out.print(gpa, BUNDLE ++ "{s} {s} {s}\n", .{ b.name, b.version, b.from });
    }
    const L = struct { name: []const u8, line: []const u8 };
    var lines: std.ArrayList(L) = .empty;
    try lines.ensureTotalCapacity(scratch, f.specs.items.len + f.off.items.len);
    for (f.specs.items) |*s| lines.appendAssumeCapacity(
        .{ .name = s.name, .line = try specText(scratch, s) },
    );
    for (f.off.items) |o| {
        var l: std.ArrayList(u8) = .empty;
        try l.appendSlice(scratch, "builtin = ");
        try settings.quote(scratch, &l, o);
        try l.appendSlice(scratch, ", enabled = false");
        lines.appendAssumeCapacity(.{ .name = o, .line = l.items });
    }
    std.mem.sort(L, lines.items, {}, struct {
        fn lt(_: void, a: L, b: L) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    for (lines.items) |l| {
        try out.appendSlice(gpa, OPEN);
        try out.appendSlice(gpa, l.line);
        try out.appendSlice(gpa, CLOSE ++ "\n");
    }
    const rows = f.specs.items.len + f.off.items.len + f.bundles.items.len;
    assert(std.mem.count(u8, out.items[start..], "\n") == rows + 2);
}

/// The fields of `s`'s line, between `OPEN` and `CLOSE`.
fn specText(a: Allocator, s: *const PackSpec) ![]const u8 {
    var l: std.ArrayList(u8) = .empty;
    switch (s.source) {
        .index => |i| {
            try kv(a, &l, "index = ", s.name);
            try kv(a, &l, ", version = ", i.version);
            switch (i.fetch.*) {
                .url => |u| {
                    try kv(a, &l, ", url = ", u.url);
                    try kv(a, &l, ", sha256 = ", u.sha256);
                },
                .git => |g| {
                    try kv(a, &l, ", src = ", g.url);
                    try kv(a, &l, ", rev = ", g.rev.?);
                },
                else => unreachable,
            }
        },
        .builtin => |b| {
            assert(std.mem.eql(u8, b, s.name));
            try kv(a, &l, "builtin = ", b);
        },
        .git => |g| {
            assert(g.rev != null);
            assert(pack.isHex(g.rev.?, 40));
            try kv(a, &l, "name = ", s.name);
            try kv(a, &l, ", src = ", g.url);
            try kv(a, &l, ", rev = ", g.rev.?);
        },
        .file => |fl| {
            try kv(a, &l, "name = ", s.name);
            try kv(a, &l, ", file = ", fl.path);
            try kv(a, &l, ", sha256 = ", fl.sha256);
        },
        .path => |p| {
            try kv(a, &l, "name = ", s.name);
            try kv(a, &l, ", path = ", p);
        },
        .url => unreachable,
    }
    if (s.bundle) |b| try kv(a, &l, ", bundle = ", b);
    if (s.grant.len != 0) {
        try l.appendSlice(a, ", grant = { ");
        for (s.grant, 0..) |g, i| {
            if (i != 0) try l.appendSlice(a, ", ");
            try settings.quote(a, &l, g);
        }
        try l.appendSlice(a, " }");
    }
    assert(l.items.len != 0);
    return l.items;
}

fn kv(a: Allocator, l: *std.ArrayList(u8), key: []const u8, v: []const u8) !void {
    try l.appendSlice(a, key);
    try settings.quote(a, l, v);
}

/// `<name> <version> <location>` after `BUNDLE`.
fn bundleRow(arena: Allocator, row: []const u8) !Res(Bundled) {
    const autocmd = @import("autocmd.zig");
    var it: autocmd.Words = .{ .s = row };
    var w: [3][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |x| : (n += 1) {
        if (n == 3) break;
        w[n] = x;
    }
    if (n != 3) return .{ .err = "a bundle row is `-- bundle <name> <version> <location>`" };
    if (!pack.isWord(w[0], pack.NAME_MAX) or !pack.isVersion(w[1])) {
        return .{ .err = try std.fmt.allocPrint(arena, "bad bundle `{s} {s}`", .{ w[0], w[1] }) };
    }
    return .{ .ok = .{ .name = w[0], .version = w[1], .from = w[2] } };
}

/// One line: `key = "string"` fields, `grant = { "a", "b" }` and `enabled = false`.
// tidy: allow-fn(allocation-in-loop, missing-reserve) error paths; grants counted as read
fn specLine(arena: Allocator, line: []const u8) !Res(Line) {
    assert(line.len != 0);
    if (!std.mem.startsWith(u8, line, OPEN) or !std.mem.endsWith(u8, line, CLOSE) or
        line.len < OPEN.len + CLOSE.len) return .{ .err = SHAPE };
    var rest = line[OPEN.len .. line.len - CLOSE.len];
    var f: Fields = .{};
    var off = false;
    var grant: std.ArrayList([]const u8) = .empty;
    // ponytail: at most 15 fields (12 strings + grant + enabled + slack); a field per loop.
    for (0..15) |_| {
        if (rest.len == 0) break;
        const eq = std.mem.indexOf(u8, rest, " = ") orelse return .{ .err = SHAPE };
        const key = rest[0..eq];
        const after = rest[eq + 3 ..];
        var next: []const u8 = undefined;
        if (std.mem.eql(u8, key, "grant")) {
            const bad = "`grant = { \"…\", … }`";
            if (!std.mem.startsWith(u8, after, "{ ")) return .{ .err = bad };
            const body = after[2..];
            const end = std.mem.indexOf(u8, body, " }") orelse return .{ .err = bad };
            var s = body[0..end];
            var k: usize = 0;
            while (stringEnd(s)) |e| : (k += 1) {
                if (k > PACKS_MAX) break;
                const g = try settings.unquote(arena, s[0..e]) orelse return .{
                    .err = "a grant is a quoted string",
                };
                try grant.append(arena, g);
                s = if (std.mem.startsWith(u8, s[e..], ", ")) s[e + 2 ..] else s[e..];
            }
            next = body[end + 2 ..];
        } else if (std.mem.eql(u8, key, "enabled")) {
            off = true;
            if (!std.mem.startsWith(u8, after, "false")) return .{ .err = "`enabled = false`" };
            next = after[5..];
        } else {
            const end = stringEnd(after) orelse return .{ .err = "a quoted string" };
            const v = try settings.unquote(arena, after[0..end]) orelse return .{
                .err = "a quoted string",
            };
            const slot = fieldSlot(&f, key) orelse return .{
                .err = try std.fmt.allocPrint(arena, "unknown field `{s}`", .{key}),
            };
            slot.* = v;
            next = after[end..];
        }
        rest = if (std.mem.startsWith(u8, next, ", ")) next[2..] else next;
        if (next.len != 0 and !std.mem.startsWith(u8, next, ", ")) return .{ .err = SHAPE };
    }
    if (rest.len != 0) return .{ .err = SHAPE };
    return finish(arena, &f, off, grant.items);
}

fn fieldSlot(f: *Fields, key: []const u8) ?*?[]const u8 {
    inline for (@typeInfo(Fields).@"struct".field_names) |name| {
        if (std.mem.eql(u8, key, name)) return &@field(f, name);
    }
    return null;
}

/// The checks after the fields are read.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
fn finish(arena: Allocator, f: *Fields, off: bool, grant: []const []const u8) !Res(Line) {
    assert(grant.len <= PACKS_MAX + 1);
    for (grant) |g| if (!pack.isWord(g, pack.WORD_MAX)) {
        return .{ .err = try std.fmt.allocPrint(arena, "bad grant `{s}`", .{g}) };
    };
    if (f.bundle) |b| if (!pack.isWord(b, pack.NAME_MAX)) return .{
        .err = "`bundle` is a bundle name",
    };
    if (f.builtin) |b| {
        f.builtin = null;
        return builtinLine(b, f, off, grant);
    }
    if (off) return .{ .err = "`enabled = false` turns off a `builtin` only" };
    const bundle = f.bundle;
    f.bundle = null;
    var spec: PackSpec = undefined;
    if (f.index) |name| {
        const url = f.url;
        const sha = if (url != null) f.sha256 else null;
        const r = try pack.indexSpec(
            arena,
            name,
            .{
                .version = f.version,
                .rev = f.rev,
                .src = f.src,
                .url = url,
                .sha256 = sha,
            },
            grant,
        );
        spec = switch (r) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
    } else {
        spec = switch (try localSpec(arena, f, grant)) {
            .ok => |s| s,
            .err => |e| return .{ .err = e },
        };
    }
    spec.bundle = bundle;
    return .{ .ok = .{ .spec = spec } };
}

/// A `builtin = "<name>"` line: its grants, or `enabled = false` alone.
fn builtinLine(b: []const u8, f: *const Fields, off: bool, grant: []const []const u8) Res(Line) {
    var pinned = false;
    inline for (@typeInfo(Fields).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "builtin")) pinned = pinned or @field(f, name) != null;
    }
    if (pinned or !pack.isWord(b, pack.NAME_MAX)) return .{
        .err = "a `builtin` line is `builtin = \"<name>\"` and its grants",
    };
    if (off) {
        if (grant.len != 0) return .{ .err = "`enabled = false` takes `builtin` and nothing else" };
        return .{ .ok = .{ .off = b } };
    }
    return .{ .ok = .{ .spec = .{ .name = b, .source = .{ .builtin = b }, .grant = grant } } };
}

/// A `name = "<n>"` line the store wrote for a pinned `src`, a `file` or a bundle's `path`.
fn localSpec(arena: Allocator, f: *Fields, grant: []const []const u8) !Res(PackSpec) {
    const name = f.name orelse return .{ .err = "no `index` or `name`" };
    if (!pack.isWord(name, pack.NAME_MAX)) return .{
        .err = try std.fmt.allocPrint(arena, "bad package name `{s}`", .{name}),
    };
    if (f.version != null or f.url != null) return .{
        .err = "`version` and `url` belong to an `index` spec",
    };
    const which = "give one of `src` + `rev`, `file` + `sha256`, an absolute `path`";
    var source: Source = undefined;
    if (f.src != null and f.file == null and f.path == null) {
        const rev = f.rev;
        f.rev = null;
        if (rev == null or !pack.isHex(rev.?, 40)) return .{
            .err = "a store `src` spec needs a 40-hex commit `rev`",
        };
        source = .{ .git = .{ .url = f.src.?, .rev = rev } };
    } else if (f.src == null and f.file != null and f.path == null) {
        const sha = f.sha256;
        f.sha256 = null;
        if (sha == null or !pack.isSha256(sha.?)) return .{
            .err = "a `file` spec needs its `sha256`",
        };
        source = .{ .file = .{ .path = f.file.?, .sha256 = sha.? } };
    } else if (f.src == null and f.file == null and f.path != null and std.mem.startsWith(
        u8,
        f.path.?,
        "/",
    )) {
        source = .{ .path = f.path.? };
    } else return .{ .err = which };
    if (f.rev != null or f.sha256 != null) return .{
        .err = "`rev` goes with `src`, `sha256` with `file`",
    };
    assert(name.len != 0);
    return .{ .ok = .{ .name = name, .source = source, .grant = grant } };
}

/// The byte just past the quoted string `s` starts with.
fn stringEnd(s: []const u8) ?usize {
    if (s.len == 0 or s[0] != '"') return null;
    var i: usize = 1;
    while (i < s.len) {
        switch (s[i]) {
            '\\' => i += 2,
            '"' => return i + 1,
            else => i += 1,
        }
    }
    return null;
}

test "the last line of a built-in decides" {
    var a_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a_state.deinit();
    const a = a_state.allocator();
    const on = "schemify.pack.add{ { builtin = \"gmid\" } }";
    const off = "schemify.pack.add{ { builtin = \"gmid\", enabled = false } }";
    var w: std.ArrayList([]const u8) = .empty;
    const f1 = try parse(a, on ++ "\n" ++ off ++ "\n", &w);
    try std.testing.expectEqual(0, f1.specs.items.len);
    try std.testing.expectEqualStrings("gmid", f1.off.items[0]);
    const f2 = try parse(a, off ++ "\n" ++ on ++ "\n", &w);
    try std.testing.expectEqual(0, f2.off.items.len);
    try std.testing.expectEqualStrings("gmid", f2.specs.items[0].source.builtin);
    try std.testing.expectEqual(0, w.items.len);
}

test "a bad line is skipped alone with its number" {
    var a_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a_state.deinit();
    const a = a_state.allocator();
    const c40 = "0123456789abcdef0123456789abcdef01234567";
    const good = "schemify.pack.add{ { index = \"t\", version = \"1.0.0\", src = " ++
        "\"https://e.org/t\", rev = \"" ++ c40 ++ "\" } }";
    const bads = [_][]const u8{
        "os.execute('rm -rf /')",
        "schemify.pack.add{ { index = \"t\", version = \"1.0\", src = " ++
            "\"https://e.org/t\", rev = \"" ++ c40 ++ "\" } }",
        "schemify.pack.add{ { index = \"t\", version = \"1.0.0\", src = " ++
            "\"https://e.org/t\", rev = \"main\" } }",
        "schemify.pack.add{ { index = \"t\", version = \"1.0.0\", url = " ++
            "\"https://e.org/t.wasm\" } }",
        "schemify.pack.add{ { index = \"t\", version = \"1.0.0\", path = \"/tmp\" } }",
        "schemify.pack.add{ { index = \"t\", version = \"1.0.0\", src = " ++
            "\"https://e.org/t\", rev = \"" ++ c40 ++ "\", grant = { \"a b\" } } }",
        "schemify.pack.add{ { index = \"t\", version = \"1.0.0\", enabled = false } }",
        "schemify.pack.add{ { builtin = \"gmid\", enabled = true } }",
        "schemify.pack.add{ { builtin = \"gmid\", enabled = false, grant = { \"a\" } } }",
        "schemify.pack.add{ { builtin = \"gmid\", version = \"1.0.0\" } }",
        "schemify.pack.add{ { builtin = \"a b\" } }",
        "schemify.pack.add{ { name = \"g\", src = \"https://e.org/g\", rev = \"v1.0.0\" } }",
        "schemify.pack.add{ { name = \"f\", file = \"/x/f.schemify-plugin\" } }",
        "schemify.pack.add{ { name = \"p\", path = \"relative/p\" } }",
        "schemify.pack.add{ { name = \"u\", url = \"https://e.org/u.wasm\", sha256 = \"ab\" } }",
        "schemify.pack.add{ { name = \"g\", src = \"https://e.org/g\", rev = \"" ++ c40 ++ "\", bundle = \"a b\" } }",
        "-- bundle acme 1.0 https://e.org/b.bundle",
        "-- bundle acme 1.0.0",
    };
    for (bads) |bad| {
        var w: std.ArrayList([]const u8) = .empty;
        const src = try std.mem.concat(a, u8, &.{ "-- c\n", bad, "\n", good, "\n" });
        const f = try parse(a, src, &w);
        try std.testing.expectEqual(1, f.specs.items.len);
        try std.testing.expectEqual(0, f.off.items.len);
        try std.testing.expectEqual(0, f.bundles.items.len);
        try std.testing.expectEqual(1, w.items.len);
        try std.testing.expect(std.mem.startsWith(u8, w.items[0], "lua/store.lua:2: "));
    }
}
