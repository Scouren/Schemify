//! The program-row and layout parts of the `schemify.*` API: `schemify.sim` (with its host rows),
//! `schemify.pdk_root`, `schemify.tool`, `schemify.step` and `schemify.layout.define`. Each
//! function returns its error string instead of raising.

const std = @import("std");
const assert = std.debug.assert;

const lua = @import("lua.zig");
const table = @import("table.zig");
const tools = @import("tools.zig");
const custom = @import("custom.zig");
const layout = @import("layout.zig");
const programs = @import("programs.zig");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Cx = lua.Cx;
const H = lua.H;
const Host = api.Host;

/// `schemify.sim(name, { path, args, env, host, grammar })`.
pub fn sim(h: *Host, x: Cx) !?[]const u8 {
    assert(h.t.hosts.items.len <= table.HOST_SIMS_MAX);
    const s = h.scratch;
    if (!h.user_init) {
        return "sim: program rows come only from your own init.lua (a project file or a " ++
            "hook cannot choose which programs run)";
    }
    const name = x.string(0) orelse return try api.badArg(s, 1, "sim", "string", x.typeName(0));
    const kind = table.SimKind.parse(name) orelse return try namedSim(h, x, name);
    if (x.kind(1) != .table) return try api.badArg(s, 2, "sim", "table", x.typeName(1));
    var host: ?[]const u8 = null;
    const hv = x.field(1, "host");
    if (x.kind(hv) != .nil) {
        const hs = x.string(hv);
        if (hs == null or !programs.validHost(hs.?)) {
            const why = "`host` must be an ssh destination `[user@]host` (a name or " ++
                "~/.ssh/config alias; no port or options)";
            return try simErr(s, name, why);
        }
        if (!programs.takesHost(kind)) return try simErr(s, name, "it runs here (no `host`)");
        host = try h.arena.dupe(u8, hs.?);
    }
    const row = switch (try simRow(h, x, kind, host != null)) {
        .ok => |r| r,
        .err => |e| return try simErr(s, name, e),
    };
    if (host) |hh| {
        if (try hostRow(h, kind, hh, row)) |why| return why;
    } else h.t.sims[@backingInt(kind)] = row;
    try tools.markInit(h.arena, h.t, .{ .sim = .{ .kind = kind, .host = host } });
    return null;
}

/// `schemify.sim(name, spec)` for a name that is no `SimKind`: a simulator the catalogue
/// knows (`vacask`, a package) given its command, or one defined here with a `grammar`
/// (then `path` is its program, `raw` the raw files it writes, `args` its command line,
/// default `{netlist}`). Names are checked against the catalogue where it is built.
fn namedSim(h: *Host, x: Cx, name: []const u8) !?[]const u8 {
    const s = h.scratch;
    if (x.kind(1) != .table) return try api.badArg(s, 2, "sim", "table", x.typeName(1));
    const host = x.string(x.field(1, "host")) orelse "";
    if (x.kind(x.field(1, "host")) != .nil and !programs.validHost(host)) {
        return try simErr(s, name, "`host` must be an ssh destination `[user@]host`");
    }
    const row = switch (try simRow(h, x, null, host.len > 0)) {
        .ok => |r| r,
        .err => |e| return try simErr(s, name, e),
    };
    var r: table.NamedSim = .{
        .name = try h.arena.dupe(u8, name),
        .sim = row,
        .host = try h.arena.dupe(u8, host),
    };
    if (row.grammar != null) {
        const rv = x.field(1, "raw");
        if (x.kind(rv) != .table) return try simErr(s, name, "`raw` (the raw files it writes) is required with `grammar`");
        r.raw = (try api.strings(h.arena, x, rv)) orelse
            return try simErr(s, name, "`raw` must be a list of file names");
        if (r.raw.len == 0 or r.raw.len > 8) return try simErr(s, name, "`raw` lists 1 to 8 files");
        if (x.string(x.field(1, "raw_format"))) |f| r.raw_format = try h.arena.dupe(u8, f);
        if (x.string(x.field(1, "veriloga"))) |f| r.veriloga = try h.arena.dupe(u8, f);
        if (row.args.len == 0) r.sim.args = &.{"{netlist}"};
    }
    if (try tools.namedRefusal(s, &r)) |why| return try simErr(s, name, why);
    try tools.markInit(h.arena, h.t, .{ .named = r.name });
    const rows = &h.t.named_sims;
    for (rows.items) |*old| if (std.mem.eql(u8, old.name, name)) {
        old.* = r;
        return null;
    };
    if (rows.items.len >= table.NAMED_SIMS_MAX) return "more than 64 named `sim` rows";
    try rows.append(h.arena, r);
    return null;
}

fn simErr(s: Allocator, name: []const u8, why: []const u8) ![]const u8 {
    assert(why.len != 0);
    return std.fmt.allocPrint(s, "sim `{s}`: {s}", .{ name, why });
}

/// The row of a `schemify.sim` spec (argument 2): path, args, env, grammar; `kind` null: a
/// simulator of the person's own, which may also read another's netlists (a word of `GRAMMARS`).
fn simRow(h: *Host, x: Cx, kind: ?table.SimKind, on_host: bool) !table.Res(table.Sim) {
    assert(x.kind(1) == .table);
    const path = x.string(x.field(1, "path")) orelse "";
    if (path.len == 0 and !on_host) return .{ .err = "`path` is required" };
    const av = x.field(1, "args");
    const args: ?[]const []const u8 = switch (x.kind(av)) {
        .nil => &.{},
        .table => try api.strings(h.arena, x, av),
        else => null,
    };
    const a = args orelse return .{ .err = "`args` must be a list of strings" };
    const ev = x.field(1, "env");
    const env: ?[]const table.EnvVar = switch (x.kind(ev)) {
        .nil => &.{},
        .table => try envPairs(h.arena, x, ev),
        else => null,
    };
    const e = env orelse return .{ .err = "`env` must map at most 64 names to strings" };
    const gv = x.field(1, "grammar");
    const word = if (kind == null) x.string(gv) orelse "" else "";
    const grammar: ?[]const u8 = if (table.isGrammarWord(word))
        try h.arena.dupe(u8, word)
    else switch (try grammarOf(h.arena, x, kind orelse .ngspice, gv)) {
        .ok => |g| g,
        .err => return .{ .err = "`grammar` is the path of a simulator's `.spgrammar` file" },
    };
    const p = try h.arena.dupe(u8, path);
    return .{ .ok = .{ .path = p, .args = a, .env = e, .grammar = grammar } };
}

/// `{ NAME = "value", … }` sorted by name; null for a bad key or value, or past 64.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
fn envPairs(a: Allocator, x: Cx, t: H) !?[]const table.EnvVar {
    var out: std.ArrayList(table.EnvVar) = .empty;
    const it = x.pairs(t) orelse return null;
    // bounded: one pass per pair of a Lua table (memory-capped); ends at `.end` or `.err`
    while (true) {
        const p = switch (x.next(it)) {
            .pair => |p| p,
            .end => break,
            .err => return null,
        };
        if (x.kind(p[0]) != .string) return null;
        const k = x.string(p[0]) orelse return null;
        if (k.len == 0 or std.mem.indexOfAny(u8, k, "=\x00") != null) return null;
        const v = x.string(p[1]) orelse return null;
        try out.append(a, .{ .name = try a.dupe(u8, k), .value = try a.dupe(u8, v) });
        if (out.items.len > table.SIM_ENV_MAX) return null;
    }
    std.mem.sort(table.EnvVar, out.items, {}, struct {
        fn lt(_: void, l: table.EnvVar, r: table.EnvVar) bool {
            return std.mem.order(u8, l.name, r.name) == .lt;
        }
    }.lt);
    for (1..@max(out.items.len, 1)) |i| assert(
        std.mem.order(u8, out.items[i - 1].name, out.items[i].name) == .lt,
    );
    return out.items;
}

/// A `schemify.sim` row's `grammar`: null when absent, the path for a simulator's
/// `.spgrammar`, else `.err`.
fn grammarOf(a: Allocator, x: Cx, kind: table.SimKind, f: H) !union(enum) { ok: ?[]const u8, err } {
    if (x.kind(f) == .nil) return .{ .ok = null };
    const p = x.string(f) orelse return .err;
    if (!std.mem.endsWith(u8, p, ".spgrammar")) return .err;
    if (!kind.isSimulator()) return .err;
    assert(p.len != 0);
    return .{ .ok = try a.dupe(u8, p) };
}

/// Sets simulator `kind`'s row on `host`, replacing an earlier one.
fn hostRow(h: *Host, kind: table.SimKind, host: []const u8, row: table.Sim) !?[]const u8 {
    assert(programs.takesHost(kind));
    assert(programs.validHost(host));
    var bad = custom.hasControl(row.path);
    for (row.args) |w| bad = bad or custom.hasControl(w);
    for (row.env) |e| bad = bad or custom.hasControl(e.name) or custom.hasControl(e.value);
    if (bad) return try std.fmt.allocPrint(
        h.scratch,
        "sim `{s}` on {s}: no control characters in `path`, `args` or `env`",
        .{ kind.word(), host },
    );
    const hosts = &h.t.hosts;
    for (hosts.items) |*r| if (r.kind == kind and std.mem.eql(u8, r.host, host)) {
        r.sim = row;
        return null;
    };
    if (hosts.items.len >= table.HOST_SIMS_MAX) return "more than 64 `sim` rows with a `host`";
    try hosts.append(h.arena, .{ .kind = kind, .host = host, .sim = row });
    assert(hosts.items.len <= table.HOST_SIMS_MAX);
    return null;
}

/// `schemify.pdk_root{ family = path, … }`: all or nothing, the user's init file only.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn pdkRoot(h: *Host, x: Cx) !?[]const u8 {
    if (!h.user_init) return "pdk_root: kit paths come only from your own init.lua";
    if (x.kind(0) != .table) {
        return try api.badArg(h.scratch, 1, "pdk_root", "table", x.typeName(0));
    }
    var rows: std.ArrayList(tools.Row) = .empty;
    const it = x.pairs(0) orelse return "pdk_root: unreadable table";
    // bounded: one pass per pair of a Lua table (memory-capped); ends at `.end` or `.err`
    while (true) {
        const p = switch (x.next(it)) {
            .pair => |p| p,
            .end => break,
            .err => return "pdk_root: unreadable table",
        };
        const f = x.string(p[0]);
        const path = x.string(p[1]);
        if (f == null or path == null) return "pdk_root: `{ family = \"path\" }` strings only";
        const row: tools.Row = .{
            .pdk_root = .{
                .family = try h.arena.dupe(u8, f.?),
                .path = try h.arena.dupe(u8, path.?),
            },
        };
        if (try tools.rowRefusal(h.scratch, &row)) |why| return try std.fmt.allocPrint(
            h.scratch,
            "pdk_root: {s}",
            .{why},
        );
        try rows.append(h.scratch, row);
        if (rows.items.len > tools.PDK_ROOTS_MAX) return "pdk_root: more than 64 families";
    }
    for (rows.items) |*r| {
        try tools.setIn(h.arena, h.t, r, h.home);
        try tools.markInit(h.arena, h.t, r.key());
    }
    assert(h.t.pdk_roots.items.len <= tools.PDK_ROOTS_MAX);
    return null;
}

/// `schemify.tool(name, { … })`: the user's init file only. `schemify.step(role, { … })`: the
/// user's init file or a trusted project's (its checks' programs and decks, over the user's).
pub fn toolOrStep(h: *Host, x: Cx, f: []const u8) !?[]const u8 {
    assert(h.t.custom.items.len <= programs.CUSTOM_MAX);
    const s = h.scratch;
    const fields = switch (try callFields(h, x, f)) {
        .ok => |fs| fs,
        .err => |e| return e,
    };
    const word = x.string(0) orelse return try api.badArg(s, 1, f, "string", x.typeName(0));
    const w = try h.arena.dupe(u8, word);
    const row: tools.Row = if (std.mem.eql(u8, f, "tool")) switch (try custom.customFrom(
        h.arena,
        w,
        fields,
    )) {
        .ok => |c| .{ .tool = c },
        .err => |e| return try std.fmt.allocPrint(s, "tool: {s}", .{e}),
    } else switch (try custom.stepFrom(h.arena, w, fields)) {
        .ok => |rs| .{ .step = .{ .role = rs[0], .step = rs[1] } },
        .err => |e| return try std.fmt.allocPrint(s, "step: {s}", .{e}),
    };
    if (row == .tool) {
        if (row.tool.host) |hh| {
            if (!programs.validHost(hh)) return "tool: `host` must be `[user@]host`";
        }
        var known = false;
        for (h.t.custom.items) |c| known = known or std.mem.eql(u8, c.name, row.tool.name);
        if (!known and h.t.custom.items.len >= programs.CUSTOM_MAX) {
            return "tool: more than 32 programs";
        }
    }
    try tools.setIn(h.arena, h.t, &row, h.home);
    if (row == .step) {
        // A trusted project's step wins over the user's and stays out of `from_init`
        // (that list locks the user's tools file).
        h.t.steps_src[row.step.role.checkIndex().?] = if (h.project) .project else .user;
        if (h.project) return null;
    }
    try tools.markInit(h.arena, h.t, row.key());
    return null;
}

/// The fields of a `tool`/`step` call's table, sorted by name (copied into the arena).
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
fn callFields(h: *Host, x: Cx, f: []const u8) !table.Res([]const custom.Field) {
    const s = h.scratch;
    const project_step = h.project and std.mem.eql(u8, f, "step");
    if (!h.user_init and !project_step) return .{
        .err = try std.fmt.allocPrint(
            s,
            "{s}: program rows come only from your own init.lua",
            .{f},
        ),
    };
    if (x.kind(1) != .table) return .{ .err = try api.badArg(s, 2, f, "table", x.typeName(1)) };
    var out: std.ArrayList(custom.Field) = .empty;
    const unreadable = try std.fmt.allocPrint(s, "{s}: unreadable table", .{f});
    const it = x.pairs(1) orelse return .{ .err = unreadable };
    // bounded: one pass per pair of a Lua table (memory-capped); ends at `.end` or `.err`
    while (true) {
        const p = switch (x.next(it)) {
            .pair => |p| p,
            .end => break,
            .err => return .{ .err = unreadable },
        };
        const k = x.string(p[0]) orelse return .{
            .err = try std.fmt.allocPrint(s, "{s}: field names are strings", .{f}),
        };
        const key = try h.arena.dupe(u8, k);
        const v: ?custom.Val = if (x.kind(p[1]) == .table)
            if (try api.strings(h.arena, x, p[1])) |l| .{ .list = l } else null
        else if (x.string(p[1])) |str| .{ .str = try h.arena.dupe(u8, str) } else null;
        const val = v orelse return .{
            .err = try std.fmt.allocPrint(
                s,
                "{s}: `{s}` is a string or a list of strings",
                .{ f, key },
            ),
        };
        try out.append(h.arena, .{ .name = key, .value = val });
        if (out.items.len > 16) return .{
            .err = try std.fmt.allocPrint(s, "{s}: too many fields", .{f}),
        };
    }
    std.mem.sort(custom.Field, out.items, {}, struct {
        fn lt(_: void, a: custom.Field, b: custom.Field) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    assert(out.items.len <= 16);
    return .{ .ok = out.items };
}

/// `schemify.layout.define(name, { left = "<pane>", …, sizes = { left = <px>, … } })`.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn layoutDefine(h: *Host, x: Cx) !?[]const u8 {
    assert(h.t.layouts.items.len <= layout.LAYOUTS_MAX);
    const s = h.scratch;
    const name = x.string(0) orelse return try api.badArg(s, 1, "define", "string", x.typeName(0));
    if (x.kind(1) != .table) return try api.badArg(s, 2, "define", "table", x.typeName(1));
    var l: layout.Layout = .{ .name = try h.arena.dupe(u8, name) };
    for (layout.DOCKS, 0..) |dock, d| {
        const v = x.field(1, dock);
        const k = x.kind(v);
        if (k == .nil or (k == .boolean and !x.boolean(v))) continue;
        const p = x.string(v) orelse return try std.fmt.allocPrint(
            s,
            "layout: `{s}` must be a pane id",
            .{dock},
        );
        l.panes[d] = try h.arena.dupe(u8, p);
    }
    const sz = x.field(1, "sizes");
    switch (x.kind(sz)) {
        .nil => {},
        .table => for (layout.DOCKS, 0..) |dock, d| {
            const v = x.field(sz, dock);
            switch (x.kind(v)) {
                .nil => {},
                .integer => l.sizes[d] = std.math.cast(u16, x.int(v)) orelse 0,
                else => return try std.fmt.allocPrint(
                    s,
                    "layout: sizes.{s} must be an integer",
                    .{dock},
                ),
            }
        },
        else => return try api.badArg(s, 2, "define", "sizes table", x.typeName(sz)),
    }
    if (try layout.refusal(s, l)) |e| return e;
    return layout.put(h.arena, &h.t.layouts, l);
}
