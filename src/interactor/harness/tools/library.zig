//! `topology.search` and `topology.stage` (harness plan T14, T15): the circuits and the benches
//! the app ships as data (`data/library/library.records`, its grammar in the file's head). A cell
//! is unsized: each device group is a current, a length and a gm/Id or a current density, and its
//! width is an expression of them, so a kit or a spec solves them again. A bench is a cell under
//! test on its roles. Both are staged through the doors the model has (`netlist.stage`'s redraw
//! and `edit.stage`'s port): nothing is written before the person accepts, an existing file is
//! never changed, and no kit's text is here.
//!
//! A bench is one edit of one new document: its records, the cell under test and a label on each
//! of its pins. A cell is two: its variables, then its connectivity, which needs them and is
//! drawn. ponytail: when the second fails the first stays staged and the reply says so; one edit
//! needs a redraw that takes the variables with the lines.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const draw = @import("../../netlist/draw/draw.zig");
const expr = @import("../../../entity/expr/expr.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const cell_mod = @import("cell.zig");
const nl = @import("netlist.zig");
const reads = @import("reads.zig");
const reply = @import("reply.zig");
const bench = @import("library_bench.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);
const Pair = draw.lines.Pair;

const TEXT = @embedFile("../data/library/library.records");
/// Entries a search answers in full.
const FOUND_MAX = 4;

/// One entry: what it is, its name and its attribute lines.
pub const Entry = struct {
    kind: Kind,
    name: []const u8,
    body: []const u8,

    /// What the entry is.
    pub const Kind = enum { cell, bench };

    /// The value of its first `key` line, or "".
    pub fn first(e: *const Entry, key: []const u8) []const u8 {
        var it = e.all(key);
        return it.next() orelse "";
    }

    /// The values of its `key` lines, in order.
    pub fn all(e: *const Entry, key: []const u8) Values {
        assert(key.len > 0);
        return .{ .key = key, .it = std.mem.splitScalar(u8, e.body, '\n') };
    }
};

/// The values of one attribute.
pub const Values = struct {
    key: []const u8,
    it: std.mem.SplitIterator(u8, .scalar),

    /// The next value.
    pub fn next(v: *Values) ?[]const u8 {
        while (v.it.next()) |raw| {
            const l = std.mem.trim(u8, raw, " ");
            if (l.len <= v.key.len or l[v.key.len] != ' ') continue;
            if (std.mem.startsWith(u8, l, v.key)) return std.mem.trim(u8, l[v.key.len..], " ");
        }
        return null;
    }
};

/// The entries in file order.
pub const Entries = struct {
    rest: []const u8 = TEXT,

    /// The next entry.
    pub fn next(it: *Entries) ?Entry {
        while (it.rest.len > 0) {
            const end = std.mem.indexOfScalar(u8, it.rest, '\n') orelse it.rest.len;
            const head = it.rest[0..end];
            const body = it.rest[@min(end + 1, it.rest.len)..];
            it.rest = body;
            const sp = std.mem.indexOfScalar(u8, head, ' ') orelse continue;
            const kind = std.meta.stringToEnum(Entry.Kind, head[0..sp]) orelse continue;
            const stop = std.mem.indexOf(u8, body, "\n\n") orelse body.len;
            return .{ .kind = kind, .name = head[sp + 1 ..], .body = body[0..stop] };
        }
        return null;
    }
};

fn find(name: []const u8) ?Entry {
    var it: Entries = .{};
    while (it.next()) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

/// `topology.search {query?, kind?}`: the entries whose words match best, in full; with no query
/// every name and title.
pub fn search(a: Allocator, args: Args) Allocator.Error!Reply {
    assert(args.tree.tagOf(args.node) == .obj);
    const query = args.optStr("query") orelse "";
    const kind = args.optStr("kind") orelse "";
    var best: [FOUND_MAX]struct { n: u32, e: Entry } = undefined;
    var found: usize = 0;
    var names: reply.Arr = .{ .a = a };
    var it: Entries = .{};
    while (it.next()) |e| {
        if (kind.len > 0 and !std.mem.eql(u8, kind, @tagName(e.kind))) continue;
        var o = try reply.Obj.begin(a);
        try o.str("name", e.name);
        try o.str("kind", @tagName(e.kind));
        try o.str("title", e.first("title"));
        try names.push(try o.end());
        const n = score(&e, query);
        if (n == 0) continue;
        var at = found;
        while (at > 0 and best[at - 1].n < n) at -= 1; // stable: an equal one stays before it
        if (at >= FOUND_MAX) continue;
        found = @min(found + 1, FOUND_MAX);
        var k = found - 1;
        while (k > at) : (k -= 1) best[k] = best[k - 1];
        best[at] = .{ .n = n, .e = e };
    }
    var out = try reply.Obj.begin(a);
    var full: reply.Arr = .{ .a = a };
    for (best[0..found]) |b| try full.push(try described(a, &b.e));
    if (found > 0) {
        try out.raw("found", try full.end());
        try out.str("next", "topology.stage stages one");
        return .{ .done = try out.end() };
    }
    if (query.len > 0) try out.str("note", "no entry has these words: this is all there is");
    try out.raw("entries", try names.end());
    return .{ .done = try out.end() };
}

/// How many words of `query` entry `e` has; a word of its name or tags counts twice.
fn score(e: *const Entry, query: []const u8) u32 {
    var n: u32 = 0;
    var words = std.mem.tokenizeAny(u8, query, " ,._-/\t");
    while (words.next()) |w| {
        if (std.ascii.findIgnoreCase(e.name, w) != null) n += 2;
        if (std.ascii.findIgnoreCase(e.first("tags"), w) != null) n += 2;
        if (std.ascii.findIgnoreCase(e.first("title"), w) != null) n += 1;
    }
    return n;
}

fn described(a: Allocator, e: *const Entry) Allocator.Error![]const u8 {
    assert(e.name.len > 0);
    var o = try reply.Obj.begin(a);
    try o.str("name", e.name);
    try o.str("kind", @tagName(e.kind));
    try o.str("title", e.first("title"));
    const lists = [_][2][]const u8{
        .{ "ports", "ports" },  .{ "roles", "roles" },
        .{ "role", "devices" }, .{ "output", "outputs" },
        .{ "limit", "limits" }, .{ "trap", "traps" },
        .{ "ref", "refs" },
    };
    for (lists) |l| {
        var it = e.all(l[0]);
        var r: reply.Arr = .{ .a = a };
        while (it.next()) |v| {
            // An output's name and unit: its expression is in the bench.
            const words = if (std.mem.eql(u8, l[0], "output")) firstWords(v, 2) else v;
            try r.pushStr(words);
        }
        if (r.n > 0) try o.raw(l[1], try r.end());
    }
    return o.end();
}

fn firstWords(v: []const u8, n: usize) []const u8 {
    var at: usize = 0;
    for (0..n) |_| at = std.mem.indexOfScalarPos(u8, v, at + 1, ' ') orelse return v;
    return v[0..at];
}

/// A refusal of `topology.stage`.
pub fn fail(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Reply {
    return reply.fail(a, "topology.stage: " ++ f, args);
}

/// `topology.stage {name, cell, ...}`: a cell entry as new cell `cell`, or a bench entry as the
/// bench `<cell>_<name>.shbench` beside existing cell `cell`.
pub fn stage(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(std.mem.indexOf(u8, TEXT, "\ncell ") != null);
    if (h.ports.ctx == null or h.ports.stage == null) {
        return fail(a, "needs the editor's stage port, not wired in this run", .{});
    }
    const e = find(args.str("name")) orelse
        return fail(a, "no entry `{s}`: topology.search lists them", .{args.str("name")});
    const cell = args.str("cell");
    if (!std.mem.endsWith(u8, cell, ".shcomp")) {
        return fail(a, "{s}: cell is a .shcomp path", .{cell});
    }
    switch (try reads.resolve(h, a, cell)) {
        .ok => {},
        .err => |why| return .{ .err = why },
    }
    // Words of records and lines: a line break would begin another one.
    for ([_][]const u8{ "set", "pins", "specs" }) |k| for (try nl.strs(a, args, k)) |s| {
        if (std.mem.indexOfAny(u8, s, "\n\r\x00") == null) continue;
        return fail(a, "{s}: one line each", .{k});
    };
    for (try nl.strs(a, args, "pins")) |s| if (std.mem.indexOfAny(u8, s, " \t/\"") != null) {
        return fail(a, "pins `{s}`: write role=port or port=net", .{s});
    };
    var vars: std.ArrayList(Pair) = .empty;
    var it = e.all("var");
    while (it.next()) |v| try vars.append(a, split(v));
    return switch (e.kind) {
        .cell => stageCell(h, a, args, &e, cell, &vars),
        .bench => bench.stage(h, a, args, &e, cell, &vars),
    };
}

/// The first word of `v`, and the rest.
pub fn split(v: []const u8) Pair {
    const sp = std.mem.indexOfScalar(u8, v, ' ') orelse return .{ v, "" };
    return .{ v[0..sp], std.mem.trim(u8, v[sp..], " ") };
}

/// Sets `vars` as the call's `set` says (`name=value`); why not, or null.
pub fn assign(
    a: Allocator,
    vars: *std.ArrayList(Pair),
    set: []const []const u8,
) Allocator.Error!?[]const u8 {
    for (vars.items) |v| assert(v[0].len > 0);
    for (set) |s| {
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse
            return try std.fmt.allocPrint(a, "`{s}`: write name=value", .{s});
        const name = std.mem.trim(u8, s[0..eq], " ");
        const value = std.mem.trim(u8, s[eq + 1 ..], " ");
        const v = for (vars.items) |*v| {
            if (std.mem.eql(u8, v[0], name)) break v;
        } else {
            var known: Out = .empty;
            for (vars.items) |x| {
                if (!std.mem.startsWith(u8, x[0], "W_")) try known.print(a, " {s}", .{x[0]});
            }
            const none = "no variable `{s}`: it has{s}";
            return try std.fmt.allocPrint(a, none, .{ name, known.items });
        };
        if (value.len == 0) return try std.fmt.allocPrint(a, "`{s}`: no value", .{s});
        v[1] = value;
    }
    return null;
}

/// A quoted word of op text.
pub fn quoted(a: Allocator, out: *Out, s: []const u8) Allocator.Error!void {
    try out.append(a, '"');
    for (s) |c| {
        if (c == '"' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
}

/// Op text that adds a record of `kind` for each variable.
pub fn insertVars(
    a: Allocator,
    ops: *Out,
    kind: []const u8,
    vars: []const Pair,
) Allocator.Error!void {
    for (vars) |v| {
        try ops.print(a, "insert {s} {s} ", .{ kind, v[0] });
        try quoted(a, ops, v[1]);
        try ops.append(a, '\n');
    }
}

/// Whether the project has a gm/Id table for both devices: then widths are asked of it.
fn hasTable(h: *const Harness) bool {
    const f = h.ports.funcs orelse return false;
    for ([_][]const u8{ "nmos", "pmos" }) |dev| {
        const args = [_]expr.Value{
            .{ .str = dev }, .{ .num = 12 }, .{ .num = 1e-6 }, .{ .num = 1e-5 },
        };
        const r = f.call("gmid.w", &args) orelse return false;
        if (r != .value) return false;
    }
    return true;
}

const NO_TABLE = "Id/jd: no gm/Id table here; with one (gmid.characterize) write each W_ as " ++
    "gmid.w(device, gmid_, L_, I_)";

/// Why not, in `a`.
pub fn no(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, f, args);
}

/// How a device cell is written: its pin names, its width and length parameters, and what a
/// metre is in their unit.
const Mos = struct { ref: []const u8, pins: [4][]const u8, w: Pair, l: Pair };

/// Device cell `ref` as the new cell at `l` would instantiate it: pins d g s b and parameters w
/// and l, in any case, in metres or (a kit's own symbols) in um.
fn mosOf(
    a: Allocator,
    l: *const cell_mod.Loaded,
    ref: []const u8,
) Allocator.Error!platform.Res(Mos) {
    assert(ref.len > 0);
    const p = &l.opened.project;
    const row = p.resolve(l.opened.top, ref) catch
        return .{ .err = try no(a, "no cell {s} (pdk.devices lists a kit's)", .{ref}) };
    const d = p.interface(row) orelse
        return .{ .err = try no(a, "cell {s} is not loaded", .{ref}) };
    var m: Mos = .{ .ref = ref, .pins = @splat(""), .w = .{ "", "" }, .l = .{ "", "" } };
    var pins: usize = 0;
    for (0..d.tableLen(.pins)) |r| {
        const f = (try d.record(a, .at(.pins, @intCast(r)))).fields;
        if (f.len == 0) continue;
        pins += 1;
        for ("dgsb", &m.pins) |c, *o| if (f[0].len == 1 and std.ascii.toLower(f[0][0]) == c) {
            o.* = f[0];
        };
    }
    for (0..d.tableLen(.params)) |r| {
        const rec = try d.record(a, .at(.params, @intCast(r)));
        if (rec.fields.len == 0 or rec.fields[0].len != 1) continue;
        const um = for (rec.attrs) |x| {
            const unit = std.mem.eql(u8, x.key, "unit") and x.values.len == 1;
            if (unit) break std.mem.eql(u8, x.values[0], "um");
        } else false;
        const of: Pair = .{ rec.fields[0], if (um) "*1e6" else "" };
        switch (std.ascii.toLower(rec.fields[0][0])) {
            'w' => m.w = of,
            'l' => m.l = of,
            else => {},
        }
    }
    for (m.pins) |x| {
        if (x.len == 0) pins = 0;
    }
    const what = "{s} is no four-terminal transistor with pins d g s b and parameters w and l";
    if (pins != 4 or m.w[0].len == 0 or m.l[0].len == 0) return .{ .err = try no(a, what, .{ref}) };
    return .{ .ok = m };
}

fn stageCell(
    h: *Harness,
    a: Allocator,
    args: Args,
    e: *const Entry,
    path: []const u8,
    vars: *std.ArrayList(Pair),
) Allocator.Error!Reply {
    assert(e.kind == .cell);
    const devices = switch (try freshCell(h, a, args, path)) {
        .ok => |d| d,
        .err => |why| return fail(a, "{s}", .{why}),
    };
    const table = hasTable(h);
    var groups = e.all("group");
    while (groups.next()) |g| try groupVars(a, vars, g, table);
    if (try assign(a, vars, try nl.strs(a, args, "set"))) |why| return fail(a, "{s}", .{why});
    var set: std.ArrayList([]const u8) = .empty;
    var mos = e.all("mos");
    while (mos.next()) |m| try set.append(a, try mosLine(a, e, m, devices));
    var plain = e.all("line");
    while (plain.next()) |x| try set.append(a, x);
    var ports: std.ArrayList([]const u8) = .empty;
    var port = std.mem.tokenizeScalar(u8, e.first("ports"), ' ');
    while (port.next()) |x| try ports.append(a, x);
    var ops: Out = .empty;
    try insertVars(a, &ops, "param", vars.items);
    const label = try std.fmt.allocPrint(a, "{s} from the library (agent)", .{e.name});
    const patch: draw.lines.Patch = .{ .set = set.items, .ports = ports.items };
    // Drawn before anything is staged: a call that has to come again for it left nothing.
    const held: cell_mod.Sibling = .{ .rel = path, .ops = ops.items };
    const change = switch (try nl.change(h, a, path, patch, true, &.{held})) {
        .ok => |c| c,
        .err => |why| return fail(a, "{s}", .{why}),
    };
    const door = h.ports.stage.?;
    if (try door.run(door.ctx, path, ops.items, label)) |why| return fail(a, "{s}", .{why});
    const drawn = try nl.staged(h, a, label, path, change.ops, change.card);
    if (drawn == .err) return fail(a, "{s} (the variables of {s} are staged: tell the person to " ++
        "reject them)", .{ drawn.err, path });
    var o = try reply.Obj.begin(a);
    try o.raw("staged", try strings(a, &.{path}));
    try o.str("widths", if (table) "gmid.w(device, gm/Id, L, Id)" else NO_TABLE);
    try about(a, &o, e, vars.items);
    try o.str("next", "netlist.read shows it. Set the intents (edit.stage set_field param), " ++
        "then stage a bench");
    return .{ .done = try o.end() };
}

/// The n and p device cells of a new cell at `path`; why it cannot be staged there.
fn freshCell(
    h: *Harness,
    a: Allocator,
    args: Args,
    path: []const u8,
) Allocator.Error!platform.Res([2]Mos) {
    assert(path.len > 0);
    var l = switch (try cell_mod.loadWith(h, a, path, &.{})) {
        .ok => |l| l,
        .err => |why| return .{ .err = why },
    };
    defer l.deinit(h.gpa);
    if (l.cell.lines.len > 0 or l.cell.ports.len > 0 or try exists(h, a, path)) {
        return .{ .err = try std.fmt.allocPrint(a, "{s} exists: name a new cell", .{path}) };
    }
    var out: [2]Mos = undefined;
    const fields = [2][2][]const u8{ .{ "nmos", "core:nmos4" }, .{ "pmos", "core:pmos4" } };
    for (fields, &out) |field, *m| {
        const k, const d = field;
        m.* = switch (try mosOf(a, &l, args.optStr(k) orelse d)) {
            .ok => |x| x,
            .err => |why| return .{ .err = why },
        };
    }
    return .{ .ok = out };
}

/// Whether `rel` is a file, or staged as one.
pub fn exists(h: *Harness, a: Allocator, rel: []const u8) Allocator.Error!bool {
    const abs = try std.fs.path.join(a, &.{ h.ports.root, rel });
    if (platform.fs.exists(h.ports.ctx.?.io, abs)) return true;
    const s = h.ports.stage orelse return false;
    return try s.text(s.ctx, a, try reads.tidy(a, rel)) != null;
}

/// The variables of group `g` (`name n|p gm/Id L Id Id/W`): its intents, then its width.
fn groupVars(
    a: Allocator,
    vars: *std.ArrayList(Pair),
    g: []const u8,
    table: bool,
) Allocator.Error!void {
    var w = std.mem.tokenizeScalar(u8, g, ' ');
    const name = w.next().?;
    const dev = if (w.next().?[0] == 'n') "nmos" else "pmos";
    const gmid, const l, const id, const jd = .{ w.next().?, w.next().?, w.next().?, w.next().? };
    const f = std.fmt.allocPrint;
    try vars.append(a, .{ try f(a, "I_{s}", .{name}), id });
    try vars.append(a, .{ try f(a, "L_{s}", .{name}), l });
    if (table) {
        try vars.append(a, .{ try f(a, "gmid_{s}", .{name}), gmid });
        const width = "gmid.w(\"{s}\", gmid_{s}, L_{s}, I_{s})";
        const text = try f(a, width, .{ dev, name, name, name });
        try vars.append(a, .{ try f(a, "W_{s}", .{name}), text });
    } else {
        try vars.append(a, .{ try f(a, "jd_{s}", .{name}), jd });
        const text = try f(a, "I_{s}/jd_{s}", .{ name, name });
        try vars.append(a, .{ try f(a, "W_{s}", .{name}), text });
    }
    assert(vars.items.len >= 4);
}

/// The connectivity line of `mos` attribute `m` (`name group d g s b [key=value]`).
fn mosLine(
    a: Allocator,
    e: *const Entry,
    m: []const u8,
    devices: [2]Mos,
) Allocator.Error![]const u8 {
    var w = std.mem.tokenizeScalar(u8, m, ' ');
    const name, const group = .{ w.next().?, w.next().? };
    const dev = devices[@intFromBool(polarity(e, group) == 'p')];
    var out: Out = .empty;
    try out.print(a, "{s} {s}", .{ name, dev.ref });
    for (dev.pins) |pin| try out.print(a, " {s}={s}", .{ pin, w.next().? });
    try out.print(a, " / {s}=W_{s}{s} {s}=L_{s}{s}", .{
        dev.w[0], group, dev.w[1], dev.l[0], group, dev.l[1],
    });
    if (w.rest().len > 0) try out.print(a, " {s}", .{w.rest()});
    return out.items;
}

fn polarity(e: *const Entry, group: []const u8) u8 {
    var it = e.all("group");
    while (it.next()) |g| {
        const p = split(g);
        if (std.mem.eql(u8, p[0], group)) return p[1][0];
    }
    unreachable; // the data's test: every device names a group of its cell
}

/// `items` as a JSON array.
pub fn strings(a: Allocator, items: []const []const u8) Allocator.Error![]const u8 {
    var out: Out = .empty;
    try reply.writeStrs(a, &out, items);
    return out.items;
}

/// What the model must know of it: the variables, the devices, the limits and the traps.
pub fn about(
    a: Allocator,
    o: *reply.Obj,
    e: *const Entry,
    vars: []const Pair,
) Allocator.Error!void {
    var vs: reply.Arr = .{ .a = a };
    for (vars) |v| try vs.pushStr(try std.fmt.allocPrint(a, "{s}={s}", .{ v[0], v[1] }));
    try o.raw("vars", try vs.end());
    const lists = [_][2][]const u8{
        .{ "role", "devices" }, .{ "limit", "limits" }, .{ "trap", "traps" },
    };
    for (lists) |k| {
        var r: reply.Arr = .{ .a = a };
        var it = e.all(k[0]);
        while (it.next()) |v| try r.pushStr(v);
        if (r.n > 0) try o.raw(k[1], try r.end());
    }
}
