//! The imports: a guest's call (raw `u32` arguments over its own linear memory) in -> a negated
//! `Code` or a byte count / handle out, plus staged requests and faults in the plugin's `Context`.
//! Every import bounds-checks against the plugin's own memory; no guest input can make the host
//! panic. Host work is charged as fuel (1 per 8 bytes moved). Every import is denied unless `live`
//! (inside `schemify_on_event` and the `alloc` before it).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const engine = @import("engine.zig");
const requests = @import("requests.zig");
const grants_ = @import("grants.zig");
const contributions = @import("contributions.zig");

/// Longest expression an `eval` import accepts.
const expr_bytes_max: usize = 64 << 10;
/// Longest path, URL or argv line a capability import accepts.
const target_bytes_max: usize = 8 << 10;
/// Bytes an import may move per unit of fuel.
const bytes_per_fuel: u64 = 8;

/// Queue room left for the current call; an import refuses with `E_SPACE` at zero, so a
/// handle is only ever returned for a request that will be queued.
pub const Room = struct {
    io: usize = 0,
    evals: usize = 0,
    logs: usize = 0,

    /// The room `q` leaves below each queue's capacity.
    pub fn left(q: *const requests.RequestQueues) Room {
        const r: Room = .{
            .io = plugin.io_max -| q.io.items.len,
            .evals = plugin.evals_max -| q.evals.items.len,
            .logs = plugin.logs_max -| q.logs.items.len,
        };
        assert(r.io <= plugin.io_max);
        assert(r.logs <= plugin.logs_max);
        return r;
    }
};

/// A contract violation seen in an import; `detail` is owned by the context's allocator.
pub const Failure = struct { code: abi.Code, detail: []u8 };

/// Requests made through imports during the current call; committed only if it completes.
pub const Staged = struct {
    arena: std.heap.ArenaAllocator,
    io: std.ArrayList(requests.IoRequest) = .empty,
    evals: std.ArrayList(requests.EvalRequest) = .empty,
    logs: std.ArrayList(requests.LogEntry) = .empty,

    /// Whether nothing is staged.
    pub fn isEmpty(s: *const Staged) bool {
        assert(s.io.items.len <= 2 * plugin.io_max);
        return s.io.items.len + s.evals.items.len + s.logs.items.len == 0;
    }

    /// Drops everything staged, keeping the arena's memory.
    pub fn reset(s: *Staged) void {
        assert(s.logs.items.len <= 2 * plugin.logs_max);
        _ = s.arena.reset(.retain_capacity);
        s.* = .{ .arena = s.arena };
        assert(s.isEmpty());
    }
};

/// Per-plugin host state, the shim's `host` pointer: heap-allocated so its address is
/// stable. Invariant: `live` only inside `schemify_on_event`, and then `snapshots` is set.
pub const Context = struct {
    gpa: Allocator,
    plugin: u32,
    grants: grants_.Grants,
    /// Set once instantiation resolved the `memory` export.
    memory_resolved: bool = false,
    snapshots: ?*const abi.Snapshots = null,
    live: bool = false,
    room: Room = .{},
    staged: Staged,
    /// Faults seen in imports; reported whatever the call's outcome.
    faults: std.ArrayList(Failure) = .empty,
    /// The next I/O or eval handle; handles are positive `i32`s, unique per plugin.
    next_handle: u32 = 1,

    /// A fresh heap context owning `grants`.
    pub fn create(gpa: Allocator, id: u32, grants: grants_.Grants) Allocator.Error!*Context {
        assert(id != plugin.broadcast);
        const ctx = try gpa.create(Context);
        ctx.* = .{ .gpa = gpa, .plugin = id, .grants = grants, .staged = .{ .arena = .init(gpa) } };
        assert(!ctx.live);
        return ctx;
    }

    /// Frees the context and everything it owns.
    pub fn destroy(ctx: *Context) void {
        assert(!ctx.live);
        const gpa = ctx.gpa;
        ctx.grants.deinit(gpa);
        ctx.dropFaults();
        ctx.faults.deinit(gpa);
        ctx.staged.arena.deinit();
        gpa.destroy(ctx);
    }

    /// Frees the recorded faults.
    pub fn dropFaults(ctx: *Context) void {
        assert(ctx.faults.items.len <= std.math.maxInt(u32));
        for (ctx.faults.items) |f| ctx.gpa.free(f.detail);
        ctx.faults.clearRetainingCapacity();
    }

    fn fault(ctx: *Context, code: abi.Code, comptime fmt: []const u8, args: anytype) void {
        const detail = std.fmt.allocPrint(ctx.gpa, fmt, args) catch return; // ponytail: an
        // OOM inside a guest call loses this fault text; the call itself still answers.
        ctx.faults.append(ctx.gpa, .{ .code = code, .detail = detail }) catch ctx.gpa.free(detail);
        assert(detail.len > 0);
    }

    fn issue(ctx: *Context) error{Space}!u32 {
        assert(ctx.next_handle > 0);
        if (ctx.next_handle > std.math.maxInt(i32)) return error.Space;
        const handle = ctx.next_handle;
        ctx.next_handle += 1;
        assert(ctx.next_handle > handle);
        return handle;
    }
};

/// The shim's host callback: dispatches import `id` of the plugin whose context is `host`.
pub fn hostFn(
    host: ?*anyopaque,
    id: u32,
    args: [*c]const i32,
    mem: [*c]u8,
    mem_len: usize,
    cost: [*c]u64,
) callconv(.c) i32 {
    const ctx: *Context = @ptrCast(@alignCast(host.?));
    assert(id < @typeInfo(engine.Import).@"enum".field_names.len);
    const memory: []u8 = if (mem == null) &.{} else mem[0..mem_len];
    var a: [8]u32 = undefined;
    for (&a, 0..) |*x, i| x.* = @bitCast(args[i]);
    var charged: usize = 0;
    const r = dispatch(ctx, @fromBackingInt(@intCast(id)), a, memory, &charged);
    cost.* = charged / bytes_per_fuel;
    return r;
}

fn dispatch(ctx: *Context, id: engine.Import, a: [8]u32, mem: []u8, charged: *usize) i32 {
    assert(charged.* == 0);
    assert(mem.len == 0 or ctx.memory_resolved);
    const none: Slice = .{ .ptr = 0, .len = 0 };
    return switch (id) {
        .table_len => tableLen(ctx, a[0]),
        .table_epoch => tableEpoch(ctx, a[0]),
        .read_column => readColumn(ctx, a, mem, charged),
        .read_strings => readStrings(ctx, a, mem, charged),
        .eval => eval(ctx, a, mem, charged),
        .log => log(ctx, a, mem, charged),
        // Nothing is sold: no licence is held. The import stays so that older modules load.
        .licensed => 0,
        .fs_read => request(ctx, .fs_read, sl(a[0], a[1]), none, mem, charged),
        .fs_list => request(ctx, .fs_list, sl(a[0], a[1]), none, mem, charged),
        .fs_write => request(ctx, .fs_write, sl(a[0], a[1]), sl(a[2], a[3]), mem, charged),
        .fs_remove => request(ctx, .fs_remove, sl(a[0], a[1]), none, mem, charged),
        .spawn => request(ctx, .spawn, sl(a[0], a[1]), sl(a[2], a[3]), mem, charged),
        .fetch => request(ctx, .fetch, sl(a[0], a[1]), sl(a[2], a[3]), mem, charged),
        .clipboard_get => request(ctx, .clipboard_get, none, none, mem, charged),
        .clipboard_set => request(ctx, .clipboard_set, none, sl(a[0], a[1]), mem, charged),
    };
}

/// A guest buffer named by (pointer, length) arguments.
const Slice = struct { ptr: u32, len: u32 };

fn sl(ptr: u32, len: u32) Slice {
    return .{ .ptr = ptr, .len = len };
}

fn neg(code: abi.Code) i32 {
    const r = code.neg();
    assert(r < 0);
    return r;
}

fn live(ctx: *const Context) bool {
    if (ctx.live) {
        assert(ctx.memory_resolved);
        assert(ctx.snapshots != null);
    }
    return ctx.live;
}

fn tableLen(ctx: *Context, table: u32) i32 {
    if (!live(ctx)) return neg(.denied);
    const t = abi.tableFromRaw(table) orelse return neg(.table);
    const rows = ctx.snapshots.?.rows(t);
    assert(rows <= abi.rows_max);
    return @intCast(rows);
}

/// The epoch masked to 31 bits so it stays a non-negative `i32`.
fn tableEpoch(ctx: *Context, table: u32) i32 {
    if (!live(ctx)) return neg(.denied);
    const t = abi.tableFromRaw(table) orelse return neg(.table);
    const e: i32 = @intCast(ctx.snapshots.?.epoch(t) & 0x7fff_ffff);
    assert(e >= 0);
    return e;
}

fn codeNeg(e: error{ Table, Column, Range }) i32 {
    return neg(switch (e) {
        error.Table => .table,
        error.Column => .column,
        error.Range => .range,
    });
}

/// `(table, column, start, count, dst, dst_len)`; charges for the bytes it copied.
fn readColumn(ctx: *Context, a: [8]u32, mem: []u8, charged: *usize) i32 {
    if (!live(ctx)) return neg(.denied);
    const src = ctx.snapshots.?.columnBytes(a[0], a[1], a[2], a[3]) catch |e| return codeNeg(e);
    const r = copyOut(mem, a[4], a[5], src);
    charged.* = if (r > 0) @intCast(r) else 0;
    assert(charged.* <= a[5]);
    return r;
}

fn readStrings(ctx: *Context, a: [8]u32, mem: []u8, charged: *usize) i32 {
    if (!live(ctx)) return neg(.denied);
    const s = ctx.snapshots.?;
    const need = s.stringsLen(a[0], a[1], a[2], a[3]) catch |e| return codeNeg(e);
    if (need > a[5]) return needMore(mem, a[4], a[5], need);
    const window = guest(mem, a[4], need) orelse return neg(.range);
    s.writeStrings(a[0], a[1], a[2], a[3], window);
    charged.* = need;
    assert(need <= std.math.maxInt(i32));
    return @intCast(need);
}

/// `(doc, ptr, len)`: stages an `EvalRequest`, returns its handle.
fn eval(ctx: *Context, a: [8]u32, mem: []u8, charged: *usize) i32 {
    charged.* = a[2];
    if (!live(ctx)) return neg(.denied);
    if (a[2] > expr_bytes_max) return neg(.space);
    const bytes = guest(mem, a[1], a[2]) orelse return neg(.range);
    if (!std.unicode.utf8ValidateSlice(bytes)) return neg(.parse);
    if (!ctx.snapshots.?.hasDoc(a[0])) return neg(.gone);
    assert(ctx.room.evals <= plugin.evals_max);
    if (ctx.room.evals == 0) return neg(.space);
    const handle = ctx.issue() catch return neg(.space);
    const arena = ctx.staged.arena.allocator();
    const expr = arena.dupe(u8, bytes) catch return neg(.space);
    ctx.staged.evals.append(arena, .{
        .plugin = ctx.plugin,
        .handle = handle,
        .doc = a[0],
        .expr = expr,
    }) catch return neg(.space);
    ctx.room.evals -= 1;
    return @intCast(handle);
}

/// `(level, ptr, len)`: stages a log line; faults instead of failing.
fn log(ctx: *Context, a: [8]u32, mem: []u8, charged: *usize) i32 {
    charged.* = a[2];
    if (!live(ctx)) return 0;
    const level = abi.Level.fromRaw(a[0]);
    const bytes = guest(mem, a[1], a[2]);
    if (level == null or bytes == null) {
        ctx.fault(.range, "log: bad level or buffer", .{});
        return 0;
    }
    if (ctx.room.logs == 0) {
        ctx.fault(.space, "log: queue full", .{});
        return 0;
    }
    const arena = ctx.staged.arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    const head = bytes.?[0..@min(bytes.?.len, plugin.log_bytes_max + 3)];
    abi.appendLossy(arena, head, &text) catch return 0;
    const cut = abi.text.truncateUtf8(text.items, plugin.log_bytes_max);
    ctx.staged.logs.append(arena, .{ .plugin = ctx.plugin, .level = level.?, .text = cut }) catch
        return 0;
    ctx.room.logs -= 1;
    assert(cut.len <= plugin.log_bytes_max);
    return 0;
}

/// The capability imports: validate, authorize, stage an `IoRequest`, return its handle. Denials
/// are also recorded as faults.
fn request(
    ctx: *Context,
    op: requests.IoOp,
    target: Slice,
    data: Slice,
    mem: []u8,
    charged: *usize,
) i32 {
    charged.* = @as(usize, target.len) + data.len;
    if (!live(ctx)) {
        // Inside the start function (no memory yet) the denial is not recorded.
        if (ctx.memory_resolved) ctx.fault(
            .denied,
            "{s} outside an event handler",
            .{op.debugName()},
        );
        return neg(.denied);
    }
    if (target.len > target_bytes_max or data.len > plugin.io_bytes_max) return neg(.space);
    const t = guest(mem, target.ptr, target.len);
    const d = guest(mem, data.ptr, data.len);
    if (t == null or d == null) return neg(.range);
    if (!std.unicode.utf8ValidateSlice(t.?)) return neg(.parse);
    const arena = ctx.staged.arena.allocator();
    if (op == .spawn and t.?.len == 0 and d.?.len > 0) return ownChild(ctx, d.?);
    const args = argsOf(arena, op, t.?) catch |e| return switch (e) {
        error.Parse => neg(.parse),
        error.OutOfMemory => neg(.space),
    };
    grants_.authorize(&ctx.grants, op, args) catch |e| {
        const code: abi.Code = if (e == error.Parse) .parse else .denied;
        faultArgs(ctx, code, op, args);
        return neg(code);
    };
    assert(args.len <= 1 or op == .spawn);
    if (ctx.room.io == 0) return neg(.space);
    const handle = ctx.issue() catch return neg(.space);
    const payload = arena.dupe(u8, d.?) catch return neg(.space);
    ctx.staged.io.append(arena, .{
        .plugin = ctx.plugin,
        .handle = handle,
        .op = op,
        .args = args,
        .data = payload,
    }) catch return neg(.space);
    ctx.room.io -= 1;
    return @intCast(handle);
}

/// A `spawn` with an empty argv: the plugin's own warm child, whose program the host checked
/// against these grants when it started it; any `spawn` grant lets the module attach to it
/// (`KEEP_ALIVE`) and call it (any other payload). The request names no child: the host knows
/// which one is the module's.
fn ownChild(ctx: *Context, data: []const u8) i32 {
    assert(live(ctx));
    assert(data.len > 0);
    const attach = std.mem.eql(u8, data, requests.KEEP_ALIVE);
    if (!ctx.grants.has(.spawn)) {
        const what = if (attach) "keep-alive" else "its child";
        ctx.fault(.denied, "Spawn {s}: no spawn grant", .{what});
        return neg(.denied);
    }
    if (ctx.room.io == 0) return neg(.space);
    const arena = ctx.staged.arena.allocator();
    const copy = arena.dupe(u8, data) catch return neg(.space);
    const handle = ctx.issue() catch return neg(.space);
    ctx.staged.io.append(arena, .{
        .plugin = ctx.plugin,
        .handle = handle,
        .op = .spawn,
        .args = &.{},
        .data = copy,
        .child = if (attach) .attach else .ask,
    }) catch return neg(.space);
    ctx.room.io -= 1;
    return @intCast(handle);
}

fn argsOf(
    arena: Allocator,
    op: requests.IoOp,
    target: []const u8,
) (error{Parse} || Allocator.Error)![]const []const u8 {
    return switch (op) {
        .clipboard_get, .clipboard_set => &.{},
        .spawn => try contributions.lineValues(arena, target),
        else => blk: {
            const one = try arena.alloc([]const u8, 1);
            one[0] = try arena.dupe(u8, target);
            break :blk one;
        },
    };
}

/// Records `<Op> <Debug args>` (`Spawn ["rm", "-rf", "/"]`).
fn faultArgs(ctx: *Context, code: abi.Code, op: requests.IoOp, args: []const []const u8) void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(ctx.gpa);
    text.appendSlice(ctx.gpa, op.debugName()) catch return;
    text.append(ctx.gpa, ' ') catch return;
    abi.debugStrings(&text, ctx.gpa, args) catch return;
    ctx.fault(code, "{s}", .{text.items});
    assert(text.items.len > op.debugName().len);
}

/// `len` bytes of guest memory at `ptr`; any pointer for `len == 0`.
fn guest(mem: []u8, ptr: u32, len: usize) ?[]u8 {
    if (len == 0) return mem[0..0];
    const end = @as(usize, ptr) + len;
    if (end > mem.len) return null;
    assert(end - ptr == len);
    return mem[ptr..end];
}

/// Copies `src` to `dst`; the size protocol when it does not fit.
fn copyOut(mem: []u8, dst: u32, dst_len: u32, src: []const u8) i32 {
    if (src.len > dst_len) return needMore(mem, dst, dst_len, src.len);
    const window = guest(mem, dst, src.len) orelse return neg(.range);
    @memcpy(window, src);
    assert(src.len <= std.math.maxInt(i32));
    return @intCast(src.len);
}

/// The size protocol: `E_SPACE`, with `need` written to `dst` when it holds 4 bytes.
fn needMore(mem: []u8, dst: u32, dst_len: u32, need: usize) i32 {
    assert(need > dst_len);
    if (dst_len >= 4) {
        const window = guest(mem, dst, 4) orelse return neg(.range);
        const n: u32 = std.math.cast(u32, need) orelse std.math.maxInt(u32);
        std.mem.writeInt(u32, window[0..4], n, .little);
    }
    return neg(.space);
}
