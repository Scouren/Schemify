//! The values of one host call (`raw.<name>`): `u32` handles that name slots of that call's Lua
//! stack (handle `h` is slot `h + 1`; arguments are handles `0..nargs`), valid only while the host
//! function runs. Each reader reads as omnilua does (`lua::string`,
//! `lua::field`, `Table::len`, `pairs`, `raw_get`), over the C API.
//!
//! Failure: a value maker that fails (Lua memory) runs protected; its error is kept as pending and
//! raised when the host returns. Strings handed to the host are copies in the call's arena, so a
//! `reset` never invalidates them.

const std = @import("std");
const assert = std.debug.assert;
const c = @import("lua_c");
const text = @import("../text/text.zig");
const lua = @import("lua.zig");
const lua_c = @import("lua_c.zig");

const Kind = lua.Kind;

/// A value of the current host call.
pub const H = u32;
/// The nil a failed read gives.
pub const nil_handle: H = std.math.maxInt(u32);

/// What `Cx.utf8` found.
pub const Utf8 = union(enum) { ok: []const u8, not_string, invalid };

/// Most results one host call returns.
const RETS_MAX = 8;

/// One host call's buffers, kept in `lua.State` and reset by `begin`.
pub const Call = struct {
    /// Over the state's allocator (`Vm.start`).
    arena: std.heap.ArenaAllocator,
    /// The first failed maker: a memory error, or the message of another error.
    pending: ?union(enum) { mem, msg: []const u8 } = null,
    raised: ?[]const u8 = null,
    rets: [RETS_MAX]H = undefined,
    nrets: u8 = 0,
    /// The last `pairs`/`next` failure: its whole message and its first line.
    last_whole: []const u8 = "",
    last_first: []const u8 = "",

    /// Clears the previous call's values.
    pub fn begin(k: *Call) void {
        assert(k.nrets <= RETS_MAX);
        _ = k.arena.reset(.retain_capacity);
        k.pending = null;
        k.raised = null;
        k.nrets = 0;
        k.last_whole = "";
        k.last_first = "";
        assert(k.pending == null);
    }

    /// Frees the buffers.
    pub fn deinit(k: *Call) void {
        k.arena.deinit();
        k.* = undefined;
    }
};

/// Ends a host call that returned `n`: raises the budget trip, the pending error or the
/// host's message, else pushes the results. Runs in `rawCall`'s C frame.
pub fn finish(L: *c.lua_State, st: *lua.State, n: i32) c_int {
    assert(!st.busy);
    const k = &st.cx;
    if (st.tripped) lua_c.raise(L, "instruction budget exhausted");
    if (k.pending) |p| switch (p) {
        .mem => {
            st.mem = true;
            lua_c.raise(L, "not enough memory");
        },
        .msg => |m| lua_c.raise(L, m),
    };
    if (n < 0) lua_c.raise(L, k.raised orelse "schemify: the host raised no message");
    assert(n == k.nrets);
    if (c.lua_checkstack(L, k.nrets) == 0) lua_c.raise(L, "stack overflow");
    for (k.rets[0..k.nrets]) |h| push(L, h);
    assert(c.lua_gettop(L) >= n);
    return n;
}

/// The kind of the value at stack index `i`.
pub fn kindAt(L: *c.lua_State, i: c_int) Kind {
    assert(i != 0);
    return switch (c.lua_type(L, i)) {
        c.LUA_TNIL, c.LUA_TNONE => .nil,
        c.LUA_TBOOLEAN => .boolean,
        c.LUA_TNUMBER => if (c.lua_isinteger(L, i) != 0) .integer else .float,
        c.LUA_TSTRING => .string,
        c.LUA_TTABLE => .table,
        c.LUA_TFUNCTION => .function,
        c.LUA_TLIGHTUSERDATA, c.LUA_TUSERDATA => .userdata,
        else => .thread,
    };
}

/// The bytes of the string at `i` (Lua's memory: valid while the value is on the stack).
pub fn stringAt(L: *c.lua_State, i: c_int) []const u8 {
    assert(i != 0);
    assert(c.lua_type(L, i) == c.LUA_TSTRING);
    var n: usize = 0;
    const p = c.lua_tolstring(L, i, &n);
    return if (n == 0) "" else p[0..n];
}

fn push(L: *c.lua_State, h: H) void {
    if (h == nil_handle) c.lua_pushnil(L) else c.lua_pushvalue(L, slot(h));
}

fn slot(h: H) c_int {
    assert(h != nil_handle);
    assert(h < std.math.maxInt(c_int));
    return @intCast(h + 1);
}

/// The values of one host call.
pub const Cx = struct {
    l: *c.lua_State,
    st: *lua.State,

    /// The value's kind.
    pub fn kind(x: Cx, h: H) Kind {
        assert(x.st.busy);
        if (h == nil_handle) return .nil;
        assert(slot(h) <= c.lua_gettop(x.l));
        return kindAt(x.l, slot(h));
    }

    /// Lua's `type(v)`.
    pub fn typeName(x: Cx, h: H) []const u8 {
        assert(x.st.busy);
        return x.kind(h).typeName();
    }

    /// A boolean's value (false for any other kind).
    pub fn boolean(x: Cx, h: H) bool {
        assert(x.st.busy);
        return x.kind(h) == .boolean and c.lua_toboolean(x.l, slot(h)) != 0;
    }

    /// An integer's value (0 for any other kind).
    pub fn int(x: Cx, h: H) i64 {
        assert(x.st.busy);
        return if (x.kind(h) == .integer) c.lua_tointegerx(x.l, slot(h), null) else 0;
    }

    /// A float's value (0 for any other kind).
    pub fn num(x: Cx, h: H) f64 {
        assert(x.st.busy);
        return if (x.kind(h) == .float) c.lua_tonumberx(x.l, slot(h), null) else 0;
    }

    /// The `lua::string`: a UTF-8 Lua string, or a number as Rust prints it.
    pub fn string(x: Cx, h: H) ?[]const u8 {
        assert(x.st.busy);
        var buf: [text.float.display_max]u8 = undefined;
        const s = switch (x.kind(h)) {
            .string => switch (x.utf8(h)) {
                .ok => |s| return s,
                else => return null,
            },
            .integer => std.fmt.bufPrint(&buf, "{d}", .{x.int(h)}) catch "0",
            .float => text.float.formatDisplay(&buf, x.num(h)),
            else => return null,
        };
        return x.copy(s);
    }

    /// A Lua string as UTF-8.
    pub fn utf8(x: Cx, h: H) Utf8 {
        assert(x.st.busy);
        if (x.kind(h) != .string) return .not_string;
        const s = stringAt(x.l, slot(h));
        if (!std.unicode.utf8ValidateSlice(s)) return .invalid;
        return .{ .ok = x.copy(s) };
    }

    /// The `lua::field(t, key)`: raw get, nil when absent or `t` is no table.
    pub fn field(x: Cx, t: H, key: []const u8) H {
        assert(x.st.busy);
        assert(key.len != 0);
        if (x.kind(t) != .table or !x.room(3)) return nil_handle;
        c.lua_pushvalue(x.l, slot(t));
        c.lua_pushlightuserdata(x.l, @ptrCast(@constCast(&key)));
        return x.made(x.protect(opField, 2, 1, .pending));
    }

    /// `t[i]` without metamethods.
    pub fn index(x: Cx, t: H, i: i64) H {
        assert(x.st.busy);
        if (x.kind(t) != .table or !x.room(1)) return nil_handle;
        _ = c.lua_rawgeti(x.l, slot(t), i);
        assert(c.lua_gettop(x.l) >= 1);
        return x.top();
    }

    /// `t.len()` (the border, no `__len`), or null when `t` is no table.
    pub fn len(x: Cx, t: H) ?u64 {
        assert(x.st.busy);
        if (x.kind(t) != .table) return null;
        return c.lua_rawlen(x.l, slot(t));
    }

    /// Starts `t.pairs()` (Lua's global `pairs`), or null on error.
    pub fn pairs(x: Cx, t: H) ?i32 {
        assert(x.st.busy);
        if (x.kind(t) != .table or !x.room(4)) return null;
        c.lua_pushvalue(x.l, slot(t));
        if (!x.protect(opPairs, 1, 3, .last)) return null;
        assert(c.lua_gettop(x.l) >= 3); // next, state, control
        return c.lua_gettop(x.l) - 3;
    }

    /// The next pair: `.pair`, `.end`, or `.err` (the iterator raised).
    pub fn next(x: Cx, it: i32) union(enum) { pair: [2]H, end, err } {
        assert(x.st.busy);
        assert(it >= 0);
        assert(it + 3 <= c.lua_gettop(x.l));
        const f = it + 1;
        if (!x.room(4)) return .err;
        for ([_]c_int{ f, f + 1, f + 2 }) |i| c.lua_pushvalue(x.l, i);
        const status = c.lua_pcallk(x.l, 2, 2, 0, 0, null);
        if (status != c.LUA_OK) {
            x.fail(status, .last);
            return .err;
        }
        if (c.lua_type(x.l, -2) == c.LUA_TNIL) {
            c.lua_settop(x.l, -3);
            return .end;
        }
        c.lua_copy(x.l, -2, f + 2);
        const v = x.top();
        return .{ .pair = .{ v - 1, v } };
    }

    /// The last `pairs`/`next` failure: the `e.to_string()` (`whole`) or first line.
    pub fn lastError(x: Cx, whole: bool) []const u8 {
        assert(x.st.busy);
        return if (whole) x.st.cx.last_whole else x.st.cx.last_first;
    }

    /// Keeps function `h`: its id, or null past `FUNCTIONS_MAX` kept functions.
    pub fn keep(x: Cx, h: H) ?u16 {
        assert(x.st.busy);
        assert(x.kind(h) == .function);
        const id = x.st.kept;
        if (id >= lua.FUNCTIONS_MAX or !x.room(4)) return null;
        _ = c.lua_rawgeti(x.l, c.LUA_REGISTRYINDEX, x.st.kept_ref);
        c.lua_pushinteger(x.l, @as(c.lua_Integer, id) + 1);
        c.lua_pushvalue(x.l, slot(h));
        if (!x.protect(opKeep, 3, 0, .pending)) return null;
        x.st.kept = id + 1;
        return @intCast(id);
    }

    /// The handle count; `reset(mark)` drops every handle made after it.
    pub fn mark(x: Cx) u32 {
        assert(x.st.busy);
        return @intCast(c.lua_gettop(x.l));
    }

    /// Drops the handles made since `m`.
    pub fn reset(x: Cx, m: u32) void {
        assert(x.st.busy);
        assert(m <= c.lua_gettop(x.l));
        c.lua_settop(x.l, @intCast(m));
    }

    /// Makes a nil.
    pub fn newNil(x: Cx) H {
        assert(x.st.busy);
        if (!x.room(1)) return nil_handle;
        c.lua_pushnil(x.l);
        assert(c.lua_type(x.l, -1) == c.LUA_TNIL);
        return x.top();
    }

    /// Makes a boolean.
    pub fn newBool(x: Cx, b: bool) H {
        assert(x.st.busy);
        if (!x.room(1)) return nil_handle;
        c.lua_pushboolean(x.l, @intFromBool(b));
        assert(c.lua_type(x.l, -1) == c.LUA_TBOOLEAN);
        return x.top();
    }

    /// Makes an integer.
    pub fn newInt(x: Cx, i: i64) H {
        assert(x.st.busy);
        if (!x.room(1)) return nil_handle;
        c.lua_pushinteger(x.l, i);
        assert(c.lua_isinteger(x.l, -1) != 0);
        return x.top();
    }

    /// Makes a float.
    pub fn newNum(x: Cx, n: f64) H {
        assert(x.st.busy);
        if (!x.room(1)) return nil_handle;
        c.lua_pushnumber(x.l, n);
        assert(c.lua_type(x.l, -1) == c.LUA_TNUMBER);
        return x.top();
    }

    /// Makes a string.
    pub fn newStr(x: Cx, s: []const u8) H {
        assert(x.st.busy);
        if (!x.room(2)) return nil_handle;
        c.lua_pushlightuserdata(x.l, @ptrCast(@constCast(&s)));
        return x.made(x.protect(opStr, 1, 1, .pending));
    }

    /// Makes an empty table.
    pub fn newTable(x: Cx) H {
        assert(x.st.busy);
        if (!x.room(1)) return nil_handle;
        return x.made(x.protect(opTable, 0, 1, .pending));
    }

    /// `t[k] = v` without metamethods.
    pub fn set(x: Cx, t: H, k: H, v: H) void {
        assert(x.st.busy);
        if (x.kind(t) != .table or !x.room(4)) return;
        for ([_]H{ t, k, v }) |h| push(x.l, h);
        _ = x.protect(opSet, 3, 0, .pending);
    }

    /// `t[key] = v` for a string key.
    pub fn setField(x: Cx, t: H, key: []const u8, v: H) void {
        assert(x.st.busy);
        assert(key.len != 0);
        x.set(t, x.newStr(key), v);
    }

    /// Appends `h` to the call's results.
    pub fn ret(x: Cx, h: H) void {
        assert(x.st.busy);
        const k = &x.st.cx;
        assert(k.nrets < RETS_MAX);
        k.rets[k.nrets] = h;
        k.nrets += 1;
    }

    /// Sets the message the host raises by returning < 0.
    pub fn raise(x: Cx, msg: []const u8) void {
        assert(x.st.busy);
        assert(msg.len != 0);
        x.st.cx.raised = x.copy(msg);
    }

    /// Compiles `src` as text chunk `name`: the function, or the first line of the error.
    pub fn chunk(x: Cx, src: []const u8, name: []const u8) union(enum) { ok: H, err: []const u8 } {
        assert(x.st.busy);
        assert(name.len > 1);
        assert(name[0] == '@');
        if (!x.room(1)) return .{ .err = "stack overflow" };
        const namez = x.st.cx.arena.allocator().dupeSentinel(u8, name, 0) catch {
            x.oom();
            return .{ .err = "not enough memory" };
        };
        const status = lua_c.textChunk(x.l, src, namez);
        if (status == c.LUA_OK) return .{ .ok = x.top() };
        var buf: lua.Buf = undefined;
        const e = if (status == c.LUA_ERRMEM)
            lua_c.outOfMemory(&buf)
        else
            lua_c.firstLine(lua_c.errorText(x.l, -1, &buf));
        const copied = x.copy(e);
        c.lua_settop(x.l, -2);
        return .{ .err = copied };
    }

    fn top(x: Cx) H {
        assert(x.st.busy);
        const n = c.lua_gettop(x.l);
        assert(n >= 1);
        const h: H = @intCast(n - 1);
        assert(h != nil_handle);
        return h;
    }

    /// The handle of a protected maker's result, or nil when it failed.
    fn made(x: Cx, ok: bool) H {
        assert(x.st.busy);
        return if (ok) x.top() else nil_handle;
    }

    /// Room for `n` more slots; a failure is a pending memory error.
    fn room(x: Cx, n: c_int) bool {
        assert(x.st.busy);
        if (c.lua_checkstack(x.l, n) != 0) return true;
        x.oom();
        return false;
    }

    fn oom(x: Cx) void {
        assert(x.st.busy);
        if (x.st.cx.pending == null) x.st.cx.pending = .mem;
    }

    /// `bytes` copied into the call's arena ("" when that fails, with a pending memory error).
    fn copy(x: Cx, bytes: []const u8) []const u8 {
        assert(x.st.busy);
        return x.st.cx.arena.allocator().dupe(u8, bytes) catch {
            x.oom();
            return "";
        };
    }

    /// Calls `op` on the top `nargs` values under `lua_pcall`, leaving its `nres` results;
    /// on failure nothing is left and the error is kept (`.pending` or for `lastError`).
    fn protect(x: Cx, op: c.lua_CFunction, nargs: c_int, nres: c_int, keep_as: Keep) bool {
        assert(x.st.busy);
        assert(nargs >= 0);
        assert(nres >= 0);
        c.lua_pushcclosure(x.l, op, 0);
        c.lua_rotate(x.l, -(nargs + 1), 1);
        const status = c.lua_pcallk(x.l, nargs, nres, 0, 0, null);
        if (status == c.LUA_OK) return true;
        x.fail(status, keep_as);
        return false;
    }

    /// Keeps the error on top (then pops it).
    fn fail(x: Cx, status: c_int, keep_as: Keep) void {
        assert(x.st.busy);
        const k = &x.st.cx;
        assert(status != c.LUA_OK);
        assert(c.lua_gettop(x.l) >= 1);
        var buf: lua.Buf = undefined;
        const mem = status == c.LUA_ERRMEM;
        const whole = if (mem) "not enough memory" else lua_c.errorText(x.l, -1, &buf);
        switch (keep_as) {
            .pending => if (k.pending == null) {
                k.pending = if (mem) .mem else .{ .msg = x.copy(whole) };
            },
            .last => {
                if (mem) x.st.mem = true;
                k.last_whole = x.copy(whole);
                var b2: [64]u8 = undefined;
                k.last_first = x.copy(if (mem) lua_c.outOfMemory(&b2) else lua_c.firstLine(whole));
            },
        }
        c.lua_settop(x.l, -2);
    }
};

const Keep = enum { pending, last };

fn opField(l: ?*c.lua_State) callconv(.c) c_int {
    assert(c.lua_type(l, 1) == c.LUA_TTABLE);
    const key: *const []const u8 = @ptrCast(@alignCast(c.lua_touserdata(l, 2)));
    assert(key.len > 0); // a field name
    _ = c.lua_pushlstring(l, key.ptr, key.len);
    _ = c.lua_rawget(l, 1);
    return 1;
}

fn opStr(l: ?*c.lua_State) callconv(.c) c_int {
    assert(c.lua_type(l, 1) == c.LUA_TLIGHTUSERDATA);
    const s: *const []const u8 = @ptrCast(@alignCast(c.lua_touserdata(l, 1)));
    _ = c.lua_pushlstring(l, s.ptr, s.len);
    return 1;
}

fn opTable(l: ?*c.lua_State) callconv(.c) c_int {
    assert(c.lua_gettop(l) == 0);
    c.lua_createtable(l, 0, 0);
    return 1;
}

fn opSet(l: ?*c.lua_State) callconv(.c) c_int {
    assert(c.lua_gettop(l) == 3);
    c.lua_rawset(l, 1);
    return 0;
}

fn opKeep(l: ?*c.lua_State) callconv(.c) c_int {
    assert(c.lua_type(l, 3) == c.LUA_TFUNCTION);
    c.lua_rawseti(l, 1, c.lua_tointegerx(l, 2, null));
    return 0;
}

fn opPairs(l: ?*c.lua_State) callconv(.c) c_int {
    assert(c.lua_type(l, 1) == c.LUA_TTABLE);
    _ = c.lua_getglobal(l, "pairs");
    c.lua_pushvalue(l, 1);
    c.lua_callk(l, 1, 3, 0, null);
    assert(c.lua_gettop(l) >= 3);
    return 3;
}
