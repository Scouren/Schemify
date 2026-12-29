//! The Model Context Protocol, server side, as text: one JSON-RPC message a line. The person's
//! own agent (Claude Code, Codex, OpenCode) is the client, and Schemify's tools are what it is
//! offered. `answer` settles what needs no app state; tool calls go on to the app
//! (`interactor/agent/session.zig`).
//!
//! It speaks the revisions that open with `initialize` (`VERSIONS`). The later ones have no
//! handshake; a client that knows them asks `server/discover` first, and goes on with
//! `initialize` when there is no such method.
// ponytail: only the handshake revisions; add the later ones when a client stops falling back
// (approvals are then `input_required` results and not requests of ours).
//!
//! Memory: every text is appended to a caller's list. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../json/json.zig");
const families = @import("families.zig");
const toolcenter = @import("../toolcenter/toolcenter.zig");
const Tool = toolcenter.Tool;
const Out = std.ArrayList(u8);

/// The server's instructions. Codex asks that the first 512 bytes stand alone, and Claude Code
/// shows 4096.
pub const INSTRUCTIONS = @embedFile("instructions.md");

const VERSIONS = [_][]const u8{ "2025-11-25", "2025-06-18" };

fn among(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Whether the client is offered package row `t`: not a provider row, which only the core tool of
/// its capability calls, nor one its author calls deprecated.
pub fn offered(t: *const Tool) bool {
    if (t.source == .command) return false;
    if (t.provides.len > 0 and !std.mem.eql(u8, t.provides, "script.run")) return false;
    return !std.mem.startsWith(u8, t.doc, "Deprecated");
}

/// The families of what packages add (`families.added`), in `a`.
fn packs(
    a: Allocator,
    dyn: ?*const toolcenter.Dynamic,
) Allocator.Error![]const families.Family {
    const d = dyn orelse return &.{};
    var rows: std.ArrayList(Tool) = try .initCapacity(a, d.rows.len);
    for (0..d.rows.len) |i| {
        const t = d.rows.get(i);
        if (offered(&t)) rows.appendAssumeCapacity(t);
    }
    return families.added(a, rows.items);
}

/// A call as the tool door takes it, or why there is none.
pub const Called = union(enum) {
    /// The row, and the arguments that are its.
    call: struct { row: Tool, args: []const u8 },
    err: []const u8,
};

/// The call a client makes as `wire` with `args` (JSON): of a family, the member `what` names.
/// Texts in `a`.
pub fn toolOf(
    a: Allocator,
    dyn: ?*const toolcenter.Dynamic,
    wire: []const u8,
    args: []const u8,
) Allocator.Error!Called {
    const f = families.find(wire) orelse for (try packs(a, dyn)) |*p| {
        if (std.mem.eql(u8, p.name, wire)) break p;
    } else return .{ .err = try std.fmt.allocPrint(a, "no tool named {s}", .{wire}) };
    if (f.members.len == 1) {
        return .{ .call = .{ .row = families.member(f, "").?.*, .args = args } };
    }
    var t: json.Tree = .empty;
    const root = switch (try json.parse(&t, a, args)) {
        .ok => |n| n,
        .err => return .{ .call = .{ .row = families.member(f, "").?.*, .args = args } },
    };
    if (t.tagOf(root) != .obj) return .{ .call = .{
        .row = families.member(f, "").?.*,
        .args = args,
    } };
    const what = if (t.get(root, families.WHAT)) |n| t.asStr(n) orelse "" else "";
    const row = families.member(f, what) orelse {
        var out: Out = .empty;
        try out.print(a, "{s}: " ++ families.WHAT ++ " is one of", .{f.name});
        for (f.members, 0..) |m, i| {
            try out.print(a, "{s} {s}", .{ if (i > 0) "," else "", m.what });
        }
        return .{ .err = out.items };
    };
    var own: Out = .empty;
    try own.append(a, '{');
    const all = t.pairs(root);
    var i: usize = 0;
    while (i < all.len) : (i += 2) {
        const key = t.asStr(all[i]).?;
        if (std.mem.eql(u8, key, families.WHAT)) continue;
        // What another member takes is left out when it says nothing.
        const its = for (row.fields) |x| {
            if (std.mem.eql(u8, x.name, key)) break true;
        } else false;
        if (!its and t.tagOf(all[i + 1]) == .null) continue;
        if (own.items.len > 1) try own.append(a, ',');
        try json.writeStr(key, a, &own);
        try own.append(a, ':');
        try json.write(&t, all[i + 1], a, &own);
    }
    try own.append(a, '}');
    return .{ .call = .{ .row = row.*, .args = own.items } };
}

/// Appends the `tools/list` result: the families, then what packages add.
pub fn tools(gpa: Allocator, out: *Out, dyn: ?*const toolcenter.Dynamic) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try out.appendSlice(gpa, "{\"tools\":[");
    for ([_][]const families.Family{ &families.FAMILIES, try packs(a, dyn) }, 0..) |list, by| {
        for (list, 0..) |*f, i| {
            if (by + i > 0) try out.append(gpa, ',');
            var doc: Out = .empty;
            try families.doc(f, a, &doc);
            try out.print(gpa, "{{\"name\":\"{s}\",\"description\":", .{f.name});
            try described(gpa, out, doc.items);
            try families.schema(f, gpa, out);
            try ended(gpa, out, families.reads(f), f.always);
        }
    }
    try out.appendSlice(gpa, "]}");
}

fn described(gpa: Allocator, out: *Out, doc: []const u8) Allocator.Error!void {
    const said = try renamed(gpa, doc);
    defer gpa.free(said);
    try json.writeStr(said, gpa, out);
    try out.appendSlice(gpa, ",\"inputSchema\":");
}

/// Ends a tool; `always`: the client should hold it from the start.
// tidy: allow-fn(bool-parameters) two marks of one tool, named at both calls
fn ended(gpa: Allocator, out: *Out, reads: bool, always: bool) Allocator.Error!void {
    const marks = ",\"annotations\":{{\"readOnlyHint\":{},\"openWorldHint\":false}}";
    try out.print(gpa, marks, .{reads});
    if (always) try out.appendSlice(gpa, ",\"_meta\":{\"anthropic/alwaysLoad\":true}");
    try out.append(gpa, '}');
}

/// `text` with every core tool it names (`sim.mc`) as the client calls it (`sim_run what=mc`),
/// owned.
pub fn renamed(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: Out = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        const from = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or
            text[i] == '_' or text[i] == '.')) i += 1;
        const word = std.mem.trimEnd(u8, text[from..i], ".");
        if (word.len > 0 and std.mem.indexOfScalar(u8, word, '.') != null) {
            if (try families.called(gpa, &out, word)) {
                try out.appendSlice(gpa, text[from + word.len .. i]);
                continue;
            }
        }
        if (i == from) i += 1;
        try out.appendSlice(gpa, text[from..i]);
    }
    return out.toOwnedSlice(gpa);
}

/// What a client said of itself when it opened the connection: where its person is asked.
pub const Peer = struct {
    asks: enum {
        /// Nowhere: what must be asked is refused.
        no,
        /// At the client (`elicit`).
        form,
        /// In the window's own pane, which started it.
        pane,
    } = .no,
};

/// The first line of a client the window's own pane started (`schemify mcp --pane`).
pub const PANE = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/schemify/pane\"}\n";

/// What became of a message `answer` read.
pub const Answer = enum {
    /// Settled: the reply, if it is owed one, is in `out`.
    done,
    /// The app's: a tool call, a cancel, or the answer to a question of ours.
    app,
};

/// Answers one message with what needs no app state. `list` is the `tools/list` result.
pub fn answer(
    gpa: Allocator,
    out: *Out,
    peer: *Peer,
    version: []const u8,
    list: []const u8,
    line: []const u8,
) Allocator.Error!Answer {
    assert(list.len > 0);
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    const root = switch (try json.parse(&t, gpa, line)) {
        .ok => |n| n,
        .err => {
            try refuse(gpa, out, "null", json.wire.PARSE_ERROR, "not JSON");
            return .done;
        },
    };
    if (t.tagOf(root) != .obj) {
        try refuse(gpa, out, "null", json.wire.INVALID_REQUEST, "a message is one JSON object");
        return .done;
    }
    const method = t.asStr(t.get(root, "method") orelse return .app) orelse return .app;
    if (std.mem.eql(u8, method, "notifications/schemify/pane")) peer.asks = .pane;
    const id = try idOf(gpa, &t, root) orelse
        return if (std.mem.eql(u8, method, "notifications/cancelled")) .app else .done;
    defer gpa.free(id);
    if (std.mem.eql(u8, method, "tools/call")) return .app;
    if (std.mem.eql(u8, method, "initialize")) {
        const params = t.get(root, "params") orelse root;
        const caps = t.get(params, "capabilities") orelse params;
        const form = t.get(caps, "elicitation") != null;
        if (peer.asks != .pane) peer.asks = if (form) .form else .no;
        const asked = if (t.get(params, "protocolVersion")) |v| t.asStr(v) else null;
        try begin(gpa, out, id);
        try out.print(gpa, "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":" ++
            "{{\"listChanged\":true}}}},\"serverInfo\":{{\"name\":\"schemify\"," ++
            "\"version\":\"{s}\"}},\"instructions\":", .{
            if (asked) |v| if (among(&VERSIONS, v)) v else VERSIONS[0] else VERSIONS[0], version,
        });
        try json.writeStr(INSTRUCTIONS, gpa, out);
        try out.appendSlice(gpa, "}}\n");
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try begin(gpa, out, id);
        try out.appendSlice(gpa, list);
        try out.appendSlice(gpa, "}\n");
    } else if (std.mem.eql(u8, method, "ping")) {
        try begin(gpa, out, id);
        try out.appendSlice(gpa, "{}}\n");
    } else try refuse(gpa, out, id, json.wire.METHOD_NOT_FOUND, "no such method");
    return .done;
}

/// The message's id as JSON text, owned; null when it has none (a notification).
pub fn idOf(gpa: Allocator, t: *const json.Tree, root: json.Node) Allocator.Error!?[]u8 {
    const n = t.get(root, "id") orelse return null;
    if (t.tagOf(n) != .num and t.tagOf(n) != .str) return null;
    var out: Out = .empty;
    errdefer out.deinit(gpa);
    try json.write(t, n, gpa, &out);
    return try out.toOwnedSlice(gpa);
}

fn begin(gpa: Allocator, out: *Out, id: []const u8) Allocator.Error!void {
    assert(id.len > 0);
    try out.print(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":", .{id});
}

/// Appends an error reply.
pub fn refuse(
    gpa: Allocator,
    out: *Out,
    id: []const u8,
    code: i32,
    why: []const u8,
) Allocator.Error!void {
    assert(code != 0);
    try out.print(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":", .{
        id, code,
    });
    try json.writeStr(why, gpa, out);
    try out.appendSlice(gpa, "}}\n");
}

/// Appends a tool's result: its text, whether it failed, and the PNGs it drew.
pub fn result(
    gpa: Allocator,
    out: *Out,
    id: []const u8,
    text: []const u8,
    failed: bool,
    pngs: []const []const u8,
) Allocator.Error!void {
    try begin(gpa, out, id);
    try out.appendSlice(gpa, "{\"content\":[{\"type\":\"text\",\"text\":");
    try json.writeStr(text, gpa, out);
    try out.append(gpa, '}');
    const enc = std.base64.standard.Encoder;
    for (pngs) |png| {
        try out.appendSlice(gpa, ",{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"");
        _ = enc.encode(try out.addManyAsSlice(gpa, enc.calcSize(png.len)), png);
        try out.appendSlice(gpa, "\"}");
    }
    try out.print(gpa, "],\"isError\":{}}}}}\n", .{failed});
}

/// Appends the question `why` to the person at the client, a yes or no; its answer comes back
/// under the id `ask-<ask>` (`allowed`).
pub fn elicit(gpa: Allocator, out: *Out, ask: u32, why: []const u8) Allocator.Error!void {
    assert(ask > 0);
    try out.print(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":\"ask-{d}\"," ++
        "\"method\":\"elicitation/create\",\"params\":{{\"message\":", .{ask});
    try json.writeStr(why, gpa, out);
    try out.appendSlice(gpa, ",\"requestedSchema\":{\"type\":\"object\",\"properties\":" ++
        "{\"allow\":{\"type\":\"boolean\",\"title\":\"Allow it\"}}," ++
        "\"required\":[\"allow\"]}}}\n");
}

/// The ask a reply answers, and whether the person said yes; null when it answers none of ours.
/// Anything but an accepted form with `allow` true is a no.
pub fn allowed(t: *const json.Tree, root: json.Node) ?struct { ask: u32, yes: bool } {
    const id = t.asStr(t.get(root, "id") orelse return null) orelse return null;
    const digits = std.mem.cutPrefix(u8, id, "ask-") orelse return null;
    const ask = std.fmt.parseInt(u32, digits, 10) catch return null;
    const r = t.get(root, "result") orelse return .{ .ask = ask, .yes = false };
    const action = t.asStr(t.get(r, "action") orelse r) orelse "";
    const content = t.get(r, "content") orelse r;
    const allow = if (t.get(content, "allow")) |v| t.asBool(v) orelse false else false;
    return .{ .ask = ask, .yes = std.mem.eql(u8, action, "accept") and allow };
}

/// Appends how far the call with progress token `token` is: `n` grows with each.
pub fn progress(
    gpa: Allocator,
    out: *Out,
    token: []const u8,
    n: u32,
    text: []const u8,
) Allocator.Error!void {
    assert(token.len > 0);
    try out.print(gpa, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":" ++
        "{{\"progressToken\":{s},\"progress\":{d},\"message\":", .{ token, n });
    try json.writeStr(text, gpa, out);
    try out.appendSlice(gpa, "}}\n");
}

/// Tells the client to read `tools/list` again.
pub const TOOLS_CHANGED =
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n";

const testing = std.testing;

fn told(line: []const u8, peer: *Peer) ![]u8 {
    var out: Out = .empty;
    errdefer out.deinit(testing.allocator);
    const got = try answer(testing.allocator, &out, peer, "1.2.3", "{\"tools\":[]}", line);
    if (got == .app) try out.appendSlice(testing.allocator, "app");
    return out.toOwnedSlice(testing.allocator);
}

fn expectTold(want: []const u8, line: []const u8) !void {
    var peer: Peer = .{};
    const got = try told(line, &peer);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "initialize echoes a version it knows, and reads whether the client can ask" {
    var peer: Peer = .{};
    const got = try told("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":" ++
        "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"elicitation\":{}}}}", &peer);
    defer testing.allocator.free(got);
    try testing.expectEqual(.form, peer.asks);
    try testing.expect(std.mem.startsWith(u8, got, "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":" ++
        "{\"protocolVersion\":\"2025-06-18\""));
    const other = try told("{\"id\":1,\"method\":\"initialize\",\"params\":" ++
        "{\"protocolVersion\":\"1900-01-01\"}}", &peer);
    defer testing.allocator.free(other);
    try testing.expectEqual(.no, peer.asks);
    try testing.expect(std.mem.indexOf(u8, other, "\"protocolVersion\":\"2025-11-25\"") != null);
}

test "what the app must see, what it must not, and what no one answers" {
    try expectTold("app", "{\"id\":\"a\",\"method\":\"tools/call\",\"params\":{}}");
    try expectTold("app", "{\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}");
    try expectTold("app", "{\"id\":\"ask-1\",\"result\":{\"action\":\"decline\"}}");
    try expectTold("", "{\"method\":\"notifications/initialized\"}");
    try expectTold(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}\n",
        "{\"id\":2,\"method\":\"tools/list\"}",
    );
    try expectTold("{\"jsonrpc\":\"2.0\",\"id\":\"p\",\"error\":{\"code\":-32601,\"message\":" ++
        "\"no such method\"}}\n", "{\"id\":\"p\",\"method\":\"server/discover\"}");
    try expectTold("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":" ++
        "\"not JSON\"}}\n", "{");
}

test "only an accepted form with allow true is a yes" {
    const yes = "{\"allow\":true}";
    const ask = "{\"id\":\"ask-7\",";
    const cases = [_]struct { []const u8, ?bool }{
        .{ ask ++ "\"result\":{\"action\":\"accept\",\"content\":" ++ yes ++ "}}", true },
        .{ ask ++ "\"result\":{\"action\":\"accept\",\"content\":{}}}", false },
        .{ ask ++ "\"result\":{\"action\":\"accept\"}}", false },
        .{ ask ++ "\"result\":{\"action\":\"decline\",\"content\":" ++ yes ++ "}}", false },
        .{ ask ++ "\"error\":{\"code\":-1,\"message\":\"no\"}}", false },
        .{ "{\"id\":7,\"result\":{\"action\":\"accept\",\"content\":" ++ yes ++ "}}", null },
    };
    for (cases) |c| {
        var t: json.Tree = .empty;
        defer t.deinit(testing.allocator);
        const root = (try json.parse(&t, testing.allocator, c[0])).ok;
        const got = allowed(&t, root);
        try testing.expectEqual(c[1], if (got) |g| g.yes else null);
        if (got) |g| try testing.expectEqual(7, g.ask);
    }
}

test "tools are named as the client knows them, and nothing else changes" {
    const got = try renamed(testing.allocator, "no run: call sim.run. See a.b, " ++
        "tb.shbench, sim.runner, file.read and task.list. Or sim.mc.");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("no run: call sim_run. See a.b, tb.shbench, sim.runner, " ++
        "file.read and job what=list. Or sim_run what=mc.", got);
}

test "the tool list is JSON, names no dot, and every name leads back to its row" {
    var out: Out = .empty;
    defer out.deinit(testing.allocator);
    try tools(testing.allocator, &out, null);
    var t: json.Tree = .empty;
    defer t.deinit(testing.allocator);
    const root = (try json.parse(&t, testing.allocator, out.items)).ok;
    const list = t.items(t.get(root, "tools").?);
    try testing.expectEqual(families.FAMILIES.len, list.len);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (list) |n| {
        const name = t.asStr(t.get(n, "name").?).?;
        try testing.expect(std.mem.indexOfScalar(u8, name, '.') == null);
        try testing.expect(try toolOf(a, null, name, "{}") == .call);
        const doc = t.asStr(t.get(n, "description").?).?;
        if (doc.len > 4096) std.debug.print("{s}: {d} bytes\n", .{ name, doc.len });
        try testing.expect(doc.len <= 4096); // Claude Code's cut
    }
    try testing.expect(out.items.len < 48 << 10);
    try testing.expect(try toolOf(a, null, "file_open", "{}") == .err); // a command is no tool
    try testing.expect(std.mem.indexOfScalar(u8, INSTRUCTIONS[0..512], '\n') != null);
    try testing.expect(INSTRUCTIONS.len <= 1500);
}

test "what picks the member, its arguments are its own, and a wrong one is told the right ones" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mc = (try toolOf(a, null, "sim_run", "{\"what\":\"mc\",\"bench\":\"tb\",\"view\":null," ++
        "\"sweep\":null}")).call;
    try testing.expectEqualStrings("sim.mc", mc.row.name);
    try testing.expect(std.mem.indexOf(u8, mc.args, "what") == null);
    try testing.expect(std.mem.indexOf(u8, mc.args, "sweep") == null); // another member's, unset
    const run = (try toolOf(a, null, "sim_run", "{\"bench\":\"tb\"}")).call;
    try testing.expectEqualStrings("sim.run", run.row.name);
    try testing.expectEqualStrings("{\"bench\":\"tb\"}", run.args);
    const bad = (try toolOf(a, null, "sim_run", "{\"what\":\"monte\"}")).err;
    try testing.expectEqualStrings("sim_run: what is one of run, sweep, mc, stability", bad);
}

test "a package's three tools are one with `what`; its two stay two, provider rows none" {
    const src = "schemify 1 tools\n\n" ++
        "tool v.pull\n  effect read\n  runs plugin\n  field host str required \"H.\"\n" ++
        "  doc \"Pull.\"\n  example \"{{}}\"\n" ++
        "tool v.push\n  effect leaves\n  runs plugin\n  field host str required \"H.\"\n" ++
        "  field cells str_list \"C.\"\n  doc \"Push.\"\n  example \"{{}}\"\n" ++
        "tool v.import\n  effect writes\n  runs plugin\n  doc \"Import.\"\n  example \"{{}}\"\n";
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(gpa);
    try testing.expect(try d.add(gpa, 1, src, .read) == .ok);
    var out: Out = .empty;
    defer out.deinit(gpa);
    try tools(gpa, &out, &d);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"name\":\"v\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "v_push") == null);
    const push = (try toolOf(a, &d, "v", "{\"what\":\"push\",\"host\":\"h\"}")).call;
    try testing.expectEqualStrings("v.push", push.row.name);
    try testing.expectEqualStrings("{\"host\":\"h\"}", push.args);
    try testing.expect(try toolOf(a, &d, "v_push", "{}") == .err);
}
