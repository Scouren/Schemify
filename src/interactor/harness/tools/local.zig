//! The `runs harness` executors that need no editor: `tools.list`, `tools.call`, `commands.search`,
//! `commands.describe` and `todo.write`, with the result shapes; the gate, recompute, task, memory
//! and artifact rows route to their files.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const gates = @import("gates.zig");
const recompute = @import("recompute/recompute.zig");
const state = @import("state.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);

/// Runs a `runs harness` row.
pub fn run(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(t.runs == .harness);
    const n = t.name;
    if (std.mem.startsWith(u8, n, "gate.")) return gates.run(h, a, n, args);
    if (std.mem.startsWith(u8, n, "recompute.")) return recompute.tool(h, a, n, args);
    const stateful = std.mem.startsWith(u8, n, "task.") or eql(n, "artifact.read");
    if (stateful) return state.run(h, a, n, args);
    if (eql(n, "skill.read")) return @import("skill.zig").read(h, a, args);
    if (eql(n, "topology.search")) return @import("library.zig").search(a, args);
    if (eql(n, "tools.list")) return toolsList(h, a, args);
    if (eql(n, "tools.call")) return toolsCall(h, a, args);
    if (eql(n, "commands.search")) return commandsSearch(h, a, args);
    if (eql(n, "commands.describe")) return commandsDescribe(h, a, args);
    if (eql(n, "todo.write")) {
        const items = args.list("items").len;
        return .{ .done = try std.fmt.allocPrint(a, "{{\"items\":{d}}}", .{items}) };
    }
    return reply.notYet(a, n);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn toolsList(h: *const Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(toolcenter.table.CORE.len > 0);
    const group = args.optStr("group") orelse "";
    const source = args.optStr("source") orelse "";
    const limit: usize = @intCast(args.int("limit", 50));
    const offset: usize = @intCast(args.int("offset", 0));
    if (group.len == 0 and limit > PAGE_MAX) if (try groupsList(h, a, source)) |all| return all;
    var out: Out = .empty;
    try out.appendSlice(a, "{\"tools\":[");
    var total: usize = 0;
    var k: usize = 0;
    const core_n = toolcenter.table.FILE_ORDER.len;
    const rows_n = core_n + if (h.ports.dyn) |d| d.rows.len else 0;
    for (0..rows_n) |i| {
        const core = i < core_n;
        if (source.len > 0 and !eql(source, if (core) "core" else "package")) continue;
        const t = if (core)
            toolcenter.table.CORE[toolcenter.table.FILE_ORDER[i]]
        else
            h.ports.dyn.?.rows.get(i - core_n);
        if (!callable(&t) or (group.len > 0 and !eql(@tagName(t.group), group))) continue;
        total += 1;
        if (total <= offset or k == limit) continue;
        if (out.items.len > PAGE_BYTES) continue; // full: no later row fits either
        if (k > 0) try out.append(a, ',');
        k += 1;
        try rowJson(a, &out, &t);
    }
    try out.print(a, "],\"total\":{d}", .{total});
    if (total == 0 and group.len > 0 and std.meta.stringToEnum(toolcenter.row.Group, group) == null) {
        return .{ .err = try std.fmt.allocPrint(a, "tools.list: no group `{s}`: {s}", .{
            group, comptime groupNames(),
        }) };
    }
    if (eql(source, "command")) {
        try out.appendSlice(a, ",\"note\":\"commands: commands.search finds them\"");
    }
    try @import("reads.zig").more(a, &out, total, offset + k, "tools");
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// Rows of every group a `tools.list` page lists: a longer list answers with the groups.
const PAGE_MAX: usize = 50;
/// Bytes of rows a page shows; the rest is the next page.
const PAGE_BYTES: usize = 6 << 10;

/// How many tools each group has: the answer to a long list of every group (its rows are 200
/// bytes each, and the model has the names already). Null when they are few enough to list.
fn groupsList(h: *const Harness, a: Allocator, source: []const u8) Allocator.Error!?Reply {
    var n: std.enums.EnumArray(toolcenter.row.Group, u32) = .initFill(0);
    var total: u32 = 0;
    if (!eql(source, "package")) for (&toolcenter.table.CORE) |*t| {
        const here = @intFromBool(callable(t));
        n.getPtr(t.group).* += here;
        total += here;
    };
    if (!eql(source, "core")) if (h.ports.dyn) |d| for (0..d.rows.len) |i| {
        const t = d.rows.get(i);
        const here = @intFromBool(callable(&t));
        n.getPtr(t.group).* += here;
        total += here;
    };
    if (total <= PAGE_MAX) return null;
    var out: Out = .empty;
    try out.appendSlice(a, "{\"groups\":[");
    var first = true;
    for (std.enums.values(toolcenter.row.Group)) |g| {
        if (n.get(g) == 0) continue;
        const gap = if (first) "" else ",";
        first = false;
        try out.print(a, "{s}{{\"group\":\"{t}\",\"tools\":{d}}}", .{ gap, g, n.get(g) });
    }
    try out.print(a, "],\"total\":{d},\"more\":\"give `group` (or a limit of {d} or less) for " ++
        "the tools themselves\"}}", .{ total, PAGE_MAX });
    assert(!first);
    return .{ .done = out.items };
}

/// The groups, for the error that names them.
fn groupNames() []const u8 {
    var s: []const u8 = "";
    for (std.meta.fieldNames(toolcenter.row.Group)) |n| s = s ++ (if (s.len > 0) ", " else "") ++ n;
    return s;
}

/// Whether the model may call row `t`: a package row that provides a capability is called by
/// the core tool of that capability (a project script's runner is the one exception).
pub fn callable(t: *const Tool) bool {
    return t.provides.len == 0 or eql(t.provides, "script.run");
}

fn rowJson(a: Allocator, out: *Out, t: *const Tool) !void {
    try out.appendSlice(a, "{\"name\":");
    try json.writeStr(t.name, a, out);
    try out.print(a, ",\"group\":\"{s}\",\"effect\":\"{s}\",\"source\":\"{s}\",\"tier\":\"{s}\"", .{
        @tagName(t.group), @tagName(t.effect), t.source.word(), @tagName(t.tier),
    });
    try out.appendSlice(a, ",\"line\":");
    try json.writeStr(t.line(), a, out);
    try out.append(a, '}');
}

/// `tools.call`: the target runs through the whole door again, gated as itself.
fn toolsCall(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const name = args.str("name");
    if (eql(name, "tools.call")) return .{ .err = "tools.call: name another tool, not tools.call" };
    var body: Out = .empty;
    try json.write(args.tree, args.tree.get(args.node, "args").?, a, &body);
    return h.call(a, name, body.items);
}

fn commandsSearch(h: *const Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    var hits: [50]toolcenter.catalogue.Hit = undefined;
    const limit: usize = @intCast(args.int("limit", 20));
    assert(limit >= 1);
    assert(limit <= hits.len);
    const found = toolcenter.catalogue.search(args.str("query"), h.ports.dyn, hits[0..limit]);
    if (found.len == 0) return .{ .done = "{\"commands\":[],\"note\":\"nothing matches: try " ++
        "other or fewer words, or tools.list\"}" };
    var out: Out = .empty;
    try out.appendSlice(a, "{\"commands\":[");
    for (found, 0..) |hit, i| {
        if (i > 0) try out.append(a, ',');
        const row = call_mod.rowOf(h, hit.name);
        const doc = if (row) |t| t.doc else "";
        // A command runs through commands.run, a tool through tools.call.
        const what = if (hit.source == .command) "command" else "tool";
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(hit.name, a, &out);
        try out.appendSlice(a, ",\"doc\":");
        try json.writeStr(firstChars(doc, 120), a, &out);
        if (row) |t| if (hit.source != .command) {
            try out.appendSlice(a, ",\"args\":");
            try json.writeStr(try std.fmt.allocPrint(a, "{f}", .{t.args()}), a, &out);
        };
        try out.print(a, ",\"is\":\"{s}\"}}", .{what});
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

/// The first `n` characters (UTF-8) of `s`.
fn firstChars(s: []const u8, n: usize) []const u8 {
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len and k < n) : (k += 1) {
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return s[0..@min(i, s.len)];
}

/// One command's, or one tool's, doc, effect and the agent's verdict; a tool row adds its `schema`
/// and `example`.
fn commandsDescribe(h: *const Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const name = args.str("name");
    assert(name.len > 0);
    const found = call_mod.rowOf(h, name);
    const command = h.ports.commandOf(name);
    if (command == null and found == null) return .{ .err = try std.fmt.allocPrint(
        a,
        "no command `{s}` the agent may run: commands.search finds one",
        .{name},
    ) };
    // A tool and a command may share a name (layout.drc, settings.set): the tool is what the
    // model calls, with a schema.
    const tool = if (found) |t| if (t.source != .command) t else null else null;
    const row: Tool = tool orelse if (command) |c| toolcenter.table.commandRow(c) else found.?;
    var p = h.policy;
    p.ask_mode = h.ports.ask_mode;
    const agent = switch (toolcenter.policy.decide(&row, .agent, &p, .{}).verdict) {
        .allow => "runs",
        .ask => "asks the person first",
        .deny => "refused",
    };
    var out: Out = .empty;
    try out.appendSlice(a, "{\"name\":");
    try json.writeStr(name, a, &out);
    try out.appendSlice(a, ",\"doc\":");
    try json.writeStr(row.doc, a, &out);
    try out.print(a, ",\"effect\":\"{s}\",\"agent\":\"{s}\"", .{ @tagName(row.effect), agent });
    try out.print(a, ",\"is\":\"{s}\"", .{if (tool != null) "tool" else "command"});
    if (tool) |t| {
        try out.appendSlice(a, ",\"schema\":");
        try toolcenter.args.schema(&t, a, &out);
        try out.appendSlice(a, ",\"example\":");
        try json.writeStr(row.example, a, &out);
    }
    try out.append(a, '}');
    return .{ .done = out.items };
}
