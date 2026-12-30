//! The expression-function half of the process host: `<prefix>.f(...)` of a plugin as an
//! `elab.Funcs`. A call answers from the plugin's result cache, keyed by (function, arguments),
//! else with one synchronous call under `CALL_MS`; errors are cached too, until a `reload`. A
//! function that gave no answer in time is not asked again for `SLOW_MS`. A child that does not run
//! is not started here (`Host.want`): what is not cached is not loaded. The host's lock is held for
//! the whole call (`callFn`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../../../entity/expr/expr.zig");
const elab = @import("../../../entity/elab/elab.zig");
const proto = @import("protocol.zig");
const worker_mod = @import("worker.zig");
const host_mod = @import("host.zig");

const Host = host_mod.Host;
const Plugin = host_mod.Plugin;
const Cached = host_mod.Cached;
const FuncResult = elab.values.FuncResult;
const CACHE_MAX = host_mod.CACHE_MAX;

/// The `elab.Funcs` callback: `name` of the plugin whose prefix it carries, null for any other.
pub fn callFn(ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?FuncResult {
    const h: *Host = @ptrCast(@alignCast(ctx.?));
    h.lock.lockUncancelable(h.io);
    defer h.lock.unlock(h.io);
    for (h.plugins.items) |p| {
        if (p.dead) continue;
        const base = baseOf(p, name) orelse continue;
        return callFuncImpl(h, p, name, base, args) catch null;
    }
    return null;
}

/// Whether `name` is `<prefix>.` of `p` and a word.
pub fn prefixed(p: *const Plugin, name: []const u8) bool {
    if (name.len <= p.prefix.len + 1 or name[p.prefix.len] != '.') return false;
    return std.mem.startsWith(u8, name, p.prefix);
}

/// `name` without `<prefix>.` when it is a function of `p`; null otherwise.
pub fn baseOf(p: *const Plugin, name: []const u8) ?proto.Decl {
    if (!prefixed(p, name)) return null;
    const base = name[p.prefix.len + 1 ..];
    for (p.decls) |d| if (std.mem.eql(u8, d.name, base)) return d;
    return null;
}

fn fault(
    p: *Plugin,
    gpa: Allocator,
    code: expr.Code,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!FuncResult {
    p.text.clearRetainingCapacity();
    try p.text.print(gpa, fmt, args);
    return .{ .err = .{ .code = code, .msg = p.text.items } };
}

/// One function call (see the file header); null: no answer in time or the child does not run.
fn callFuncImpl(
    h: *Host,
    p: *Plugin,
    name: []const u8,
    d: proto.Decl,
    args: []const expr.Value,
) Allocator.Error!?FuncResult {
    assert(name.len > p.prefix.len + 1);
    if (args.len < d.min or args.len > d.max) {
        const fmt = "{s} takes {d} arguments, got {d}";
        return try fault(p, h.gpa, .X008, fmt, .{ name, d.max, args.len });
    }
    _ = h.scratch.reset(.retain_capacity);
    const sa = h.scratch.allocator();
    const list = (try proto.argList(sa, args)) orelse {
        const fmt = "{s}: an argument is not a finite number, bool or string";
        return try fault(p, h.gpa, .X003, fmt, .{name});
    };
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(name);
    hasher.update("\x00");
    hasher.update(list);
    const key = hasher.final();
    if (p.cache.get(key)) |c| return try fromCache(h, p, c);
    const fn_key = std.hash.Wyhash.hash(0, name);
    if (p.slow.get(fn_key)) |at| {
        const ago = at.durationTo(std.Io.Timestamp.now(h.io, .awake)).toMilliseconds();
        if (ago < host_mod.SLOW_MS) return null;
        _ = p.slow.remove(fn_key);
    }
    if (!p.up()) return null;
    const id = p.nextId();
    const line = try proto.call(sa, id, name[p.prefix.len + 1 ..], list);
    if (line.len > worker_mod.LINE_MAX) {
        return try fault(p, h.gpa, .X003, "{s}: arguments over 64 KiB", .{name});
    }
    if (!p.worker.send(h.io, line)) return null;
    const m = (try answerImpl(h, p, id)) orelse {
        // Alive and silent: one that died is `want`'s to start again.
        if (p.worker.alive()) try p.slow.put(h.gpa, fn_key, std.Io.Timestamp.now(h.io, .awake));
        return null;
    };
    h.noteReads(p, m.reads);
    return try store(h, p, key, m);
}

/// The reply with id `id`, reading (and routing the other ids' lines) for at most `CALL_MS`.
fn answerImpl(h: *Host, p: *Plugin, id: u32) Allocator.Error!?proto.Msg {
    assert(id != 0);
    const since = std.Io.Timestamp.now(h.io, .awake);
    // The whole wait is `CALL_MS`: other jobs' lines do not extend it.
    // A line per pass; ends on the answer, a timeout or the end of the child.
    while (p.worker.alive()) {
        const gone = since.durationTo(std.Io.Timestamp.now(h.io, .awake)).toMilliseconds();
        const left = h.call_ms -| @as(u32, @intCast(std.math.clamp(gone, 0, h.call_ms)));
        const line = switch (p.worker.next(h.io, left)) {
            .line => |l| l,
            .timeout => return null,
            .gone, .too_long => {
                h.orphan(p);
                return null;
            },
        };
        const m = (try proto.parseMsg(h.scratch.allocator(), line)) orelse continue;
        if (m.id == id and (m.body == .ok or m.body == .err)) return m;
        _ = h.route(p, m);
    }
    return null;
}

fn fromCache(h: *Host, p: *Plugin, c: Cached) Allocator.Error!FuncResult {
    return switch (c) {
        .num => |x| .{ .value = .{ .num = x } },
        .boolean => |b| .{ .value = .{ .bool = b } },
        .str => |s| blk: {
            p.text.clearRetainingCapacity();
            try p.text.appendSlice(h.gpa, s);
            break :blk .{ .value = .{ .str = p.text.items } };
        },
        .fault => |f| try fault(p, h.gpa, f.code, "{s}", .{f.msg}),
    };
}

/// Caches the answer `m` under `key` and returns it as a result.
fn store(h: *Host, p: *Plugin, key: u64, m: proto.Msg) Allocator.Error!FuncResult {
    if (p.cache.count() >= CACHE_MAX) h.clearCache(p);
    const c: Cached = switch (m.body) {
        .ok => |v| switch (v) {
            .num => |x| .{ .num = x },
            .boolean => |b| .{ .boolean = b },
            .str => |s| .{ .str = try h.gpa.dupe(u8, s) },
        },
        .err => |f| .{ .fault = .{ .code = f.code, .msg = try h.gpa.dupe(u8, f.msg) } },
        else => unreachable,
    };
    try p.cache.put(h.gpa, key, c);
    return fromCache(h, p, c);
}
