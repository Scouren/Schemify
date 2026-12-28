//!
//! Each function here runs in a C frame: it may raise (`lua_error` unwinds to the nearest
//! protected call), so none holds state that would need cleaning up.

const std = @import("std");
const assert = std.debug.assert;
const c = @import("lua_c");
const text = @import("../text/text.zig");
const lua = @import("lua.zig");
const lua_cx = @import("lua_cx.zig");

const State = lua.State;
const Buf = lua.Buf;
const Kind = lua.Kind;
const Raw = lua.Raw;
const BUDGET = lua.BUDGET;
const MEMORY_MAX = lua.MEMORY_MAX;

/// VM instructions between budget charges.
const CHECK_EVERY: c_int = 1000;
/// The API prelude (one change: `require` protects with `raw.pcall`).
const PRELUDE = @embedFile("prelude.lua");
/// Globals the config never sees; io, os, package and coroutine are never opened, the rest are base
/// and debug globals.
const REMOVED = [_][:0]const u8{
    "io", "os", "debug", "package", "coroutine", "dofile", "loadfile", "load", "collectgarbage",
};
/// The `raw.<name>` functions and their argument counts (missing ones nil, extra dropped).
const RAW = [_]struct { [:0]const u8, u8 }{
    .{ "get_opt", 1 },     .{ "set_opt", 2 },             .{ "keymap_set", 3 },
    .{ "keymap_del", 2 },  .{ "layout_define", 2 },       .{ "cmd", 2 },
    .{ "on", 2 },          .{ "create_augroup", 2 },      .{ "create_autocmd", 2 },
    .{ "del_autocmd", 1 }, .{ "create_user_command", 3 }, .{ "del_user_command", 1 },
    .{ "sim", 2 },         .{ "pdk_root", 1 },            .{ "tool", 2 },
    .{ "step", 2 },        .{ "notify", 2 },              .{ "pack_add", 2 },
    .{ "find_module", 1 }, .{ "view", 3 },
};

comptime {
    assert(CHECK_EVERY < BUDGET);
    assert(RAW.len == @typeInfo(Raw).@"enum".field_names.len);
}

/// The state whose call is running on this thread, for `schemify_lua_step`, which
/// `lstrlib.c` calls without a `lua_State`.
// ponytail: one thread-local pointer, set only while a run or call is on the stack; a
// per-state hook needs a field in lstrlib's MatchState (a source patch).
pub threadlocal var running: ?*State = null;

/// Refills the budget for a run or call and installs the count hook.
pub fn arm(st: *State) void {
    assert(st.host != null);
    assert(!st.busy);
    st.remaining = BUDGET;
    st.tripped = false;
    st.mem = false;
    st.at_len = 0;
    c.lua_sethook(st.l, hook, c.LUA_MASKCOUNT, CHECK_EVERY);
    running = st;
}

/// Opens the kept libraries, builds `raw`, runs the prelude and removes `REMOVED`; raises
/// on failure (protected by `Vm.start`).
pub fn sandbox(l: ?*c.lua_State) callconv(.c) c_int {
    const L = l.?;
    const st = state(L);
    assert(c.lua_gettop(L) == 0);
    assert(st.host == null);
    const libs = [_]struct { [:0]const u8, c.lua_CFunction }{
        .{ "_G", c.luaopen_base },     .{ "string", c.luaopen_string },
        .{ "table", c.luaopen_table }, .{ "math", c.luaopen_math },
        .{ "utf8", c.luaopen_utf8 },   .{ "debug", c.luaopen_debug },
    };
    for (libs) |lib| {
        c.luaL_requiref(L, lib[0], lib[1], 1);
        c.lua_settop(L, -2);
    }
    c.lua_createtable(L, 0, RAW.len + 2);
    for (RAW, 0..) |r, id| {
        c.lua_pushinteger(L, @intCast(id));
        c.lua_pushcclosure(L, rawCall, 1);
        if (id == @backingInt(Raw.view)) {
            st.view_ref = c.luaL_ref(L, c.LUA_REGISTRYINDEX);
        } else c.lua_setfield(L, -2, r[0]);
    }
    c.lua_pushcclosure(L, pcall, 0);
    c.lua_setfield(L, -2, "pcall");
    c.lua_pushcclosure(L, xpcall, 0);
    c.lua_setfield(L, -2, "xpcall");
    c.lua_pushvalue(L, -1);
    st.raw_ref = c.luaL_ref(L, c.LUA_REGISTRYINDEX);
    c.lua_createtable(L, 64, 0);
    st.kept_ref = c.luaL_ref(L, c.LUA_REGISTRYINDEX);
    // The prelude keeps `debug.getinfo` private before the global is removed.
    _ = c.lua_getglobal(L, "debug");
    _ = c.lua_getfield(L, -1, "getinfo");
    c.lua_rotate(L, -2, -1);
    c.lua_settop(L, -2);
    if (c.luaL_loadbufferx(L, PRELUDE.ptr, PRELUDE.len, "=schemify", "t") != c.LUA_OK) {
        _ = c.lua_error(L);
    }
    c.lua_rotate(L, -3, 1);
    c.lua_callk(L, 2, 0, 0, null);
    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, c.LUA_RIDX_GLOBALS);
    for (REMOVED) |g| {
        c.lua_pushnil(L);
        c.lua_setfield(L, -2, g);
    }
    // Negative space: what the config must never reach is gone, the API it needs is there.
    for (REMOVED) |g| {
        assert(c.lua_getfield(L, -1, g) == c.LUA_TNIL);
        c.lua_settop(L, -2);
    }
    assert(c.lua_getfield(L, -1, "schemify") == c.LUA_TTABLE);
    c.lua_settop(L, 0);
    return 0;
}

/// One `raw.<RAW[id]>` call: the host answers through a `Cx` over this C frame.
fn rawCall(l: ?*c.lua_State) callconv(.c) c_int {
    const L = l.?;
    const st = state(L);
    const id: u32 = @intCast(c.lua_tointegerx(L, c.LUA_REGISTRYINDEX - 1, null));
    assert(id < RAW.len);
    const arity = RAW[id][1];
    c.lua_settop(L, arity);
    assert(c.lua_gettop(L) == arity);
    const host = st.host orelse raise(L, "schemify: the config API runs only inside a config call");
    if (st.busy) raise(L, "schemify: the config API was re-entered");
    st.busy = true;
    st.cx.begin();
    const n = st.host_fn(host, @fromBackingInt(id), .{ .l = L, .st = st }, arity);
    st.busy = false;
    assert(n >= -1);
    return lua_cx.finish(L, st, n);
}

/// `pcall` that cannot swallow budget exhaustion: a memory error gives the text, any other the
/// first line of its message.
fn pcall(l: ?*c.lua_State) callconv(.c) c_int {
    const L = l.?;
    if (c.lua_gettop(L) == 0) raise(L, "bad argument #1 to 'pcall' (value expected)");
    assert(c.lua_gettop(L) >= 1);
    var buf: Buf = undefined;
    const failed = protected(L, 1, &buf) orelse return c.lua_gettop(L);
    // The error value stays below while its text is copied.
    if (c.lua_checkstack(L, 2) == 0) raise(L, "stack overflow");
    c.lua_pushboolean(L, 0);
    _ = c.lua_pushlstring(L, failed.ptr, failed.len);
    return 2;
}

/// `xpcall` with the rule of `pcall`; the handler gets the message string.
fn xpcall(l: ?*c.lua_State) callconv(.c) c_int {
    const L = l.?;
    if (c.lua_gettop(L) < 2) raise(L, "bad argument #2 to 'xpcall' (value expected)");
    if (c.lua_type(L, 2) != c.LUA_TFUNCTION) {
        var buf: [96]u8 = undefined;
        const t = Kind.typeName(lua_cx.kindAt(L, 2));
        raise(L, std.fmt.bufPrint(
            &buf,
            "bad argument #2 to 'xpcall' (function expected, got {s})",
            .{t},
        ) catch "bad argument #2 to 'xpcall' (function expected)");
    }
    // f, handler, args... -> handler, f, args...
    if (c.lua_checkstack(L, 3) == 0) raise(L, "stack overflow");
    c.lua_pushvalue(L, 1);
    c.lua_copy(L, 2, 1);
    c.lua_copy(L, -1, 2);
    c.lua_settop(L, -2);
    var buf: Buf = undefined;
    const failed = protected(L, 2, &buf) orelse return c.lua_gettop(L) - 1;
    assert(c.lua_type(L, 1) == c.LUA_TFUNCTION);
    c.lua_pushboolean(L, 0);
    c.lua_pushvalue(L, 1);
    _ = c.lua_pushlstring(L, failed.ptr, failed.len);
    c.lua_callk(L, 1, 1, 0, null);
    return 2;
}

/// Calls the function at `base` with the values above it: null with `true, results…` from
/// `base` up, or the failure's message. A tripped budget propagates (raises).
fn protected(L: *c.lua_State, base: c_int, buf: *Buf) ?[]const u8 {
    const st = state(L);
    assert(base >= 1);
    const n = c.lua_gettop(L) - base;
    assert(n >= 0);
    const status = c.lua_pcallk(L, n, c.LUA_MULTRET, 0, 0, null);
    if (status == c.LUA_OK) {
        if (c.lua_checkstack(L, 1) == 0) raise(L, "stack overflow");
        c.lua_pushboolean(L, 1);
        c.lua_rotate(L, base, 1);
        assert(c.lua_type(L, base) == c.LUA_TBOOLEAN);
        return null;
    }
    if (st.tripped) _ = c.lua_error(L);
    if (status == c.LUA_ERRMEM or st.mem) {
        st.mem = false;
        return outOfMemory(buf);
    }
    return firstLine(errorText(L, -1, buf));
}

/// Charges `n` instructions; raises once the budget is spent (and on every charge after).
pub fn charge(st: *State, n: u64) void {
    assert(n > 0);
    st.remaining -|= n;
    assert(st.remaining < BUDGET or n == 0);
    if (st.remaining == 0) {
        st.tripped = true;
        raise(st.l, "instruction budget exhausted");
    }
}

fn hook(l: ?*c.lua_State, ar: [*c]c.lua_Debug) callconv(.c) void {
    assert(ar != null);
    assert(ar.*.event == c.LUA_HOOKCOUNT);
    charge(state(l.?), @intCast(CHECK_EVERY));
}

/// One pattern-matching step from `c/lstrlib_step.c`.
export fn schemify_lua_step() void {
    const st = running orelse return;
    assert(st.host != null);
    charge(st, 1);
}

/// The message handler: records the innermost `*.lua` frame.
pub fn msgh(l: ?*c.lua_State) callconv(.c) c_int {
    const L = l.?;
    const st = state(L);
    assert(st.host != null);
    st.at_len = 0;
    var ar: c.lua_Debug = undefined;
    var level: c_int = 1;
    while (level < 64 and c.lua_getstack(L, level, &ar) != 0) : (level += 1) {
        if (c.lua_getinfo(L, "Sl", &ar) == 0 or ar.currentline <= 0) continue;
        const src = std.mem.sliceTo(&ar.short_src, 0);
        if (std.mem.indexOf(u8, src, ".lua") == null) continue;
        const at = std.fmt.bufPrint(&st.at, "{s}:{d}", .{ src, ar.currentline }) catch continue;
        st.at_len = at.len;
        break;
    }
    assert(st.at_len <= st.at.len);
    return 1;
}

/// Compiles `source` as text chunk `name` (`@file`) onto the stack: `LUA_OK`, or an error
/// status with the message pushed instead. Bytecode never loads.
pub fn textChunk(L: *c.lua_State, source: []const u8, name: [:0]const u8) c_int {
    assert(name.len > 1);
    assert(name[0] == '@');
    if (source.len != 0 and source[0] == 0x1b) {
        var buf: [320]u8 = undefined;
        const m = std.fmt.bufPrint(
            &buf,
            "{s}: attempt to load a binary chunk (mode is 't')",
            .{name[1..]},
        ) catch "attempt to load a binary chunk (mode is 't')";
        _ = c.lua_pushlstring(L, m.ptr, m.len);
        return c.LUA_ERRSYNTAX;
    }
    return c.luaL_loadbufferx(L, source.ptr, source.len, name.ptr, "t");
}

/// The text of the error value at `i` (omnilua's `message_lossy`): strings as they are,
/// nil, booleans and numbers printed, any other `"<type> error"`.
pub fn errorText(L: *c.lua_State, i: c_int, buf: *Buf) []const u8 {
    assert(i != 0);
    return switch (lua_cx.kindAt(L, i)) {
        .string => lua_cx.stringAt(L, i),
        .nil => "nil",
        .boolean => if (c.lua_toboolean(L, i) != 0) "true" else "false",
        .integer => std.fmt.bufPrint(buf, "{d}", .{c.lua_tointegerx(L, i, null)}) catch "",
        .float => {
            const n = c.lua_tonumberx(L, i, null);
            return text.float.formatDisplay(buf[0..text.float.display_max], n);
        },
        else => |k| std.fmt.bufPrint(buf, "{s} error", .{k.typeName()}) catch "",
    };
}

/// The first line of a message (Rust `str::lines`).
pub fn firstLine(s: []const u8) []const u8 {
    const line = s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
    assert(line.len <= s.len);
    return std.mem.trimEnd(u8, line, "\r");
}

/// The memory error text.
pub fn outOfMemory(buf: []u8) []const u8 {
    assert(buf.len >= 32);
    return std.fmt.bufPrint(buf, "not enough memory ({d} MiB cap)", .{MEMORY_MAX >> 20}) catch
        "not enough memory";
}

/// Raises `msg` (no position: callers locate it through `msgh`).
pub fn raise(L: *c.lua_State, msg: []const u8) noreturn {
    assert(msg.len != 0);
    _ = c.lua_pushlstring(L, msg.ptr, msg.len);
    _ = c.lua_error(L);
    unreachable;
}

/// The `State` of `L` (the allocator's userdata).
pub fn state(L: *c.lua_State) *State {
    var ud: ?*anyopaque = null;
    _ = c.lua_getallocf(L, &ud);
    const st: *State = @ptrCast(@alignCast(ud.?));
    assert(st.used <= MEMORY_MAX);
    return st;
}

/// The C library's allocator.
extern fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
extern fn free(ptr: ?*anyopaque) void;

/// The allocator: refuses any growth past `MEMORY_MAX` (Lua then collects and retries once,
/// then raises its memory error); shrinking and freeing never fail.
pub fn alloc(
    ud: ?*anyopaque,
    ptr: ?*anyopaque,
    osize: usize,
    nsize: usize,
) callconv(.c) ?*anyopaque {
    const st: *State = @ptrCast(@alignCast(ud.?));
    const old = if (ptr == null) 0 else osize;
    assert(st.used >= old);
    if (nsize == 0) {
        free(ptr);
        st.used -= old;
        return null;
    }
    // `nsize` is script-controlled (up to maxInt(usize)): compare the growth, never add it.
    if (nsize > old and nsize - old > MEMORY_MAX - st.used) return null;
    const q = realloc(ptr, nsize) orelse return null;
    st.used = st.used - old + nsize;
    assert(st.used <= MEMORY_MAX or nsize <= old);
    return q;
}
