//! The config's Lua: PUC-Rio Lua 5.4.7 (build.zig) behind the sandbox. `Vm` is one state: a
//! counting allocator that refuses past `MEMORY_MAX` (an exact cap), a count hook that charges
//! `BUDGET` every `CHECK_EVERY` instructions (and `c/lstrlib_step.c` one per pattern step), only
//! the base, string, table, math and utf8 libraries, the prelude, the budget-proof
//! `pcall`/`xpcall`, and the kept functions. Every `raw.<name>` call goes to one host function
//! (`HostFn`, api.zig), which reads and builds values through `Cx` (lua_cx.zig). Only this module
//! and `api*.zig` see Lua; every table they write is Zig's.
//!
//! Mirrors the (with_state, pcall/xpcall, text_chunk, first_line, traceback_location). Known drift
//! from the omnilua: `tostring` number text, `pairs` order, budget counts, memory errors without
//! their line. Failure: `run`/`call` return the formatted error request text (owned by the `Vm`
//! until its next call); every API call that can raise runs protected, so no Lua error unwinds
//! through Zig frames other than the C functions here.

const std = @import("std");
const assert = std.debug.assert;
const c = @import("lua_c");
const text = @import("../text/text.zig");

pub const lua_cx = @import("lua_cx.zig");
const lua_c = @import("lua_c.zig");
/// The number conversions `c/lobject_num.c` calls.
const lua_num = @import("lua_num.zig");
const lua_fmt = @import("lua_fmt.zig");
comptime {
    _ = lua_num;
    _ = lua_fmt;
}
pub const Cx = lua_cx.Cx;
pub const H = lua_cx.H;
pub const nil_handle = lua_cx.nil_handle;
pub const Utf8 = lua_cx.Utf8;

/// Lua VM instructions per call.
pub const BUDGET: u64 = 100_000_000;
/// Bytes the Lua state may hold: every allocation is charged.
pub const MEMORY_MAX: usize = 64 << 20;
/// Most functions one config may keep.
pub const FUNCTIONS_MAX: u32 = @import("table.zig").FUNCTIONS_MAX;
comptime {
    assert(FUNCTIONS_MAX <= std.math.maxInt(u16) + 1);
    assert(MEMORY_MAX % (1 << 20) == 0);
}

/// Lua's value kinds.
pub const Kind = enum(u8) {
    nil,
    boolean,
    integer,
    float,
    string,
    table,
    function,
    userdata,
    thread,

    /// Lua's `type(v)` word.
    pub fn typeName(k: Kind) []const u8 {
        return switch (k) {
            .integer, .float => "number",
            else => @tagName(k),
        };
    }
};

/// The host function every `raw.<name>` calls with its `nargs` arguments (handles
/// `0..nargs` of `x`): the number of results it `ret`urned, or < 0 to raise what it `raise`d.
pub const HostFn = *const fn (host: *anyopaque, id: Raw, x: Cx, nargs: u32) i32;

/// The `raw.<name>` functions, in `RAW` order.
pub const Raw = enum(u32) {
    get_opt,
    set_opt,
    keymap_set,
    keymap_del,
    layout_define,
    cmd,
    on,
    create_augroup,
    create_autocmd,
    del_autocmd,
    create_user_command,
    del_user_command,
    sim,
    pdk_root,
    tool,
    step,
    notify,
    pack_add,
    find_module,
    view,
};

/// A byte string of an `entryList`.
pub const Bytes = []const u8;

/// A byte string for `entryList`.
pub fn bytes(s: []const u8) Bytes {
    assert(s.len <= std.math.maxInt(u32));
    return s;
}

/// One field of the table a kept function is called with.
pub const Entry = struct {
    key: []const u8,
    value: union(enum) { int: i64, str: []const u8, list: []const Bytes },
};

/// An integer field.
pub fn entryInt(key: []const u8, v: i64) Entry {
    assert(key.len != 0);
    return .{ .key = key, .value = .{ .int = v } };
}

/// A string field.
pub fn entryStr(key: []const u8, v: []const u8) Entry {
    assert(key.len != 0);
    return .{ .key = key, .value = .{ .str = v } };
}

/// A list-of-strings field.
pub fn entryList(key: []const u8, list: []const Bytes) Entry {
    assert(key.len != 0);
    return .{ .key = key, .value = .{ .list = list } };
}

/// What one Lua state shares with its C functions (the allocator's userdata).
// tidy: allow-fn(bool-heavy-struct) one per Lua state, never a table row
pub const State = struct {
    gpa: std.mem.Allocator,
    l: *c.lua_State = undefined,
    /// Bytes the state holds now; never above `MEMORY_MAX`.
    used: usize = 0,
    /// Instructions left in this call's budget.
    remaining: u64 = BUDGET,
    /// The budget ran out: every later charge raises again, `pcall` re-raises.
    tripped: bool = false,
    /// A memory error was re-raised as a plain error (a host value maker failed).
    mem: bool = false,
    host: ?*anyopaque = null,
    host_fn: HostFn,
    /// A host call is running: a second one (Lua re-entered from a host read) is refused.
    busy: bool = false,
    kept: u32 = 0,
    /// Registry references: the kept functions' table, `raw`, `raw.view`'s function.
    kept_ref: c_int = 0,
    raw_ref: c_int = 0,
    view_ref: c_int = 0,
    /// The innermost `*.lua` frame of the last error (`file:line`), set by `msgh`.
    at: [96]u8 = undefined,
    at_len: usize = 0,
    /// The last `run`/`call` failure's text.
    err: std.ArrayList(u8) = .empty,
    /// One host call's buffers (strings handed out, the raised message, results).
    cx: lua_cx.Call,
};

/// A buffer for one error or number text (Rust's longest float Display fits).
pub const Buf = [384]u8;
comptime {
    assert(@sizeOf(Buf) >= text.float.display_max);
}

/// One config's Lua state.
pub const Vm = struct {
    st: *State,

    /// Builds the sandbox and runs the prelude; on failure, the first line of the reason
    /// (in `why`, truncated to its length).
    pub fn start(
        gpa: std.mem.Allocator,
        host_fn: HostFn,
        why: []u8,
    ) union(enum) { ok: Vm, err: []const u8 } {
        assert(why.len != 0);
        const st = gpa.create(State) catch return .{ .err = copyInto(why, "not enough memory") };
        st.* = .{ .gpa = gpa, .host_fn = host_fn, .cx = .{ .arena = .init(gpa) } };
        st.l = c.lua_newstate(lua_c.alloc, st) orelse {
            gpa.destroy(st);
            return .{ .err = copyInto(why, "not enough memory") };
        };
        c.lua_pushcclosure(st.l, lua_c.sandbox, 0);
        if (c.lua_pcallk(st.l, 0, 0, 0, 0, null) != c.LUA_OK) {
            var buf: Buf = undefined;
            const e = copyInto(why, lua_c.firstLine(lua_c.errorText(st.l, -1, &buf)));
            c.lua_close(st.l);
            st.cx.deinit();
            gpa.destroy(st);
            return .{ .err = e };
        }
        assert(c.lua_gettop(st.l) == 0);
        assert(st.used <= MEMORY_MAX);
        return .{ .ok = .{ .st = st } };
    }

    /// Closes the state (finalizers run with no host: their API calls raise).
    pub fn deinit(vm: *Vm) void {
        assert(vm.st.host == null);
        assert(!vm.st.busy);
        c.lua_close(vm.st.l);
        const gpa = vm.st.gpa;
        vm.st.err.deinit(gpa);
        vm.st.cx.deinit();
        gpa.destroy(vm.st);
        vm.* = undefined;
    }

    /// Runs `src` as text chunk `@name` under a fresh budget, `host` answering `raw.*`.
    /// Null, or the error request's text (valid until the next call).
    pub fn run(vm: *Vm, host: *anyopaque, name: []const u8, src: []const u8) ?[]const u8 {
        assert(name.len != 0);
        assert(vm.st.host == null);
        var job: Job = .{ .run = .{ .name = name, .src = src } };
        return vm.withState(host, name, &job);
    }

    /// Calls kept function `f` with the table of `arg` (null: no argument) under a fresh
    /// budget, `raw.view` set for the call. Result as `run`.
    pub fn call(vm: *Vm, host: *anyopaque, f: u16, arg: ?[]const Entry) ?[]const u8 {
        var what: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&what, "function {d}", .{f}) catch "function";
        assert(f < FUNCTIONS_MAX);
        assert(name.len != 0);
        var job: Job = .{ .call = .{ .f = f, .arg = arg } };
        return vm.withState(host, name, &job);
    }

    /// Functions kept so far: every stored `FnId` is below this.
    pub fn kept(vm: *const Vm) u32 {
        assert(vm.st.kept <= FUNCTIONS_MAX);
        assert(vm.st.kept_ref != 0);
        return vm.st.kept;
    }

    /// Runs `job` with a fresh budget and `host` answering `raw.*`: null, or the one error
    /// request's text (`what` names it when the error carries no location).
    fn withState(vm: *Vm, host: *anyopaque, what: []const u8, job: *Job) ?[]const u8 {
        const st = vm.st;
        const l = st.l;
        assert(!st.busy);
        assert(st.host == null);
        assert(c.lua_gettop(l) == 0);
        st.host = host;
        lua_c.arm(st);
        c.lua_pushcclosure(l, lua_c.msgh, 0);
        c.lua_pushcclosure(l, runJob, 0);
        c.lua_pushlightuserdata(l, job);
        const status = c.lua_pcallk(l, 1, 0, 1, 0, null);
        if (job.* == .call) clearView(st);
        lua_c.running = null;
        st.host = null;
        defer c.lua_settop(l, 0);
        if (status == c.LUA_OK) return null;
        var buf: Buf = undefined;
        const message = if (st.tripped)
            std.fmt.bufPrint(&buf, "instruction budget exhausted ({d} per call)", .{BUDGET}) catch
                "instruction budget exhausted"
        else if (status == c.LUA_ERRMEM or st.mem)
            lua_c.outOfMemory(&buf)
        else
            lua_c.firstLine(lua_c.errorText(l, -1, &buf));
        const located = std.mem.indexOf(u8, message, ".lua:") != null or
            std.mem.startsWith(u8, message, what);
        st.err.clearRetainingCapacity();
        const at = st.at[0..st.at_len];
        const parts: [3][]const u8 = if (located)
            .{ "", "", message }
        else if (at.len != 0) .{ at, ": ", message } else .{ what, ": ", message };
        for (parts) |p| st.err.appendSlice(st.gpa, p) catch return "not enough memory (host)";
        assert(st.err.items.len != 0);
        return st.err.items;
    }
};

/// What `runJob` does under the message handler.
const Job = union(enum) {
    run: struct { name: []const u8, src: []const u8 },
    call: struct { f: u16, arg: ?[]const Entry },
};

/// The protected body of `withState`: compile and run a chunk, or call a kept function.
fn runJob(l: ?*c.lua_State) callconv(.c) c_int {
    const L = l.?;
    const st = lua_c.state(L);
    assert(c.lua_gettop(L) == 1);
    const job: *const Job = @ptrCast(@alignCast(c.lua_touserdata(L, 1)));
    assert(st.host != null);
    switch (job.*) {
        .run => |r| {
            var name: [256]u8 = undefined;
            const chunk = std.fmt.bufPrintSentinel(&name, "@{s}", .{r.name}, 0) catch "@config";
            if (lua_c.textChunk(L, r.src, chunk) != c.LUA_OK) _ = c.lua_error(L);
            c.lua_callk(L, 0, 0, 0, null);
        },
        .call => |k| {
            _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, st.kept_ref);
            if (c.lua_rawgeti(L, -1, @as(c.lua_Integer, k.f) + 1) != c.LUA_TFUNCTION) {
                var buf: [32]u8 = undefined;
                const m = std.fmt.bufPrint(&buf, "no function {d}", .{k.f}) catch "no function";
                lua_c.raise(L, m);
            }
            argument(L, k.arg);
            _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, st.raw_ref);
            _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, st.view_ref);
            c.lua_setfield(L, -2, "view");
            c.lua_settop(L, -2);
            c.lua_callk(L, 1, 0, 0, null);
        },
    }
    return 0;
}

/// Pushes the table a kept function is called with (nil for no argument).
fn argument(L: *c.lua_State, arg: ?[]const Entry) void {
    const entries = arg orelse return c.lua_pushnil(L);
    assert(entries.len < 64);
    const top = c.lua_gettop(L);
    defer assert(c.lua_gettop(L) == top + 1);
    c.lua_createtable(L, 0, @intCast(entries.len));
    for (entries) |e| {
        _ = c.lua_pushlstring(L, e.key.ptr, e.key.len);
        switch (e.value) {
            .int => |i| c.lua_pushinteger(L, i),
            .str => |s| _ = c.lua_pushlstring(L, s.ptr, s.len),
            .list => |words| {
                c.lua_createtable(L, @intCast(words.len), 0);
                for (words, 1..) |w, i| {
                    _ = c.lua_pushlstring(L, w.ptr, w.len);
                    c.lua_rawseti(L, -2, @intCast(i));
                }
            },
        }
        c.lua_rawset(L, -3);
    }
}

/// `raw.view = nil` after a call, whatever the call did (protected: it cannot fail, as
/// the key exists, but nothing unprotected runs on this state).
fn clearView(st: *State) void {
    const l = st.l;
    assert(st.raw_ref != 0);
    c.lua_pushcclosure(l, struct {
        fn f(s: ?*c.lua_State) callconv(.c) c_int {
            _ = c.lua_rawgeti(s.?, c.LUA_REGISTRYINDEX, lua_c.state(s.?).raw_ref);
            c.lua_pushnil(s.?);
            c.lua_setfield(s.?, -2, "view");
            return 0;
        }
    }.f, 0);
    const status = c.lua_pcallk(l, 0, 0, 0, 0, null);
    if (status != c.LUA_OK) c.lua_settop(l, -2);
    assert(status == c.LUA_OK or status == c.LUA_ERRMEM);
}

fn copyInto(buf: []u8, s: []const u8) []const u8 {
    assert(buf.len != 0);
    const n = @min(buf.len, s.len);
    @memcpy(buf[0..n], s[0..n]);
    return buf[0..n];
}
