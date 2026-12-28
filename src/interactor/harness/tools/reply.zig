//! The words every tool answers with, written once: in an allocator and a format or JSON parts → a
//! `Reply`, or a JSON text. `fail` and `notYet` make the error replies; `Obj` and `Arr` write a
//! JSON object or array member by member (the recompute results, the layout reads); `field`, `flag`
//! and `writeStrs` append members to an object being built in an `Out`. No file here runs a tool;
//! it imports only `ports.zig` for `Reply`.
//!
//! Contents: LIST_MAX, Obj, Arr, fail, notYet, field, flag, writeStrs.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const ports_mod = @import("ports.zig");
const Reply = ports_mod.Reply;
const Out = std.ArrayList(u8);

/// Rows one list in a result holds (specs, nets, labels, rules, notes).
pub const LIST_MAX: usize = 64;

/// A JSON object written member by member (the result's numbers).
pub const Obj = struct {
    a: Allocator,
    out: Out = .empty,

    pub fn begin(a: Allocator) Allocator.Error!Obj {
        var o: Obj = .{ .a = a };
        try o.out.append(a, '{');
        return o;
    }

    fn key(o: *Obj, k: []const u8) Allocator.Error!void {
        if (o.out.items.len > 1) try o.out.append(o.a, ',');
        try json.writeStr(k, o.a, &o.out);
        try o.out.append(o.a, ':');
    }

    pub fn str(o: *Obj, k: []const u8, v: []const u8) Allocator.Error!void {
        try o.key(k);
        try json.writeStr(v, o.a, &o.out);
    }

    pub fn num(o: *Obj, k: []const u8, v: ?f64) Allocator.Error!void {
        try o.key(k);
        const x = v orelse return o.out.appendSlice(o.a, "null");
        var buf: [json.number_max]u8 = undefined;
        try o.out.appendSlice(o.a, json.number(&buf, x));
    }

    pub fn boolean(o: *Obj, k: []const u8, v: bool) Allocator.Error!void {
        try o.key(k);
        try o.out.appendSlice(o.a, if (v) "true" else "false");
    }

    /// A member whose value is JSON text already.
    pub fn raw(o: *Obj, k: []const u8, v: []const u8) Allocator.Error!void {
        assert(v.len > 0);
        try o.key(k);
        try o.out.appendSlice(o.a, v);
    }

    pub fn end(o: *Obj) Allocator.Error![]const u8 {
        try o.out.append(o.a, '}');
        return o.out.items;
    }
};

/// A JSON array of objects or strings, at most `max` items.
pub const Arr = struct {
    a: Allocator,
    out: Out = .empty,
    n: usize = 0,
    max: usize = LIST_MAX,

    pub fn push(r: *Arr, item: []const u8) Allocator.Error!void {
        if (r.n >= r.max) return;
        try r.out.append(r.a, if (r.n == 0) '[' else ',');
        try r.out.appendSlice(r.a, item);
        r.n += 1;
    }

    pub fn pushStr(r: *Arr, s: []const u8) Allocator.Error!void {
        var t: Out = .empty;
        try json.writeStr(s, r.a, &t);
        try r.push(t.items);
    }

    pub fn end(r: *Arr) Allocator.Error![]const u8 {
        if (r.n == 0) return "[]";
        try r.out.append(r.a, ']');
        return r.out.items;
    }
};

/// A tool error reply with `args` formatted into `f`, in the call's allocator.
pub fn fail(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, f, args) };
}

/// The answer of a row whose executor is not in this build.
pub fn notYet(a: Allocator, name: []const u8) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, "{s}: not available in this build yet", .{name}) };
}

/// `["a","b"]` of `items`, as a JSON array.
pub fn writeStrs(a: Allocator, out: *Out, items: []const []const u8) Allocator.Error!void {
    try out.append(a, '[');
    for (items, 0..) |s, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(s, a, out);
    }
    try out.append(a, ']');
    assert(out.items[out.items.len - 1] == ']');
}

/// `,"key":"value"` (the value a JSON string).
pub fn field(a: Allocator, out: *Out, key: []const u8, value: []const u8) Allocator.Error!void {
    assert(key.len > 0);
    try out.append(a, ',');
    try json.writeStr(key, a, out);
    try out.append(a, ':');
    try json.writeStr(value, a, out);
}

/// `,"key":true|false`.
pub fn flag(a: Allocator, out: *Out, key: []const u8, value: bool) Allocator.Error!void {
    assert(key.len > 0);
    try out.append(a, ',');
    try json.writeStr(key, a, out);
    try out.appendSlice(a, if (value) ":true" else ":false");
}
