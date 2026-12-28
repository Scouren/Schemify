//! Running guests: module bytes in -> a started instance whose exports and ABI version are checked;
//! an event or a pure call in -> the guest's output bytes, under a fuel budget. Guest faults come
//! back as codes, never as panics.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const engine = @import("engine.zig");
const imports = @import("imports.zig");
const Context = imports.Context;

/// A failed load: its code and detail (owned by the allocator `instantiate` got).
const LoadFailure = struct { code: abi.Code, detail: []u8 };

/// A loaded instance and whether it exports `schemify_call`.
pub const Loaded = struct { instance: engine.Instance, has_call: bool };

/// What `instantiate` returns.
const Instantiated = union(enum) { ok: Loaded, failed: LoadFailure };

const name_abi = std.fmt.comptimePrint("{s}", .{abi.exports.abi});
const name_alloc = std.fmt.comptimePrint("{s}", .{abi.exports.alloc});
const name_on_event = std.fmt.comptimePrint("{s}", .{abi.exports.on_event});
const name_call = std.fmt.comptimePrint("{s}", .{abi.exports.call});
const sig_abi = [_]engine.Ty{};
const res_i32 = [_]engine.Ty{.i32};
const res_i64 = [_]engine.Ty{.i64};
const sig_alloc = [_]engine.Ty{.i32};
const sig_on_event = [_]engine.Ty{ .i32, .i32 };
const sig_call = [_]engine.Ty{ .i32, .i32, .i32 };

fn codeOf(e: engine.Failure) abi.Code {
    const code: abi.Code = switch (e) {
        error.Fuel => .fuel,
        error.Trap => .trap,
        error.Module => .module,
    };
    assert(code.neg() < 0);
    return code;
}

fn failed(gpa: Allocator, code: abi.Code) Allocator.Error!Instantiated {
    const detail = try engine.errorText(gpa);
    assert(detail.len <= 64 << 10);
    return .{ .failed = .{ .code = code, .detail = detail } };
}

/// Compiles, links and starts `wasm` with `fuel` for the start function and `schemify_abi`
/// together, then checks the exports in this order and the ABI version (only 1 loads).
pub fn instantiate(
    gpa: Allocator,
    wasm: []const u8,
    ctx: *Context,
    fuel: u64,
) Allocator.Error!Instantiated {
    assert(fuel > 0);
    assert(!ctx.live);
    assert(!ctx.memory_resolved);
    const p = engine.load(wasm, imports.hostFn, ctx, fuel) catch |e| return failed(gpa, codeOf(e));
    ctx.memory_resolved = true;
    const Ty = []const engine.Ty;
    const Sig = struct { name: [*:0]const u8, params: Ty, results: Ty };
    const required = [_]Sig{
        .{ .name = name_abi, .params = &sig_abi, .results = &res_i32 },
        .{ .name = name_alloc, .params = &sig_alloc, .results = &res_i32 },
        .{ .name = name_on_event, .params = &sig_on_event, .results = &res_i64 },
    };
    for (required) |r| {
        if (engine.exportSig(p, r.name, r.params, r.results) != .ok) {
            engine.free(p);
            return failed(gpa, .module);
        }
    }
    const has_call = switch (engine.exportSig(p, name_call, &sig_call, &res_i64)) {
        .ok => true,
        .absent => false,
        .mistyped => {
            engine.free(p);
            return failed(gpa, .module);
        },
    };
    const raw = engine.call(p, name_abi, &.{}) catch |e| {
        engine.free(p);
        return failed(gpa, codeOf(e));
    };
    const version = engine.asU32(raw);
    if (version != abi.abi_version) {
        engine.free(p);
        const detail = try std.fmt.allocPrint(
            gpa,
            "abi {d}, host {d}",
            .{ version, abi.abi_version },
        );
        return .{ .failed = .{ .code = .version, .detail = detail } };
    }
    assert(ctx.staged.isEmpty());
    assert(ctx.next_handle == 1);
    return .{ .ok = .{ .instance = p, .has_call = has_call } };
}

/// What running a guest export can fail with: a guest fault code, or host memory.
pub const RunError = abi.Error || Allocator.Error;

/// Runs one event: allocate, write `input`, call, copy the output into `out`. Asserts the
/// context is live (snapshots lent).
pub fn runEvent(
    gpa: Allocator,
    p: engine.Instance,
    ctx: *const Context,
    input: []const u8,
    fuel: u64,
    out: *std.ArrayList(u8),
) RunError!void {
    assert(fuel > 0);
    assert(ctx.live);
    assert(ctx.snapshots != null);
    out.clearRetainingCapacity();
    engine.setFuel(p, fuel);
    const buf = try writeInput(p, input);
    const raw = engine.call(p, name_on_event, &.{ buf.ptr, buf.len }) catch |e|
        return abi.errorOf(codeOf(e));
    const got = abi.unpack(@bitCast(raw));
    if (got.ptr == 0) {
        if (got.len != 0) return error.Range;
        return;
    }
    try readOutput(gpa, p, got.ptr, got.len, out);
    assert(out.items.len <= plugin.output_bytes_max);
}

/// The answer of a pure call that ran: ok (output in `out`) or the function's own code.
const CallAnswer = union(enum) { ok, code: abi.Code };

/// One pure call: the function, its args (values text) and the fuel budget.
pub const Call = struct { fn_id: u32, args: []const u8, fuel: u64 };

/// Runs pure function `fn_id` with every import denied (`live` stays false). The error is a
/// guest fault; `.code` is the code the function returned (`E_RANGE` without
/// `schemify_call`).
pub fn runCall(
    gpa: Allocator,
    loaded: Loaded,
    ctx: *const Context,
    call: Call,
    out: *std.ArrayList(u8),
) RunError!CallAnswer {
    const fn_id = call.fn_id;
    const args = call.args;
    const fuel = call.fuel;
    assert(fuel > 0);
    assert(!ctx.live);
    assert(args.len <= plugin.call_args_bytes_max);
    out.clearRetainingCapacity();
    if (!loaded.has_call) return .{ .code = .range };
    const p = loaded.instance;
    engine.setFuel(p, fuel);
    const buf = try writeInput(p, args);
    const raw = engine.call(p, name_call, &.{ fn_id, buf.ptr, buf.len }) catch |e|
        return abi.errorOf(codeOf(e));
    const got = abi.unpack(@bitCast(raw));
    if (got.ptr == 0) return .{ .code = abi.Code.fromRaw(got.len) orelse .range };
    try readOutput(gpa, p, got.ptr, got.len, out);
    assert(ctx.staged.isEmpty());
    return .ok;
}

const Buffer = struct { ptr: u32, len: u32 };

/// Copies `input` into a buffer from the guest's `schemify_alloc`.
fn writeInput(p: engine.Instance, input: []const u8) abi.Error!Buffer {
    assert(input.len <= plugin.event_bytes_max);
    const len = std.math.cast(u32, input.len) orelse return error.Space;
    const raw = engine.call(p, name_alloc, &.{len}) catch |e| return abi.errorOf(codeOf(e));
    const ptr = engine.asU32(raw);
    if (ptr == 0) return error.Space;
    const mem = engine.memory(p);
    const end = @as(usize, ptr) + input.len;
    if (end > mem.len) return error.Range;
    @memcpy(mem[ptr..end], input);
    assert(end - ptr == len);
    return .{ .ptr = ptr, .len = len };
}

/// Copies the guest's output buffer into `out`.
fn readOutput(
    gpa: Allocator,
    p: engine.Instance,
    ptr: u32,
    len: u32,
    out: *std.ArrayList(u8),
) RunError!void {
    assert(ptr != 0);
    if (len > plugin.output_bytes_max) return error.Space;
    const mem = engine.memory(p);
    const end = @as(usize, ptr) + len;
    if (end > mem.len) return error.Range;
    try out.appendSlice(gpa, mem[ptr..end]);
    assert(out.items.len == len);
}
