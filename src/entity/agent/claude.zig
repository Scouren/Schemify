//! Claude Code as a child process (`claude -p` with `stream-json` both ways): the words it is
//! started with, the messages written to it, and its lines read into `Event`s. The person's own
//! program with their own login: nothing here sees a credential.
//!
//! The control messages (`initialize`, `interrupt`, `can_use_tool`) are the ones its SDKs use and
//! have no published specification: what is not known is skipped, never an error. Tested against
//! lines recorded from version 2.1.332. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../json/json.zig");
const event = @import("event.zig");
const Start = @import("agents.zig").Start;
const Event = event.Event;
const str = event.str;
const jsonOf = event.jsonOf;
const Tree = json.Tree;
const Node = json.Node;
const Out = std.ArrayList(u8);

/// The levels of `--effort`, in the order the pane lists them ("" its own choice).
pub const EFFORTS = [_][]const u8{ "", "low", "medium", "high", "xhigh", "max" };

/// Rules for a session of the window: Schemify's tools are allowed (the window asks for what
/// needs the person), and design files are only changed through them.
pub const SETTINGS = @embedFile("setup/claude.json");
/// Its own tools it may ask for, by what the person lets the agent do. `ToolSearch` finds the
/// Schemify tools that are not shown from the start.
const TOOLS_AGENT = "Bash,Read,Grep,Glob,Edit,Write,WebFetch,WebSearch,ToolSearch";
const TOOLS_READ = "Read,Grep,Glob,WebFetch,WebSearch,ToolSearch";
const TOOLS_PRIVATE = "ToolSearch";

/// `SETTINGS` with the members `more` at its end (`Start.sign_in`).
fn settings(a: Allocator, more: []const u8) Allocator.Error![]const u8 {
    if (more.len == 0) return SETTINGS;
    assert(more[0] == ',');
    const end = std.mem.lastIndexOfScalar(u8, SETTINGS, '}').?;
    return std.mem.concat(a, u8, &.{ SETTINGS[0..end], more, "}" });
}

/// The conversation, as text. One per process.
pub const Driver = struct {
    /// Text of the message that is being answered came as it was written.
    streams: bool = false,

    /// Words written during a turn reach it at its next step.
    pub const steers = true;

    /// It takes the first message as it is.
    pub fn ready(_: *const Driver) bool {
        return true;
    }

    /// The words the program is started with, in `a`.
    pub fn argv(_: *const Driver, a: Allocator, s: Start) Allocator.Error![]const []const u8 {
        assert(s.effort < EFFORTS.len);
        const f = "{{\"mcpServers\":{{\"schemify\":{{\"command\":{s},\"args\":" ++
            "[\"mcp\",\"--pane\",{s}],\"env\":{{\"XDG_RUNTIME_DIR\":{s}}}}}}}}}";
        const given = try std.fmt.allocPrint(a, f, .{
            try event.quoted(a, s.exe),
            try event.quoted(a, s.root),
            try event.quoted(a, s.runtime_dir),
        });
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, &.{
            "claude",                         "-p",
            "--input-format",                 "stream-json",
            "--output-format",                "stream-json",
            "--verbose",                      "--include-partial-messages",
            "--permission-prompt-tool",       "stdio",
            "--strict-mcp-config",            "--settings",
            try settings(a, s.sign_in),       "--setting-sources",
            if (s.trusted) "project" else "", "--tools",
            switch (s.reach) {
                .all => TOOLS_AGENT,
                .reads => TOOLS_READ,
                .none => TOOLS_PRIVATE,
            },
        });
        if (s.exe.len > 0) try out.appendSlice(a, &.{ "--mcp-config", given });
        if (s.model.len > 0) try out.appendSlice(a, &.{ "--model", s.model });
        if (s.effort > 0) try out.appendSlice(a, &.{ "--effort", EFFORTS[s.effort] });
        if (s.session.len > 0) try out.appendSlice(a, &.{ "--resume", s.session });
        return out.items;
    }

    /// Appends the first message: what it offers comes back, and what is used of the plan.
    pub fn hello(d: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        try out.appendSlice(gpa, "{\"type\":\"control_request\",\"request_id\":\"hello\"," ++
            "\"request\":{\"subtype\":\"initialize\"}}\n");
        try d.usage(gpa, out);
    }

    /// Appends the question how much of the plan is used. No model hears it.
    pub fn usage(_: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        try out.appendSlice(gpa, "{\"type\":\"control_request\",\"request_id\":\"usage\"," ++
            "\"request\":{\"subtype\":\"get_usage\"}}\n");
    }

    /// It is started with its conversation: nothing opens it.
    pub fn open(_: *Driver, _: Allocator, _: *Out, _: Start) Allocator.Error!void {}

    /// Appends the person's words.
    pub fn say(
        _: *Driver,
        gpa: Allocator,
        out: *Out,
        text: []const u8,
        _: ?event.Command,
    ) Allocator.Error!void {
        assert(text.len > 0);
        try out.appendSlice(gpa, "{\"type\":\"user\",\"message\":{\"role\":\"user\"," ++
            "\"content\":[{\"type\":\"text\",\"text\":");
        try json.writeStr(text, gpa, out);
        try out.appendSlice(gpa, "}]}}\n");
    }

    /// Appends the request to stop the turn.
    pub fn stop(_: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        try out.appendSlice(gpa, "{\"type\":\"control_request\",\"request_id\":\"stop\"," ++
            "\"request\":{\"subtype\":\"interrupt\"}}\n");
    }

    /// Appends what `line` says to `out`; slices are `t`'s and `a`'s.
    pub fn read(
        r: *Driver,
        a: Allocator,
        t: *Tree,
        line: []const u8,
        out: *std.ArrayList(Event),
    ) Allocator.Error!void {
        const root = switch (try json.parse(t, a, line)) {
            .ok => |n| n,
            .err => return,
        };
        if (t.tagOf(root) != .obj) return;
        // What an agent it started does is in that agent's result.
        if (str(t, root, "parent_tool_use_id").len > 0) return;
        const Type = enum {
            system,
            stream_event,
            assistant,
            user,
            result,
            control_request,
            control_response,
            control_cancel_request,
            rate_limit_event,
        };
        switch (std.meta.stringToEnum(Type, str(t, root, "type")) orelse return) {
            .system => if (std.mem.eql(u8, str(t, root, "subtype"), "init")) {
                try out.append(a, .{ .session = str(t, root, "session_id") });
                try servers(a, t, root, out);
            },
            .stream_event => try r.stream(a, t, t.get(root, "event") orelse return, out),
            .assistant => try r.message(a, t, root, out),
            .user => try results(a, t, root, out),
            .result => try ended(a, t, root, out),
            .control_request => try asked(a, t, root, out),
            .control_response => try offers(a, t, root, out),
            .control_cancel_request => {
                const id = t.get(root, "request_id") orelse return;
                try out.append(a, .{ .unasked = try jsonOf(a, t, id) });
            },
            .rate_limit_event => {
                const n = t.get(root, "rate_limit_info") orelse return;
                if (!std.mem.eql(u8, str(t, n, "status"), "rejected")) return;
                const at = if (t.get(n, "resetsAt")) |x| t.asNum(x) orelse 0 else 0;
                const known = at > 0 and at < 1e12;
                try out.append(a, .{ .limit = if (known) @intFromFloat(at) else 0 });
            },
        }
    }

    fn stream(r: *Driver, a: Allocator, t: *Tree, n: Node, out: *std.ArrayList(Event)) !void {
        const Type = enum {
            message_start,
            content_block_start,
            content_block_delta,
            content_block_stop,
        };
        switch (std.meta.stringToEnum(Type, str(t, n, "type")) orelse return) {
            .message_start => r.streams = true,
            .content_block_start => {
                const block = t.get(n, "content_block") orelse return;
                if (std.mem.eql(u8, str(t, block, "type"), "thinking")) {
                    try out.append(a, .thinks);
                }
            },
            .content_block_delta => {
                const piece = str(t, t.get(n, "delta") orelse return, "text");
                if (piece.len > 0) try out.append(a, .{ .text = piece });
            },
            .content_block_stop => try out.append(a, .said),
        }
    }

    /// A whole message: its calls, and its text when it did not stream (one the program wrote
    /// itself: a limit, a failure).
    fn message(r: *Driver, a: Allocator, t: *Tree, root: Node, out: *std.ArrayList(Event)) !void {
        const m = t.get(root, "message") orelse return;
        if (std.mem.eql(u8, str(t, root, "error"), "authentication_failed")) {
            const why = if (t.get(m, "content")) |x| try resultText(a, t, x) else "";
            return out.append(a, .{ .signed_out = why });
        }
        const own = std.mem.eql(u8, str(t, m, "model"), "<synthetic>");
        for (t.items(t.get(m, "content") orelse return)) |b| {
            const kind = str(t, b, "type");
            if (std.mem.eql(u8, kind, "tool_use")) {
                const args = if (t.get(b, "input")) |x| try jsonOf(a, t, x) else "{}";
                const call: @FieldType(Event, "call") = .{
                    .id = str(t, b, "id"),
                    .name = str(t, b, "name"),
                    .args = args,
                };
                if (call.id.len > 0 and call.name.len > 0) try out.append(a, .{ .call = call });
            } else if ((own or !r.streams) and std.mem.eql(u8, kind, "text")) {
                const words = str(t, b, "text");
                if (words.len == 0) continue;
                try out.appendSlice(a, &.{ .{ .text = words }, .said });
            }
        }
    }
};

/// A tool server that did not come up.
fn servers(a: Allocator, t: *Tree, root: Node, out: *std.ArrayList(Event)) !void {
    for (t.items(t.get(root, "mcp_servers") orelse return)) |s| {
        if (!std.mem.eql(u8, str(t, s, "status"), "failed")) continue;
        try out.append(a, .{ .note = try std.fmt.allocPrint(
            a,
            "The tool server {s} did not start: the agent works without it.",
            .{str(t, s, "name")},
        ) });
    }
}

fn results(a: Allocator, t: *Tree, root: Node, out: *std.ArrayList(Event)) !void {
    const content = t.get(t.get(root, "message") orelse return, "content") orelse return;
    if (t.tagOf(content) != .arr) return;
    for (t.items(content)) |b| {
        if (!std.mem.eql(u8, str(t, b, "type"), "tool_result")) continue;
        const failed = if (t.get(b, "is_error")) |x| t.asBool(x) orelse false else false;
        try out.append(a, .{ .result = .{
            .id = str(t, b, "tool_use_id"),
            .ok = !failed,
            .text = try resultText(a, t, t.get(b, "content")),
        } });
    }
}

/// A result's text: a string, or the text blocks of a list.
fn resultText(a: Allocator, t: *const Tree, node: ?Node) Allocator.Error![]const u8 {
    const n = node orelse return "";
    if (t.asStr(n)) |s| return s;
    if (t.tagOf(n) != .arr) return "";
    var out: Out = .empty;
    for (t.items(n)) |b| {
        const s = str(t, b, "text");
        if (s.len == 0) continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, s);
    }
    return out.items;
}

fn ended(a: Allocator, t: *Tree, root: Node, out: *std.ArrayList(Event)) !void {
    const failed = if (t.get(root, "is_error")) |x| t.asBool(x) orelse false else false;
    const sub = str(t, root, "subtype");
    if (std.mem.eql(u8, sub, "success")) return out.append(a, .{ .end = if (failed)
        .{ .how = .failed, .why = str(t, root, "result") }
    else
        .{ .how = .done } });
    if (std.mem.startsWith(u8, str(t, root, "terminal_reason"), "aborted")) {
        return out.append(a, .{ .end = .{ .how = .stopped } });
    }
    var why = sub;
    if (t.get(root, "errors")) |x| if (t.tagOf(x) == .arr) for (t.items(x)) |e| {
        why = t.asStr(e) orelse continue;
        break;
    };
    try out.append(a, .{ .end = .{ .how = .failed, .why = why } });
}

/// It asks something of its host: may a tool run. Anything else is answered that it cannot be.
fn asked(a: Allocator, t: *Tree, root: Node, out: *std.ArrayList(Event)) !void {
    const id = try jsonOf(a, t, t.get(root, "request_id") orelse return);
    const q = t.get(root, "request") orelse return;
    if (std.mem.eql(u8, str(t, q, "subtype"), "can_use_tool")) {
        const args = if (t.get(q, "input")) |x| try jsonOf(a, t, x) else "{}";
        const says = "\"behavior\":\"deny\",\"message\":\"The person said no.\"";
        var ask: event.Ask = .{
            .id = id,
            .tool = str(t, q, "tool_name"),
            .args = args,
            .yes = try answer(a, id, try std.fmt.allocPrint(a, ALLOW, .{args})),
            .no = try answer(a, id, says),
        };
        if (t.get(q, "permission_suggestions")) |x| try grants(a, t, x, &ask);
        return out.append(a, .{ .ask = ask });
    }
    try out.append(a, .{ .reply = try std.fmt.allocPrint(
        a,
        "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"error\"," ++
            "\"request_id\":{s},\"error\":\"not offered here\"}}}}\n",
        .{id},
    ) });
}

const ALLOW = "\"behavior\":\"allow\",\"updatedInput\":{s}";

/// The line that answers ask `id` with the members `says`.
fn answer(a: Allocator, id: []const u8, says: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{{\"type\":\"control_response\",\"response\":{{\"subtype\":" ++
        "\"success\",\"request_id\":{s},\"response\":{{{s}}}}}}}\n", .{ id, says });
}

/// What the program suggests to allow with this call, for this conversation only, whatever it
/// says: a rule kept in a settings file would outlive what the person read. A suggestion that is
/// not known is none.
fn grants(a: Allocator, t: *Tree, list: Node, ask: *event.Ask) Allocator.Error!void {
    if (t.tagOf(list) != .arr) return;
    var rules: Out = .empty;
    var said: Out = .empty;
    for (t.items(list)) |s| {
        const kind = str(t, s, "type");
        const edits = std.mem.eql(u8, str(t, s, "mode"), "acceptEdits");
        if (edits and std.mem.eql(u8, kind, "setMode")) {
            if (rules.items.len > 0) try rules.append(a, ',');
            try rules.appendSlice(a, "{\"type\":\"setMode\",\"mode\":\"acceptEdits\"," ++
                "\"destination\":\"session\"}");
            if (said.items.len > 0) try said.append(a, '\n');
            try said.appendSlice(a, "Write and Edit, any file of the project but the design's");
            continue;
        }
        if (!std.mem.eql(u8, kind, "addRules")) continue;
        if (!std.mem.eql(u8, str(t, s, "behavior"), "allow")) continue;
        const node = t.get(s, "rules") orelse continue;
        if (t.tagOf(node) != .arr or t.items(node).len == 0) continue;
        if (rules.items.len > 0) try rules.append(a, ',');
        try rules.print(a, "{{\"type\":\"addRules\",\"behavior\":\"allow\"," ++
            "\"destination\":\"session\",\"rules\":{s}}}", .{try jsonOf(a, t, node)});
        for (t.items(node)) |r| {
            if (said.items.len > 0) try said.append(a, '\n');
            const what = str(t, r, "ruleContent");
            try said.appendSlice(a, str(t, r, "toolName"));
            if (what.len > 0) try said.print(a, "({s})", .{what});
        }
    }
    if (rules.items.len == 0) return;
    const says = ALLOW ++ ",\"updatedPermissions\":[{s}]";
    ask.always = try answer(a, ask.id, try std.fmt.allocPrint(a, says, .{ ask.args, rules.items }));
    ask.grants = said.items;
}

/// The answers to `hello`, its commands and its models, and to `usage`.
fn offers(a: Allocator, t: *Tree, root: Node, out: *std.ArrayList(Event)) !void {
    const r = t.get(root, "response") orelse return;
    const said = event.member(t, r, "response") orelse return;
    const id = str(t, r, "request_id");
    if (std.mem.eql(u8, id, "usage")) {
        return out.append(a, .{ .usage = try limits(a, t, said) });
    }
    if (!std.mem.eql(u8, id, "hello")) return;
    var commands: std.ArrayList(event.Command) = .empty;
    for (event.list(t, said, "commands")) |c| {
        const name = str(t, c, "name");
        const note = str(t, c, "description");
        // Its own plumbing, and names it kept to say where a thing went.
        const gone = std.mem.startsWith(u8, name, "__") or
            std.mem.startsWith(u8, note, "(removed)") or std.mem.startsWith(u8, note, "Renamed");
        if (name.len > 0 and !gone) try commands.append(a, .{ .name = name, .note = note });
    }
    try out.append(a, .{ .commands = commands.items });
    const models = t.get(said, "models") orelse return;
    if (t.tagOf(models) != .arr) return;
    for (t.items(models), 0..) |m, i| try out.append(a, .{ .model = .{ .first = i == 0, .it = .{
        .id = str(t, m, "value"),
        .name = str(t, m, "displayName"),
        .note = str(t, m, "description"),
        .thinks = if (t.get(m, "supportsEffort")) |x| t.asBool(x) orelse false else false,
    } } });
}

/// The plan's limits as the answer `said` has them; none with an API key.
fn limits(a: Allocator, t: *Tree, said: Node) Allocator.Error![]const event.Limit {
    var out: std.ArrayList(event.Limit) = .empty;
    const all = event.member(t, said, "rate_limits") orelse return out.items;
    for (event.list(t, all, "limits")) |x| {
        const week = std.mem.eql(u8, str(t, x, "group"), "weekly");
        const scope = event.member(t, x, "scope");
        const model = if (scope) |s| event.member(t, s, "model") else null;
        const of = if (model) |m| str(t, m, "display_name") else "";
        const span = if (week) "Week" else "5 hours";
        try out.append(a, .{
            .name = if (of.len > 0) try std.fmt.allocPrint(a, "{s}, {s}", .{ span, of }) else span,
            .used = event.percent(t, x, "percent") orelse continue,
            .until = event.unixOf(str(t, x, "resets_at")),
        });
    }
    if (out.items.len > 0) return out.items;
    // A version that does not list them.
    for ([_][2][]const u8{ .{ "five_hour", "5 hours" }, .{ "seven_day", "Week" } }) |w| {
        const x = event.member(t, all, w[0]) orelse continue;
        try out.append(a, .{
            .name = w[1],
            .used = event.percent(t, x, "utilization") orelse continue,
            .until = event.unixOf(str(t, x, "resets_at")),
        });
    }
    return out.items;
}

const testing = std.testing;

/// What `line` is read as, in `a`.
fn one(a: Allocator, r: *Driver, line: []const u8) ![]const Event {
    const t = try a.create(Tree);
    t.* = .empty;
    var out: std.ArrayList(Event) = .empty;
    try r.read(a, t, line, &out);
    return out.items;
}

test "a turn's lines read as the session, streamed text, a call, its result and the end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Driver = .{};
    const init = try one(a, &r,
        \\{"type":"system","subtype":"init","session_id":"8c9b",
        \\ "mcp_servers":[{"name":"schemify","status":"failed"}]}
    );
    try testing.expectEqualStrings("8c9b", init[0].session);
    try testing.expect(std.mem.indexOf(u8, init[1].note, "schemify") != null);
    const quiet = [_][]const u8{
        \\{"type":"stream_event","event":{"type":"message_start"},"parent_tool_use_id":null}
        ,
        \\{"type":"stream_event","event":{"type":"message_stop"}}
        ,
        \\{"type":"system","subtype":"hook_started"}
        ,
        \\{"type":"assistant","message":{"model":"m","content":[{"type":"text","text":"Hi"}]}}
        ,
        \\{"type":"stream_event","parent_tool_use_id":"toolu_1",
        \\ "event":{"type":"content_block_delta","delta":{"text":"x"}}}
        ,
        \\{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":5}}
        ,
        "not json",
        "[1]",
    };
    for (quiet) |line| try testing.expectEqual(0, (try one(a, &r, line)).len);
    const delta = try one(a, &r,
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":0,
        \\ "delta":{"type":"text_delta","text":"Hi"}}}
    );
    try testing.expectEqualStrings("Hi", delta[0].text);
    const call = try one(a, &r,
        \\{"type":"assistant","message":{"model":"m","content":[{"type":"tool_use",
        \\ "id":"toolu_01","name":"mcp__schemify__sim_run","input":{"bench":"tb"}}]}}
    );
    try testing.expectEqualStrings("mcp__schemify__sim_run", call[0].call.name);
    try testing.expectEqualStrings("{\"bench\":\"tb\"}", call[0].call.args);
    const result = try one(a, &r,
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_01",
        \\ "type":"tool_result","is_error":true,"content":[{"type":"text","text":"no"}]}]}}
    );
    try testing.expect(!result[0].result.ok);
    try testing.expectEqualStrings("no", result[0].result.text);
}

test "its sign-in settings go behind the window's rules; with no tools it is given no server" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r: Driver = .{};
    const more = ",\"apiKeyHelper\":\"pass claude\"";
    const argv = try r.argv(a, .{ .exe = "", .root = "/", .sign_in = more });
    const at = for (argv, 0..) |x, i| {
        try testing.expect(!std.mem.eql(u8, x, "--mcp-config"));
        if (std.mem.eql(u8, x, "--settings")) break i;
    } else return error.NoSettings;
    const got = try std.json.parseFromSlice(std.json.Value, a, argv[at + 1], .{});
    try testing.expectEqualStrings("pass claude", got.value.object.get("apiKeyHelper").?.string);
    try testing.expect(got.value.object.get("permissions").?.object.contains("deny"));
}

test "a turn ends done, stopped or with why it failed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Driver = .{};
    const done = try one(a, &r,
        \\{"type":"result","subtype":"success","is_error":false}
    );
    try testing.expectEqual(event.How.done, done[0].end.how);
    const stopped = try one(a, &r,
        \\{"type":"result","subtype":"error_during_execution","is_error":true,
        \\ "terminal_reason":"aborted_streaming"}
    );
    try testing.expectEqual(event.How.stopped, stopped[0].end.how);
    const broke = try one(a, &r,
        \\{"type":"result","subtype":"error_during_execution","is_error":true,
        \\ "errors":["no session"]}
    );
    try testing.expectEqualStrings("no session", broke[0].end.why);
}

test "an ask names the tool and is answered with its own arguments; other requests are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Driver = .{};
    const got = try one(a, &r,
        \\{"type":"control_request","request_id":"95df","request":{"subtype":"can_use_tool",
        \\ "tool_name":"Write","input":{"file_path":"notes.txt"},
        \\ "permission_suggestions":[{"type":"addDirectories"},{"type":"addRules",
        \\ "behavior":"allow","destination":"userSettings",
        \\ "rules":[{"toolName":"Bash","ruleContent":"npm *"}]}]}}
    );
    const q = got[0].ask;
    try testing.expectEqualStrings("Write", q.tool);
    try testing.expectEqualStrings("Bash(npm *)", q.grants);
    try testing.expectEqualStrings("{\"type\":\"control_response\",\"response\":{" ++
        \\"subtype":"success","request_id":"95df","response":{"behavior":"allow",
    ++
        \\"updatedInput":{"file_path":"notes.txt"},"updatedPermissions":[
    ++
        \\{"type":"addRules","behavior":"allow","destination":"session",
    ++
        \\"rules":[{"toolName":"Bash","ruleContent":"npm *"}]}]}}}
    ++ "\n", q.always);
    const other = try one(a, &r,
        \\{"type":"control_request","request_id":"e1","request":{"subtype":"elicitation"}}
    );
    try testing.expect(std.mem.indexOf(u8, other[0].reply, "\"request_id\":\"e1\"") != null);
}

test "signed out, a limit and the models are told apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Driver = .{};
    const out = try one(a, &r,
        \\{"type":"assistant","error":"authentication_failed","message":{"content":[
        \\ {"type":"text","text":"Invalid API key"}]}}
    );
    try testing.expectEqualStrings("Invalid API key", out[0].signed_out);
    const limit = try one(a, &r,
        \\{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1798682400}}
    );
    try testing.expectEqual(1798682400, limit[0].limit);
    const models = try one(a, &r,
        \\{"type":"control_response","response":{"subtype":"success","request_id":"hello",
        \\ "response":{"models":[{"value":"default","displayName":"Default","supportsEffort":true},
        \\ {"value":"haiku","displayName":"Haiku"}]}}}
    );
    try testing.expectEqual(0, models[0].commands.len);
    try testing.expectEqual(3, models.len);
    try testing.expect(models[1].model.first and models[1].model.it.thinks);
    try testing.expectEqualStrings("haiku", models[2].model.it.id);
}
