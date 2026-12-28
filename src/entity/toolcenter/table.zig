//! The core table: `tools.lua`, as records (`build.zig`), read at compile time
//! into `CORE` (tools, sorted by name) and
//! `VERBS` (CLI verb listing rows, file order), plus the commands as computed rows (`commandRow`),
//! never copied into the file.
//!
//! Invariants, all compile errors when broken: the file reads with no reject; tool names are
//! unique; a tool takes a command's name only when it runs that command; every core row names its
//! group and what the chat says and draws of it (`ui verb`, `ui show`); every `runs … <command>`
//! target and every verb's `same` exists; no tool has effect `consent` or `commit`; docs ≤
//! `DOC_MAX`; field names unique per tool; essential rows ≤ `CATALOGUE_MAX`; rows ≤ `TOOLS_MAX`.
//! Nothing fails at run time.

const std = @import("std");
const assert = std.debug.assert;
const commands = @import("../commands/cmd.zig");
const row = @import("row.zig");
const records = @import("records.zig");

const Tool = row.Tool;
const Verb = row.Verb;
const Field = row.Field;

const SRC = @embedFile("tools.records");

const Counts = struct { tools: usize, verbs: usize };
const COUNTS: Counts = count();
const PARSED = parse();

/// Every core tool, sorted by name (binary search; the listings group them).
pub const CORE: [COUNTS.tools]Tool = PARSED.tools;
/// `CORE` indices in `tools.lua` order (by group): the catalogue's and listings' order.
pub const FILE_ORDER: [COUNTS.tools]u8 = PARSED.order;
/// Every CLI verb listing row, in file order.
pub const VERBS: [COUNTS.verbs]Verb = PARSED.verbs;

/// The one field of a command row: `{"arg"?: string}`.
const ARG_FIELDS = [_]Field{.{
    .name = "arg",
    .ty = .str,
    .required = false,
    .doc = "The command's argument.",
}};

comptime {
    assert(CORE.len <= row.TOOLS_MAX);
    assert(row.TOOLS_MAX <= std.math.maxInt(u8) + 1);
    assert(essentialCount() <= row.CATALOGUE_MAX);
}

/// The core tool named exactly `name`, by binary search.
pub fn find(name: []const u8) ?*const Tool {
    assert(CORE.len > 0);
    var lo: usize = 0;
    var hi: usize = CORE.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, CORE[mid].name, name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return &CORE[mid],
        }
    }
    assert(lo <= CORE.len);
    return null;
}

/// The row a core tool or a command named `name` has; null when neither does.
pub fn lookup(name: []const u8) ?Tool {
    if (find(name)) |t| return t.*;
    const c = commands.lookup(name) orelse return null;
    return commandRow(c);
}

/// Rows in the whole core table: the tools, then the commands.
pub fn len() usize {
    return CORE.len + commands.ROWS.len;
}

/// Row `i` of the whole core table (`i < len()`).
pub fn at(i: usize) Tool {
    assert(i < len());
    if (i < CORE.len) return CORE[i];
    return commandRow(@fromBackingInt(@as(u16, @intCast(i - CORE.len))));
}

/// A command's computed row: its name, doc and effect, `runs command`, deferred.
pub fn commandRow(c: commands.Cmd) Tool {
    const t: Tool = .{
        .name = c.name(),
        .doc = c.doc(),
        .example = "{}",
        .fields = &ARG_FIELDS,
        .source = .command,
        .target = @backingInt(c),
        .group = .command,
        .effect = row.Effect.of(c.effect()),
        .runs = .command,
    };
    assert(t.target < commands.ROWS.len);
    return t;
}

/// The verb named `name`.
pub fn verb(name: []const u8) ?*const Verb {
    for (&VERBS) |*v| {
        if (std.mem.eql(u8, v.name, name)) return v;
    }
    return null;
}

/// Essential core rows (the frozen catalogue's).
pub fn essentialCount() usize {
    var n: usize = 0;
    for (CORE) |t| n += @intFromBool(t.tier == .essential);
    assert(n <= CORE.len);
    return n;
}

fn count() Counts {
    @setEvalBranchQuota(10_000_000);
    var c: Counts = .{ .tools = 0, .verbs = 0 };
    var r = records.Reader.init(SRC) catch @compileError("tools.records: no header");
    var f: [row.FIELDS_MAX]Field = undefined;
    while (r.next(&f) catch fail(r)) |item| switch (item) {
        .tool => c.tools += 1,
        .verb => c.verbs += 1,
    };
    assert(c.tools > 0);
    return c;
}

const Parsed = struct {
    tools: [COUNTS.tools]Tool,
    verbs: [COUNTS.verbs]Verb,
    order: [COUNTS.tools]u8,
};

fn parse() Parsed {
    @setEvalBranchQuota(50_000_000);
    assert(COUNTS.tools > 0);
    var tools: [COUNTS.tools]Tool = undefined;
    var verbs: [COUNTS.verbs]Verb = undefined;
    var r = records.Reader.init(SRC) catch @compileError("tools.records: no header");
    var f: [row.FIELDS_MAX]Field = undefined;
    var nt: usize = 0;
    var nv: usize = 0;
    while (r.next(&f) catch fail(r)) |item| switch (item) {
        .tool => |d| {
            tools[nt] = toolOf(d);
            nt += 1;
        },
        .verb => |v| {
            verbs[nv] = verbOf(v);
            nv += 1;
        },
    };
    const declared = tools;
    std.sort.insertion(Tool, &tools, {}, lessThan);
    var order: [COUNTS.tools]u8 = undefined;
    for (declared, &order) |d, *o| {
        for (tools, 0..) |t, i| {
            if (std.mem.eql(u8, t.name, d.name)) o.* = i;
        }
    }
    for (tools[1..], 0..) |t, i| {
        if (std.mem.eql(u8, tools[i].name, t.name)) @compileError("tools.records: two " ++ t.name);
    }
    for (verbs) |v| {
        if (v.same.len > 0 and !hasTool(&tools, v.same)) @compileError("verb same: " ++ v.same);
    }
    assert(nt == tools.len);
    assert(nv == verbs.len);
    return .{ .tools = tools, .verbs = verbs, .order = order };
}

fn toolOf(comptime d: records.Decl) Tool {
    const at_line = std.fmt.comptimePrint("tools.records: tool {s}: ", .{d.name});
    assert(d.name.len > 0);
    assert(d.fields.len <= row.FIELDS_MAX);
    if (commands.lookup(d.name) != null and !std.mem.eql(u8, d.name, d.target)) {
        @compileError(at_line ++ "a command has this name and the tool does not run it");
    }
    const group = d.group orelse @compileError(at_line ++ "a core tool names its group");
    const verbs = d.verbs orelse @compileError(at_line ++ "a core tool has a `ui verb` line");
    if (d.ui.show == .none) @compileError(at_line ++ "a core tool has a `ui show` line");
    const effect = d.effect.?;
    if (effect == .consent or effect == .commit) @compileError(at_line ++ "effect never a tool's");
    var target: u16 = row.NO_TARGET;
    if (d.target.len > 0) {
        const c = commands.lookup(d.target) orelse
            @compileError(at_line ++ "no command " ++ d.target);
        target = @backingInt(c);
    }
    const doc = comptime unfolded(d.doc, " ");
    if (doc.len > row.DOC_MAX) @compileError(at_line ++ "doc over 2048 bytes");
    for (d.fields, 0..) |a, i| for (d.fields[0..i]) |b| {
        if (std.mem.eql(u8, a.name, b.name)) @compileError(at_line ++ "two fields " ++ a.name);
    };
    const fields: [d.fields.len]Field = d.fields[0..d.fields.len].*;
    return .{
        .name = d.name,
        .doc = doc,
        .example = comptime unfolded(d.example, ""),
        .fields = &fields,
        .source = .core,
        .target = target,
        .group = group,
        .effect = effect,
        .runs = d.runs.?,
        .admit = d.admit,
        .tier = d.tier,
        .long = d.long,
        .verbs = verbs,
        .ui = d.ui,
    };
}

fn verbOf(comptime v: records.VerbDecl) Verb {
    const group = v.group orelse
        @compileError("tools.records: verb " ++ v.name ++ " needs a group");
    return .{ .name = v.name, .doc = v.doc, .argv = v.argv, .same = v.same, .group = group };
}

fn unfolded(comptime t: records.Text, comptime sep: []const u8) []const u8 {
    var buf: [records.unfoldLen(t, sep)]u8 = undefined;
    _ = records.unfold(t, sep, &buf);
    const out = buf;
    return &out;
}

fn hasTool(tools: []const Tool, name: []const u8) bool {
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, name)) return true;
    }
    return false;
}

fn lessThan(_: void, a: Tool, b: Tool) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn fail(r: records.Reader) noreturn {
    const at_line = std.fmt.comptimePrint("tools.records:{d}: ", .{r.reject.line});
    @compileError(at_line ++ r.reject.why);
}

test "lookup finds tools and commands; core names are reserved" {
    const sim = find("sim.run").?;
    try std.testing.expectEqual(row.Effect.spawn, sim.effect);
    try std.testing.expectEqualStrings("sim.simulate", sim.cmd().?.name());
    try std.testing.expect(sim.long);
    const undo = lookup("edit.undo").?;
    try std.testing.expectEqual(row.Source.command, undo.source);
    try std.testing.expectEqual(row.Effect.commit, undo.effect);
    try std.testing.expect(lookup("no.such") == null);
    for (CORE) |t| {
        const c = commands.lookup(t.name) orelse continue;
        try std.testing.expectEqual(c, t.cmd().?);
    }
    const last = commands.ROWS[commands.ROWS.len - 1].name;
    try std.testing.expectEqualStrings(last, at(len() - 1).name);
}
