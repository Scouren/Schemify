//! The lines of the process plugin protocol (docs/plugins/process-plugins.md), as pure
//! functions: the ones the host writes (`hello`, `call`, `tool`) and the ones it reads
//! (`parseHello`, `parseMsg`). One JSON object per line, at most `worker.LINE_MAX` bytes.
//!
//!     host   {"abi":1,"root":"<project>","op_dir":"<dir>"}
//!     plugin {"abi":1,"prefix":"p","functions":[{"name":"w","arity":[3,4]}],"tools":["p.t"]}
//!            (`"tools"` is accepted and ignored: the tool rows come from `tools.records`)
//!     host   {"id":7,"fn":"w","args":[1,"nch",2.5]}      plugin {"id":7,"ok":3.5}
//!     host   {"id":8,"tool":"p.t","args":{...}}          plugin {"id":8,"progress":"text"}
//!                                                        plugin {"id":8,"result":{...}}
//!     host   {"event":"saved","doc":3,"path":"a.shcomp","cell":"a"}   (no reply; only the
//!            events the hello lists in `"events"`)
//!     any failure: {"id":N,"err":{"code":"X010","msg":"why"}}
//!     any answer may add "reads":["/abs/path",...]: the files it read (the kit-learn report)
//!     "reload":true on a result: every cached function value is stale
//!
//! Failure: a line that is no message is `null`/`.err` text, never a crash.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const expr = @import("../../../entity/expr/expr.zig");

pub const ABI = 1;
const FUNCS_MAX = 256;
/// Paths one answer may report as read, and the longest one.
pub const READS_MAX = 256;
const PATH_MAX = 4096;

/// The milliseconds a call's `timeout_s` argument gives its job, and a minute for the tool to
/// say so itself; 0 without one.
pub fn timeoutMs(a: Allocator, args: []const u8) Allocator.Error!u32 {
    var t: json.Tree = .empty;
    const root = switch (try json.parse(&t, a, args)) {
        .ok => |n| n,
        .err => return 0,
    };
    const s = t.asNum(t.get(root, "timeout_s") orelse return 0) orelse return 0;
    return @as(u32, @trunc(std.math.clamp(s, 0, 24 * 3600) + 60)) * 1000;
}

/// Whether `p` is a path the host believes: absolute, no NUL or newline, no `.` or `..` part,
/// at most `PATH_MAX` bytes. A plugin cannot name a relative or traversing path as read.
pub fn readable(p: []const u8) bool {
    if (p.len == 0 or p.len > PATH_MAX or p[0] != '/') return false;
    if (std.mem.indexOfAny(u8, p, "\x00\n") != null) return false;
    var it = std.mem.splitScalar(u8, p[1..], '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return false;
    }
    return true;
}

/// A function the plugin declares: `name` without the prefix, and its argument counts.
pub const Decl = struct { name: []const u8, min: u8, max: u8 };

pub const Hello = struct {
    prefix: []const u8,
    funcs: []const Decl,
    /// The editor events it wants as notifications (`doc_opened`, `doc_closed`, `saved`,
    /// `doc_changed`, `selection_changed`).
    events: []const []const u8 = &.{},
};

const HelloRes = union(enum) { ok: Hello, err: []const u8 };

/// What a function answer carries.
pub const Value = union(enum) { num: f64, str: []const u8, boolean: bool };

pub const Fault = struct { code: expr.Code, msg: []const u8 };

/// One line from the plugin.
pub const Msg = struct {
    id: u32,
    /// The absolute paths the plugin says it read for this answer (`"reads":[...]`); the host
    /// keeps those that pass `readable`.
    reads: []const []const u8 = &.{},
    body: union(enum) {
        ok: Value,
        err: Fault,
        progress: []const u8,
        /// The result object, as JSON text, and whether cached values are now stale.
        result: struct { text: []const u8, reload: bool },
    },
};

/// An editor event the plugin asked for (`"events"` of its hello): `kind`, the document it is
/// about (`doc`, null for none), its project path and cell (empty: not known), and for
/// `doc_changed` the edit `epoch`. One line.
pub fn event(
    a: Allocator,
    kind: []const u8,
    doc: ?u32,
    path: []const u8,
    cell: []const u8,
    epoch: ?u32,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"event\":");
    try json.writeStr(kind, a, &out);
    if (doc) |d| try out.print(a, ",\"doc\":{d}", .{d});
    if (epoch) |x| try out.print(a, ",\"epoch\":{d}", .{x});
    if (path.len > 0) {
        try out.appendSlice(a, ",\"path\":");
        try json.writeStr(path, a, &out);
    }
    if (cell.len > 0) {
        try out.appendSlice(a, ",\"cell\":");
        try json.writeStr(cell, a, &out);
    }
    try out.append(a, '}');
    return out.items;
}

/// The handshake line the host writes.
pub fn hello(a: Allocator, root: []const u8, op_dir: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"abi\":{d},\"root\":", .{ABI});
    try json.writeStr(root, a, &out);
    try out.appendSlice(a, ",\"op_dir\":");
    try json.writeStr(op_dir, a, &out);
    try out.append(a, '}');
    return out.items;
}

/// The arguments of a call as a JSON array; null when one cannot be JSON (a non-finite number,
/// a complex).
pub fn argList(a: Allocator, list: []const expr.Value) Allocator.Error!?[]const u8 {
    assert(list.len <= expr.max_plugin_args);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (list, 0..) |v, i| {
        if (i > 0) try out.append(a, ',');
        switch (v) {
            .num => |x| {
                if (!std.math.isFinite(x)) return null;
                var buf: [json.number_max]u8 = undefined;
                try out.appendSlice(a, json.number(&buf, x));
            },
            .int => |n| try out.print(a, "{d}", .{n}),
            .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
            .str => |s| try json.writeStr(s, a, &out),
            .cnum => return null,
        }
    }
    try out.append(a, ']');
    return out.items;
}

/// A function call line over `args_text` (`argList`).
pub fn call(
    a: Allocator,
    id: u32,
    name: []const u8,
    args_text: []const u8,
) Allocator.Error![]const u8 {
    assert(args_text.len >= 2);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"id\":{d},\"fn\":", .{id});
    try json.writeStr(name, a, &out);
    try out.appendSlice(a, ",\"args\":");
    try out.appendSlice(a, args_text);
    try out.append(a, '}');
    return out.items;
}

/// A tool call line; `args` is the verbatim JSON object text.
pub fn tool(a: Allocator, id: u32, name: []const u8, args: []const u8) Allocator.Error![]const u8 {
    assert(args.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"id\":{d},\"tool\":", .{id});
    try json.writeStr(name, a, &out);
    try out.appendSlice(a, ",\"args\":");
    try out.appendSlice(a, args);
    try out.append(a, '}');
    return out.items;
}

/// A module's call of its child as it wrote it, `<tool> <JSON object>`; null when it is not that.
/// The arguments go into a protocol line verbatim, so they are one whole JSON object and hold no
/// line break (JSON allows them between tokens; a second line would be a message of its own).
pub fn askOf(a: Allocator, data: []const u8) Allocator.Error!?struct { []const u8, []const u8 } {
    const sp = std.mem.indexOfScalar(u8, data, ' ') orelse return null;
    const name = data[0..sp];
    const args = std.mem.trim(u8, data[sp + 1 ..], " ");
    if (name.len == 0 or name.len > 64) return null;
    for (name) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '.') return null;
    }
    if (args.len == 0 or args[0] != '{') return null;
    if (std.mem.indexOfAny(u8, args, "\r\n") != null) return null;
    if (!std.unicode.utf8ValidateSlice(args)) return null;
    var t: json.Tree = .empty;
    defer t.deinit(a);
    if (try json.parse(&t, a, args) == .err) return null;
    return .{ name, args };
}

test "a module's call is a tool name and one JSON object on one line" {
    const gpa = std.testing.allocator;
    const got = (try askOf(gpa, "demo.echo {\"text\": \"a\\nb\"}")).?;
    try std.testing.expectEqualStrings("demo.echo", got[0]);
    try std.testing.expectEqualStrings("{\"text\": \"a\\nb\"}", got[1]);
    for ([_][]const u8{
        "",
        "demo.echo",
        "demo.echo ",
        " {}",
        "demo.echo [1]",
        "demo.echo {",
        "demo.echo {}{}",
        "demo.echo {} {\"id\":0}",
        "Demo {}",
        "a\"b {}",
        "demo.echo {}\n",
        "demo.echo {\"a\":\n1}",
        "demo.echo {\"a\":\"\xff\"}",
    }) |bad| try std.testing.expectEqual(null, try askOf(gpa, bad));
}

/// The handshake answer; texts are copied into `a`.
pub fn parseHello(a: Allocator, line: []const u8) Allocator.Error!HelloRes {
    assert(line.len <= 1 << 20);
    var t: json.Tree = .empty;
    defer t.deinit(a);
    const root = switch (try json.parse(&t, a, line)) {
        .ok => |n| n,
        .err => return .{ .err = "the handshake is not JSON" },
    };
    const abi = t.get(root, "abi") orelse return .{ .err = "the handshake has no `abi`" };
    if (t.asNum(abi) != ABI) return .{ .err = "the plugin speaks another ABI than 1" };
    const prefix = if (t.get(root, "prefix")) |n| t.asStr(n) else null;
    if (prefix == null) return .{ .err = "the handshake has no `prefix`" };
    var funcs: std.ArrayList(Decl) = .empty;
    const list = t.get(root, "functions") orelse
        return .{ .err = "the handshake has no `functions`" };
    for (t.items(list)) |n| {
        if (funcs.items.len == FUNCS_MAX) return .{ .err = "more than 256 functions" };
        const name = if (t.get(n, "name")) |x| t.asStr(x) else null;
        const ar = t.get(n, "arity") orelse return .{ .err = "a function has no `arity`" };
        const lo = t.items(ar);
        if (name == null or lo.len != 2) return .{ .err = "a function is {name, arity:[min,max]}" };
        const min = t.asNum(lo[0]) orelse return .{ .err = "an arity is two numbers" };
        const max = t.asNum(lo[1]) orelse return .{ .err = "an arity is two numbers" };
        if (!(min >= 0 and max >= min and max <= expr.max_plugin_args)) {
            return .{ .err = "an arity is 0 <= min <= max <= the argument limit" };
        }
        try funcs.append(a, .{
            .name = try a.dupe(u8, name.?),
            .min = @intFromFloat(min),
            .max = @intFromFloat(max),
        });
    }
    var events: std.ArrayList([]const u8) = .empty;
    if (t.get(root, "events")) |es| for (t.items(es)) |n| {
        if (t.asStr(n)) |e| try events.append(a, try a.dupe(u8, e));
    };
    return .{ .ok = .{
        .prefix = try a.dupe(u8, prefix.?),
        .funcs = funcs.items,
        .events = events.items,
    } };
}

/// One message line; null when it is no message of the protocol. Texts are copied into `a`.
pub fn parseMsg(a: Allocator, line: []const u8) Allocator.Error!?Msg {
    assert(line.len <= 1 << 20);
    var t: json.Tree = .empty;
    defer t.deinit(a);
    const root = switch (try json.parse(&t, a, line)) {
        .ok => |n| n,
        .err => return null,
    };
    const idn = t.get(root, "id") orelse return null;
    const idv = t.asNum(idn) orelse return null;
    if (!(idv >= 0 and idv < 4294967296.0)) return null;
    const id: u32 = @intFromFloat(idv);
    var reads: std.ArrayList([]const u8) = .empty;
    if (t.get(root, "reads")) |rs| for (t.items(rs)) |n| {
        if (t.asStr(n)) |p| if (readable(p) and reads.items.len < READS_MAX) {
            try reads.append(a, try a.dupe(u8, p));
        };
    };
    if (t.get(root, "ok")) |n| {
        const v = (try value(a, &t, n)) orelse return null;
        return .{ .id = id, .reads = reads.items, .body = .{ .ok = v } };
    }
    if (t.get(root, "err")) |n| {
        return .{ .id = id, .reads = reads.items, .body = .{ .err = try fault(a, &t, n) } };
    }
    if (t.get(root, "progress")) |n| {
        const s = t.asStr(n) orelse return null;
        return .{ .id = id, .body = .{ .progress = try a.dupe(u8, s) } };
    }
    const r = t.get(root, "result") orelse return null;
    var text: std.ArrayList(u8) = .empty;
    try json.write(&t, r, a, &text);
    const reload = if (t.get(root, "reload")) |n| t.asBool(n) orelse false else false;
    return .{ .id = id, .reads = reads.items, .body = .{ .result = .{
        .text = text.items,
        .reload = reload,
    } } };
}

fn value(a: Allocator, t: *const json.Tree, n: json.Node) Allocator.Error!?Value {
    return switch (t.tagOf(n)) {
        .num => .{ .num = t.asNum(n).? },
        .boolean => .{ .boolean = t.asBool(n).? },
        .str => .{ .str = try a.dupe(u8, t.asStr(n).?) },
        else => null,
    };
}

fn fault(a: Allocator, t: *const json.Tree, n: json.Node) Allocator.Error!Fault {
    const code_text = if (t.get(n, "code")) |c| t.asStr(c) orelse "" else "";
    const msg = if (t.get(n, "msg")) |m| t.asStr(m) orelse "" else "";
    return .{
        .code = std.meta.stringToEnum(expr.Code, code_text) orelse .X010,
        .msg = try a.dupe(u8, msg),
    };
}

test "lines round trip" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = (try argList(a, &.{ .{ .str = "nch" }, .{ .num = 5e-7 }, .{ .int = 3 } })).?;
    try t.expectEqualStrings("[\"nch\",5e-7,3]", list);
    const line = try call(a, 7, "w", list);
    try t.expectEqualStrings("{\"id\":7,\"fn\":\"w\",\"args\":[\"nch\",5e-7,3]}", line);
    try t.expect((try argList(a, &.{.{ .num = std.math.inf(f64) }})) == null);
    const m = (try parseMsg(a, "{\"id\":7,\"ok\":3.5}")).?;
    try t.expectEqual(@as(f64, 3.5), m.body.ok.num);
    const e = (try parseMsg(a, "{\"id\":2,\"err\":{\"code\":\"X008\",\"msg\":\"no\"}}")).?;
    try t.expectEqual(expr.Code.X008, e.body.err.code);
    const r = (try parseMsg(a, "{\"id\":9,\"result\":{\"a\":1},\"reload\":true}")).?;
    try t.expectEqualStrings("{\"a\":1}", r.body.result.text);
    try t.expect(r.body.result.reload);
    try t.expect((try parseMsg(a, "not json")) == null);
    const rd = (try parseMsg(a, "{\"id\":3,\"ok\":1," ++
        "\"reads\":[\"/k/a.lib\",\"rel\",\"/k/../x\",\"/k/b\"]}")).?;
    try t.expectEqual(@as(usize, 2), rd.reads.len); // the relative and the traversing path drop
    try t.expectEqualStrings("/k/b", rd.reads[1]);
    const hello_line =
        "{\"abi\":1,\"prefix\":\"p\",\"functions\":[{\"name\":\"w\",\"arity\":[3,4]}]}";
    const h = try parseHello(a, hello_line);
    try t.expectEqual(@as(u8, 4), h.ok.funcs[0].max);
    try t.expect((try parseHello(a, "{\"abi\":2}")) == .err);
}
