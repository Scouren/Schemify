//! The `schemify.*` API as the host functions under the prelude's `raw` table: Lua arguments
//! (through `lua.Cx`) -> rows of the config `Table`, or requests. Each function validates its
//! arguments and returns an error string instead of raising; the prelude raises it at the caller's
//! line. `api_autocmd.zig` and `api_pack.zig` hold the rest.
//!
//! `Host` is the state one run or call lends the Lua state: the table, the requests, the flags.
//! Strings read from Lua live only for the host call: they are copied into `arena` (table
//! rows) or `scratch` (requests, messages) before they are kept.

const std = @import("std");
const assert = std.debug.assert;

const lua = @import("lua.zig");
const table = @import("table.zig");
const options = @import("options.zig");
const settings = @import("settings.zig");
const tools = @import("tools.zig");
const custom = @import("custom.zig");
const layout = @import("layout.zig");
const pack = @import("pack.zig");
const store = @import("store.zig");
const view = @import("view.zig");
const api_autocmd = @import("api_autocmd.zig");
const api_pack = @import("api_pack.zig");
const api_sim = @import("api_sim.zig");

const Allocator = std.mem.Allocator;
const Cx = lua.Cx;
const H = lua.H;
const Table = table.Table;
const OPTIONS = options.OPTIONS;

const HEX = "0123456789abcdef";

/// One pre-read file under the config root: `path` relative to it (`lua/a/b.lua`).
pub const File = struct { path: []const u8, bytes: []const u8 };

/// Key of the keymap index: (chord, when).
const KeymapKey = struct { chord: []const u8, when: table.When };

const KeymapCtx = struct {
    pub fn hash(_: KeymapCtx, k: KeymapKey) u64 {
        var h = std.hash.Wyhash.init(@backingInt(k.when));
        h.update(k.chord);
        return h.final();
    }
    pub fn eql(_: KeymapCtx, a: KeymapKey, b: KeymapKey) bool {
        return a.when == b.when and std.mem.eql(u8, a.chord, b.chord);
    }
};

/// (chord, when) -> keymap row; empty, or one entry per row (rebuilt when they differ).
pub const KeymapIndex = std.HashMapUnmanaged(KeymapKey, u16, KeymapCtx, 80);

/// What one Lua run or call lends the API.
// tidy: allow-fn(bool-heavy-struct) one per Lua run, lent to the Lua state; never a table row
pub const Host = struct {
    /// The index's allocator.
    gpa: Allocator,
    /// The table's arena: rows and their strings.
    arena: Allocator,
    /// The caller's arena: requests and messages.
    scratch: Allocator,
    t: *Table,
    out: *std.ArrayList(table.Request),
    /// `out.items.len` when the run started: the run's requests are those after it.
    base: usize,
    root: ?[]const u8,
    files: []const File,
    home: tools.Home,
    build: options.Build,
    /// The project's init file is running.
    project: bool = false,
    /// The user's own init file's top level is running.
    user_init: bool = false,
    /// A file of `lua/plugins/` is running: its specs go here, with its name.
    store: ?*store.StoreFile = null,
    file: []const u8 = "",
    autocmds: *u32,
    keymap_rows: *KeymapIndex,
    view: ?*const view.View = null,
    /// A host allocation failed: the run ends with `error.OutOfMemory`.
    oom: bool = false,
    /// The keymap columns changed during the run.
    keymaps_changed: bool = false,
};

/// The Lua state's host function (`lua.HostFn`): dispatches `raw.<name>` to its function.
pub fn hostFn(ptr: *anyopaque, id: lua.Raw, x: Cx, nargs: u32) i32 {
    const h: *Host = @ptrCast(@alignCast(ptr));
    assert(nargs <= 3);
    return dispatch(h, x, id) catch {
        h.oom = true;
        x.raise("not enough memory (host)");
        return -1;
    };
}

fn dispatch(h: *Host, x: Cx, id: lua.Raw) !i32 {
    assert(h.out.items.len >= h.base);
    return switch (id) {
        .get_opt => getOpt(h, x),
        .set_opt => ret1(x, try setOpt(h, x)),
        .keymap_set => keymapSet(h, x),
        .keymap_del => keymapDel(h, x),
        .layout_define => ret1(x, try api_sim.layoutDefine(h, x)),
        .cmd => ret1(x, try cmd(h, x)),
        .notify => ret1(x, try notify(h, x)),
        .sim => ret1(x, try api_sim.sim(h, x)),
        .pdk_root => ret1(x, try api_sim.pdkRoot(h, x)),
        .tool => ret1(x, try api_sim.toolOrStep(h, x, "tool")),
        .step => ret1(x, try api_sim.toolOrStep(h, x, "step")),
        .find_module => findModule(h, x),
        .pack_add => ret1(x, try api_pack.packAdd(h, x)),
        .on, .create_augroup, .create_autocmd, .del_autocmd => api_autocmd.dispatch(h, x, id),
        .create_user_command, .del_user_command => api_autocmd.dispatch(h, x, id),
        .view => view.read(h, x, h.view orelse &view.NONE),
    };
}

/// Pushes nil or the error string: one result.
fn ret1(x: Cx, err: ?[]const u8) i32 {
    x.ret(if (err) |e| x.newStr(e) else x.newNil());
    return 1;
}

/// Pushes the value and nil or the error string: two results.
pub fn ret2(x: Cx, v: H, err: ?[]const u8) i32 {
    x.ret(v);
    x.ret(if (err) |e| x.newStr(e) else x.newNil());
    return 2;
}

/// `luaL_argerror`'s message.
pub fn badArg(s: Allocator, n: u8, f: []const u8, want: []const u8, got: []const u8) ![]const u8 {
    assert(n >= 1);
    assert(f.len != 0);
    assert(want.len != 0);
    return std.fmt.allocPrint(
        s,
        "bad argument #{d} to '{s}' ({s} expected, got {s})",
        .{ n, f, want, got },
    );
}

/// The sequence part of `t` as strings (copied into `a`); null if an element is not a string or a
/// number.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
pub fn strings(a: Allocator, x: Cx, t: H) !?[]const []const u8 {
    const n = x.len(t) orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    var i: u64 = 1;
    while (i <= n) : (i += 1) {
        const m = x.mark();
        const s = x.string(x.index(t, @intCast(i))) orelse return null;
        try out.append(a, try a.dupe(u8, s));
        x.reset(m);
    }
    assert(out.items.len == n);
    return out.items;
}

/// Queues a request; past `REQUESTS_MAX` the error that fails the call.
pub fn push(h: *Host, r: table.Request) !?[]const u8 {
    if (r == .command) assert(pack.isWord(r.command.name, 128));
    if (h.out.items.len - h.base >= table.REQUESTS_MAX) return "more than 256 requests in one call";
    try h.out.append(h.scratch, r);
    assert(h.out.items.len - h.base <= table.REQUESTS_MAX);
    return null;
}

/// `schemify.opt.<key>`: the value in Lua units, or nil and the error.
fn getOpt(h: *Host, x: Cx) !i32 {
    assert(h.t.opts_set >> @intCast(OPTIONS.len) == 0);
    const key = x.string(0) orelse "";
    const row = options.find(key) orelse {
        if (settings.isPluginKey(key)) {
            const lit = (h.t.pluginValue(key) orelse return ret2(x, x.newNil(), null))[0];
            return ret2(x, try pluginLua(h, x, lit), null);
        }
        return ret2(
            x,
            x.newNil(),
            try std.fmt.allocPrint(h.scratch, "unknown option `{s}`", .{key}),
        );
    };
    assert(row < OPTIONS.len);
    const spec = OPTIONS[row];
    const v = h.t.opts.get(row);
    const out: H = switch (v) {
        .bool => |b| x.newBool(b),
        .int => |i| switch (spec.kind) {
            .number => |n| x.newNum(@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n.scale))),
            .word => |w| x.newStr(w.words[@intCast(i)]),
            else => x.newNil(),
        },
        .name => |n| x.newStr(n),
        .colors => |cs| blk: {
            const t = x.newTable();
            for (cs, 0..) |c, layer| if (c) |rgb| {
                var hex: [6]u8 = undefined;
                for (&hex, 0..) |*d, k| d.* = HEX[(rgb >> @intCast(20 - 4 * k)) & 0xf];
                x.set(t, x.newInt(@intCast(layer)), x.newStr(&hex));
            };
            break :blk t;
        },
        .nil => x.newNil(),
    };
    return ret2(x, out, null);
}

/// A plugin option literal as its Lua value.
fn pluginLua(h: *Host, x: Cx, lit: []const u8) !H {
    assert(lit.len > 0); // a stored literal is never empty
    if (std.mem.eql(u8, lit, "true")) return x.newBool(true);
    if (std.mem.eql(u8, lit, "false")) return x.newBool(false);
    if (try settings.unquote(h.scratch, lit)) |s| return x.newStr(s);
    return x.newNum(std.fmt.parseFloat(f64, lit) catch 0);
}

/// `schemify.opt.<key> = v`.
fn setOpt(h: *Host, x: Cx) !?[]const u8 {
    assert(h.t.opts_set >> @intCast(OPTIONS.len) == 0);
    const s = h.scratch;
    const key = x.string(0) orelse "";
    const v: H = 1;
    const layer: settings.Layer = if (h.project) .project else .user;
    const bad = "option `{s}`: bad value ({s})";
    const row = options.find(key) orelse {
        if (!settings.isPluginKey(key)) return try std.fmt.allocPrint(
            s,
            "unknown option `{s}`",
            .{key},
        );
        const lit = try pluginLiteral(h, x, v) orelse return try std.fmt.allocPrint(
            s,
            bad,
            .{ key, x.typeName(v) },
        );
        try settings.setPlugin(h.arena, h.t, key, layer, lit);
        return null;
    };
    assert(row < OPTIONS.len);
    const spec = OPTIONS[row];
    if (spec.user_only and !h.user_init) return try std.fmt.allocPrint(
        s,
        "{s}: only your own init.lua sets it",
        .{key},
    );
    const k = x.kind(v);
    const value: ?options.OptValue = switch (spec.kind) {
        .bool => if (k == .boolean) .{ .bool = x.boolean(v) } else null,
        .number => if (number(x, v)) |n| options.numberValue(n, spec.kind) else null,
        .word => |w| if (w.unset and k == .nil) .nil else if (k == .string) blk: {
            break :blk options.valueOf(x.string(v) orelse break :blk null, spec.kind, h.build);
        } else null,
        .name => if (k == .string) options.nameValue(x.string(v) orelse "") else null,
        .url => if (k == .string) options.urlValue(x.string(v) orelse "\x00", h.build) else null,
        .colors => if (try layerColors(x, v)) |cs| .{ .colors = cs } else null,
    };
    var val = value orelse return try std.fmt.allocPrint(s, bad, .{ key, x.typeName(v) });
    if (val == .name) val = .{ .name = try h.arena.dupe(u8, val.name) };
    if (try h.t.policy.checkOpt(s, row, val)) |e| return e;
    h.t.opts.set(row, val);
    const bit = @as(u64, 1) << @intCast(row);
    h.t.opts_set |= bit;
    h.t.opts_src[layer.bit()] |= bit;
    h.t.opts.assertInDomain();
    return null;
}

/// A plugin option's literal from a Lua value, or null (a type or text it does not take).
fn pluginLiteral(h: *Host, x: Cx, v: H) !?[]const u8 {
    const lit: []const u8 = switch (x.kind(v)) {
        .boolean => if (x.boolean(v)) "true" else "false",
        .integer => x.string(v).?,
        .float => if (std.math.isFinite(x.num(v))) x.string(v).? else return null,
        .string => blk: {
            const str = x.string(v) orelse return null;
            if (str.len > settings.TEXT_MAX or settings.hasControlButTab(str)) return null;
            break :blk try settings.quoted(h.scratch, str);
        },
        else => return null,
    };
    if (!settings.pluginLiteralOk(lit)) return null;
    assert(lit.len > 0);
    return lit;
}

/// A finite Lua number (integer or float).
fn number(x: Cx, v: H) ?f64 {
    return switch (x.kind(v)) {
        .integer => @floatFromInt(x.int(v)),
        .float => if (std.math.isFinite(x.num(v))) x.num(v) else null,
        else => null,
    };
}

/// `{ [layer] = "rrggbb" | "#rrggbb", … }`, layers in `[0, 22)`; null for anything else.
fn layerColors(x: Cx, v: H) !?options.Colors {
    if (x.kind(v) != .table) return null;
    var out: options.Colors = @splat(null);
    const it = x.pairs(v) orelse return null;
    var n: usize = 0;
    // bounded: one pass per pair of a Lua table (memory-capped); ends at `.end` or `.err`
    while (true) : (n += 1) {
        const p = switch (x.next(it)) {
            .pair => |p| p,
            .end => break,
            .err => return null,
        };
        if (n >= table.USER_LAYERS) return null;
        if (x.kind(p[0]) != .integer or x.kind(p[1]) != .string) return null;
        const layer = x.int(p[0]);
        if (layer < 0 or layer >= table.USER_LAYERS) return null;
        const text = switch (x.utf8(p[1])) {
            .ok => |s| s,
            else => return null,
        };
        const hex = if (text.len > 0 and text[0] == '#') text[1..] else text;
        if (hex.len != 6) return null;
        for (hex) |b| if (!std.ascii.isHex(b)) return null;
        out[@intCast(layer)] = std.fmt.parseInt(u32, hex, 16) catch return null;
    }
    for (out) |c| assert(c == null or c.? <= 0xffffff);
    return out;
}

/// `schemify.keymap.set(chord, target, opts)`.
fn keymapSet(h: *Host, x: Cx) !i32 {
    return switch (try bind(h, x, .{ 0, 1, 2 })) {
        .ok => ret1(x, null),
        .err => |e| ret1(x, e),
    };
}

/// Binds the chord at handle `at[0]` to the command or function at `at[1]`, with the options at
/// `at[2]` (a table, or anything else for none); what it is bound to, or why it is not.
pub fn bind(h: *Host, x: Cx, at: [3]H) !table.Res(table.Target) {
    assert(h.t.keymaps.len <= table.KEYMAPS_MAX);
    const s = h.scratch;
    const chord = switch (try chordArg(h, x, at[0], "set")) {
        .ok => |c| c,
        .err => |e| return .{ .err = e },
    };
    assert(chord.len > 0);
    const t = at[1];
    const target: table.Target = switch (x.kind(t)) {
        .string => blk: {
            const str = switch (x.utf8(t)) {
                .ok => |str| str,
                else => return .{ .err = "string is not valid UTF-8" },
            };
            if (!pack.isWord(str, 128)) return .{
                .err = try std.fmt.allocPrint(s, "bad command name `{s}`", .{str}),
            };
            break :blk .{ .command = try h.arena.dupe(u8, str) };
        },
        .function => .{
            .function = x.keep(t) orelse return .{ .err = "more than 8192 functions kept" },
        },
        else => return .{ .err = try std.fmt.allocPrint(
            s,
            "keymap target must be a command name or a function, not {s}",
            .{x.typeName(t)},
        ) },
    };
    const when = whenOpt(x, at[2]) orelse return .{ .err = whenError() };
    var desc: []const u8 = "";
    if (x.kind(at[2]) == .table) desc = x.string(x.field(at[2], "desc")) orelse "";
    const why = try putKeymap(h, chord, when, target, try h.arena.dupe(u8, desc));
    return if (why) |e| .{ .err = e } else .{ .ok = target };
}

/// Sets `<plugin>.<key>` of the table at `v`, `opts` of plugin `name`; why not, or null.
// tidy: allow-fn(allocation-in-loop) the keys and values are the table's
pub fn setOpts(h: *Host, x: Cx, name: []const u8, v: H) !?[]const u8 {
    assert(name.len > 0);
    const shape = "`opts` is a table of names, each a boolean, a number or a string";
    if (x.kind(v) != .table) return shape;
    const it = x.pairs(v) orelse return shape;
    // bounded: one pass per pair of a Lua table (memory-capped); ends at `.end` or `.err`
    while (true) {
        const p = switch (x.next(it)) {
            .pair => |p| p,
            .end => return null,
            .err => return shape,
        };
        if (x.kind(p[0]) != .string) return shape;
        const key = try std.fmt.allocPrint(h.arena, "{s}.{s}", .{ name, x.string(p[0]) orelse "" });
        if (!settings.isPluginKey(key)) {
            return try std.fmt.allocPrint(h.scratch, "`opts`: bad name `{s}`", .{key});
        }
        const lit = try pluginLiteral(h, x, p[1]) orelse return shape;
        try settings.setPlugin(h.arena, h.t, key, .user, lit);
    }
}

/// `schemify.keymap.del(chord, opts)`: an unbind row.
fn keymapDel(h: *Host, x: Cx) !i32 {
    const chord = switch (try chordArg(h, x, 0, "del")) {
        .ok => |c| c,
        .err => |e| return ret1(x, e),
    };
    assert(chord.len > 0);
    const when = whenOpt(x, 1) orelse return ret1(x, whenError());
    return ret1(x, try putKeymap(h, chord, when, .unbind, ""));
}

fn chordArg(h: *Host, x: Cx, at: H, f: []const u8) !table.Res([]const u8) {
    const c = x.string(at) orelse return .{
        .err = try badArg(h.scratch, 1, f, "string", x.typeName(at)),
    };
    if (!pack.isWord(c, 64)) return .{
        .err = try std.fmt.allocPrint(h.scratch, "bad chord `{s}`", .{c}),
    };
    assert(c.len <= 64);
    return .{ .ok = try h.arena.dupe(u8, c) };
}

/// `opts.when`: none, or one of `KEY_CONTEXTS`; null for anything else.
fn whenOpt(x: Cx, opts: H) ?table.When {
    if (x.kind(opts) != .table) return .none;
    const w = x.field(opts, "when");
    if (x.kind(w) == .nil) return .none;
    const word = x.string(w) orelse return null;
    if (word.len == 0) return null;
    return table.When.parse(word);
}

fn whenError() []const u8 {
    const list = comptime blk: {
        var s: []const u8 = table.KEY_CONTEXTS[0];
        for (table.KEY_CONTEXTS[1..]) |w| s = s ++ ", " ++ w;
        break :blk s;
    };
    return "keymap: `when` must be one of " ++ list;
}

/// Sets the (chord, when) row in place, or appends it; the error when the table is full.
fn putKeymap(
    h: *Host,
    chord: []const u8,
    when: table.When,
    target: table.Target,
    desc: []const u8,
) !?[]const u8 {
    const km = &h.t.keymaps;
    const rows = h.keymap_rows;
    if (rows.count() != km.len) {
        rows.clearRetainingCapacity();
        const sl = km.slice();
        for (sl.items(.chord), sl.items(.when), 0..) |c, w, i| try rows.put(
            h.gpa,
            .{ .chord = c, .when = w },
            @intCast(i),
        );
        assert(rows.count() == km.len);
    }
    h.keymaps_changed = true;
    if (rows.get(.{ .chord = chord, .when = when })) |i| {
        const sl = km.slice();
        sl.items(.target)[i] = target;
        sl.items(.description)[i] = desc;
        return null;
    }
    if (km.len >= table.KEYMAPS_MAX) return "more than 4096 keymaps";
    try rows.put(h.gpa, .{ .chord = chord, .when = when }, @intCast(km.len));
    try km.append(
        h.arena,
        .{ .chord = chord, .when = when, .target = target, .description = desc },
    );
    assert(rows.count() == km.len);
    return null;
}

/// `schemify.cmd(name, args)`: queues a command request.
fn cmd(h: *Host, x: Cx) !?[]const u8 {
    const s = h.scratch;
    const name = x.string(0) orelse return try badArg(s, 1, "cmd", "string", x.typeName(0));
    if (!pack.isWord(name, 128)) return try std.fmt.allocPrint(
        s,
        "bad command name `{s}`",
        .{name},
    );
    const args = if (x.kind(1) == .nil) "" else x.string(1) orelse return try badArg(
        s,
        2,
        "cmd",
        "string",
        x.typeName(1),
    );
    return push(h, .{ .command = .{ .name = try s.dupe(u8, name), .args = try s.dupe(u8, args) } });
}

/// `schemify.notify(msg, level)`: queues a notification.
fn notify(h: *Host, x: Cx) !?[]const u8 {
    const s = h.scratch;
    const text = x.string(0) orelse return try badArg(s, 1, "notify", "string", x.typeName(0));
    const lw = x.string(1);
    const level: table.Level = if (lw == null or std.mem.eql(u8, lw.?, "info"))
        .info
    else if (std.mem.eql(u8, lw.?, "warn"))
        .warn
    else if (std.mem.eql(u8, lw.?, "error"))
        .err
    else
        return try std.fmt.allocPrint(s, "unknown level `{s}`", .{lw.?});
    return push(h, .{ .notify = .{ .level = level, .text = try s.dupe(u8, text) } });
}

/// `require "a.b"`'s file, compiled: the chunk, or nil and the error.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
fn findModule(h: *Host, x: Cx) !i32 {
    const s = h.scratch;
    const name = x.string(0) orelse "";
    var ok = name.len != 0;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |seg| {
        ok = ok and seg.len != 0;
        for (seg) |b| ok = ok and (std.ascii.isAlphanumeric(b) or b == '_' or b == '-');
    }
    if (!ok) return ret2(
        x,
        x.newNil(),
        try std.fmt.allocPrint(s, "bad module name `{s}`", .{name}),
    );
    const root = h.root orelse return ret2(
        x,
        x.newNil(),
        try std.fmt.allocPrint(s, "module `{s}`: no config directory", .{name}),
    );
    const rel = try s.dupe(u8, name);
    std.mem.replaceScalar(u8, rel, '.', '/');
    assert(rel.len == name.len);
    assert(std.mem.indexOf(u8, rel, "..") == null);
    const candidates = [_][]const u8{
        try std.fmt.allocPrint(s, "lua/{s}.lua", .{rel}),
        try std.fmt.allocPrint(s, "lua/{s}/init.lua", .{rel}),
    };
    for (candidates) |cand| {
        const src = fileOf(h.files, cand) orelse continue;
        const chunk_name = try std.fmt.allocPrint(s, "@{s}", .{cand});
        return switch (x.chunk(src, chunk_name)) {
            .ok => |f| ret2(x, f, null),
            .err => |e| ret2(x, x.newNil(), e),
        };
    }
    return ret2(
        x,
        x.newNil(),
        try std.fmt.allocPrint(s, "module `{s}` not found under {s}/lua", .{ name, root }),
    );
}

/// The bytes of file `path` when present and UTF-8.
pub fn fileOf(files: []const File, path: []const u8) ?[]const u8 {
    assert(path.len > 0);
    for (files) |f| {
        if (!std.mem.eql(u8, f.path, path)) continue;
        if (!std.unicode.utf8ValidateSlice(f.bytes)) return null;
        return f.bytes;
    }
    return null;
}
