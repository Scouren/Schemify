//! The settings files: `lua/settings.lua` of the user and of a project, a strict subset of Lua
//! (`schemify.opt.<key> = <literal>` per line) read without running it. Text in -> `Settings` (key
//! -> literal, sorted, unique, <= `ROWS_MAX`) out, and back; and `Layer`, who assigned an option
//! (default < user settings < user Lua < project settings < project Lua).
//!
//! Strings are allocated with the arena the caller passes; a bad line is one warning and is
//! skipped alone.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");

const options = @import("options.zig");
const table = @import("table.zig");

const Allocator = std.mem.Allocator;
const OPTIONS = options.OPTIONS;
const OptKind = options.OptKind;
const OptValue = options.OptValue;
const Build = options.Build;
const USER_LAYERS = table.USER_LAYERS;

/// The settings file, relative to its scope's directory.
pub const FILE = "lua/settings.lua";
/// Most plugin option keys one table holds.
const PLUGIN_OPTS_MAX = 256;
/// Most rows of one settings file: every core option plus the plugin keys.
pub const ROWS_MAX = OPTIONS.len + PLUGIN_OPTS_MAX;
/// The writer's two header lines.
const HEADER = "-- Written by Schemify's settings editor (Ctrl+,). Set an option in " ++
    "init.lua to\n" ++
    "-- override it there; other lines you write here stay as they are.\n";
/// Longest string value, bytes.
pub const TEXT_MAX = 4096;

/// Who assigned an option, lowest precedence first.
pub const Layer = enum(u3) {
    default,
    user_settings,
    user,
    project_settings,
    project,

    /// The bit index of this layer in `Table.opts_src` (never for `.default`).
    pub fn bit(l: Layer) usize {
        assert(l != .default);
        const i: usize = @backingInt(l) - 1;
        assert(i < 4);
        return i;
    }

    /// Rust's `Debug` name.
    pub fn debugName(l: Layer) []const u8 {
        const names = [_][]const u8{
            "Default", "UserSettings", "User", "ProjectSettings", "Project",
        };
        return names[@backingInt(l)];
    }
};

/// Which settings file the overlay edits.
pub const Scope = enum(u1) {
    user,
    project,

    /// The layer this scope's settings file fills.
    pub fn layer(s: Scope) Layer {
        return if (s == .user) .user_settings else .project_settings;
    }

    /// The Lua layer that overrides this scope's file.
    pub fn lua(s: Scope) Layer {
        return if (s == .user) .user else .project;
    }
};

/// One plugin option assignment: `schemify.opt["<plugin>.<key>"] = <literal>`.
pub const PluginOpt = struct {
    key: []const u8,
    /// Never `.default`.
    layer: Layer,
    literal: []const u8,
};

/// One settings file: rows sorted by key, keys unique, at most `ROWS_MAX`.
pub const Settings = struct {
    keys: std.ArrayList([]const u8) = .empty,
    literals: std.ArrayList([]const u8) = .empty,

    /// Reads a settings file; one `lua/settings.lua:N: …` warning per skipped line.
    // tidy: allow-fn(allocation-in-loop) error path: one message, then return
    pub fn parse(
        arena: Allocator,
        src: []const u8,
        build: Build,
        warnings: *std.ArrayList([]const u8),
    ) !Settings {
        var s: Settings = .{};
        const warned = warnings.items.len;
        var it = text.lines.lines(src);
        var n: usize = 0;
        while (it.next()) |raw| : (n += 1) {
            const line = text.unicode.trim(raw);
            if (line.len == 0 or std.mem.startsWith(u8, line, "--")) continue;
            const why: ?[]const u8 = if (try assignment(arena, line)) |a|
                try s.set(arena, a[0], a[1], build)
            else
                "not `schemify.opt.<key> = <value>`";
            if (why) |e| try warnings.append(
                arena,
                try std.fmt.allocPrint(arena, FILE ++ ":{d}: {s}", .{ n + 1, e }),
            );
        }
        assert(s.keys.items.len == s.literals.items.len);
        assert(warnings.items.len - warned <= n); // a warning per line at most
        return s;
    }

    /// The file text: a header comment, then one line per row in key order.
    // tidy: allow-fn(allocation-in-loop) a writer: length known only as written
    pub fn write(s: *const Settings, gpa: Allocator, out: *std.ArrayList(u8)) !void {
        const start = out.items.len;
        assert(s.keys.items.len == s.literals.items.len);
        try out.appendSlice(gpa, HEADER);
        for (s.keys.items, s.literals.items) |key, lit| try assign(gpa, out, key, lit);
        assert(std.mem.count(u8, out.items[start..], "\n") == s.len() + 2);
    }

    /// Rows.
    pub fn len(s: *const Settings) usize {
        assert(s.keys.items.len == s.literals.items.len);
        return s.keys.items.len;
    }

    fn find(s: *const Settings, key: []const u8) struct { bool, usize } {
        var lo: usize = 0;
        var hi = s.keys.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, s.keys.items[mid], key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return .{ true, mid },
            }
        }
        assert(lo <= s.keys.items.len);
        if (lo < s.keys.items.len) assert(std.mem.order(u8, s.keys.items[lo], key) == .gt);
        return .{ false, lo };
    }

    /// The literal `key` is set to.
    pub fn get(s: *const Settings, key: []const u8) ?[]const u8 {
        const f = s.find(key);
        return if (f[0]) s.literals.items[f[1]] else null;
    }

    /// Sets `key` to `literal`; the refusal text (unknown key, bad literal, full) or null.
    pub fn set(
        s: *Settings,
        arena: Allocator,
        key: []const u8,
        lit: []const u8,
        build: Build,
    ) !?[]const u8 {
        const ok = if (options.find(key)) |row|
            value(lit, OPTIONS[row].kind, build) != null
        else if (isPluginKey(key))
            pluginLiteralOk(lit)
        else
            return try std.fmt.allocPrint(arena, "unknown option `{s}`", .{key});
        if (!ok) return try std.fmt.allocPrint(arena, "option `{s}`: bad value {s}", .{ key, lit });
        const f = s.find(key);
        if (f[0]) {
            s.literals.items[f[1]] = try arena.dupe(u8, lit);
        } else {
            if (s.len() >= ROWS_MAX) return try std.fmt.allocPrint(
                arena,
                "more than {d} rows",
                .{ROWS_MAX},
            );
            try s.keys.insert(arena, f[1], try arena.dupe(u8, key));
            try s.literals.insert(arena, f[1], try arena.dupe(u8, lit));
        }
        assert(std.mem.eql(u8, s.get(key).?, lit));
        assert(s.len() <= ROWS_MAX);
        return null;
    }

    /// Removes `key`'s row; whether there was one.
    pub fn remove(s: *Settings, key: []const u8) bool {
        const f = s.find(key);
        if (!f[0]) return false;
        _ = s.keys.orderedRemove(f[1]);
        _ = s.literals.orderedRemove(f[1]);
        assert(s.get(key) == null);
        assert(s.keys.items.len == s.literals.items.len);
        return true;
    }

    /// Rust's `PartialEq`.
    pub fn eql(a: *const Settings, b: *const Settings) bool {
        assert(a.keys.items.len == a.literals.items.len);
        if (a.len() != b.len()) return false;
        for (a.keys.items, b.keys.items, a.literals.items, b.literals.items) |ka, kb, la, lb| {
            if (!std.mem.eql(u8, ka, kb) or !std.mem.eql(u8, la, lb)) return false;
        }
        return true;
    }
};

/// The settings file `old` ("" none yet) with `key` set to `lit`, or without it (null): its line is
/// changed in place, and every other line stays, also one this file would not read. `scratch` holds
/// the keys read.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
pub fn edit(
    gpa: Allocator,
    scratch: Allocator,
    old: []const u8,
    key: []const u8,
    lit: ?[]const u8,
) ![]u8 {
    assert(key.len > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var todo = lit;
    var it = std.mem.splitScalar(u8, if (old.len == 0) HEADER else old, '\n');
    while (it.next()) |raw| {
        const line = text.unicode.trim(raw);
        const row = if (line.len == 0) null else try assignment(scratch, line);
        const last = it.peek() == null;
        if (row != null and std.mem.eql(u8, row.?[0], key)) {
            if (todo) |x| try assign(gpa, &out, key, x); // a second line of it goes
            todo = null;
        } else if (!last or raw.len > 0) try out.print(gpa, "{s}\n", .{raw});
    }
    if (todo) |x| try assign(gpa, &out, key, x);
    assert(out.items.len == 0 or out.items[out.items.len - 1] == '\n');
    return out.toOwnedSlice(gpa);
}

/// One line of the file: `key` set to `lit`.
fn assign(gpa: Allocator, out: *std.ArrayList(u8), key: []const u8, lit: []const u8) !void {
    if (isPluginKey(key)) {
        try out.appendSlice(gpa, "schemify.opt[");
        try quote(gpa, out, key);
        try out.print(gpa, "] = {s}\n", .{lit});
    } else try out.print(gpa, "schemify.opt.{s} = {s}\n", .{ key, lit });
}

/// `v` of `kind` as the Lua literal a settings file holds (`5`, `true`, `"light"`, `nil`,
/// `{ [3] = "ff0000" }`). `v` is a value of `kind`.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
pub fn literal(gpa: Allocator, v: OptValue, kind: OptKind, out: *std.ArrayList(u8)) !void {
    const start = out.items.len;
    switch (kind) {
        .colors => {
            var any = false;
            for (v.colors, 0..) |c, l| {
                const rgb = c orelse continue;
                try out.appendSlice(gpa, if (any) ", " else "{ ");
                try out.print(gpa, "[{d}] = \"{x:0>6}\"", .{ l, rgb });
                any = true;
            }
            try out.appendSlice(gpa, if (any) " }" else "{}");
        },
        .word, .name, .url => if (v == .nil) {
            try out.appendSlice(gpa, "nil");
        } else {
            var t: std.ArrayList(u8) = .empty;
            defer t.deinit(gpa);
            try options.textOf(gpa, &t, v, kind);
            try quote(gpa, out, t.items);
        },
        .bool, .number => try options.textOf(gpa, out, v, kind),
    }
    assert(out.items.len > start);
}

/// A settings literal as a value of `kind`; null outside its domain or the grammar. A
/// `.name` result borrows `lit`'s body (no name, word or URL holds an escaped byte).
pub fn value(lit: []const u8, kind: OptKind, build: Build) ?OptValue {
    assert(lit.len > 0);
    return switch (kind) {
        .bool => options.valueOf(lit, kind, build),
        .number => if (luaNumber(lit)) options.valueOf(lit, kind, build) else null,
        .word => |w| if (w.unset and std.mem.eql(u8, lit, "nil"))
            .nil
        else
            options.valueOf(unquoteSimple(lit) orelse return null, kind, build),
        .name, .url => options.valueOf(unquoteSimple(lit) orelse return null, kind, build),
        .colors => .{ .colors = colors(lit) orelse return null },
    };
}

/// A plugin option key: `<plugin>.<name>`, two or more segments of `A–Z a–z 0–9 _ -`, at
/// most 128 bytes, never `core.`.
pub fn isPluginKey(key: []const u8) bool {
    if (key.len > 128 or std.mem.indexOfScalar(u8, key, '.') == null) return false;
    if (std.mem.startsWith(u8, key, "core.")) return false;
    var it = std.mem.splitScalar(u8, key, '.');
    while (it.next()) |seg| {
        if (seg.len == 0) return false;
        for (seg) |b| if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-') return false;
    }
    assert(key.len >= 3);
    return true;
}

/// Whether `lit` is a plugin option literal: `true`, `false`, a Lua number or a quoted
/// string.
pub fn pluginLiteralOk(lit: []const u8) bool {
    if (std.mem.eql(u8, lit, "true") or std.mem.eql(u8, lit, "false")) return true;
    return luaNumber(lit) or unquoteCheck(lit);
}

/// Rust `char::is_control` (Unicode Cc).
pub fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp <= 0x9f);
}

/// Whether `s` (valid UTF-8) holds a control character other than tab.
pub fn hasControlButTab(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const c = text.unicode.decode(s, i);
        if (isControl(c[0]) and c[0] != '\t') return true;
        i += c[1];
    }
    assert(i == s.len);
    return false;
}

/// Appends `s` as a Lua string literal: `"…"` with `\\`, `\"` and `\t` escaped.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
pub fn quote(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    assert(!hasControlButTab(s));
    const start = out.items.len;
    try out.append(gpa, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(gpa, "\\\""),
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '\t' => try out.appendSlice(gpa, "\\t"),
        else => try out.append(gpa, c),
    };
    try out.append(gpa, '"');
    assert(out.items.len >= start + s.len + 2);
}

/// `quote` into a new arena string.
pub fn quoted(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try quote(arena, &out, s);
    assert(out.items.len >= 2);
    assert(out.items[0] == '"');
    return out.items;
}

/// The string a `quote`d literal holds; null for anything else.
pub fn unquote(arena: Allocator, lit: []const u8) !?[]const u8 {
    if (!unquoteCheck(lit)) return null;
    const body = lit[1 .. lit.len - 1];
    assert(lit.len >= 2);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '\\') {
            i += 1;
            try out.append(arena, switch (body[i]) {
                't' => '\t',
                else => body[i],
            });
        } else try out.append(arena, body[i]);
    }
    assert(out.items.len <= TEXT_MAX);
    return out.items;
}

/// The body of a quoted literal without escapes (borrowed), else null (also for escapes:
/// callers that must see escaped names use `unquote`).
fn unquoteSimple(lit: []const u8) ?[]const u8 {
    if (!unquoteCheck(lit)) return null;
    const body = lit[1 .. lit.len - 1];
    if (std.mem.indexOfScalar(u8, body, '\\') != null) return escapedBody(body);
    assert(body.len <= TEXT_MAX);
    return body;
}

/// Names, words and URLs never hold `"`, `\` or tab, so an escape means "not in the domain"; return
/// a body that no domain accepts.
fn escapedBody(body: []const u8) []const u8 {
    assert(body.len != 0);
    return "\\";
}

/// Whether `lit` is a `quote`d literal (Rust `unquote(lit).is_some()`).
fn unquoteCheck(lit: []const u8) bool {
    assert(lit.len < std.math.maxInt(usize));
    if (lit.len < 2 or lit[0] != '"' or lit[lit.len - 1] != '"') return false;
    const body = lit[1 .. lit.len - 1];
    if (std.unicode.utf8ValidateSlice(body) == false) return false;
    var n: usize = 0;
    var i: usize = 0;
    while (i < body.len) {
        const c = text.unicode.decode(body, i);
        i += c[1];
        if (c[0] == '\\') {
            if (i >= body.len) return false;
            const e = body[i];
            if (e != '"' and e != '\\' and e != 't') return false;
            i += 1;
            n += 1;
        } else if (c[0] == '"' or isControl(c[0])) {
            return false;
        } else n += c[1];
    }
    assert(i == body.len);
    return n <= TEXT_MAX;
}

/// Lays `s` (scope `scope`'s file) over `t`; one message per row the scope may not set.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn apply(
    arena: Allocator,
    s: *const Settings,
    t: *table.Table,
    scope: Scope,
    build: Build,
    refused: *std.ArrayList([]const u8),
) !void {
    const layer = scope.layer();
    assert(s.keys.items.len == s.literals.items.len);
    for (s.keys.items, s.literals.items) |key, lit| {
        const row = options.find(key) orelse {
            try setPlugin(arena, t, key, layer, lit);
            continue;
        };
        const spec = OPTIONS[row];
        if (spec.user_only and scope == .project) {
            try refused.append(
                arena,
                try std.fmt.allocPrint(
                    arena,
                    FILE ++ ": {s}: only your own init.lua sets it",
                    .{key},
                ),
            );
            continue;
        }
        const v = value(lit, spec.kind, build).?;
        t.opts.set(row, v);
        t.opts_src[layer.bit()] |= @as(u64, 1) << @intCast(row);
    }
    t.opts.assertInDomain();
    assert(t.plugin_opts.items.len <= PLUGIN_OPTS_MAX * 4);
}

/// Sets (or with null drops) plugin key `key`'s assignment of `layer`; a new key past
/// `PLUGIN_OPTS_MAX` distinct keys is dropped silently.
pub fn setPlugin(
    arena: Allocator,
    t: *table.Table,
    key: []const u8,
    layer: Layer,
    lit: ?[]const u8,
) !void {
    assert(isPluginKey(key));
    assert(lit == null or pluginLiteralOk(lit.?));
    const rows = &t.plugin_opts;
    var at: ?usize = null;
    var known = false;
    for (rows.items, 0..) |o, i| {
        if (!std.mem.eql(u8, o.key, key)) continue;
        known = true;
        if (o.layer == layer) at = i;
    }
    if (at) |i| {
        if (lit) |l| rows.items[i].literal = try arena.dupe(u8, l) else _ = rows.orderedRemove(i);
    } else if (lit) |l| {
        if (known or distinctKeys(rows.items) < PLUGIN_OPTS_MAX) {
            try rows.append(
                arena,
                .{
                    .key = try arena.dupe(u8, key),
                    .layer = layer,
                    .literal = try arena.dupe(u8, l),
                },
            );
        }
    }
    assert(rows.items.len <= PLUGIN_OPTS_MAX * 4);
}

/// Distinct keys among `rows`. O(n^2) over at most 1024 rows.
fn distinctKeys(rows: []const PluginOpt) usize {
    var n: usize = 0;
    for (rows, 0..) |o, i| {
        var seen = false;
        for (rows[0..i]) |p| seen = seen or std.mem.eql(u8, p.key, o.key);
        n += @intFromBool(!seen);
    }
    assert(n <= rows.len);
    return n;
}

/// `schemify.opt.<key> = <lit>` or `schemify.opt["<key>"] = <lit>` as (key, lit).
fn assignment(arena: Allocator, line: []const u8) !?[2][]const u8 {
    assert(line.len != 0);
    const pre = "schemify.opt";
    if (!std.mem.startsWith(u8, line, pre)) return null;
    var rest = line[pre.len..];
    var key: []const u8 = undefined;
    if (rest.len > 0 and rest[0] == '.') {
        const r = rest[1..];
        var end: usize = 0;
        while (end < r.len and (std.ascii.isAlphanumeric(r[end]) or r[end] == '_')) end += 1;
        key = r[0..end];
        rest = r[end..];
    } else {
        if (rest.len == 0 or rest[0] != '[') return null;
        const r = rest[1..];
        const close = std.mem.indexOfScalar(u8, r, ']') orelse return null;
        key = try unquote(arena, text.unicode.trim(r[0..close])) orelse return null;
        rest = r[close + 1 ..];
    }
    rest = trimStart(rest);
    if (rest.len == 0 or rest[0] != '=') return null;
    const lit = text.unicode.trim(rest[1..]);
    if (key.len == 0 or lit.len == 0) return null;
    assert(lit.len < line.len);
    return .{ key, lit };
}

fn trimStart(s: []const u8) []const u8 {
    var a: usize = 0;
    while (a < s.len) {
        const c = text.unicode.decode(s, a);
        if (!text.unicode.isWhitespace(c[0])) break;
        a += c[1];
    }
    assert(a <= s.len);
    return s[a..];
}

/// A Lua decimal numeral: `-?digits(.digits)?([eE][+-]?digits)?`.
fn luaNumber(lit: []const u8) bool {
    const s = if (lit.len > 0 and lit[0] == '-') lit[1..] else lit;
    const e = std.mem.indexOfAny(u8, s, "eE");
    const mantissa = if (e) |i| s[0..i] else s;
    var exp_ok = true;
    if (e) |i| {
        const ex = s[i + 1 ..];
        exp_ok = digits(if (ex.len > 0 and (ex[0] == '+' or ex[0] == '-')) ex[1..] else ex);
    }
    const dot = std.mem.indexOfScalar(u8, mantissa, '.');
    const whole = if (dot) |d| mantissa[0..d] else mantissa;
    const frac = if (dot) |d| mantissa[d + 1 ..] else "0";
    return digits(whole) and digits(frac) and exp_ok;
}

fn digits(d: []const u8) bool {
    if (d.len == 0) return false;
    for (d) |b| if (!std.ascii.isDigit(b)) return false;
    return true;
}

/// `{ [l] = "rrggbb", … }` (also `"#rrggbb"`, `{}`), layers in `[0, 22)`, each once.
fn colors(lit: []const u8) ?options.Colors {
    if (lit.len < 2 or lit[0] != '{' or lit[lit.len - 1] != '}') return null;
    const body = text.unicode.trim(lit[1 .. lit.len - 1]);
    var out: options.Colors = @splat(null);
    var it = std.mem.splitScalar(u8, body, ',');
    while (it.next()) |raw| {
        const entry = text.unicode.trim(raw);
        if (entry.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return null;
        const l = text.unicode.trim(entry[0..eq]);
        if (l.len < 2 or l[0] != '[' or l[l.len - 1] != ']') return null;
        const layer = text.int.parse(
            usize,
            text.unicode.trim(l[1 .. l.len - 1]),
            10,
        ) catch return null;
        const t = unquoteSimple(text.unicode.trim(entry[eq + 1 ..])) orelse return null;
        const hex = if (t.len > 0 and t[0] == '#') t[1..] else t;
        if (layer >= USER_LAYERS or out[layer] != null or hex.len != 6) return null;
        out[layer] = std.fmt.parseInt(u32, hex, 16) catch return null;
        if (hex[0] == '+' or hex[0] == '-') return null;
    }
    for (out) |c| assert(c == null or c.? <= 0xffffff);
    return out;
}
