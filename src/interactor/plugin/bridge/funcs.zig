//! The function registry over the plugin host: `ns.f(args)` of an expression becomes the values
//! text of its arguments, a pure `Plugins.call` of the plugin the composition names, and the answer
//! text parsed back as a number, a bool or one quoted string.
//!
//! A function nobody exports, or whose plugin runs an event on a worker, answers null (the
//! record's cached value stands in); a wrong argument count, a complex argument, a plugin's
//! code or an answer that is no value is an expression error. Never fails otherwise.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const plugin = @import("../plugin.zig");
const expr = @import("../../../entity/expr/expr.zig");
const elab = @import("../../../entity/elab/elab.zig");

const FuncResult = elab.values.FuncResult;

/// What one registry call reuses: the argument and answer text and the unquoted string.
pub const Scratch = struct {
    gpa: Allocator,
    args: std.ArrayList(u8) = .empty,
    result: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,

    /// Frees the buffers.
    pub fn deinit(s: *Scratch) void {
        s.args.deinit(s.gpa);
        s.result.deinit(s.gpa);
        s.text.deinit(s.gpa);
    }
};

/// Calls function `name` of the composition of `p` with `args`; null when it is not served.
/// A string answer lives in `s` until the next call.
pub fn call(
    p: *plugin.Plugins,
    s: *Scratch,
    name: []const u8,
    args: []const expr.Value,
) Allocator.Error!?FuncResult {
    assert(name.len > 0);
    assert(args.len <= expr.max_plugin_args);
    const f = &p.composed().functions;
    const row = f.find(name) orelse return null;
    const owner, const fn_id, const arity = .{ f.plugin[row], f.fn_id[row], f.arity[row] };
    if (p.busy(owner)) return null; // its event runs on a worker: the cached value
    if (args.len != arity) return try failed(s, .X008, "{s} takes {d} arguments, got {d}", .{
        name, arity, args.len,
    });
    s.args.clearRetainingCapacity();
    for (args, 0..) |a, k| {
        if (k > 0) try s.args.append(s.gpa, ' ');
        switch (a) {
            .num => |x| try expr.num_text.appendNum(&s.args, s.gpa, x),
            .int => |i| try expr.num_text.appendInt(&s.args, s.gpa, i),
            .bool => |b| try s.args.appendSlice(s.gpa, if (b) "true" else "false"),
            .str => |t| try abi.text.pushValue(&s.args, s.gpa, t),
            .cnum => return try failed(s, .X003, "{s}: complex arguments unsupported", .{name}),
        }
    }
    p.call(owner, fn_id, s.args.items, &s.result, s.gpa) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try failed(s, .X010, "{s}: plugin reports {t}", .{ name, e }),
    };
    const t = std.mem.trim(u8, s.result.items, " \t\r\n");
    return answer(s, name, t) orelse try failed(s, .X003, "{s} returned `{s}`: not a number, " ++
        "bool or quoted string", .{ name, t });
}

/// The value `t` spells: `true`, `false`, one quoted string, a number.
fn answer(s: *Scratch, name: []const u8, t: []const u8) ?FuncResult {
    assert(name.len > 0);
    if (std.mem.eql(u8, t, "true")) return .{ .value = .{ .bool = true } };
    if (std.mem.eql(u8, t, "false")) return .{ .value = .{ .bool = false } };
    if (t.len > 0 and t[0] == '"') {
        var arena: std.heap.ArenaAllocator = .init(s.gpa); // an escaped answer decodes here
        defer arena.deinit();
        var v = abi.text.values(t);
        const one = v.need(arena.allocator()) catch return null;
        v.end() catch return null;
        s.text.clearRetainingCapacity();
        s.text.appendSlice(s.gpa, one.bytes) catch return null;
        return .{ .value = .{ .str = s.text.items } };
    }
    return switch (expr.num_text.parseNum(t)) {
        .ok => |x| .{ .value = .{ .num = x } },
        .err => null,
    };
}

fn failed(
    s: *Scratch,
    code: expr.Code,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!FuncResult {
    s.text.clearRetainingCapacity();
    try s.text.print(s.gpa, fmt, args);
    return .{ .err = .{ .code = code, .msg = s.text.items } };
}

test "a quoted answer of any length decodes, escapes included" {
    const t = std.testing;
    var s: Scratch = .{ .gpa = t.allocator };
    defer s.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(t.allocator);
    try text.append(t.allocator, '"');
    for (0..3000) |_| try text.appendSlice(t.allocator, "\\n");
    try text.append(t.allocator, '"');
    const got = answer(&s, "x.f", text.items) orelse return error.Refused;
    try t.expectEqual(@as(usize, 3000), got.value.str.len);
    for (got.value.str) |c| try t.expectEqual(@as(u8, '\n'), c);
    try t.expect(answer(&s, "x.f", "\"open") == null);
}
