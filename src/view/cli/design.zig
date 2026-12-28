//! The design verbs: a cell file and flags -> a violation report (`check`), a netlist (`netlist`),
//! the hierarchy (`tree`) or a back-annotation (`annotate`). Each is one spine over `spines`, the
//! steps the editor shares; `run` is `run_cmd.zig`.
//!
//! The opened project lives in `ctx.gpa` until the verb returns; texts in the command's arena. Exit
//! codes: an unopenable file 2, a refused design 1.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const json = @import("../../entity/json/json.zig");
const nl = @import("../../interactor/netlist/netlist.zig");
const pdk = @import("../../interactor/pdk/pdk.zig");
const platform = @import("../../interactor/platform/platform.zig");
const spines = @import("../../interactor/spines/spines.zig");
const rows = @import("../../entity/tree/tree.zig");
const import_ = @import("../../interactor/import/import.zig");
const choice = @import("../../interactor/commands/editor.zig").sim_pick;
const cli = @import("cli.zig");
const args_mod = @import("args.zig");

const Cli = cli.Cli;
const Opened = spines.Opened;

/// `check <cell> [--config C] [--corner K]`: load -> elaborate -> violations; exit 1 on any
/// error (`E…`).
pub fn check(c: *const Cli, words: []const []const u8) !u8 {
    const d = (try args_mod.design(c.a, words)) orelse return c.usageError();
    var o = switch (try openDesign(c, d.cell)) {
        .ok => |x| x,
        .code => |code| return code,
    };
    defer o.deinit();
    const env = try spines.envPairs(c.a, c.ctx.environ);
    const req: elab.Request = .{
        .config = first(d.configs),
        .corner = first(d.corners),
        .env = env,
        .checking = true,
    };
    const e = (try elaborateAll(c, &o, req)) orelse return cli.DESIGN_ERROR;
    return if (try report(c, &o.project, &e)) cli.DESIGN_ERROR else cli.OK;
}

/// `netlist <cell> [flags]`: load -> elaborate -> check -> gate -> emit, to `-o` or stdout.
pub fn netlist(c: *const Cli, cfg: *const config.Config, words: []const []const u8) !u8 {
    assert(c.cwd.len > 0);
    assert(words.len < 1 << 16);
    const d = (try args_mod.design(c.a, words)) orelse return c.usageError();
    const explicit = (try explicitDialect(c, d.dialect)) orelse return cli.USAGE_ERROR;
    var o = switch (try openDesign(c, d.cell)) {
        .ok => |x| x,
        .code => |code| return code,
    };
    defer o.deinit();
    const rig = choice.rigOf(&cfg.table);
    const user = try choice.simUser(&c.ctx, &rig);
    const target = switch (try spines.sim.simDialect(c.a, explicit.d, &o.project, user)) {
        .ok => |x| x,
        .err => |e| return fail(c, e, cli.DESIGN_ERROR),
    };
    const python = d.python or d.grammar != null;
    if (python and target == .verilog) {
        return fail(c, "--python: Verilog is not a SPICE dialect", cli.USAGE_ERROR);
    }
    // A script reads SPICE rows: Spectre's come from the ngspice ones.
    const dialect: elab.Dialect = if (python and target == .spectre) .ngspice else target;
    const req: elab.Request = .{
        .config = first(d.configs),
        .corner = first(d.corners),
        .overrides = d.sets,
        .env = try envFor(c, &cfg.table),
        .dialect = dialect,
    };
    const e = (try elaborateAll(c, &o, req)) orelse return cli.DESIGN_ERROR;
    if (try report(c, &o.project, &e) and !d.allow_errors) {
        return fail(c, "not netlisted: fix the errors above or pass --allow-errors", 1);
    }
    var text: std.ArrayList(u8) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(c.ctx.gpa);
    defer scratch.deinit();
    var map: nl.NameMap = .{};
    if (python) {
        const stem = std.fs.path.stem(d.cell);
        const out_file = try std.fmt.allocPrint(c.a, "{s}.{s}.cir", .{
            if (stem.len == 0) "netlist" else stem, target.asStr(),
        });
        var s: nl.Script = .{};
        try nl.emitScript(c.a, &scratch, &e, .{ .source = dialect }, &s, &map);
        try s.finish(c.a, out_file, d.grammar orelse target.asStr(), &text);
    } else try nl.emit(c.a, &scratch, &e, dialect, &text, &map);
    if (d.out) |path| {
        const werr = try platform.fs.writeAtomic(c.ctx.io, c.a, path, text.items);
        if (werr) |m| return fail(c, m, cli.USAGE_ERROR);
    } else try c.out.writeAll(text.items);
    return cli.OK;
}

/// `tree <cell|bench> [--config C]... [--json]`: per view (each `--config`, else the
/// default) elaborate as `check` does -> violations -> tree rows -> text, or one JSON line
/// per view. Exit 1 when a view has an error; `count_va` never changes the exit code.
pub fn tree(c: *const Cli, words: []const []const u8) !u8 {
    assert(c.cwd.len > 0);
    assert(words.len < 1 << 16);
    const t = (try args_mod.tree(c.a, words)) orelse return c.usageError();
    var o = switch (try openDesign(c, t.file)) {
        .ok => |x| x,
        .code => |code| return code,
    };
    defer o.deinit();
    const bench = switch (o.project.doc(o.top).?.kind) {
        .shbench => true,
        .shcomp => false,
        else => {
            try c.err.print("{s}: tree takes a .shcomp or a .shbench\n", .{t.file});
            return cli.USAGE_ERROR;
        },
    };
    const env = try spines.envPairs(c.a, c.ctx.environ);
    const none = [_]?[]const u8{null};
    const views: []const ?[]const u8 = if (t.configs.len == 0) &none else blk: {
        const v = try c.a.alloc(?[]const u8, t.configs.len);
        for (v, t.configs) |*x, y| x.* = y;
        break :blk v;
    };
    var walk = spines.Walk.init(c.ctx.gpa, env);
    defer walk.deinit();
    var out: std.ArrayList(u8) = .empty;
    var errors = false;
    for (views) |view| {
        const e = (try elaborateAll(c, &o, spines.walk.request(view, env))) orelse
            return cli.DESIGN_ERROR;
        errors = try report(c, &o.project, &e) or errors;
        var nodes: rows.Nodes = .empty;
        const why = if (bench)
            try walk.bench(c.a, &o, &e, &nodes)
        else
            try walk.cell(c.a, &o, o.top, &e, &nodes);
        if (why) |m| {
            try c.err.print("{s}: {s}\n", .{ t.file, m });
            return cli.DESIGN_ERROR;
        }
        if (t.json) {
            var jt: json.Tree = .empty;
            const root = try rows.toJson(&jt, c.a, view, nodes.slice());
            try json.write(&jt, root, c.a, &out);
            try out.append(c.a, '\n');
        } else {
            if (view) |name| try out.print(c.a, "config {s}\n", .{name});
            try rows.text(c.a, nodes.slice(), &out);
        }
    }
    try c.out.writeAll(out.items);
    return if (errors) cli.DESIGN_ERROR else cli.OK;
}

/// `annotate <cell> <extracted.spice> [flags]` (the import spine).
pub fn annotate(c: *const Cli, words: []const []const u8) !u8 {
    var r: import_.annotate.Report = .{};
    const seed = platform.env.seed(c.ctx.io);
    try import_.annotate.run(c.context(), c.a, c.cwd, words, seed, &r);
    try c.out.writeAll(r.out.items);
    try c.err.writeAll(r.err.items);
    return @backingInt(r.code);
}

/// An opened design, or the exit code after printing why it did not open.
pub const Open = union(enum) { ok: Opened, code: u8 };

/// The project around `file` with `file` open; notes print as `note: …`. An unopenable
/// file is exit 2, a refused design exit 1.
pub fn openDesign(c: *const Cli, file: []const u8) !Open {
    const seed = platform.env.seed(c.ctx.io);
    const r = try spines.open.openFile(c.context(), c.a, c.cwd, file, seed);
    switch (r) {
        .ok => |o| {
            assert(o.project.doc(o.top) != null); // openFile opens its file
            for (o.notes) |n| try c.err.print("note: {s}\n", .{n});
            return .{ .ok = o };
        },
        .io, .design => |e| try c.err.print("{s}: {s}\n", .{ file, e }),
    }
    return .{ .code = if (r == .io) cli.USAGE_ERROR else cli.DESIGN_ERROR };
}

/// Elaborates `o.top`, opening every cell elaboration asks for; null after printing why.
pub fn elaborateAll(c: *const Cli, o: *Opened, req: elab.Request) !?elab.Elab {
    switch (try spines.elaborateAll(c.a, o, o.top, req, elab.no_funcs)) {
        .ok => |e| {
            assert(e.needs_open.items.len == 0); // every cell was opened
            return e;
        },
        .err => |m| {
            try c.err.print("{s}\n", .{m});
            return null;
        },
    }
}

/// Prints each violation, of documents of `p`; whether any is an error.
pub fn report(c: *const Cli, p: *const doc.project.Project, e: *const elab.Elab) !bool {
    var errors = false;
    for (e.violations.rows.items) |*v| {
        errors = errors or v.code.asStr()[0] == 'E';
        try c.err.print("{s}\n", .{try spines.violationLine(c.a, p, &e.names, v)});
    }
    assert(!errors or e.violations.rows.items.len > 0);
    return errors;
}

/// `envPairs` plus the user config's kit paths as `PDK_ROOT_<FAMILY>` (a variable the
/// process has wins), sorted by name.
pub fn envFor(c: *const Cli, t: *const config.Table) ![]const doc.Assignment {
    const base = try spines.envPairs(c.a, c.ctx.environ);
    const roots = try pdk.rootEnv(c.a, t.pdk_roots.items);
    var v: std.ArrayList(doc.Assignment) = .empty;
    try v.appendSlice(c.a, base);
    for (roots) |kv| {
        const have = for (base) |b| {
            if (std.mem.eql(u8, b.name, kv[0])) break true;
        } else false;
        if (!have) try v.append(c.a, .{ .name = kv[0], .value = kv[1] });
    }
    std.mem.sortUnstable(doc.Assignment, v.items, {}, lessPair);
    assert(v.items.len >= base.len);
    return v.items;
}

/// The `--dialect` of the verb (`.d` null without one); null after printing an unknown word.
pub fn explicitDialect(c: *const Cli, word: ?[]const u8) !?struct { d: ?elab.Dialect } {
    const w = word orelse return .{ .d = null };
    const d = elab.Dialect.parse(w) catch {
        const list = "(ngspice espice xyce ltspice hspice cdl spectre verilog)";
        try c.err.print("unknown dialect `{s}` {s}\n", .{ w, list });
        return null;
    };
    assert(std.mem.eql(u8, d.asStr(), w)); // dialect words round-trip
    return .{ .d = d };
}

/// Prints `msg` and returns `code`.
pub fn fail(c: *const Cli, msg: []const u8, code: u8) !u8 {
    assert(code > 0);
    try c.err.print("{s}\n", .{msg});
    return code;
}

// ---- private ----

fn first(list: []const []const u8) ?[]const u8 {
    return if (list.len > 0) list[0] else null;
}

fn lessPair(_: void, x: doc.Assignment, y: doc.Assignment) bool {
    const o = std.mem.order(u8, x.name, y.name);
    return if (o == .eq) std.mem.order(u8, x.value, y.value) == .lt else o == .lt;
}
