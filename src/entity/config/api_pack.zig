//! `schemify.pack.add`: Lua spec tables -> validated `PackSpec` rows. A bad spec is one located
//! error request and is dropped; the others stay.

const std = @import("std");
const assert = std.debug.assert;

const lua = @import("lua.zig");
const table = @import("table.zig");
const pack = @import("pack.zig");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Cx = lua.Cx;
const H = lua.H;
const Host = api.Host;
const PackSpec = table.PackSpec;
const Res = table.Res;

/// `schemify.pack.add { spec, … }`, or one spec alone; the error that fails the call, or null.
pub fn packAdd(h: *Host, x: Cx) !?[]const u8 {
    const here = x.string(0) orelse "";
    const specs: H = 1;
    if (x.kind(specs) != .table) return try api.badArg(
        h.scratch,
        1,
        "add",
        "table",
        x.typeName(specs),
    );
    const listed = x.len(specs) orelse 0;
    // One spec without the list around it is that spec, not an empty list.
    const sources = [_][]const u8{ "src", "url", "path", "file", "builtin", "index" };
    const one = listed == 0 and for (sources) |k| {
        if (x.kind(x.field(specs, k)) != .nil) break true;
    } else false;
    const n = if (one) 1 else listed;
    var i: u64 = 1;
    while (i <= n) : (i += 1) {
        const m = x.mark();
        defer x.reset(m);
        const v = if (one) specs else x.index(specs, @intCast(i));
        var off = try offOf(h, x, v);
        if (off == .ok and off.ok != null and h.project) off = .{
            .err = "only your own config can turn a built-in off",
        };
        switch (off) {
            .ok => |name| if (name) |b| {
                if (h.store) |f| {
                    try f.turnOff(h.arena, try h.arena.dupe(u8, b), h.file);
                    continue;
                }
                const list = &h.t.builtins_off;
                var known = false;
                for (list.items) |o| known = known or std.mem.eql(u8, o, b);
                if (!known and list.items.len < table.PACKS_MAX) try list.append(
                    h.arena,
                    try h.arena.dupe(u8, b),
                );
                assert(list.items.len <= table.PACKS_MAX);
                continue;
            },
            .err => |e| {
                if (try bad(h, here, e)) |full| return full;
                continue;
            },
        }
        var spec = switch (try packSpec(h, x, v)) {
            .ok => |s| s,
            .err => |e| {
                if (try bad(h, here, e)) |full| return full;
                continue;
            },
        };
        spec.project = h.project;
        if (try putSpec(h, spec)) |full| return full;
        if (h.store) |f| { // turned off, it stays installed
            const on = x.field(v, "enabled");
            if (x.kind(on) == .boolean and !x.boolean(on)) {
                try f.turnOff(h.arena, spec.name, h.file);
            } else try f.at(h.arena, spec.name, h.file);
        }
    }
    const packs = h.t.packs.items;
    assert(packs.len <= table.PACKS_MAX);
    if (packs.len != 0) for (packs[0 .. packs.len - 1]) |p| assert(
        !std.mem.eql(u8, p.name, packs[packs.len - 1].name),
    );
    return null;
}

/// Queues `{here}pack spec: {e}` as an error request; the error that fails the call, or null.
fn bad(h: *Host, here: []const u8, e: []const u8) !?[]const u8 {
    const text = try std.fmt.allocPrint(h.scratch, "{s}pack spec: {s}", .{ here, e });
    return api.push(h, .{ .notify = .{ .level = .err, .text = text } });
}

fn putSpec(h: *Host, spec: PackSpec) !?[]const u8 {
    const packs = if (h.store) |f| &f.specs else &h.t.packs;
    for (packs.items) |*p| if (std.mem.eql(u8, p.name, spec.name)) {
        p.* = spec;
        return null;
    };
    if (packs.items.len >= table.PACKS_MAX) return "more than 128 packages";
    try packs.append(h.arena, spec);
    return null;
}

/// The built-in a spec turns off (`{ builtin = "<name>", enabled = false }`), or null.
fn offOf(h: *Host, x: Cx, v: H) !Res(?[]const u8) {
    assert(h.t.builtins_off.items.len <= table.PACKS_MAX);
    if (x.kind(v) != .table) return .{ .ok = null };
    const en = x.field(v, "enabled");
    switch (x.kind(en)) {
        .nil => return .{ .ok = null },
        .boolean => if (x.boolean(en)) return .{ .ok = null },
        else => return .{ .err = "`enabled` must be true or false" },
    }
    const b = x.field(v, "builtin");
    if (x.kind(b) != .string) {
        // The host's own file keeps the spec: it stays installed (`packAdd`).
        if (h.store != null) return .{ .ok = null };
        return .{ .err = "`enabled = false` turns off a `builtin` only" };
    }
    const name = switch (x.utf8(b)) {
        .ok => |s| s,
        else => return .{ .err = "string is not valid UTF-8" },
    };
    const it = x.pairs(v) orelse return .{ .err = try h.scratch.dupe(u8, x.lastError(true)) };
    var count: usize = 0;
    // bounded: one pass per pair of a Lua table (memory-capped); ends at `.end` or `.err`
    while (true) : (count += 1) switch (x.next(it)) {
        .pair => {},
        .end => break,
        .err => return .{ .err = try h.scratch.dupe(u8, x.lastError(true)) },
    };
    if (count != 2 and h.store == null) {
        return .{ .err = "`enabled = false` takes `builtin` and nothing else" };
    }
    if (!pack.isWord(name, pack.NAME_MAX)) return .{
        .err = try std.fmt.allocPrint(h.scratch, "bad built-in name `{s}`", .{name}),
    };
    return .{ .ok = name };
}

/// A string field: null when absent, its text (in the arena), or the refusal.
fn str(h: *Host, x: Cx, t: H, k: []const u8) !Res(?[]const u8) {
    const v = x.field(t, k);
    return switch (x.kind(v)) {
        .nil => .{ .ok = null },
        .string => switch (x.utf8(v)) {
            .ok => |s| .{ .ok = try h.arena.dupe(u8, s) },
            else => .{ .err = "string is not valid UTF-8" },
        },
        else => .{ .err = try std.fmt.allocPrint(h.scratch, "`{s}` must be a string", .{k}) },
    };
}

/// Every string field of a spec, read in this order.
const Strs = struct {
    src: ?[]const u8,
    url: ?[]const u8,
    path: ?[]const u8,
    builtin: ?[]const u8,
    rev: ?[]const u8,
    version: ?[]const u8,
    index: ?[]const u8,
    bundle: ?[]const u8,
};

fn readStrs(h: *Host, x: Cx, t: H) !Res(Strs) {
    var out: Strs = undefined;
    inline for (@typeInfo(Strs).@"struct".field_names) |k| {
        @field(out, k) = switch (try str(h, x, t, k)) {
            .ok => |v| v,
            .err => |e| return .{ .err = e },
        };
    }
    return .{ .ok = out };
}

/// Validates one spec; a bare string is `{ src = … }`.
fn packSpec(h: *Host, x: Cx, v: H) !Res(PackSpec) {
    assert(h.t.packs.items.len <= table.PACKS_MAX);
    const a = h.arena;
    if (x.kind(v) == .string) {
        const url = switch (x.utf8(v)) {
            .ok => |s| try a.dupe(u8, s),
            else => return .{ .err = "string is not valid UTF-8" },
        };
        return pack.named(a, .{ .git = .{ .url = url } }, null, &.{}, null, .{});
    }
    if (x.kind(v) != .table) return .{
        .err = try std.fmt.allocPrint(h.scratch, "a spec is a table, not {s}", .{x.typeName(v)}),
    };
    if (try unknownField(h, x, v)) |e| return .{ .err = e };
    const s = switch (try readStrs(h, x, v)) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    if (s.bundle) |b| if (!pack.isWord(b, pack.NAME_MAX)) return .{
        .err = "`bundle` is a bundle name",
    };
    var spec = switch (try sourced(h, x, v, s)) {
        .ok => |sp| sp,
        .err => |e| return .{ .err = e },
    };
    spec.bundle = s.bundle;
    return .{ .ok = spec };
}

/// The first key not in `SPEC_FIELDS`, as `unknown field {k}`.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
fn unknownField(h: *Host, x: Cx, v: H) !?[]const u8 {
    assert(x.kind(v) == .table);
    const it = x.pairs(v) orelse return try h.scratch.dupe(u8, x.lastError(true));
    // bounded: one pass per pair of a Lua table (memory-capped); ends at `.end` or `.err`
    while (true) {
        const m = x.mark();
        const p = switch (x.next(it)) {
            .pair => |p| p,
            .end => return null,
            .err => return try h.scratch.dupe(u8, x.lastError(true)),
        };
        const known = x.kind(p[0]) == .string and switch (x.utf8(p[0])) {
            .ok => |k| pack.isSpecField(k),
            else => false,
        };
        if (!known) {
            const shown = x.string(p[0]) orelse x.typeName(p[0]);
            return try std.fmt.allocPrint(h.scratch, "unknown field {s}", .{shown});
        }
        x.reset(m);
    }
}

const EXACTLY = "give exactly one of `src`, `url`, `path`, `file`, `builtin`";
const REV_GIT = "`rev`/`version` apply to `src` (git) only";
const BAD_SHA = "`sha256` must be 64 lowercase hex digits";

/// The spec's source and name, after its string fields are read.
fn sourced(h: *Host, x: Cx, v: H, s: Strs) !Res(PackSpec) {
    assert(x.kind(v) == .table);
    if (s.index) |index| {
        var sha: ?[]const u8 = null;
        if (s.url != null) switch (try str(h, x, v, "sha256")) {
            .ok => |o| sha = o,
            .err => |e| return .{ .err = e },
        };
        const f: pack.IndexFields = .{
            .version = s.version,
            .rev = s.rev,
            .src = s.src,
            .url = s.url,
            .sha256 = sha,
            .path = s.path,
        };
        return switch (try pack.indexSource(h.arena, f)) {
            .ok => |src| finish(h, x, v, src, index),
            .err => |e| .{ .err = e },
        };
    }
    const file = switch (try str(h, x, v, "file")) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    if (file) |f| return fileSpec(h, x, v, s, f);
    if (s.rev != null and s.version != null) return .{ .err = "give `rev` or `version`, not both" };
    const rev = s.rev orelse s.version;
    var n: u8 = 0;
    for ([_]?[]const u8{ s.src, s.url, s.path, s.builtin }) |o| n += @intFromBool(o != null);
    if (n != 1) return .{ .err = EXACTLY };
    const src = switch (try plainSource(h, x, v, s, rev)) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    };
    if (rev != null and src != .git) return .{ .err = REV_GIT };
    return finish(h, x, v, src, null);
}

/// A `file` spec: the package file and its sha256.
fn fileSpec(h: *Host, x: Cx, v: H, s: Strs, f: []const u8) !Res(PackSpec) {
    assert(x.kind(v) == .table);
    const other = s.src != null or s.url != null or s.path != null or s.builtin != null;
    if (other) return .{ .err = EXACTLY };
    if (s.rev != null or s.version != null) return .{ .err = REV_GIT };
    const sha = switch (try str(h, x, v, "sha256")) {
        .ok => |o| o orelse return .{ .err = "a `file` source needs `sha256`" },
        .err => |e| return .{ .err = e },
    };
    if (!pack.isSha256(sha)) return .{ .err = BAD_SHA };
    const path = try pack.expand(h.arena, f, h.root, h.home.home);
    return finish(h, x, v, .{ .file = .{ .path = path, .sha256 = sha } }, null);
}

/// The one source of `src`, `url`, `path` or `builtin` that `s` names.
fn plainSource(h: *Host, x: Cx, v: H, s: Strs, rev: ?[]const u8) !Res(table.Source) {
    const a = h.arena;
    assert(x.kind(v) == .table);
    if (s.src) |u| {
        const git = try pack.gitUrl(a, u, h.root, h.home.home);
        return .{ .ok = .{ .git = .{ .url = git, .rev = rev } } };
    }
    if (s.url) |u| {
        const sha = switch (try str(h, x, v, "sha256")) {
            .ok => |o| o orelse return .{ .err = "a `url` source needs `sha256`" },
            .err => |e| return .{ .err = e },
        };
        if (!pack.isSha256(sha)) return .{ .err = BAD_SHA };
        return .{ .ok = .{ .url = .{ .url = u, .sha256 = sha } } };
    }
    if (s.path) |p| return .{ .ok = .{ .path = try pack.expand(a, p, h.root, h.home.home) } };
    const b = s.builtin.?;
    if (!pack.isWord(b, pack.NAME_MAX)) {
        return .{ .err = try std.fmt.allocPrint(h.scratch, "bad built-in name `{s}`", .{b}) };
    }
    return .{ .ok = .{ .builtin = b } };
}

/// `named(source, name, grant, fuel, lazy)` with the evaluation order.
fn finish(h: *Host, x: Cx, v: H, src: table.Source, index_name: ?[]const u8) !Res(PackSpec) {
    assert(x.kind(v) == .table);
    const name = if (index_name) |n| n else switch (try str(h, x, v, "name")) {
        .ok => |n| n,
        .err => |e| return .{ .err = e },
    };
    const grant = switch (try grantOf(h, x, v)) {
        .ok => |g| g,
        .err => |e| return .{ .err = e },
    };
    const fv = x.field(v, "fuel");
    const fuel: ?u64 = switch (x.kind(fv)) {
        .nil => null,
        .integer => pack.fuelOf(x.int(fv)) orelse return .{
            .err = "`fuel` must be a whole number in [10^6, 10^11]",
        },
        else => return .{ .err = "`fuel` must be a whole number in [10^6, 10^11]" },
    };
    var lazy = switch (try lazyOf(h, x, v)) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    const keys = x.field(v, "keys");
    if (x.kind(keys) != .nil) lazy.cmd = switch (try keysOf(h, x, keys, lazy.cmd)) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };
    const spec = try pack.named(h.arena, src, name, grant, fuel, lazy);
    const opts = x.field(v, "opts");
    if (spec == .ok and x.kind(opts) != .nil) {
        if (try api.setOpts(h, x, spec.ok.name, opts)) |e| return .{ .err = e };
    }
    return spec;
}

/// `keys = { { "Ctrl+G", "gmid.open", desc = "…" }, … }`: binds each, as `schemify.keymap.set`
/// does; its command loads the plugin, after those of `cmd`.
fn keysOf(h: *Host, x: Cx, keys: H, cmd: []const []const u8) !Res([]const []const u8) {
    const shape = "`keys` is a list of `{ chord, command }`";
    if (x.kind(keys) != .table) return .{ .err = shape };
    const listed = x.len(keys) orelse return .{ .err = shape };
    const one = listed > 0 and x.kind(x.index(keys, 1)) == .string;
    const n = if (one) 1 else listed;
    if (n == 0 or n > table.PACKS_MAX) return .{ .err = shape };
    const out = try h.arena.alloc([]const u8, cmd.len + @as(usize, @intCast(n)));
    @memcpy(out[0..cmd.len], cmd);
    var len = cmd.len;
    var i: u64 = 1;
    while (i <= n) : (i += 1) {
        const m = x.mark();
        defer x.reset(m);
        const row = if (one) keys else x.index(keys, @intCast(i));
        if (x.kind(row) != .table) return .{ .err = shape };
        switch (try api.bind(h, x, .{ x.index(row, 1), x.index(row, 2), row })) {
            .ok => |to| if (to == .command) {
                out[len] = to.command;
                len += 1;
            },
            .err => |e| return .{ .err = e },
        }
    }
    return .{ .ok = out[0..len] };
}

fn grantOf(h: *Host, x: Cx, v: H) !Res([]const []const u8) {
    const g = x.field(v, "grant");
    const list: []const []const u8 = switch (x.kind(g)) {
        .nil => &.{},
        .table => try api.strings(h.arena, x, g) orelse return .{
            .err = "`grant` must be a list of strings",
        },
        else => return .{ .err = "`grant` must be a list of strings" },
    };
    if (try pack.grantRefusal(h.scratch, list)) |e| return .{ .err = e };
    return .{ .ok = list };
}

/// `cmd` and `event`, of the spec or of its `lazy` table; `lazy = false` waits for neither.
fn lazyOf(h: *Host, x: Cx, v: H) !Res(pack.Lazy) {
    const l = x.field(v, "lazy");
    const from = switch (x.kind(l)) {
        .nil => v,
        .table => l,
        .boolean => if (x.boolean(l)) v else return .{ .ok = .{ .eager = true } },
        else => return .{ .err = "`lazy` is true, false or a table of `cmd` and `event`" },
    };
    const cmd = switch (try words(h, x, from, "cmd")) {
        .ok => |w| w,
        .err => |e| return .{ .err = e },
    };
    const ev = switch (try words(h, x, from, "event")) {
        .ok => |w| w,
        .err => |e| return .{ .err = e },
    };
    return pack.lazyFrom(h.arena, cmd, ev);
}

/// `cmd = "x"` or `cmd = { "x", "y" }`: words of at most 128 bytes.
fn words(h: *Host, x: Cx, t: H, key: []const u8) !Res([]const []const u8) {
    const v = x.field(t, key);
    const bad_words = try pack.badWords(h.scratch, key);
    const list: []const []const u8 = switch (x.kind(v)) {
        .nil => &.{},
        .string => switch (x.utf8(v)) {
            .ok => |s| try h.arena.dupe([]const u8, &.{try h.arena.dupe(u8, s)}),
            else => return .{ .err = bad_words },
        },
        .table => try api.strings(h.arena, x, v) orelse return .{ .err = bad_words },
        else => return .{ .err = bad_words },
    };
    for (list) |w| if (!pack.isWord(w, pack.WORD_MAX)) return .{ .err = bad_words };
    return .{ .ok = list };
}
