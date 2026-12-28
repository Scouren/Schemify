//! The wasm engine: the only file that sees the shim's C header (`c`, shim/shim.h). Module
//! bytes in -> a started instance; calls, fuel, memory and the last error's text out. One
//! instance is touched by one thread at a time (the caller's, or its worker's). Failures are
//! codes (`E_FUEL`, `E_TRAP`, `E_MODULE`) plus a message read with `errorText` on the same
//! thread.
const std = @import("std");
const assert = std.debug.assert;
const c = @import("wasmi_c");
const abi = @import("../../abi/abi.zig");

/// A started instance.
pub const Instance = *c.swi_plugin;

/// The host callback: `(host, import id, args[8], memory or null, memory length, fuel cost)`.
pub const HostFn = *const fn (
    ?*anyopaque,
    u32,
    [*c]const i32,
    [*c]u8,
    usize,
    [*c]u64,
) callconv(.c) i32;

/// The 15 imports of `abi.import_module`, all `i32` params; the id is the index here.
pub const Import = enum(u32) {
    table_len,
    table_epoch,
    read_column,
    read_strings,
    eval,
    log,
    licensed,
    fs_read,
    fs_list,
    fs_write,
    fs_remove,
    spawn,
    fetch,
    clipboard_get,
    clipboard_set,
};

const signatures = [_]c.swi_import{
    .{ .name = "table_len", .params = 1, .results = 1 },
    .{ .name = "table_epoch", .params = 1, .results = 1 },
    .{ .name = "read_column", .params = 6, .results = 1 },
    .{ .name = "read_strings", .params = 6, .results = 1 },
    .{ .name = "eval", .params = 3, .results = 1 },
    .{ .name = "log", .params = 3, .results = 0 },
    .{ .name = "licensed", .params = 2, .results = 1 },
    .{ .name = "fs_read", .params = 2, .results = 1 },
    .{ .name = "fs_list", .params = 2, .results = 1 },
    .{ .name = "fs_write", .params = 4, .results = 1 },
    .{ .name = "fs_remove", .params = 2, .results = 1 },
    .{ .name = "spawn", .params = 4, .results = 1 },
    .{ .name = "fetch", .params = 4, .results = 1 },
    .{ .name = "clipboard_get", .params = 0, .results = 1 },
    .{ .name = "clipboard_set", .params = 2, .results = 1 },
};

comptime {
    assert(signatures.len == @typeInfo(Import).@"enum".field_names.len);
    for (signatures) |s| assert(s.params <= 8);
}

/// What failed in the shim.
pub const Failure = error{ Fuel, Trap, Module };

fn failure(code: i32) Failure {
    assert(code != 0);
    return switch (code) {
        8 => error.Fuel,
        10 => error.Trap,
        else => blk: {
            assert(code == 11);
            break :blk error.Module;
        },
    };
}

/// Compiles, links and starts `wasm` with `fuel` for its start function; imports call
/// `host_fn(host, ...)`; memory is capped at `abi.memory_bytes_max`.
pub fn load(wasm: []const u8, host_fn: HostFn, host: *anyopaque, fuel: u64) Failure!Instance {
    assert(fuel > 0);
    var out: ?*c.swi_plugin = null;
    const code = c.swi_load(
        wasm.ptr,
        wasm.len,
        &signatures,
        signatures.len,
        host_fn,
        host,
        abi.memory_bytes_max,
        fuel,
        &out,
    );
    if (code != 0) return failure(code);
    assert(out != null);
    return out.?;
}

/// A wasm value type for `exportSig`.
pub const Ty = enum(u8) { i32 = 0, i64 = 1 };

/// How an export compares with a function type.
const ExportCheck = enum { ok, absent, mistyped };

/// Checks export `name` against `(params) -> (results)`; absent = no export of that name.
pub fn exportSig(
    p: Instance,
    name: [*:0]const u8,
    params: []const Ty,
    results: []const Ty,
) ExportCheck {
    const answer = c.swi_export(
        p,
        name,
        @ptrCast(params.ptr),
        params.len,
        @ptrCast(results.ptr),
        results.len,
    );
    assert(answer >= 0);
    assert(answer <= 2);
    return @fromBackingInt(@intCast(answer));
}

/// Frees an instance.
pub fn free(p: Instance) void {
    assert(@intFromPtr(p) != 0);
    c.swi_free(p);
}

/// Sets the fuel left.
pub fn setFuel(p: Instance, fuel: u64) void {
    assert(@intFromPtr(p) != 0);
    c.swi_set_fuel(p, fuel);
}

/// The fuel left.
pub fn getFuel(p: Instance) u64 {
    assert(@intFromPtr(p) != 0);
    return c.swi_get_fuel(p);
}

/// Calls export `name`; returns its first result widened to i64 (an i32 sign-extended).
pub fn call(p: Instance, name: [*:0]const u8, args: []const i64) Failure!i64 {
    assert(args.len <= 3);
    var result: i64 = 0;
    const code = c.swi_call(p, name, args.ptr, args.len, &result);
    if (code != 0) return failure(code);
    return result;
}

/// The guest's linear memory; valid until the next call into the guest.
pub fn memory(p: Instance) []u8 {
    var len: usize = 0;
    const ptr = c.swi_memory(p, &len);
    assert(ptr != null);
    return ptr[0..len];
}

/// Longest error text kept.
const error_bytes_max: usize = 64 << 10;

/// The last failure's text on this thread, in a fresh allocation.
pub fn errorText(gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    var empty: [0]u8 = .{};
    const n = @min(c.swi_error(&empty, 0), error_bytes_max);
    const buf = try gpa.alloc(u8, n);
    const got = c.swi_error(buf.ptr, buf.len);
    assert(got >= n);
    return buf;
}

/// A result read as a `u32` (bad-actor's `alloc` returns `0xFFFF_FF00`, sign-extended).
pub fn asU32(r: i64) u32 {
    const v: u32 = @truncate(@as(u64, @bitCast(r)));
    assert(@as(i64, @as(i32, @bitCast(v))) == r or r >= 0);
    return v;
}
