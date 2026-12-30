//! Codex as a child process (`codex app-server`): JSON-RPC, a line each, without the version
//! member. The person's own program with their own login.
//!
//! It is started read-only and asks for what goes further, so a change of a file or a command that
//! writes comes to the person. Written against the schema version 0.172.0 prints of itself
//! (`codex app-server generate-json-schema`); what is not known is skipped, and a request that is
//! not is answered with an error. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../json/json.zig");
const event = @import("event.zig");
const Start = @import("agents.zig").Start;
const Event = event.Event;
const Tree = json.Tree;
const Node = json.Node;
const Out = std.ArrayList(u8);
const str = event.str;

/// The levels a turn takes, in the order the pane lists them ("" the model's own).
pub const EFFORTS = [_][]const u8{ "", "low", "medium", "high", "xhigh", "max" };

/// The ids of what is asked of it; an answer to any other is not waited for.
const Id = enum(u8) { hello = 1, account, models, thread, turn, other, limits, skills };

const LIST = "{\"id\":3,\"method\":\"model/list\",\"params\":{}}\n" ++ LIMITS ++
    "{\"id\":8,\"method\":\"skills/list\",\"params\":{}}\n";
const LIMITS = "{\"id\":7,\"method\":\"account/rateLimits/read\"}\n";

/// Appends what asks for the models, the skills and the plan's use, and opens nothing.
pub fn list(gpa: Allocator, out: *Out) Allocator.Error!void {
    try out.appendSlice(gpa, "{\"method\":\"initialized\"}\n" ++ LIST);
}

pub const Driver = struct {
    thread: event.Kept(128) = .{},
    /// The turn that runs; "" none.
    turn: event.Kept(128) = .{},
    model: event.Kept(96) = .{},
    effort: u8 = 0,
    /// The answer that streams came as it was written.
    streams: bool = false,

    pub const steers = true;

    pub fn ready(d: *const Driver) bool {
        return d.thread.len > 0;
    }

    pub fn argv(_: *const Driver, a: Allocator, _: Start) Allocator.Error![]const []const u8 {
        return a.dupe([]const u8, &.{ "codex", "app-server" });
    }

    pub fn hello(_: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        try out.appendSlice(gpa, "{\"id\":1,\"method\":\"initialize\",\"params\":" ++
            "{\"clientInfo\":{\"name\":\"schemify\",\"title\":\"Schemify\",\"version\":\"1\"}}}\n");
    }

    /// Appends the question how much of the plan is used. No model hears it.
    pub fn usage(_: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        try out.appendSlice(gpa, LIMITS);
    }

    /// Appends the opening of the conversation: a new one, or the one of `s.session`.
    pub fn open(d: *Driver, gpa: Allocator, out: *Out, s: Start) Allocator.Error!void {
        assert(s.effort < EFFORTS.len);
        d.model.set(s.model);
        d.effort = @intCast(s.effort);
        try out.appendSlice(gpa, "{\"method\":\"initialized\"}\n" ++
            "{\"id\":2,\"method\":\"account/read\",\"params\":{}}\n" ++
            LIST ++ "{\"id\":4,\"method\":\"thread/");
        try out.appendSlice(gpa, if (s.session.len > 0) "resume" else "start");
        try out.appendSlice(gpa, "\",\"params\":{\"cwd\":");
        try json.writeStr(s.root, gpa, out);
        if (s.session.len > 0) {
            try out.appendSlice(gpa, ",\"excludeTurns\":true,\"threadId\":");
            try json.writeStr(s.session, gpa, out);
        }
        // The window asks for what needs the person; a call may wait for them.
        try out.appendSlice(gpa, ",\"sandbox\":\"read-only\",\"approvalPolicy\":\"on-request\"," ++
            "\"config\":{\"mcp_servers\":{\"schemify\":{\"tool_timeout_sec\":3600," ++
            "\"default_tools_approval_mode\":\"approve\",\"command\":");
        try json.writeStr(s.exe, gpa, out);
        try out.appendSlice(gpa, ",\"args\":[\"mcp\",\"--pane\",");
        try json.writeStr(s.root, gpa, out);
        try out.appendSlice(gpa, "],\"env\":{\"XDG_RUNTIME_DIR\":");
        try json.writeStr(s.runtime_dir, gpa, out);
        try out.appendSlice(gpa, "}}}}}}\n");
    }

    /// Appends the person's words: a turn, or into the one that runs, with the skill they name.
    pub fn say(
        d: *Driver,
        gpa: Allocator,
        out: *Out,
        text: []const u8,
        skill: ?event.Command,
    ) Allocator.Error!void {
        assert(d.ready());
        const steers_ = d.turn.len > 0;
        try out.print(gpa, "{{\"id\":{d},\"method\":\"turn/{s}\",\"params\":{{\"threadId\":", .{
            @backingInt(if (steers_) Id.other else Id.turn), if (steers_) "steer" else "start",
        });
        try json.writeStr(d.thread.get(), gpa, out);
        if (steers_) {
            try out.appendSlice(gpa, ",\"expectedTurnId\":");
            try json.writeStr(d.turn.get(), gpa, out);
        } else {
            if (d.model.len > 0) {
                try out.appendSlice(gpa, ",\"model\":");
                try json.writeStr(d.model.get(), gpa, out);
            }
            if (d.effort > 0) try out.print(gpa, ",\"effort\":\"{s}\"", .{EFFORTS[d.effort]});
        }
        try out.appendSlice(gpa, ",\"input\":[");
        if (skill) |k| {
            try out.appendSlice(gpa, "{\"type\":\"skill\",\"name\":");
            try json.writeStr(k.name, gpa, out);
            try out.appendSlice(gpa, ",\"path\":");
            try json.writeStr(k.path, gpa, out);
            try out.appendSlice(gpa, "},");
        }
        try out.appendSlice(gpa, "{\"type\":\"text\",\"text\":");
        try json.writeStr(text, gpa, out);
        try out.appendSlice(gpa, "}]}}\n");
    }

    pub fn stop(d: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        if (d.turn.len == 0) return;
        try out.appendSlice(gpa, "{\"id\":6,\"method\":\"turn/interrupt\"," ++
            "\"params\":{\"threadId\":");
        try json.writeStr(d.thread.get(), gpa, out);
        try out.appendSlice(gpa, ",\"turnId\":");
        try json.writeStr(d.turn.get(), gpa, out);
        try out.appendSlice(gpa, "}}\n");
    }

    /// Appends what `line` says to `out`; slices are `t`'s and `a`'s.
    pub fn read(
        d: *Driver,
        a: Allocator,
        t: *Tree,
        line: []const u8,
        out: *std.ArrayList(Event),
    ) Allocator.Error!void {
        const root = switch (try json.parse(t, a, line)) {
            .ok => |n| n,
            .err => return,
        };
        const method = str(t, root, "method");
        const id = event.member(t, root, "id");
        if (method.len == 0) {
            const n = t.asNum(id orelse return) orelse return;
            if (n < 1 or n > @backingInt(Id.skills)) return;
            return d.answered(a, t, root, @fromBackingInt(@as(u8, @intFromFloat(n))), out);
        }
        const p = event.member(t, root, "params") orelse root;
        if (id) |x| return asked(a, t, method, p, try event.jsonOf(a, t, x), out);
        try d.told(a, t, method, p, out);
    }

    fn answered(
        d: *Driver,
        a: Allocator,
        t: *Tree,
        root: Node,
        id: Id,
        out: *std.ArrayList(Event),
    ) Allocator.Error!void {
        const failed = event.member(t, root, "error");
        const r = event.member(t, root, "result") orelse root;
        switch (id) {
            .hello => try out.append(a, .opens),
            .account => {
                const need = event.member(t, r, "requiresOpenaiAuth") orelse return;
                const account = event.member(t, r, "account");
                const none = if (account) |x| t.tagOf(x) != .obj else true;
                const asks = t.asBool(need) orelse false;
                if (none and asks) try out.append(a, .{ .signed_out = "" });
            },
            .models => {
                var first = true;
                for (event.list(t, r, "data")) |m| {
                    if (event.member(t, m, "hidden")) |h| if (t.asBool(h) orelse false) continue;
                    try out.append(a, .{ .model = .{ .first = first, .it = .{
                        .id = str(t, m, "model"),
                        .name = str(t, m, "displayName"),
                        .note = str(t, m, "description"),
                        .thinks = event.list(t, m, "supportedReasoningEfforts").len > 0,
                    } } });
                    first = false;
                }
            },
            .thread => {
                if (failed != null) return out.append(a, .lost);
                const x = event.member(t, r, "thread") orelse return;
                d.thread.set(str(t, x, "id"));
                if (d.thread.len > 0) try out.append(a, .{ .session = str(t, x, "id") });
            },
            .turn => if (failed) |e| {
                try out.append(a, .{ .end = .{ .how = .failed, .why = str(t, e, "message") } });
            },
            .limits => try out.append(a, .{ .usage = try limits(a, t, r) }),
            .skills => {
                var all: std.ArrayList(event.Command) = .empty;
                for (event.list(t, r, "data")) |place| for (event.list(t, place, "skills")) |s| {
                    const on = event.member(t, s, "enabled") orelse continue;
                    if (!(t.asBool(on) orelse false)) continue;
                    try all.append(a, .{
                        .name = str(t, s, "name"),
                        .note = str(t, s, "description"),
                        .path = str(t, s, "path"),
                    });
                };
                try out.append(a, .{ .commands = all.items });
            },
            .other => {},
        }
    }

    fn told(
        d: *Driver,
        a: Allocator,
        t: *Tree,
        method: []const u8,
        p: Node,
        out: *std.ArrayList(Event),
    ) Allocator.Error!void {
        const eql = std.mem.eql;
        if (eql(u8, method, "item/agentMessage/delta")) {
            d.streams = true;
            const piece = str(t, p, "delta");
            if (piece.len > 0) try out.append(a, .{ .text = piece });
        } else if (eql(u8, method, "item/started")) {
            try d.item(a, t, event.member(t, p, "item") orelse return, false, out);
        } else if (eql(u8, method, "item/completed")) {
            try d.item(a, t, event.member(t, p, "item") orelse return, true, out);
        } else if (eql(u8, method, "turn/started")) {
            d.turn.set(str(t, event.member(t, p, "turn") orelse return, "id"));
        } else if (eql(u8, method, "turn/completed")) {
            d.turn.set("");
            try ended(a, t, event.member(t, p, "turn") orelse return, out);
        } else if (eql(u8, method, "turn/plan/updated")) {
            var steps: Out = .empty;
            for (event.list(t, p, "plan")) |s| {
                const how = str(t, s, "status");
                const now = eql(u8, how, "inProgress");
                const mark: u8 = if (eql(u8, how, "completed")) 'x' else if (now) '>' else ' ';
                try event.step(a, &steps, mark, str(t, s, "step"));
            }
            const args = try std.fmt.allocPrint(a, "{{\"items\":[{s}]}}", .{steps.items});
            try out.append(a, .{ .plan = args });
        } else if (eql(u8, method, "account/rateLimits/updated")) {
            // It says what changed alone: the whole is asked for.
            try out.append(a, .{ .reply = LIMITS });
        } else if (eql(u8, method, "mcpServer/startupStatus/updated")) {
            if (!eql(u8, str(t, p, "name"), "schemify")) return;
            if (!eql(u8, str(t, p, "status"), "failed")) return;
            const f = "Schemify's tools did not start in Codex: {s}";
            try out.append(a, .{ .note = try std.fmt.allocPrint(a, f, .{str(t, p, "error")}) });
        }
    }

    /// An item of the turn that began, or is `whole`.
    fn item(
        d: *Driver,
        a: Allocator,
        t: *Tree,
        x: Node,
        whole: bool,
        out: *std.ArrayList(Event),
    ) Allocator.Error!void {
        const Type = enum {
            agentMessage,
            reasoning,
            commandExecution,
            fileChange,
            mcpToolCall,
            webSearch,
        };
        const kind = std.meta.stringToEnum(Type, str(t, x, "type")) orelse return;
        const id = str(t, x, "id");
        switch (kind) {
            .agentMessage => {
                if (!whole) return;
                if (!d.streams and str(t, x, "text").len > 0) {
                    try out.append(a, .{ .text = str(t, x, "text") });
                }
                d.streams = false;
                return out.append(a, .said);
            },
            .reasoning => return if (!whole) out.append(a, .thinks),
            else => {},
        }
        if (!whole) return out.append(a, .{ .call = .{
            .id = id,
            .name = switch (kind) {
                .commandExecution => "Bash",
                .fileChange => "Edit",
                .webSearch => "WebSearch",
                else => try std.fmt.allocPrint(a, "mcp__{s}__{s}", .{
                    str(t, x, "server"), str(t, x, "tool"),
                }),
            },
            .args = switch (kind) {
                .commandExecution => try only(a, "command", str(t, x, "command")),
                .fileChange => try only(a, "path", try paths(a, t, x)),
                .webSearch => try only(a, "query", str(t, x, "query")),
                else => if (event.member(t, x, "arguments")) |n|
                    try event.jsonOf(a, t, n)
                else
                    "{}",
            },
        } });
        const text = switch (kind) {
            .commandExecution => str(t, x, "aggregatedOutput"),
            .mcpToolCall => if (event.member(t, x, "error")) |e| switch (t.tagOf(e)) {
                .obj => str(t, e, "message"),
                else => try content(a, t, x),
            } else try content(a, t, x),
            else => "",
        };
        const code = if (event.member(t, x, "exitCode")) |n| t.asNum(n) orelse 0 else 0;
        const how = str(t, x, "status");
        const bad = std.mem.eql(u8, how, "failed") or std.mem.eql(u8, how, "declined");
        const ok = code == 0 and !bad;
        try out.append(a, .{ .result = .{ .id = id, .ok = ok, .text = text } });
    }
};

/// The plan's limits as the answer `r` has them; none for an API key, which is answered with an
/// error.
fn limits(a: Allocator, t: *const Tree, r: Node) Allocator.Error![]const event.Limit {
    var out: std.ArrayList(event.Limit) = .empty;
    const all = event.member(t, r, "rateLimits") orelse return out.items;
    for ([_][]const u8{ "primary", "secondary" }) |key| {
        const x = event.member(t, all, key) orelse continue;
        const until = if (event.member(t, x, "resetsAt")) |n| t.asNum(n) orelse 0 else 0;
        const span = if (event.member(t, x, "windowDurationMins")) |n| t.asNum(n) orelse 0 else 0;
        const known = until > 0 and until < 1e12;
        try out.append(a, .{
            .name = try spanName(a, if (span > 0 and span < 1e6) @intFromFloat(span) else 0),
            .used = event.percent(t, x, "usedPercent") orelse continue,
            .until = if (known) @intFromFloat(until) else 0,
        });
    }
    return out.items;
}

/// What a limit over `min` minutes is called.
fn spanName(a: Allocator, min: u32) Allocator.Error![]const u8 {
    if (min == 0) return "Plan";
    if (min == 7 * 1440) return "Week";
    if (min % 1440 == 0) return std.fmt.allocPrint(a, "{d} days", .{min / 1440});
    return std.fmt.allocPrint(a, "{d} hours", .{@max(min / 60, 1)});
}

/// `{"<key>":"<value>"}`.
fn only(a: Allocator, comptime key: []const u8, value: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{{\"" ++ key ++ "\":{s}}}", .{try event.quoted(a, value)});
}

/// The files a change names, a space between two.
fn paths(a: Allocator, t: *const Tree, x: Node) Allocator.Error![]const u8 {
    var out: Out = .empty;
    for (event.list(t, x, "changes")) |c| {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, str(t, c, "path"));
    }
    return out.items;
}

/// The text of a tool's result.
fn content(a: Allocator, t: *const Tree, x: Node) Allocator.Error![]const u8 {
    var out: Out = .empty;
    const r = event.member(t, x, "result") orelse return "";
    for (event.list(t, r, "content")) |b| {
        const s = str(t, b, "text");
        if (s.len == 0) continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, s);
    }
    return out.items;
}

fn ended(a: Allocator, t: *Tree, turn: Node, out: *std.ArrayList(Event)) Allocator.Error!void {
    const how = str(t, turn, "status");
    if (std.mem.eql(u8, how, "interrupted")) return out.append(a, .{ .end = .{ .how = .stopped } });
    if (!std.mem.eql(u8, how, "failed")) return out.append(a, .{ .end = .{ .how = .done } });
    const e = event.member(t, turn, "error") orelse turn;
    const info = str(t, e, "codexErrorInfo");
    if (std.mem.eql(u8, info, "unauthorized")) try out.append(a, .{ .signed_out = "" });
    const limit = std.mem.eql(u8, info, "usageLimitExceeded");
    if (limit) try out.append(a, .{ .limit = 0 });
    try out.append(a, .{ .end = .{
        .how = .failed,
        .why = if (limit) "" else str(t, e, "message"),
    } });
}

/// Codex asks: may a command run, may files change. Anything else is answered that it is not here.
fn asked(
    a: Allocator,
    t: *Tree,
    method: []const u8,
    p: Node,
    id: []const u8,
    out: *std.ArrayList(Event),
) Allocator.Error!void {
    const command = std.mem.eql(u8, method, "item/commandExecution/requestApproval");
    if (!command and !std.mem.eql(u8, method, "item/fileChange/requestApproval")) {
        const f = "{{\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"not offered here\"}}}}\n";
        return out.append(a, .{ .reply = try std.fmt.allocPrint(a, f, .{id}) });
    }
    const says = "{{\"id\":{s},\"result\":{{\"decision\":\"{s}\"}}}}\n";
    const what = str(t, p, "command");
    const reason = str(t, p, "reason");
    try out.append(a, .{ .ask = .{
        .id = id,
        .tool = if (command) "Bash" else "Edit",
        .args = if (command)
            try std.fmt.allocPrint(a, "{{\"command\":{s},\"why\":{s}}}", .{
                try event.quoted(a, what), try event.quoted(a, reason),
            })
        else
            try std.fmt.allocPrint(a, "{{\"call\":{s},\"why\":{s}}}", .{
                try event.quoted(a, str(t, p, "itemId")), try event.quoted(a, reason),
            }),
        .yes = try std.fmt.allocPrint(a, says, .{ id, "accept" }),
        .no = try std.fmt.allocPrint(a, says, .{ id, "decline" }),
        .always = try std.fmt.allocPrint(a, says, .{ id, "acceptForSession" }),
        .grants = if (command)
            try std.fmt.allocPrint(a, "Bash({s})", .{what})
        else
            "Edit, the same files again",
    } });
}

const testing = std.testing;

fn one(a: Allocator, d: *Driver, line: []const u8) ![]const Event {
    const t = try a.create(Tree);
    t.* = .empty;
    var out: std.ArrayList(Event) = .empty;
    try d.read(a, t, line, &out);
    return out.items;
}

test "it opens after the handshake, takes words once it has a thread, and steers a running turn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Driver = .{};
    var out: Out = .empty;
    try d.hello(a, &out);
    try testing.expect((try one(a, &d, "{\"id\":1,\"result\":{}}"))[0] == .opens);
    try d.open(a, &out, .{ .exe = "/x/schemify", .root = "/p", .model = "luna", .effort = 3 });
    var lines = std.mem.tokenizeScalar(u8, out.items, '\n');
    while (lines.next()) |l| { // each is JSON
        var t: Tree = .empty;
        try testing.expect(try json.parse(&t, a, l) == .ok);
    }
    try testing.expect(!d.ready());
    const got = try one(a, &d, "{\"id\":4,\"result\":{\"thread\":{\"id\":\"01a2\"}}}");
    try testing.expectEqualStrings("01a2", got[0].session);
    out.clearRetainingCapacity();
    try d.say(a, &out, "size it", null);
    try testing.expectEqualStrings(
        \\{"id":5,"method":"turn/start","params":{"threadId":"01a2","model":"luna",
    ++
        \\"effort":"high","input":[{"type":"text","text":"size it"}]}}
    ++ "\n", out.items);
    try testing.expectEqual(0, (try one(a, &d,
        \\{"method":"turn/started","params":{"threadId":"01a2","turn":{"id":"t9"}}}
    )).len);
    out.clearRetainingCapacity();
    try d.say(a, &out, "now", null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"expectedTurnId\":\"t9\"") != null);
    const end = try one(a, &d,
        \\{"method":"turn/completed","params":{"turn":{"id":"t9","status":"interrupted"}}}
    );
    try testing.expectEqual(event.How.stopped, end[0].end.how);
    try testing.expectEqual(0, d.turn.len);
}

test "calls, asks, a plan, no account and a lost thread are told apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Driver = .{};
    const call = try one(a, &d,
        \\{"method":"item/started","params":{"item":{"type":"mcpToolCall","id":"c1",
        \\ "server":"schemify","tool":"sim_run","status":"inProgress","arguments":{"bench":"tb"}}}}
    );
    try testing.expectEqualStrings("mcp__schemify__sim_run", call[0].call.name);
    const done = try one(a, &d,
        \\{"method":"item/completed","params":{"item":{"type":"mcpToolCall","id":"c1",
        \\ "server":"schemify","tool":"sim_run","status":"completed","error":null,
        \\ "result":{"content":[{"type":"text","text":"ok"}]}}}}
    );
    try testing.expect(done[0].result.ok);
    try testing.expectEqualStrings("ok", done[0].result.text);
    const ask = (try one(a, &d,
        \\{"id":7,"method":"item/commandExecution/requestApproval","params":{"itemId":"c2",
        \\ "command":"make","reason":"build"}}
    ))[0].ask;
    try testing.expectEqualStrings("Bash(make)", ask.grants);
    try testing.expectEqualStrings("{\"id\":7,\"result\":{\"decision\":\"decline\"}}\n", ask.no);
    const other = try one(a, &d, "{\"id\":8,\"method\":\"attestation/generate\",\"params\":{}}");
    try testing.expect(std.mem.indexOf(u8, other[0].reply, "-32601") != null);
    const plan = try one(a, &d,
        \\{"method":"turn/plan/updated","params":{"plan":[{"step":"a","status":"completed"},
        \\ {"step":"b","status":"inProgress"},{"step":"c","status":"pending"}]}}
    );
    try testing.expectEqualStrings("{\"items\":[\"[x] a\",\"[>] b\",\"[ ] c\"]}", plan[0].plan);
    const out = try one(a, &d,
        \\{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}
    );
    try testing.expect(out[0] == .signed_out);
    try testing.expect((try one(a, &d, "{\"id\":4,\"error\":{\"message\":\"no\"}}"))[0] == .lost);
}
