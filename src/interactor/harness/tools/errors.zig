//! What kind of error a tool call ended with, and what the model is told to do about it
//!. The door (`call.zig`) decides the class once, where it knows why
//! it refused, and from the executor's text otherwise (`classify`): the words live here and
//! nowhere else. The loop adds `next` to the text the model reads; the telemetry counts the class.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const ports_mod = @import("ports.zig");
const call_mod = @import("call.zig");
const nearest = @import("nearest.zig");
const reads_project = @import("reads_project.zig");
const Harness = call_mod.Harness;
const Tool = toolcenter.Tool;

/// How a call ended. `denied` is the gate's or the person's no, `refused` the tool's own:
/// it understood the call and would not do it. `busy`: the call was right, but a job has what it
/// needs, so the same call works once that ends. `internal` is a fault of the app's.
pub const Class = enum {
    ok,
    denied,
    bad_args,
    not_found,
    stale,
    busy,
    refused,
    environment,
    timeout,
    provider,
    internal,
};

/// Bytes of an error text `classify` reads: the refusal comes first.
const HEAD_MAX = 1024;
/// Names offered at most to `nearest` (a project's cells).
const NAMES_MAX = 4096;

/// Words of an executor's error text and the class they mean, first match wins.
const WORDS = [_]struct { []const u8, Class }{
    .{ "OutOfMemory", .internal },
    .{ ": Unexpected", .internal },
    .{ "timed out", .timeout },
    .{ "TimedOut", .timeout },
    .{ ". Example: ", .bad_args },
    .{ "since it was read", .stale },
    .{ "is stale", .stale },
    .{ "bound to an old revision", .stale },
    .{ " holds it: wait", .busy },
    .{ " are in use: wait", .busy },
    .{ " are running: wait for one", .busy },
    .{ "still going: wait for it", .busy },
    .{ "no tool named", .not_found },
    .{ "no such ", .not_found },
    .{ "No such file", .not_found },
    .{ "not found", .not_found },
    .{ "no saved run", .not_found },
    .{ "no task ", .not_found },
    .{ "no artifact ", .not_found },
    .{ "no command ", .not_found },
    .{ "no library ", .not_found },
    .{ "no vector ", .not_found },
    .{ "no gate ", .not_found },
    .{ "no block ", .not_found },
    .{ "no job ", .not_found },
    .{ "no child ", .not_found },
    .{ "FileNotFound", .not_found },
    .{ "not available in this build", .environment },
    .{ "not set up", .environment },
    .{ "no editor", .environment },
    .{ "needs the editor", .environment },
    .{ "no simulator", .environment },
    .{ "no config in this run", .environment },
    .{ "no plugin provides", .environment },
    .{ "not installed", .environment },
    .{ "not on PATH", .environment },
    .{ "not reachable", .environment },
    .{ "is not running", .environment },
    .{ "needs a project", .environment },
    .{ "AccessDenied", .environment },
};

/// The class of the error text `text` that the executor of row `t` answered (null: no row). One
/// no word names is the plugin's or the server's when the row runs there, else `refused`.
pub fn classify(t: ?*const Tool, text: []const u8) Class {
    if (std.mem.startsWith(u8, text, "denied")) return .denied;
    const head = text[0..@min(text.len, HEAD_MAX)];
    for (WORDS) |w| if (std.mem.indexOf(u8, head, w[0]) != null) return w[1];
    const row = t orelse return .refused;
    return if (row.runs == .plugin or row.runs == .net) .provider else .refused;
}

/// What the model does next about an error of class `c`; "" when the text says it already.
pub fn next(c: Class) []const u8 {
    const said = switch (c) {
        .ok, .bad_args => "Correct the arguments and call it again.",
        .denied => "Do not repeat it: go on without it, or tell the person what you need and why.",
        .not_found => "Use a name that exists; a list or find tool shows them.",
        .stale => "Read it again, then repeat the call on what it says now.",
        .busy => "Wait for one to end (task.list, task.status), then repeat this call.",
        .refused => "The same call is refused again: change what it names, or tell the person " ++
            "what is missing.",
        .environment => "Nothing in the call fixes this: tell the person what is missing, and " ++
            "go on with what does not need it.",
        .timeout => "Make it smaller before you run it again; task.list shows what still runs.",
        .provider => "Read its message. Try once more with simpler arguments, else go on " ++
            "without it.",
        .internal => "This is a fault of the app, not of your arguments: do not repeat it, and " ++
            "tell the person.",
    };
    assert(said.len > 0);
    return said;
}

/// The error `text` of tool `name` as the model reads it, in `a`: the text, the names nearest
/// to one that is not there, then `[class]` and what to do. A cut error (a truncated object,
/// whose shape the model relies on) and one with no room stay as they are.
pub fn say(
    h: *Harness,
    a: Allocator,
    name: []const u8,
    class: Class,
    text: []const u8,
) Allocator.Error![]const u8 {
    assert(text.len <= ports_mod.CONTENT_MAX);
    if (class == .ok or std.mem.startsWith(u8, text, "{\"truncated\":")) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, text);
    if (class == .not_found and std.mem.indexOf(u8, text, "nearest:") == null) {
        try near(h, a, &out, name, text);
    }
    if (class == .busy) if (holder(text)) |task| {
        try out.print(a, "\n[busy] Wait for {s} (task.status), then repeat this call.", .{task});
        return if (out.items.len <= ports_mod.CONTENT_MAX) out.items else text;
    };
    try out.print(a, "\n[{t}] {s}", .{ class, next(class) });
    return if (out.items.len <= ports_mod.CONTENT_MAX) out.items else text;
}

/// The task (`t2`) that a busy text says holds what the call needs; null when it names none.
fn holder(text: []const u8) ?[]const u8 {
    const end = std.mem.indexOf(u8, text, " holds it: wait") orelse return null;
    const from = if (std.mem.lastIndexOfScalar(u8, text[0..end], ' ')) |i| i + 1 else 0;
    const task = text[from..end];
    if (task.len < 2 or task[0] != 't') return null;
    for (task[1..]) |c| if (!std.ascii.isDigit(c)) return null;
    return task;
}

/// Appends the names nearest to the one `text` says is missing: tools for an unknown tool, the
/// project's cells for an unknown cell. The text lists any others itself.
fn near(
    h: *Harness,
    a: Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    text: []const u8,
) Allocator.Error!void {
    var names: std.ArrayList([]const u8) = .empty;
    if (call_mod.rowOf(h, name) == null) {
        for (&toolcenter.table.CORE) |*t| try names.append(a, t.name);
        if (h.ports.dyn) |d| try names.appendSlice(a, d.rows.items(.name));
        try nearest.append(a, out, name, names.items);
        var buf: [nearest.SHOWN]usize = undefined;
        const found = nearest.find(name, names.items, &buf);
        const t = call_mod.rowOf(h, if (found.len > 0) names.items[found[0]] else "") orelse return;
        return if (t.tier == .deferred) through(a, out, &t);
    }
    const want = text[0 .. std.mem.indexOfScalar(u8, text, ':') orelse return];
    const cell = std.mem.endsWith(u8, want, ".shcomp") or std.mem.endsWith(u8, want, ".shbench");
    if (!cell or h.ports.ctx == null) return;
    const files = switch (try reads_project.cellFiles(h, a)) {
        .ok => |f| f,
        .err => return, // no project to name cells of
    };
    assert(h.ports.root.len > 0);
    try nearest.append(a, out, want, files[0..@min(files.len, NAMES_MAX)]);
}

/// Appends how the model reaches deferred row `t`: `tools.call`, with every argument it takes.
fn through(a: Allocator, out: *std.ArrayList(u8), t: *const Tool) Allocator.Error!void {
    assert(t.name.len > 0);
    const call = ". {s} is reached through tools.call {{\"name\":\"{s}\",\"args\":{{";
    try out.print(a, call, .{ t.name, t.name });
    for (t.fields, 0..) |f, i| {
        const gap = if (i > 0) "," else "";
        const word = if (f.required) "required" else "null";
        try out.print(a, "{s}\"{s}\":<{s}>", .{ gap, f.name, word });
    }
    try out.appendSlice(a, "}}");
}

test "the class of an error, as the tools word it" {
    const t = std.testing;
    for ([_]struct { []const u8, Class }{
        .{ "denied: edit.accept_staged needs you", .denied },
        .{ "doc.read: no argument `file`; it takes path (str). Example: {}", .bad_args },
        .{ "no tool named nope.x; commands.search finds one", .not_found },
        .{ "a.shcomp: no such file", .not_found },
        .{ "sim.run: no simulator is set up in this run", .environment },
        .{ "python.run: timed out after 10 s", .timeout },
        .{ "a.shcomp: Unexpected", .internal },
        .{ "sim.mc: t2 holds it: wait for it (task.status)", .busy },
        .{ "netlist.stage: port A is still connected in tb (X1)", .refused },
        .{ "{\"error\":\"denied\"}", .refused }, // a word inside a body is no verdict
    }) |row| try t.expectEqual(row[1], classify(null, row[0]));
    const web = toolcenter.table.lookup("web.fetch").?;
    try t.expectEqual(Class.provider, classify(&web, "web.fetch: the server said 500"));
    for (std.enums.values(Class)) |c| try t.expect(next(c).len > 0);
}
