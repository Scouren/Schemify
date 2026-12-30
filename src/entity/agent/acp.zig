//! An agent program that speaks the Agent Client Protocol, version 1, on its stdin and stdout
//! (agentclientprotocol.com): OpenCode (`opencode acp`) and Antigravity (`agy acp`). JSON-RPC 2.0,
//! a line each. The person's own program with their own login.
//!
//! What the two differ in is matched by the protocol's own words (an option's `category`, a
//! permission's `kind`), never by their ids. The protocol takes no words into a running turn, so
//! they wait for its end. Neither reads the instructions of a tool server: the first message of a
//! new conversation carries them. What is not known is skipped, and a request that is not is
//! answered with an error. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../json/json.zig");
const event = @import("event.zig");
const mcp = @import("mcp.zig");
const Start = @import("agents.zig").Start;
const Event = event.Event;
const Tree = json.Tree;
const Node = json.Node;
const Out = std.ArrayList(u8);
const str = event.str;

/// The levels asked for, where the program has one of the name ("" its own).
pub const EFFORTS = [_][]const u8{ "", "low", "medium", "high" };

/// Signed out, as the protocol says it.
const AUTH: f64 = -32000;

const Id = enum(u8) { hello = 1, session, model, effort, prompt };

/// The conversation, as text. One per process.
pub const Driver = struct {
    /// The program it is: `opencode`, `agy`.
    program: []const u8,
    session: event.Kept(128) = .{},
    model: event.Kept(96) = .{},
    effort: u8 = 0,
    /// The options that set the model and how hard it thinks; whether it has the level picked.
    model_option: event.Kept(48) = .{},
    thinks: bool = false,
    effort_option: event.Kept(48) = .{},
    /// Options asked for that are not set yet.
    sets: u8 = 0,
    /// The conversation is new: its first message carries the instructions.
    new: bool = false,

    pub const steers = false;

    pub fn ready(d: *const Driver) bool {
        return d.session.len > 0 and d.sets == 0;
    }

    pub fn argv(d: *const Driver, a: Allocator, _: Start) Allocator.Error![]const []const u8 {
        return a.dupe([]const u8, &.{ d.program, "acp" });
    }

    pub fn hello(_: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        try out.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
            "\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":" ++
            "false,\"writeTextFile\":false},\"terminal\":false},\"clientInfo\":{\"name\":" ++
            "\"schemify\",\"title\":\"Schemify\",\"version\":\"1\"}}}\n");
    }

    /// Appends the opening of the conversation: a new one, or the one of `s.session`.
    pub fn open(d: *Driver, gpa: Allocator, out: *Out, s: Start) Allocator.Error!void {
        assert(s.effort < EFFORTS.len);
        d.model.set(s.model);
        d.effort = @intCast(s.effort);
        d.new = s.session.len == 0;
        d.session.set("");
        try out.print(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/{s}\"," ++
            "\"params\":{{\"cwd\":", .{if (d.new) "new" else "resume"});
        try json.writeStr(s.root, gpa, out);
        if (!d.new) {
            try out.appendSlice(gpa, ",\"sessionId\":");
            try json.writeStr(s.session, gpa, out);
            // Its answer does not say the id again.
            if (s.session.len <= d.session.buf.len) d.session.set(s.session);
            d.sets = 1;
        }
        try out.appendSlice(gpa, ",\"mcpServers\":[{\"name\":\"schemify\",\"command\":");
        try json.writeStr(s.exe, gpa, out);
        try out.appendSlice(gpa, ",\"args\":[\"mcp\",\"--pane\",");
        try json.writeStr(s.root, gpa, out);
        try out.appendSlice(gpa, "],\"env\":[{\"name\":\"XDG_RUNTIME_DIR\",\"value\":");
        try json.writeStr(s.runtime_dir, gpa, out);
        try out.appendSlice(gpa, "}]}]}}\n");
    }

    /// The protocol does not say how much of a plan is used.
    pub fn usage(_: *Driver, _: Allocator, _: *Out) Allocator.Error!void {}

    pub fn say(
        d: *Driver,
        gpa: Allocator,
        out: *Out,
        text: []const u8,
        command: ?event.Command,
    ) Allocator.Error!void {
        assert(d.ready());
        try out.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/prompt\"," ++
            "\"params\":{\"sessionId\":");
        try json.writeStr(d.session.get(), gpa, out);
        try out.appendSlice(gpa, ",\"prompt\":[");
        if (d.new and command == null) { // a command is one only as the message's first word
            try out.appendSlice(gpa, "{\"type\":\"text\",\"text\":");
            try json.writeStr(mcp.INSTRUCTIONS, gpa, out);
            try out.appendSlice(gpa, "},");
            d.new = false;
        }
        try out.appendSlice(gpa, "{\"type\":\"text\",\"text\":");
        try json.writeStr(text, gpa, out);
        try out.appendSlice(gpa, "}]}}\n");
    }

    pub fn stop(d: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        if (d.session.len == 0) return;
        try out.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\"," ++
            "\"params\":{\"sessionId\":");
        try json.writeStr(d.session.get(), gpa, out);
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
            if (n < 1 or n > @backingInt(Id.prompt)) return;
            return d.answered(a, t, root, @fromBackingInt(@as(u8, @intFromFloat(n))), out);
        }
        const p = event.member(t, root, "params") orelse root;
        if (id) |x| return asked(a, t, method, p, try event.jsonOf(a, t, x), out);
        if (!std.mem.eql(u8, method, "session/update")) return;
        const u = event.member(t, p, "update") orelse return;
        const kind = str(t, u, "sessionUpdate");
        if (std.mem.eql(u8, kind, "config_option_update")) {
            return d.options(a, t, event.list(t, u, "configOptions"), out);
        }
        try update(a, t, kind, u, out);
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
        const at = if (failed) |e| event.member(t, e, "code") else null;
        const code = if (at) |c| t.asNum(c) orelse 0 else 0;
        const r = event.member(t, root, "result") orelse root;
        if (code == AUTH) try out.append(a, .{ .signed_out = "" });
        switch (id) {
            .hello => try out.append(a, .opens),
            .session => {
                d.sets = 0;
                if (failed) |e| {
                    d.session.set("");
                    if (code == AUTH) return;
                    if (!d.new) return out.append(a, .lost);
                    const why = str(t, e, "message");
                    return out.append(a, .{ .end = .{ .how = .failed, .why = why } });
                }
                if (d.new) d.session.set(str(t, r, "sessionId"));
                try out.append(a, .{ .session = try a.dupe(u8, d.session.get()) });
                try d.options(a, t, event.list(t, r, "configOptions"), out);
                try d.set(a, .model, d.model_option.get(), d.model.get(), out);
                if (d.thinks) try d.set(a, .effort, d.effort_option.get(), EFFORTS[d.effort], out);
            },
            .model, .effort => {
                d.sets -|= 1;
                if (failed) |e| try out.append(a, .{ .note = str(t, e, "message") });
            },
            .prompt => {
                const why = str(t, r, "stopReason");
                const stopped = std.mem.eql(u8, why, "cancelled");
                const done = std.mem.eql(u8, why, "end_turn");
                try out.append(a, .{ .end = if (failed) |e|
                    .{ .how = .failed, .why = str(t, e, "message") }
                else if (stopped)
                    .{ .how = .stopped }
                else if (done)
                    .{ .how = .done }
                else
                    .{ .how = .failed, .why = why } });
            },
        }
    }

    /// Asks for `value` of option `option`, when there is one and it is another than its own.
    fn set(
        d: *Driver,
        a: Allocator,
        id: Id,
        option: []const u8,
        value: []const u8,
        out: *std.ArrayList(Event),
    ) Allocator.Error!void {
        if (option.len == 0 or value.len == 0) return;
        const f = "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/set_config_option\"," ++
            "\"params\":{{\"sessionId\":{s},\"configId\":{s},\"value\":{s}}}}}\n";
        d.sets += 1;
        try out.append(a, .{ .reply = try std.fmt.allocPrint(a, f, .{
            @backingInt(id),
            try event.quoted(a, d.session.get()),
            try event.quoted(a, option),
            try event.quoted(a, value),
        }) });
    }

    /// The models it offers, and which options set the model and the thinking.
    fn options(
        d: *Driver,
        a: Allocator,
        t: *Tree,
        all: []const Node,
        out: *std.ArrayList(Event),
    ) Allocator.Error!void {
        var thinks = false;
        for (all) |o| if (std.mem.eql(u8, str(t, o, "category"), "thought_level")) {
            d.effort_option.set(str(t, o, "id"));
            thinks = true;
            d.thinks = for (event.list(t, o, "options")) |x| {
                if (std.mem.eql(u8, str(t, x, "value"), EFFORTS[d.effort])) break true;
            } else false;
        };
        for (all) |o| {
            if (!std.mem.eql(u8, str(t, o, "category"), "model")) continue;
            d.model_option.set(str(t, o, "id"));
            var first = true;
            for (event.list(t, o, "options")) |x| {
                // Values, or groups of them.
                const group = event.list(t, x, "options");
                for (if (group.len > 0) group else &[_]Node{x}) |m| {
                    try out.append(a, .{ .model = .{ .first = first, .it = .{
                        .id = str(t, m, "value"),
                        .name = str(t, m, "name"),
                        .note = str(t, m, "description"),
                        .thinks = thinks,
                    } } });
                    first = false;
                }
            }
        }
    }
};

fn update(
    a: Allocator,
    t: *Tree,
    kind: []const u8,
    u: Node,
    out: *std.ArrayList(Event),
) Allocator.Error!void {
    const Kind = enum {
        agent_message_chunk,
        agent_thought_chunk,
        tool_call,
        tool_call_update,
        plan,
        available_commands_update,
    };
    const id = str(t, u, "toolCallId");
    switch (std.meta.stringToEnum(Kind, kind) orelse return) {
        .agent_message_chunk => {
            const piece = str(t, event.member(t, u, "content") orelse return, "text");
            if (piece.len > 0) try out.append(a, .{ .text = piece });
        },
        .agent_thought_chunk => try out.append(a, .thinks),
        .available_commands_update => {
            const said = event.list(t, u, "availableCommands");
            const all = try a.alloc(event.Command, said.len);
            for (all, said) |*c, x| c.* = .{
                .name = str(t, x, "name"),
                .note = str(t, x, "description"),
            };
            try out.append(a, .{ .commands = all });
        },
        .tool_call => try out.append(a, .{ .call = .{
            .id = id,
            .name = try nameOf(a, t, u),
            .args = try argsOf(a, t, u),
        } }),
        .tool_call_update => {
            const how = str(t, u, "status");
            const ok = std.mem.eql(u8, how, "completed");
            if (!ok and !std.mem.eql(u8, how, "failed")) {
                if (event.member(t, u, "rawInput") == null) return;
                return out.append(a, .{ .call = .{
                    .id = id,
                    .name = try nameOf(a, t, u),
                    .args = try argsOf(a, t, u),
                } });
            }
            var text: Out = .empty;
            for (event.list(t, u, "content")) |c| {
                const s = str(t, event.member(t, c, "content") orelse continue, "text");
                if (text.items.len > 0) try text.append(a, '\n');
                try text.appendSlice(a, s);
            }
            try out.append(a, .{ .result = .{ .id = id, .ok = ok, .text = text.items } });
        },
        .plan => {
            var steps: Out = .empty;
            for (event.list(t, u, "entries")) |e| {
                const how = str(t, e, "status");
                const done = std.mem.eql(u8, how, "completed");
                const now = std.mem.eql(u8, how, "in_progress");
                const mark: u8 = if (done) 'x' else if (now) '>' else ' ';
                try event.step(a, &steps, mark, str(t, e, "content"));
            }
            const args = try std.fmt.allocPrint(a, "{{\"items\":[{s}]}}", .{steps.items});
            try out.append(a, .{ .plan = args });
        },
    }
}

/// The tool a call names: one of ours as every program's (`mcp__schemify__sim_run`), else its own
/// name, or a word for its kind.
fn nameOf(a: Allocator, t: *const Tree, u: Node) Allocator.Error![]const u8 {
    const given = event.member(t, u, "rawInput") orelse u;
    if (std.mem.eql(u8, str(t, given, "ServerName"), "schemify")) {
        return std.fmt.allocPrint(a, "mcp__schemify__{s}", .{str(t, given, "ToolName")});
    }
    const name = str(t, u, "name");
    for ([_][]const u8{ "mcp_schemify_", "schemify_" }) |prefix| {
        const tool = std.mem.cutPrefix(u8, name, prefix) orelse continue;
        return std.fmt.allocPrint(a, "mcp__schemify__{s}", .{tool});
    }
    const KINDS = [_][2][]const u8{
        .{ "execute", "Bash" },   .{ "edit", "Edit" }, .{ "delete", "Edit" },
        .{ "move", "Edit" },      .{ "read", "Read" }, .{ "search", "Search" },
        .{ "fetch", "WebFetch" },
    };
    for (KINDS) |k| if (std.mem.eql(u8, k[0], str(t, u, "kind"))) return k[1];
    if (name.len > 0) return name;
    const title = str(t, u, "title");
    return if (title.len > 0) title else "tool";
}

fn argsOf(a: Allocator, t: *const Tree, u: Node) Allocator.Error![]const u8 {
    const x = event.member(t, u, "rawInput") orelse return "{}";
    if (std.mem.eql(u8, str(t, x, "ServerName"), "schemify")) {
        return event.jsonOf(a, t, event.member(t, x, "Arguments") orelse return "{}");
    }
    return event.jsonOf(a, t, x);
}

/// The program asks whether a call may run. One of Schemify's tools may: the window asks for what
/// needs the person.
fn asked(
    a: Allocator,
    t: *Tree,
    method: []const u8,
    p: Node,
    id: []const u8,
    out: *std.ArrayList(Event),
) Allocator.Error!void {
    const none = "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":" ++
        "\"not offered here\"}}}}\n";
    if (!std.mem.eql(u8, method, "session/request_permission")) {
        return out.append(a, .{ .reply = try std.fmt.allocPrint(a, none, .{id}) });
    }
    const call = event.member(t, p, "toolCall") orelse p;
    const all = event.list(t, p, "options");
    const name = try nameOf(a, t, call);
    const yes = try pickOf(a, t, all, id, "allow_once");
    if (std.mem.startsWith(u8, name, "mcp__schemify__")) return out.append(a, .{ .reply = yes });
    // An "always" of these programs is kept past the conversation: it is not offered.
    try out.append(a, .{ .ask = .{
        .id = id,
        .tool = name,
        .args = try argsOf(a, t, call),
        .yes = yes,
        .no = try pickOf(a, t, all, id, "reject_once"),
    } });
}

/// The answer that takes the option of `kind`; without one, that nothing was chosen.
fn pickOf(
    a: Allocator,
    t: *const Tree,
    all: []const Node,
    id: []const u8,
    kind: []const u8,
) Allocator.Error![]const u8 {
    for (all) |o| if (std.mem.eql(u8, str(t, o, "kind"), kind)) {
        return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":" ++
            "{{\"outcome\":\"selected\",\"optionId\":{s}}}}}}}\n", .{
            id, try event.quoted(a, str(t, o, "optionId")),
        });
    };
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":" ++
        "{{\"outcome\":\"cancelled\"}}}}}}\n", .{id});
}

const testing = std.testing;

fn one(a: Allocator, d: *Driver, line: []const u8) ![]const Event {
    const t = try a.create(Tree);
    t.* = .empty;
    var out: std.ArrayList(Event) = .empty;
    try d.read(a, t, line, &out);
    return out.items;
}

test "it opens, sets the picked model, then takes a prompt that begins with the instructions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Driver = .{ .program = "opencode" };
    var out: Out = .empty;
    try d.hello(a, &out);
    const hello = try one(a, &d, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    try testing.expect(hello[0] == .opens);
    try d.open(a, &out, .{ .exe = "/x/schemify", .root = "/p", .model = "m2" });
    var lines = std.mem.tokenizeScalar(u8, out.items, '\n');
    while (lines.next()) |l| {
        var t: Tree = .empty;
        try testing.expect(try json.parse(&t, a, l) == .ok);
    }
    const got = try one(a, &d,
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"sess_1","configOptions":[
        \\ {"id":"model","category":"model","type":"select","currentValue":"m1",
        \\  "options":[{"value":"m1","name":"One"},{"value":"m2","name":"Two"}]}]}}
    );
    try testing.expectEqualStrings("sess_1", got[0].session);
    try testing.expectEqualStrings("Two", got[2].model.it.name);
    try testing.expect(std.mem.indexOf(u8, got[3].reply, "\"value\":\"m2\"") != null);
    try testing.expect(!d.ready());
    _ = try one(a, &d, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"configOptions\":[]}}");
    try testing.expect(d.ready());
    out.clearRetainingCapacity();
    try d.say(a, &out, "size it", null);
    try testing.expect(std.mem.indexOf(u8, out.items, "Schemify is the person's") != null);
    out.clearRetainingCapacity();
    try d.say(a, &out, "again", null);
    try testing.expect(std.mem.indexOf(u8, out.items, "Schemify is the person's") == null);
    const end = try one(a, &d,
        \\{"jsonrpc":"2.0","id":5,"result":{"stopReason":"cancelled"}}
    );
    try testing.expectEqual(event.How.stopped, end[0].end.how);
}

test "both programs' names of our tools, permissions by kind, and what is not there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Driver = .{ .program = "opencode" };
    for ([_][]const u8{
        \\{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call",
        \\ "toolCallId":"c1","name":"schemify_sim_run","kind":"other","rawInput":{"bench":"tb"}}}}
        ,
        \\{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call",
        \\ "toolCallId":"c1","name":"call_mcp_tool","rawInput":{"ServerName":"schemify",
        \\ "ToolName":"sim_run","Arguments":{"bench":"tb"}}}}}
    }) |line| {
        const got = (try one(a, &d, line))[0].call;
        try testing.expectEqualStrings("mcp__schemify__sim_run", got.name);
        try testing.expectEqualStrings("{\"bench\":\"tb\"}", got.args);
    }
    const ours = try one(a, &d,
        \\{"id":5,"method":"session/request_permission","params":{"toolCall":{"name":"schemify_x"},
        \\ "options":[{"optionId":"o1","kind":"allow_once"},
        \\ {"optionId":"no","kind":"reject_once"}]}}
    );
    try testing.expect(std.mem.indexOf(u8, ours[0].reply, "\"optionId\":\"o1\"") != null);
    const own = try one(a, &d,
        \\{"id":6,"method":"session/request_permission","params":{"toolCall":{"name":"shell",
        \\ "kind":"execute","rawInput":{"command":"make"}},"options":[
        \\ {"optionId":"o1","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]}}
    );
    try testing.expectEqualStrings("Bash", own[0].ask.tool);
    try testing.expect(std.mem.indexOf(u8, own[0].ask.no, "\"optionId\":\"no\"") != null);
    try testing.expectEqualStrings("", own[0].ask.always);
    const auth = try one(a, &d, "{\"id\":2,\"error\":{\"code\":-32000,\"message\":\"auth\"}}");
    try testing.expect(auth.len == 1 and auth[0] == .signed_out);
    const fs = try one(a, &d, "{\"id\":9,\"method\":\"fs/read_text_file\",\"params\":{}}");
    try testing.expect(std.mem.indexOf(u8, fs[0].reply, "-32601") != null);
}
