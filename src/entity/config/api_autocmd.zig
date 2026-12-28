//! Autocommands and user commands, Neovim-shaped: the Lua arguments of `schemify.on`,
//! `schemify.api.create_augroup`, `create_autocmd`, `del_autocmd`, `create_user_command` and
//! `del_user_command` -> rows of `Table.hooks`, `.groups` and `.commands`.

const std = @import("std");
const assert = std.debug.assert;

const lua = @import("lua.zig");
const table = @import("table.zig");
const autocmd = @import("autocmd.zig");
const pack = @import("pack.zig");
const api = @import("api.zig");

const Cx = lua.Cx;
const H = lua.H;
const Host = api.Host;
const Event = table.Event;

/// Runs autocommand function `id`; pushes its two results.
pub fn dispatch(h: *Host, x: Cx, id: lua.Raw) !i32 {
    const r = switch (id) {
        .on => try on(h, x),
        .create_augroup => try createAugroup(h, x),
        .create_autocmd => try createAutocmd(h, x),
        .del_autocmd => try delAutocmd(h, x),
        .create_user_command => try createUserCommand(h, x),
        .del_user_command => try delUserCommand(h, x),
        else => unreachable,
    };
    return switch (r) {
        .ok => |v| api.ret2(x, v, null),
        .err => |e| api.ret2(x, x.newNil(), e),
    };
}

const Ret = table.Res(H);

fn fail(e: []const u8) Ret {
    assert(e.len != 0);
    return .{ .err = e };
}

/// `schemify.on(event, f)`: `create_autocmd(event, { callback = f })`.
fn on(h: *Host, x: Cx) !Ret {
    const s = h.scratch;
    if (x.string(0) == null) return fail(try api.badArg(s, 1, "on", "string", x.typeName(0)));
    if (x.kind(1) != .function) return fail(try api.badArg(s, 2, "on", "function", x.typeName(1)));
    var buf: [Event.ALL.len]Event = undefined;
    const evs = switch (try events(h, x, 0, "on", &buf)) {
        .ok => |e| e,
        .err => |e| return fail(e),
    };
    return addHooks(h, x, evs, 1, .{});
}

/// `create_augroup(name, { clear = true })`: the group's id.
fn createAugroup(h: *Host, x: Cx) !Ret {
    const s = h.scratch;
    const name = x.string(0);
    if (name == null or !pack.isWord(name.?, 64)) return fail(
        try api.badArg(s, 1, "create_augroup", "group name", x.typeName(0)),
    );
    const clear = switch (x.kind(1)) {
        .nil => true,
        .table => blk: {
            if (try only(h, x, 1, &.{"clear"}, "create_augroup")) |e| return fail(e);
            const c = x.field(1, "clear");
            break :blk !(x.kind(c) == .boolean and !x.boolean(c));
        },
        else => return fail(try api.badArg(s, 2, "create_augroup", "table", x.typeName(1))),
    };
    const t = h.t;
    var id: usize = 0;
    for (t.groups.items, 1..) |g, i| if (id == 0 and std.mem.eql(u8, g, name.?)) {
        id = i;
    };
    if (id == 0) {
        if (t.groups.items.len >= table.GROUPS_MAX) return fail("more than 256 autocommand groups");
        try t.groups.append(h.arena, try h.arena.dupe(u8, name.?));
        id = t.groups.items.len;
    }
    const gid: u16 = @intCast(id);
    if (clear) {
        var i: usize = 0;
        while (i < t.hooks.items.len) {
            if (t.hooks.items[i].group == gid) _ = t.hooks.orderedRemove(i) else i += 1;
        }
    }
    assert(id <= t.groups.items.len);
    return .{ .ok = x.newInt(@intCast(id)) };
}

/// `create_autocmd(event | { event, … }, { callback, group, pattern, once, desc })`.
fn createAutocmd(h: *Host, x: Cx) !Ret {
    assert(h.t.hooks.items.len <= table.HOOKS_MAX);
    const s = h.scratch;
    const what = "create_autocmd";
    var buf: [Event.ALL.len]Event = undefined;
    const evs = switch (try events(h, x, 0, what, &buf)) {
        .ok => |e| e,
        .err => |e| return fail(e),
    };
    if (x.kind(1) != .table) return fail(try api.badArg(s, 2, what, "table", x.typeName(1)));
    if (try only(
        h,
        x,
        1,
        &.{ "callback", "group", "pattern", "once", "desc" },
        what,
    )) |e| return fail(e);
    const f = x.field(1, "callback");
    if (x.kind(f) != .function) return fail("create_autocmd: `callback` must be a function");
    const group = groupOf(h, x, x.field(1, "group")) orelse return fail(
        "create_autocmd: no such group (create_augroup first)",
    );
    const pattern = try patterns(h, x, x.field(1, "pattern")) orelse return fail(
        "create_autocmd: `pattern` must be a cell-name glob or a list of at most 64",
    );
    const o = x.field(1, "once");
    const once = switch (x.kind(o)) {
        .nil => false,
        .boolean => x.boolean(o),
        else => return fail(try api.badArg(s, 2, what, "boolean `once`", x.typeName(o))),
    };
    return addHooks(h, x, evs, f, .{ .group = group, .pattern = pattern, .once = once });
}

/// `del_autocmd(id)`: removes every row of autocommand `id`.
fn delAutocmd(h: *Host, x: Cx) !Ret {
    if (x.kind(0) != .integer) return fail(
        try api.badArg(h.scratch, 1, "del_autocmd", "autocommand id", x.typeName(0)),
    );
    const id = x.int(0);
    const hooks = &h.t.hooks;
    const before = hooks.items.len;
    var i: usize = 0;
    while (i < hooks.items.len) {
        if (hooks.items[i].id == id) _ = hooks.orderedRemove(i) else i += 1;
    }
    if (hooks.items.len == before) return fail(
        try std.fmt.allocPrint(h.scratch, "del_autocmd: invalid autocommand id {d}", .{id}),
    );
    assert(hooks.items.len < before);
    return .{ .ok = x.newNil() };
}

/// `create_user_command(name, f, { desc, nargs, force })`.
fn createUserCommand(h: *Host, x: Cx) !Ret {
    const s = h.scratch;
    const what = "create_user_command";
    const name = x.string(0) orelse "";
    if (!autocmd.validCommandName(name)) return fail(
        try std.fmt.allocPrint(
            s,
            "create_user_command: bad name `{s}` (an uppercase letter, then letters, " ++
                "digits or `_`; lowercase `menu.action` names are the core's and plugins')",
            .{name},
        ),
    );
    if (x.kind(1) != .function) return fail(try api.badArg(s, 2, what, "function", x.typeName(1)));
    var desc: []const u8 = "";
    var nargs: table.Nargs = .zero;
    var force = true;
    switch (x.kind(2)) {
        .nil => {},
        .table => {
            if (try only(h, x, 2, &.{ "desc", "nargs", "force" }, what)) |e| return fail(e);
            desc = x.string(x.field(2, "desc")) orelse "";
            nargs = parseNargs(x, x.field(2, "nargs")) orelse return fail(
                "create_user_command: `nargs` is 0, 1, \"?\", \"*\" or \"+\"",
            );
            const fv = x.field(2, "force");
            force = !(x.kind(fv) == .boolean and !x.boolean(fv));
        },
        else => return fail(try api.badArg(s, 3, what, "table", x.typeName(2))),
    }
    const cmds = &h.t.commands;
    var existing: ?usize = null;
    for (cmds.items, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) {
        existing = i;
    };
    if (existing != null and !force) return fail(
        try std.fmt.allocPrint(
            s,
            "create_user_command: `{s}` exists (pass force = true to replace it)",
            .{name},
        ),
    );
    if (existing == null and cmds.items.len >= table.USER_COMMANDS_MAX) return fail(
        "more than 1024 user commands",
    );
    const f = x.keep(1) orelse return fail("more than 8192 functions kept");
    const row: table.UserCommand = .{
        .name = try h.arena.dupe(u8, name),
        .function = f,
        .description = try h.arena.dupe(u8, desc),
        .nargs = nargs,
    };
    if (existing) |i| cmds.items[i] = row else try cmds.append(h.arena, row);
    assert(cmds.items.len <= table.USER_COMMANDS_MAX);
    return .{ .ok = x.newNil() };
}

/// `del_user_command(name)`.
fn delUserCommand(h: *Host, x: Cx) !Ret {
    const name = x.string(0) orelse "";
    const cmds = &h.t.commands;
    for (cmds.items, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) {
        _ = cmds.orderedRemove(i);
        return .{ .ok = x.newNil() };
    };
    return fail(
        try std.fmt.allocPrint(h.scratch, "del_user_command: no user command `{s}`", .{name}),
    );
}

/// An event word or a non-empty list of them (at most 7), duplicates collapsed.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
fn events(
    h: *Host,
    x: Cx,
    v: H,
    what: []const u8,
    buf: *[Event.ALL.len]Event,
) !table.Res([]const Event) {
    const s = h.scratch;
    const words: ?[]const []const u8 = if (x.kind(v) == .table) blk: {
        const w = try api.strings(s, x, v) orelse break :blk null;
        break :blk if (w.len == 0 or w.len > Event.ALL.len) null else w;
    } else if (x.string(v)) |w| try s.dupe([]const u8, &.{w}) else null;
    const ws = words orelse return .{
        .err = try api.badArg(s, 1, what, "event or list of events", x.typeName(v)),
    };
    var n: usize = 0;
    for (ws) |w| {
        const e = Event.parse(w) orelse return .{
            .err = try std.fmt.allocPrint(s, "unknown event `{s}`", .{w}),
        };
        if (std.mem.indexOfScalar(Event, buf[0..n], e) == null) {
            buf[n] = e;
            n += 1;
        }
    }
    assert(n >= 1);
    return .{ .ok = buf[0..n] };
}

/// The group `opts.group` names (a name or an id); 0 for nil; null for none.
fn groupOf(h: *Host, x: Cx, v: H) ?u16 {
    const groups = h.t.groups.items;
    const index: ?usize = switch (x.kind(v)) {
        .nil => return 0,
        .integer => blk: {
            const i = x.int(v);
            break :blk if (i >= 1 and i <= groups.len) @intCast(i) else null;
        },
        else => blk: {
            const n = x.string(v) orelse break :blk null;
            for (groups, 1..) |g, i| if (std.mem.eql(u8, g, n)) break :blk i;
            break :blk null;
        },
    };
    const i = index orelse return null;
    assert(i <= table.GROUPS_MAX);
    return @intCast(i);
}

/// nil, one glob, or a list of at most 64 globs of 1 to 256 bytes (copied into the arena).
fn patterns(h: *Host, x: Cx, v: H) !?[]const []const u8 {
    const globs: []const []const u8 = switch (x.kind(v)) {
        .nil => &.{},
        .table => try api.strings(h.arena, x, v) orelse return null,
        else => try h.arena.dupe(
            []const u8,
            &.{try h.arena.dupe(u8, x.string(v) orelse return null)},
        ),
    };
    if (globs.len > autocmd.PATTERNS_MAX) return null;
    for (globs) |g| if (g.len == 0 or g.len > autocmd.PATTERN_MAX) return null;
    return globs;
}

/// `nargs`: nil = 0; the integers 0 and 1 or the strings of `Nargs`.
fn parseNargs(x: Cx, v: H) ?table.Nargs {
    if (x.kind(v) == .nil) return .zero;
    const w = x.string(v) orelse return null;
    const words = [_]struct { []const u8, table.Nargs }{
        .{ "0", .zero }, .{ "1", .one }, .{ "?", .optional }, .{ "*", .any }, .{ "+", .some },
    };
    for (words) |p| if (std.mem.eql(u8, p[0], w)) return p[1];
    return null;
}

/// An error naming the first key of `t` not in `keys`.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
fn only(h: *Host, x: Cx, t: H, keys: []const []const u8, what: []const u8) !?[]const u8 {
    assert(keys.len != 0);
    const it = x.pairs(t) orelse return try h.scratch.dupe(u8, x.lastError(false));
    // bounded: one pass per pair of a Lua table (memory-capped); ends at `.end` or `.err`
    while (true) {
        const m = x.mark();
        const p = switch (x.next(it)) {
            .pair => |p| p,
            .end => break,
            .err => return try h.scratch.dupe(u8, x.lastError(false)),
        };
        const k = x.string(p[0]) orelse "";
        var known = false;
        for (keys) |key| known = known or std.mem.eql(u8, key, k);
        if (!known) {
            const list = try std.mem.join(h.scratch, ", ", keys);
            return try std.fmt.allocPrint(
                h.scratch,
                "{s}: unknown option `{s}` ({s})",
                .{ what, k, list },
            );
        }
        x.reset(m);
    }
    return null;
}

/// Appends one hook per event under a fresh autocommand id; the id.
/// A hook's options besides its events and function.
const HookOpts = struct { group: u16 = 0, pattern: []const []const u8 = &.{}, once: bool = false };

fn addHooks(
    h: *Host,
    x: Cx,
    evs: []const Event,
    f: H,
    o: HookOpts,
) !Ret {
    assert(evs.len != 0);
    if (h.t.hooks.items.len + evs.len > table.HOOKS_MAX) return fail("more than 1024 hooks");
    const function = x.keep(f) orelse return fail("more than 8192 functions kept");
    h.autocmds.* += 1;
    const id = h.autocmds.*;
    for (evs) |e| {
        try h.t.hooks.append(
            h.arena,
            .{
                .id = id,
                .event = e,
                .function = function,
                .group = o.group,
                .pattern = o.pattern,
                .once = o.once,
            },
        );
    }
    assert(h.t.hooks.items.len <= table.HOOKS_MAX);
    return .{ .ok = x.newInt(id) };
}
