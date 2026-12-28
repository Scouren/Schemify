//! `check`, `doc.tree`, `netlist.emit`, `netlist.script` and `netlist.dialects`: a project cell
//! opened as the CLI's `schemify check`, `tree` and `netlist` open it (`design.zig`), then the same
//! spines: elaborate and report, walk the hierarchy, emit the deck or the builder script. A design
//! with errors still answers: the model reads the errors beside the text.
//!
//! The deck is the Zig netlister's (`nl.emit`, as `schemify netlist` writes it), not the
//! SPRack deck step's: it needs no process. Kit text stays references; `learnIncludes` has
//! the kit files the deck names fingerprinted so the scrub drops any pasted line.
// tidy: allow-file(missing-reserve) cold, arena-backed, one call's rows

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const elab = @import("../../../entity/elab/elab.zig");
const nl = @import("../../netlist/netlist.zig");
const spines = @import("../../spines/spines.zig");
const rows = @import("../../../entity/tree/tree.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const platform = @import("../../platform/platform.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const design = @import("design.zig");
const gate_state = @import("gate_state.zig");
const sim = @import("reads_sim.zig");
const view = @import("view.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);

/// `check`: elaboration errors and warnings, then the frozen golden benches that changed.
pub fn check(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const rel = args.str("cell");
    assert(rel.len > 0); // a required field
    var o = switch (try design.openView(h, a, "check", rel, view.of(args))) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    };
    defer o.deinit();
    const req: elab.Request = .{ .env = try design.envOf(h, a), .checking = true };
    var e = switch (try design.elaborate(h, a, rel, &o, req)) {
        .ok => |e| e,
        .err => |why| return .{ .err = why },
    };
    defer e.deinit(h.gpa);
    const f = try design.findings(a, &o.project, &e);
    const frozen = try freezeAll(h, a);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"cell\":");
    try json.writeStr(rel, a, &out);
    try view.fields(a, &out, &o, &e);
    try reply.flag(a, &out, "ok", f.errors.len == 0 and frozen.len == 0);
    try out.appendSlice(a, ",\"errors\":");
    try reply.writeStrs(a, &out, f.errors);
    try out.appendSlice(a, ",\"warnings\":");
    try reply.writeStrs(a, &out, try warnings(a, &e, f.warnings));
    try out.appendSlice(a, ",\"freeze_mismatches\":[");
    for (frozen, 0..) |m, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"block\":");
        try json.writeStr(m[0], a, &out);
        try reply.field(a, &out, "path", m[1]);
        try reply.field(a, &out, "why", FROZEN);
        try out.append(a, '}');
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

/// `all`, the warnings of `e`, without the single-connection one of a bench's net that the bench's
/// own code connects to: elaboration does not read that code, so to it the net has the one pin.
fn warnings(
    a: Allocator,
    e: *const elab.Elab,
    all: []const []const u8,
) Allocator.Error![]const []const u8 {
    if (e.bench.code_lines.items.len == 0) return all;
    const nodes = try codeNodes(a, e);
    assert(e.cells.items.len > 0); // code is the bench's: the top, cell 0
    const top = e.cells.items[0].cell;
    var kept: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    for (e.violations.rows.items) |v| {
        if (v.code.severity() == .err) continue;
        defer i += 1;
        const named = if (v.code == .W016 and v.cell == top) e.names.get(v.param) else "";
        for (nodes) |n| {
            if (std.ascii.eqlIgnoreCase(n, named)) break;
        } else try kept.append(a, all[i]);
    }
    assert(i == all.len);
    return kept.items;
}

/// Code lines one bench is read for, and words of one element line.
const CODE_LINES_MAX = 4096;
const WORDS_MAX = 64;

/// The nets the bench's code connects to: the node words of its element lines. Not those of a
/// card, a comment, a `.control` block (a language of its own) or a subcircuit (its nets are not
/// the bench's). A word that cannot be told for a node is left out: the warning then stays.
fn codeNodes(a: Allocator, e: *const elab.Elab) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var inside = false;
    const lines = e.bench.code_lines.items;
    for (lines[0..@min(lines.len, CODE_LINES_MAX)]) |l| {
        const raw = std.mem.trim(u8, e.names.get(l), " \t\r");
        if (raw.len == 0 or raw[0] == '*') continue;
        if (raw[0] != '+') {
            try nodesOf(a, words.items, &out);
            words.clearRetainingCapacity();
            if (card(raw, ".subckt") or card(raw, ".control")) inside = true;
            if (card(raw, ".ends") or card(raw, ".endc")) inside = false;
        }
        if (inside) continue;
        var it = std.mem.tokenizeAny(u8, if (raw[0] == '+') raw[1..] else raw, " \t,()");
        while (it.next()) |w| {
            if (w[0] == ';' or w[0] == '$' or words.items.len == WORDS_MAX) break; // a comment
            try words.append(a, w);
        }
    }
    try nodesOf(a, words.items, &out);
    assert(words.items.len <= WORDS_MAX);
    return out.items;
}

fn card(line: []const u8, word: []const u8) bool {
    return line.len >= word.len and std.ascii.eqlIgnoreCase(line[0..word.len], word);
}

/// Appends the node words of one element (`words[0]` is its name) to `out`.
fn nodesOf(a: Allocator, words: []const []const u8, out: *std.ArrayList([]const u8)) !void {
    if (words.len == 0) return;
    const max: usize = switch (std.ascii.toLower(words[0][0])) {
        'r', 'c', 'l', 'v', 'i', 'd', 'b', 'f', 'h' => 2,
        'q', 'j', 'z' => 3,
        'm', 'e', 'g', 's', 't', 'w' => 4,
        'x' => WORDS_MAX,
        else => return, // a card, or what is no element
    };
    const rest = words[1..];
    const n = for (rest, 0..) |w, i| {
        const no_node = std.mem.indexOfAny(u8, w, "={}'\"") != null;
        if (no_node or std.ascii.eqlIgnoreCase(w, "params:")) break i;
    } else rest.len;
    // An instance's last word is its subcircuit's name.
    const is_x = std.ascii.toLower(words[0][0]) == 'x';
    const count = @min(max, n -| @intFromBool(is_x));
    assert(count <= rest.len);
    try out.appendSlice(a, rest[0..count]);
}

const FROZEN = "a frozen golden bench changed: revert it, or the person logs the change";

/// Every frozen bench of the gate state whose bytes changed without a logged change, as (block,
/// path).
fn freezeAll(h: *Harness, a: Allocator) Allocator.Error![]const [2][]const u8 {
    const s = switch (try gate_state.state(h, a)) {
        .ok => |x| x,
        .err => return &.{},
    };
    var out: std.ArrayList([2][]const u8) = .empty;
    for (s.benches, 0..) |b, i| {
        const seen = for (s.benches[0..i]) |p| {
            if (std.mem.eql(u8, p[0], b[0])) break true;
        } else false;
        if (seen) continue;
        const bad = try s.freezeMismatches(a, b[0], @as(*const Harness, h), gate_state.hashOf);
        for (bad) |path| try out.append(a, .{ b[0], path });
    }
    return out.items;
}

/// `doc.tree`: the hierarchy below a cell or bench and the burn-down count.
pub fn docTree(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const rel = args.str("cell");
    assert(rel.len > 0); // a required field
    var o = switch (try design.open(h, a, "doc.tree", rel)) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    };
    defer o.deinit();
    const bench = switch (o.project.doc(o.top).?.kind) {
        .shbench => true,
        .shcomp => false,
        else => return .{ .err = try std.fmt.allocPrint(
            a,
            "{s}: doc.tree takes a .shcomp or a .shbench",
            .{rel},
        ) },
    };
    const env = try design.envOf(h, a);
    var e = switch (try design.elaborate(h, a, rel, &o, spines.walk.request(null, env))) {
        .ok => |e| e,
        .err => |why| return .{ .err = why },
    };
    defer e.deinit(h.gpa);
    var walk = spines.Walk.init(h.gpa, env);
    defer walk.deinit();
    var nodes: rows.Nodes = .empty;
    const why = if (bench)
        try walk.bench(a, &o, &e, &nodes)
    else
        try walk.cell(a, &o, o.top, &e, &nodes);
    if (why) |m| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, m }) };
    var t: json.Tree = .empty;
    const full = try rows.toJson(&t, a, null, nodes.slice());
    const shown = if (args.detailed()) full else try t.obj(a, &.{
        .{ .key = "roots", .value = t.get(full, "roots").? },
        .{ .key = "count_va", .value = t.get(full, "count_va").? },
    });
    const top = try t.obj(a, &.{
        .{ .key = "cell", .value = try t.str(a, rel) },
        .{ .key = "burn_down", .value = try t.num(a, @floatFromInt(rows.countVa(nodes.slice()))) },
        .{ .key = "tree", .value = shown },
    });
    var out: Out = .empty;
    try json.write(&t, top, a, &out);
    return .{ .done = out.items };
}

/// The deck dialect: `word`, else the simulator choice the CLI's `netlist` makes.
fn dialectOf(
    h: *Harness,
    a: Allocator,
    o: *const spines.open.Opened,
    word: ?[]const u8,
) Allocator.Error!platform.Res(elab.Dialect) {
    if (word) |w| {
        const d = elab.Dialect.parse(w) catch return .{ .err = try std.fmt.allocPrint(
            a,
            "netlist.emit: no dialect {s} (ngspice espice xyce ltspice hspice cdl spectre verilog)",
            .{w},
        ) };
        return .{ .ok = d };
    }
    return switch (try spines.sim.simDialect(a, null, &o.project, sim.simUser(h))) {
        .ok => |d| .{ .ok = d },
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "netlist.emit: {s}", .{e}) },
    };
}

/// `netlist.emit`: the deck of a bench or cell, with the elaboration's errors and warnings.
pub fn emit(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const rel = args.str("cell");
    assert(rel.len > 0); // a required field
    var o = switch (try design.open(h, a, "netlist.emit", rel)) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    };
    defer o.deinit();
    const dialect = switch (try dialectOf(h, a, &o, args.optStr("dialect"))) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    const req: elab.Request = .{ .env = try design.envOf(h, a), .dialect = dialect };
    var e = switch (try design.elaborate(h, a, rel, &o, req)) {
        .ok => |e| e,
        .err => |why| return .{ .err = why },
    };
    defer e.deinit(h.gpa);
    const f = try design.findings(a, &o.project, &e);
    var scratch: std.heap.ArenaAllocator = .init(h.gpa);
    defer scratch.deinit();
    var map: nl.NameMap = .{};
    var text: Out = .empty;
    try nl.emit(a, &scratch, &e, dialect, &text, &map);
    try learn(h, a, text.items);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"cell\":");
    try json.writeStr(rel, a, &out);
    try reply.field(a, &out, "dialect", dialect.asStr());
    try out.appendSlice(a, ",\"errors\":");
    try reply.writeStrs(a, &out, f.errors);
    try out.appendSlice(a, ",\"warnings\":");
    try reply.writeStrs(a, &out, try warnings(a, &e, f.warnings));
    try out.print(a, ",\"lines\":{d},\"netlist\":", .{std.mem.count(u8, text.items, "\n")});
    // Concise: the deck's head, to the end of a line. A long deck would come back as a cut
    // reply of escaped JSON, which costs the same and reads worse.
    const whole = args.detailed() or text.items.len <= CONCISE_MAX;
    const head = if (whole) text.items else text.items[0..if (std.mem.lastIndexOfScalar(
        u8,
        text.items[0..CONCISE_MAX],
        '\n',
    )) |nl_at| nl_at + 1 else CONCISE_MAX];
    try json.writeStr(head, a, &out);
    if (!whole) try out.print(a, ",\"more\":\"{d} more lines: response_format detailed\"", .{
        std.mem.count(u8, text.items[head.len..], "\n"),
    });
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// Deck bytes a concise `netlist.emit` shows.
const CONCISE_MAX: usize = 8 << 10;

/// The kit files `text` includes, fingerprinted for the final scrub.
fn learn(h: *Harness, a: Allocator, text: []const u8) Allocator.Error!void {
    const k = if (h.kits) |*k| k else return;
    try k.learnIncludes(h.ports.ctx.?.io, a, text, h.ports.root);
}

/// `netlist.script`: the sprack builder script of a cell and its gap lines.
pub fn script(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const rel = args.str("cell");
    assert(rel.len > 0); // a required field
    var o = switch (try design.open(h, a, "netlist.script", rel)) {
        .ok => |o| o,
        .err => |e| return .{ .err = e },
    };
    defer o.deinit();
    const req: elab.Request = .{ .env = try design.envOf(h, a), .dialect = .ngspice };
    var e = switch (try design.elaborate(h, a, rel, &o, req)) {
        .ok => |e| e,
        .err => |why| return .{ .err = why },
    };
    defer e.deinit(h.gpa);
    var scratch: std.heap.ArenaAllocator = .init(h.gpa);
    defer scratch.deinit();
    var map: nl.NameMap = .{};
    var s: nl.Script = .{};
    try nl.emitScript(a, &scratch, &e, .{ .source = .ngspice }, &s, &map);
    var text: Out = .empty;
    const stem = std.fs.path.stem(rel);
    const base = if (stem.len == 0) "netlist" else stem;
    const file = try std.fmt.allocPrint(a, "{s}.ngspice.cir", .{base});
    try s.finish(a, file, "ngspice", &text);
    try learn(h, a, text.items);
    var gaps: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, s.gaps.items, '\n');
    while (it.next()) |g| try gaps.append(a, g);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"cell\":");
    try json.writeStr(rel, a, &out);
    try out.appendSlice(a, ",\"script\":");
    try json.writeStr(text.items, a, &out);
    try out.appendSlice(a, ",\"gaps\":");
    try reply.writeStrs(a, &out, gaps.items);
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// `netlist.dialects`: each dialect with its file extension, whether it is a simulator, and
/// what a run netlisted for it starts or why that is refused.
pub fn dialects(h: *Harness, a: Allocator) Allocator.Error!Reply {
    assert(spines.DIALECTS.len > 0);
    var p = switch (try design.loadProject(h, a, "netlist.dialects")) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer design.dropProject(h, &p);
    const user = sim.simUser(h);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"dialects\":[");
    for (spines.DIALECTS, 0..) |x, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"word\":");
        try json.writeStr(x.word, a, &out);
        try reply.field(a, &out, "ext", x.ext);
        try reply.flag(a, &out, "simulator", spines.sim.isSimulator(x.dialect));
        switch (try spines.sim.runDialect(a, x.dialect, &p.project, user)) {
            .ok => |d| try reply.field(a, &out, "runs_on", d.asStr()),
            .err => |why| try reply.field(a, &out, "refused", why),
        }
        try out.append(a, '}');
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}
