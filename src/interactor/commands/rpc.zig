//! The command stream's JSON-RPC methods over the editor: a request becomes a queued command,
//! answered with the status it leaves (`queue.commandAnswered`, so it runs as `.stream` under the
//! stream's consent rules), or an immediate answer. The socket server is the app's.
//!
//! Methods are the command table's names (core, plugin and user rows, `<name>.<word>`
//! suffixes included) plus `rpc.methods`; params are an array of strings, joined as
//! line-record values. Errors: `-32601` unknown method, `-32602` bad params. Allocation
//! failure is the only other error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const json = @import("../../entity/json/json.zig");
const abi = @import("../../abi/abi.zig");
const ed = @import("editor.zig");
const queue = @import("queue.zig");
const Editor = ed.Editor;

/// A JSON-RPC error: code and message (`gpa`-owned).
const RpcError = struct { code: i32, message: []u8 };

/// What `dispatch` did with a request.
const Dispatched = union(enum(u8)) {
    /// Queued as a command: the ticket for `queue.takeSaid`.
    queued: u32,
    /// Answered now: a result node in the caller's tree.
    result: json.Node,
    /// Answered now: an error.
    err: RpcError,
};

/// Runs `method` with `params` (a node of `t`) against the editor; a result is written to
/// `t`.
pub fn dispatch(
    e: *Editor,
    t: *json.Tree,
    method: []const u8,
    params: json.Node,
) Allocator.Error!Dispatched {
    assert(params < t.len());
    if (std.mem.eql(u8, method, "rpc.methods")) return .{ .result = try methods(e, t) };
    if (method.len == 0 or e.commands.resolveArg(method)[0] == .unknown) {
        const msg = try std.fmt.allocPrint(e.gpa, "no command `{s}`", .{method});
        return .{ .err = .{ .code = json.wire.METHOD_NOT_FOUND, .message = msg } };
    }
    const items: []const json.Node = if (t.tagOf(params) == .arr) t.items(params) else &.{};
    var bad = t.tagOf(params) != .arr;
    for (items) |n| bad = bad or t.tagOf(n) != .str;
    if (bad) {
        const msg = try e.gpa.dupe(u8, "params: an array of strings");
        return .{ .err = .{ .code = json.wire.INVALID_PARAMS, .message = msg } };
    }
    var arg: std.ArrayList(u8) = .empty;
    defer arg.deinit(e.gpa);
    for (items, 0..) |n, i| {
        if (i > 0) try arg.append(e.gpa, ' ');
        abi.text.pushValue(&arg, e.gpa, t.asStr(n).?) catch return error.OutOfMemory;
    }
    assert(arg.items.len + 1 >= items.len); // a value per param, space separated
    return .{ .queued = try queue.commandAnswered(e, method, arg.items) };
}

/// Every method name, as an array node of `t`: `rpc.methods`, the core commands, then the
/// plugin and user commands, sorted and distinct.
pub fn methods(e: *const Editor, t: *json.Tree) Allocator.Error!json.Node {
    const gpa = e.gpa;
    var nodes: std.ArrayList(json.Node) = .empty;
    defer nodes.deinit(gpa);
    try nodes.append(gpa, try t.str(gpa, "rpc.methods"));
    for (commands.ROWS) |r| try nodes.append(gpa, try t.str(gpa, r.name));
    var other: std.ArrayList([]const u8) = .empty;
    defer other.deinit(gpa);
    for (0..e.commands.plugin.len()) |i| try other.append(gpa, e.commands.plugin.get(i));
    for (0..e.commands.user.len()) |i| try other.append(gpa, e.commands.user.get(i));
    std.mem.sort([]const u8, other.items, {}, lessStr);
    for (other.items, 0..) |n, i| {
        if (i > 0 and std.mem.eql(u8, other.items[i - 1], n)) continue;
        try nodes.append(gpa, try t.str(gpa, n));
    }
    assert(nodes.items.len > commands.ROWS.len);
    return t.arr(gpa, nodes.items);
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "methods list every command; unknown names and bad params are refused" {
    const tt = std.testing;
    const gpa = tt.allocator;
    const doc = @import("../../entity/doc/doc.zig");
    const format = @import("../../entity/format/format.zig");
    const session_mod = @import("../../entity/session/session.zig");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    var e: Editor = .init(gpa, p, try session_mod.Session.init(gpa, "/p", &.{"/p"}));
    defer e.deinit();
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    const empty = try t.arr(gpa, &.{});
    const all = (try dispatch(&e, &t, "rpc.methods", empty)).result;
    try tt.expectEqual(commands.ROWS.len + 1, t.items(all).len);
    const none = (try dispatch(&e, &t, "no.such", empty)).err;
    defer gpa.free(none.message);
    try tt.expectEqual(@as(i32, -32601), none.code);
    try tt.expectEqualStrings("no command `no.such`", none.message);
    const num = try t.num(gpa, 3);
    const bad = (try dispatch(&e, &t, "edit.undo", num)).err;
    defer gpa.free(bad.message);
    try tt.expectEqual(@as(i32, -32602), bad.code);
    const args = try t.arr(gpa, &.{ try t.str(gpa, "a b"), try t.str(gpa, "c") });
    const q = try dispatch(&e, &t, "file.open", args);
    try tt.expectEqualStrings("\"a b\" c", e.q.queued.items[0].arg);
    try tt.expect(e.q.queued.items[0].caller == .stream);
    try tt.expectEqual(@as(?u32, q.queued), e.q.queued.items[0].ticket);
}

/// An editor with one tab on tests/fixtures/format/ota5t.shcomp (run from the repository root)
fn openOta(gpa: Allocator) !Editor {
    const doc = @import("../../entity/doc/doc.zig");
    const format = @import("../../entity/format/format.zig");
    const session_mod = @import("../../entity/session/session.zig");
    const io = std.testing.io;
    const lim: std.Io.Limit = .limited(1 << 22);
    const path = "tests/fixtures/format/ota5t.shcomp";
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, lim);
    assert(bytes.len > 0);
    defer gpa.free(bytes);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const o = try p.open(gpa, "", "ota5t.shcomp", bytes, null, &diags);
    gpa.free(o.diags);
    var s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    errdefer s.deinit(gpa);
    var e: Editor = .init(gpa, p, s);
    errdefer e.deinit();
    try e.session.docs.add(gpa, o.handle, "/p/ota5t.shcomp", "/p/.schemify/journal/x.journal");
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, .schematic, false);
    assert(e.active() != null);
    return e;
}

/// Runs the queue and takes what `ticket` said (the caller frees it).
fn said(e: *Editor, ticket: u32) ![]u8 {
    var reqs: @import("apply.zig").Reqs = .empty;
    defer reqs.deinit(e.gpa);
    _ = try queue.dispatchQueued(e, &reqs);
    return (try queue.takeSaid(e, ticket)).?;
}

test "every registered command is reachable" {
    const gpa = std.testing.allocator;
    var e = try openOta(gpa);
    defer e.deinit();
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    const none = try t.arr(gpa, &.{});
    const all = (try dispatch(&e, &t, "rpc.methods", none)).result;
    for (t.items(all)) |n| {
        const name = t.asStr(n).?;
        if (std.mem.eql(u8, name, "rpc.methods")) continue;
        try std.testing.expect((try dispatch(&e, &t, name, none)) == .queued);
    }
    try std.testing.expect((try dispatch(&e, &t, "layers.set_current.3", none)) == .queued);
    for ([_][]const u8{ "no.such_command", "edit.undo.x" }) |m| {
        const r = (try dispatch(&e, &t, m, none)).err;
        defer gpa.free(r.message);
        try std.testing.expectEqual(json.wire.METHOD_NOT_FOUND, r.code);
    }
    const bad = try t.arr(gpa, &.{try t.num(gpa, 1)});
    const r = (try dispatch(&e, &t, "edit.undo", bad)).err;
    defer gpa.free(r.message);
    try std.testing.expectEqual(json.wire.INVALID_PARAMS, r.code);
    try std.testing.expectEqualStrings("params: an array of strings", r.message);
}

test "consent commands refuse the command stream; each answer carries its own status" {
    const gpa = std.testing.allocator;
    var e = try openOta(gpa);
    defer e.deinit();
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    const none = try t.arr(gpa, &.{});
    const consent = [_][]const u8{
        "edit.accept_staged", "edit.reject_staged", "core.trust.ok",
        "core.trust.skip",    "file.delete_files",  "pdk.remote.trust",
    };
    for (consent) |name| {
        const ticket = (try dispatch(&e, &t, name, none)).queued;
        const s = try said(&e, ticket);
        defer gpa.free(s);
        try std.testing.expect(std.mem.indexOf(u8, s, "needs you (a click or a key)") != null);
        try std.testing.expect(!e.dialogs.modal());
    }
    for (0..2) |_| {
        const ticket = (try dispatch(&e, &t, "edit.pop", none)).queued;
        const s = try said(&e, ticket);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("already at the top level", s);
    }
    const never = try queue.takeSaid(&e, 9999);
    defer gpa.free(never.?);
    try std.testing.expectEqualStrings("", never.?);
}
