//! What the agent's program says, as rows of the pane: its text as it streams, its calls and what
//! came of them, what it asks. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const agents = @import("../../entity/agent/agents.zig");
const mcp = @import("../../entity/agent/mcp.zig");
const job_rows = @import("job_rows.zig");
const visible = @import("../../entity/harness/harness.zig").transcript.visible;
const wants = @import("wants.zig");
const Thread = @import("thread.zig").Thread;

/// Schemify's tools as an agent names them: the server's name, and the program's own prefix.
const SERVER = "mcp__schemify__";
/// Calls the pane does not show: the program looks for a tool.
const QUIET = [_][]const u8{"ToolSearch"};

pub fn apply(c: *Thread, a: Allocator, e: agents.Event) Allocator.Error!void {
    switch (e) {
        .opens => {
            var out: std.ArrayList(u8) = .empty;
            try c.driver.open(a, &out, c.opening());
            if (out.items.len > 0) if (c.cli) |x| try x.send(out.items);
        },
        .lost => try c.anew(),
        .plan => |args| try plan(c, a, args),
        .session => |id| if (agents.sessionId(id)) {
            c.confirmed = true;
            c.id.clearRetainingCapacity();
            try c.id.appendSlice(c.gpa, id);
        },
        .model => |m| try offer(c, m.first, m.it),
        .commands => |all| {
            _ = c.commands_arena.reset(.retain_capacity);
            c.commands = try ownCommands(c.commands_arena.allocator(), all);
        },
        .usage => |all| {
            _ = c.usage_arena.reset(.retain_capacity);
            c.usage = try ownLimits(c.usage_arena.allocator(), all);
        },
        .text => |piece| {
            c.busy = true; // words that came too late for a turn begin the next
            c.lack = .none;
            if (c.live) |i| return c.rows.grow(c.gpa, i, piece);
            c.live = try c.rows.push(c.gpa, .text, .running, piece, "");
        },
        .said => c.whole(),
        .thinks => c.busy = true,
        .call => |k| try called(c, a, k.id, k.name, k.args),
        .result => |r| {
            const i = take(c, r.id) orelse return;
            const t = c.h.tasks.find(c.rows.rows.items(.task)[i]);
            // The call was answered while its job goes on: so does the row.
            const runs = if (t) |x| x.state == .running else false;
            if (!runs) try job_rows.end(c, i, r.ok, r.text);
        },
        .ask => |q| try ask(c, q),
        .unasked => |id| for (c.asks.items, 0..) |q, i| if (std.mem.eql(u8, q.q.id, id)) {
            _ = c.asks.orderedRemove(i);
            try settled(c, q.n, false);
            c.freeAsk(q);
            return;
        },
        .note => |text| try c.note(.failed, text),
        .signed_out => |why| {
            c.lack = .login;
            c.lack_why.clearRetainingCapacity();
            try c.lack_why.appendSlice(c.gpa, why);
            if (c.busy and c.waits) try c.ended(.failed, "");
        },
        .limit => |until| try limited(c, a, until),
        .reply => |text| if (c.cli) |x| try x.send(text),
        .end => |x| try c.ended(x.how, x.why),
    }
}

/// `all` with its texts, in `a`.
pub fn ownCommands(
    a: Allocator,
    all: []const agents.Command,
) Allocator.Error![]const agents.Command {
    const out = try a.alloc(agents.Command, all.len);
    for (out, all) |*o, x| o.* = .{
        .name = try a.dupe(u8, x.name),
        .note = try a.dupe(u8, x.note),
        .path = try a.dupe(u8, x.path),
    };
    return out;
}

/// `all` with its texts, in `a`.
pub fn ownLimits(a: Allocator, all: []const agents.Limit) Allocator.Error![]const agents.Limit {
    const out = try a.alloc(agents.Limit, all.len);
    for (out, all) |*o, x| o.* = .{
        .name = try a.dupe(u8, x.name),
        .used = x.used,
        .until = x.until,
    };
    return out;
}

fn offer(c: *Thread, first: bool, m: agents.Model) Allocator.Error!void {
    const a = c.models_arena.allocator();
    if (first) {
        _ = c.models_arena.reset(.retain_capacity);
        c.models = &.{};
    }
    const all = try a.alloc(agents.Model, c.models.len + 1);
    @memcpy(all[0..c.models.len], c.models);
    all[c.models.len] = .{
        .id = try a.dupe(u8, m.id),
        .name = try a.dupe(u8, m.name),
        .note = try a.dupe(u8, m.note),
        .thinks = m.thinks,
    };
    c.models = all;
}

/// A call of the program's own tool or of one of ours, which has its name here again.
fn called(c: *Thread, a: Allocator, id: []const u8, name: []const u8, args: []const u8) !void {
    c.busy = true;
    c.whole();
    for (QUIET) |q| if (std.mem.eql(u8, q, name)) return;
    const wire = std.mem.cutPrefix(u8, name, SERVER);
    const got = if (wire) |x| try mcp.toolOf(a, c.h.ports.dyn, x, args) else null;
    const text, const given = if (got) |x| switch (x) {
        .call => |k| .{ k.row.name, k.args },
        .err => .{ wire.?, args },
    } else .{ name, args };
    const detail = try std.fmt.allocPrint(a, "args: {s}", .{given});
    for (c.calls.items) |k| if (std.mem.eql(u8, k.id, id)) {
        return c.rows.patch(c.gpa, k.row, null, null, detail);
    };
    const i = try c.rows.push(c.gpa, .step, .running, text, detail) orelse return;
    c.rows.rows.items(.start_ms)[i] = job_rows.wallMs(c);
    const own = try c.gpa.dupe(u8, id);
    errdefer c.gpa.free(own);
    try c.calls.append(c.gpa, .{ .id = own, .row = i });
}

fn take(c: *Thread, id: []const u8) ?u32 {
    for (c.calls.items, 0..) |k, i| if (std.mem.eql(u8, k.id, id)) {
        _ = c.calls.orderedRemove(i);
        c.gpa.free(k.id);
        return k.row;
    };
    return null;
}

/// The turn's plan, in one row that changes.
fn plan(c: *Thread, a: Allocator, args: []const u8) Allocator.Error!void {
    const detail = try std.fmt.allocPrint(a, "args: {s}", .{args});
    if (c.plan) |i| return c.rows.patch(c.gpa, i, null, null, detail);
    c.whole();
    c.plan = try c.rows.push(c.gpa, .step, .ok, "todo.write", detail);
}

/// The program asks for a tool of its own. While the person lets it only read, nobody is asked:
/// no. Nor for a change of a design file: the window holds newer text.
fn ask(c: *Thread, q: agents.Ask) Allocator.Error!void {
    const design = std.mem.eql(u8, q.tool, "Edit") and designFile(q.args);
    if (c.reach() != .all or design) {
        if (c.cli) |x| try x.send(q.no);
        if (design) try c.note(.ok, "A direct change of a design file was refused: it goes " ++
            "through the editor, as a staged change.");
        return;
    }
    const n = c.h.next_id;
    c.h.next_id += 1;
    try c.asks.ensureUnusedCapacity(c.gpa, 1);
    c.asks.appendAssumeCapacity(.{ .n = n, .q = .{
        .id = try c.gpa.dupe(u8, q.id),
        .tool = try c.gpa.dupe(u8, q.tool),
        .args = try c.gpa.dupe(u8, q.args),
        .yes = try c.gpa.dupe(u8, q.yes),
        .no = try c.gpa.dupe(u8, q.no),
        .always = try c.gpa.dupe(u8, q.always),
        .grants = try c.gpa.dupe(u8, q.grants),
    } });
    const who = agents.of(c.cfg.which).name;
    const why = try std.fmt.allocPrint(c.gpa, "{s} wants to use its tool {s}.", .{ who, q.tool });
    defer c.gpa.free(why);
    try askRow(c, n, why, q.tool, q.args);
}

/// Whether a change's arguments name a design file.
fn designFile(args: []const u8) bool {
    for ([_][]const u8{ ".shcomp", ".shprim", ".shbench", ".schemify/" }) |x| {
        if (std.mem.indexOf(u8, args, x) != null) return true;
    }
    return false;
}

/// The row of ask `n`: its question, and the call it is about for the record.
fn askRow(
    c: *Thread,
    n: u32,
    why: []const u8,
    tool: []const u8,
    args: []const u8,
) Allocator.Error!void {
    assert(n > 0);
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const what = try (try wants.of(a, args)).whole(a);
    const name = try std.mem.replaceOwned(u8, a, try visible(a, tool), "\n", " ");
    const detail = try std.fmt.allocPrint(a, "\n{s}\n{s}", .{ name, what });
    c.whole();
    const i = try c.rows.push(c.gpa, .ask, .running, why, detail) orelse return;
    c.rows.rows.items(.ask)[i] = n;
}

/// The asks of Schemify's own tools that came since.
pub fn asked(c: *Thread) Allocator.Error!void {
    const d = c.door orelse return;
    for (d.asked.items) |q| {
        const tool, const args = for (c.h.asks.items) |x| {
            if (x.id == q.id) break .{ x.name, x.args };
        } else .{ "", "" };
        try askRow(c, q.id, q.why, tool, args);
        d.gpa.free(q.why);
    }
    d.asked.clearRetainingCapacity();
}

pub fn settled(c: *Thread, n: u32, yes: bool) Allocator.Error!void {
    for (0..c.rows.len()) |i| {
        if (c.rows.kindOf(@intCast(i)) != .ask) continue;
        if (c.rows.rows.items(.ask)[i] != n) continue;
        if (c.rows.rows.items(.state)[i] != .running) continue;
        try c.rows.patch(c.gpa, @intCast(i), if (yes) .ok else .failed, null, null);
    }
}

/// Gives each running row of one of our tools the job its call started: the row shows how far
/// it is, and has its Stop.
pub fn link(c: *Thread) Allocator.Error!void {
    for (c.calls.items) |k| {
        if (c.rows.rows.items(.task)[k.row] != 0) continue;
        const name = c.rows.textOf(k.row);
        const id = for (c.h.tasks.rows.items) |*t| {
            if (t.state != .running or !std.mem.eql(u8, t.tool, name)) continue;
            const had = std.mem.indexOfScalar(u32, c.rows.rows.items(.task), t.id) != null;
            if (!had) break t.id;
        } else continue;
        try job_rows.follow(c, k.row, id);
    }
}

/// Says that the turn failed, for `why` as the program says it ("" it does not); not what was said
/// already: the plan's limit is reached.
pub fn failed(c: *Thread, why: []const u8) Allocator.Error!void {
    const n = c.rows.len();
    const told = n > 0 and c.rows.kindOf(n - 1) == .note and
        c.rows.rows.items(.state)[n - 1] == .failed;
    if (told) return;
    if (why.len == 0) return c.note(.failed, "The agent could not finish.");
    const dot = if (std.mem.endsWith(u8, why, ".")) "" else ".";
    const text = try std.mem.concat(c.gpa, u8, &.{ "The agent could not finish: ", why, dot });
    defer c.gpa.free(text);
    try c.note(.failed, text);
}

fn limited(c: *Thread, a: Allocator, until: i64) Allocator.Error!void {
    const who = agents.of(c.cfg.which).name;
    if (until <= 0) return c.note(.failed, try std.fmt.allocPrint(
        a,
        "{s}: your plan's limit is reached.",
        .{who},
    ));
    const left = @max(until - @divFloor(job_rows.wallMs(c), 1000), 0);
    try c.note(.failed, try std.fmt.allocPrint(a, "{s}: your plan's limit is reached. It ends " ++
        "in {d} h {d} min.", .{ who, @divFloor(left, 3600), @divFloor(@mod(left, 3600), 60) }));
}
