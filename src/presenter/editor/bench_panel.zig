//! A bench's sections of the cell settings panel (`cell_panel.zig`): what drives the circuit and is
//! simulated, what a run goes over (corners, configs, sweeps, Monte Carlo), what it measures
//! (outputs, specs) and its optimizers. What Simulate runs is ticked here, for this window
//! (`cell_cmd.State`). Pure: tables in, records out.

const std = @import("std");
const assert = std.debug.assert;
const doc = @import("../../entity/doc/doc.zig");
const run = @import("../../entity/run/run.zig");
const panel = @import("cell_panel.zig");
const editor = panel.editor;
const icons = @import("settings.zig");
const ops = editor.cell_ops;
const bench_ops = editor.bench_ops;
const Bench = bench_ops.Bench;
const Document = doc.Document;
const DocHandle = doc.open.DocHandle;
const P = panel.P;
const Error = panel.Error;

/// The sections of bench `d`, open as `h`.
pub fn sections(p: P, d: *const Document, e: *const editor.Editor, h: DocHandle) Error!void {
    assert(d.kind == .shbench);
    const path = e.session.docs.pathOf(h) orelse "";
    try codeBlocks(p, d);
    try corners(p, d, e, path);
    try configs(p, d, e, path);
    try sweeps(p, d, e, path);
    try monteCarlo(p, d, e, path);
    try outputs(p, d);
    try specs(p, d);
    try p.section("cell.s.opt", "Optimizers");
    for (0..d.optimizes.len) |r| try optimizer(p, d, r);
    const opt_tip = "Add an optimizer setup";
    try p.act("cell.add.opt", "+ Optimizer", "cell.add_bench", opt_tip, "cell.page");
}

/// The bench's own SPICE text, a block each: what drives the circuit and what is simulated.
fn codeBlocks(p: P, d: *const Document) Error!void {
    try p.section("cell.s.code", "Sources and analyses");
    try p.note("cell.code.hint", "SPICE text that goes into the netlist as it is written. " ++
        "Enter starts a line; Ctrl+Enter, or a click elsewhere, keeps the text.");
    for (0..d.codes.len) |r| {
        const c = try d.record(p.a, .at(.codes, @intCast(r)));
        const id = try p.f("cell.code.{d}", .{r});
        const blk = try p.block(id);
        try p.input(try p.f("{s}.name", .{id}), "name", c.fields[0], blk);
        try p.node(try p.f("{s}.text", .{id}), "text_area", blk);
        try p.attr("value", try std.mem.join(p.a, "\n", c.verbatim));
        try p.attr("command", "cell.set");
        try p.attr("style", "cell-body");
        try p.act(try p.f("{s}.del", .{id}), "Delete block", "cell.delete", "", blk);
    }
    try p.bar("cell.add.code", "cell.page");
    for (ops.CODE) |c| {
        const id = try p.f("cell.add.code.{s}", .{c[0]});
        try p.button(id, try p.f("+ {s}", .{c[1]}), "cell.add_bench", c[2], "cell.add.code");
    }
}

/// The block of record `row` of `b` with its name field and its "simulate" box.
const Block = struct { rec: doc.RecordBuf, id: []const u8, blk: []const u8 };

fn open(
    p: P,
    d: *const Document,
    e: *const editor.Editor,
    path: []const u8,
    b: Bench,
    row: usize,
) Error!Block {
    const rec = try d.record(p.a, .at(b.table(), @intCast(row)));
    const id = try p.f("cell.{s}.{d}", .{ b.word(), row });
    const blk = try p.block(id);
    try p.input(try p.f("{s}.name", .{id}), "name", rec.fields[0], blk);
    const line = try p.f("{s}.run.row", .{id});
    try p.node(line, "panel", blk);
    try p.attr("style", "cell-row");
    try p.node(try p.f("{s}.run.key", .{id}), "label", line);
    try p.attr("label", "simulate");
    try p.attr("style", "cell-key");
    const box = try p.f("{s}.run", .{id});
    try p.node(box, "checkbox", line);
    try p.attr("label", "simulate");
    try p.attr("icon", icons.CHECK);
    try p.attr("command", "cell.set");
    const word = try p.f("{s}={s}", .{ b.word(), rec.fields[0] });
    try p.attr("checked", if (e.cell.simulates(path, word)) "1" else "0");
    try p.attr("style", "settings-check");
    return .{ .rec = rec, .id = id, .blk = blk };
}

/// The bench's own corner or config, of those it has: what an optimizer runs, and a run with none
/// ticked.
fn own(p: P, d: *const Document, b: Bench) Error!void {
    const key = b.word();
    const cur = d.headerValue(key) orelse "";
    const have = try ops.names(p.a, d, b.table());
    if (have.len == 0 and cur.len == 0) return;
    const all = try std.mem.concat(p.a, []const u8, &.{ &.{""}, have });
    const id = try p.f("cell.hdr.{s}", .{key});
    try p.dropdown(id, try p.f("default {s}", .{key}), cur, all, "cell.page");
}

fn corners(p: P, d: *const Document, e: *const editor.Editor, path: []const u8) Error!void {
    try p.section("cell.s.corner", "Corners");
    try p.note("cell.corner.hint", "The model library a run uses. library: <file> <section>; " ++
        "set: <variable> <value>; several are separated by ;");
    try own(p, d, .corner);
    for (0..d.corners.len) |r| {
        const b = try open(p, d, e, path, .corner, r);
        try lists(p, .corner, &b);
        const temp = ops.attrOf(&b.rec, "temp") orelse "";
        try p.input(try p.f("{s}.temp", .{b.id}), "temperature", temp, b.blk);
        try p.act(try p.f("{s}.del", .{b.id}), "Delete corner", "cell.delete", "", b.blk);
    }
    // The kit's corners the bench lacks, then an empty one.
    const have = try ops.names(p.a, d, .corners);
    try p.bar("cell.add.corners", "cell.page");
    for (try bench_ops.kitCorners(p.a, &e.project)) |name| {
        for (have) |x| {
            if (std.mem.eql(u8, x, name)) break;
        } else {
            const id = try p.f("cell.add.corner.{s}", .{name});
            const tip = "This corner of the project's kit";
            try p.button(id, try p.f("+ {s}", .{name}), "cell.add_bench", tip, "cell.add.corners");
        }
    }
    const tip = "A corner to fill in";
    try p.button("cell.add.corner", "+ Corner", "cell.add_bench", tip, "cell.add.corners");
}

/// The fields of `b`'s record that stand for several lines each.
fn lists(p: P, b: Bench, k: *const Block) Error!void {
    for (bench_ops.LISTS) |l| if (l[0] == b) {
        const text = try bench_ops.listText(p.a, &k.rec, l[2]);
        try p.input(try p.f("{s}.{s}", .{ k.id, l[1] }), l[1], text, k.blk);
    };
}

fn configs(p: P, d: *const Document, e: *const editor.Editor, path: []const u8) Error!void {
    try p.section("cell.s.config", "Configs");
    try p.note("cell.config.hint", "Which implementation of a cell a run uses. cells: " ++
        "<cell> <implementation>; parts: <path of a part> <implementation>; several are " ++
        "separated by ;");
    try own(p, d, .config);
    for (0..d.configs.len) |r| {
        const b = try open(p, d, e, path, .config, r);
        try lists(p, .config, &b);
        try p.act(try p.f("{s}.del", .{b.id}), "Delete config", "cell.delete", "", b.blk);
    }
    const tip = "Simulate with another implementation of a cell: a model, an extracted netlist";
    try p.act("cell.add.config", "+ Config", "cell.add_bench", tip, "cell.page");
}

fn sweeps(p: P, d: *const Document, e: *const editor.Editor, path: []const u8) Error!void {
    try p.section("cell.s.sweep", "Sweeps");
    try p.note("cell.sweep.hint", "A run for each value of a variable of the Docs page. points: " ++
        "values 1 2 5, or lin <from> <to> <count>, or log <from> <to> <count>");
    const vars = try bench_ops.variables(p.a, d);
    for (0..d.sweeps.len) |r| {
        const b = try open(p, d, e, path, .sweep, r);
        const over = ops.attrOf(&b.rec, "var") orelse "";
        const id = try p.f("{s}.var", .{b.id});
        if (vars.len > 0) {
            try p.dropdown(id, "variable", over, vars, b.blk);
        } else try p.input(id, "variable", over, b.blk);
        const points = try bench_ops.pointsText(p.a, &b.rec);
        try p.input(try p.f("{s}.points", .{b.id}), "points", points, b.blk);
        try p.act(try p.f("{s}.del", .{b.id}), "Delete sweep", "cell.delete", "", b.blk);
    }
    const tip = "Run the bench at several values of one of its variables";
    try p.act("cell.add.sweep", "+ Sweep", "cell.add_bench", tip, "cell.page");
}

fn monteCarlo(p: P, d: *const Document, e: *const editor.Editor, path: []const u8) Error!void {
    try p.section("cell.s.mc", "Monte Carlo");
    try p.note("cell.mc.hint", "Runs with drawn values; one record at a time. A variable of the " ++
        "Docs page varies by gauss <spread> or uniform <spread>, with rel for a share of " ++
        "its value.");
    for (0..d.montecarlos.len) |r| {
        const b = try open(p, d, e, path, .mc, r);
        for ([_][]const u8{ "samples", "seed" }) |k| {
            const v = ops.attrOf(&b.rec, k) orelse "";
            try p.input(try p.f("{s}.{s}", .{ b.id, k }), k, v, b.blk);
        }
        try p.act(try p.f("{s}.del", .{b.id}), "Delete Monte Carlo", "cell.delete", "", b.blk);
    }
    if (d.montecarlos.len > 0) for (0..d.doc_blocks.len) |r| {
        const v = try d.record(p.a, .at(.doc_blocks, @intCast(r)));
        if (v.kind != .@"var") continue;
        const dist = try bench_ops.listText(p.a, &v, "dist");
        const id = try p.f("cell.vary.{d}.dist", .{r});
        try p.input(id, try p.f("{s} varies", .{v.fields[0]}), dist, "cell.page");
    };
    const tip = "Run the bench many times with its variables drawn at random";
    try p.act("cell.add.mc", "+ Monte Carlo", "cell.add_bench", tip, "cell.page");
}

fn outputs(p: P, d: *const Document) Error!void {
    try p.section("cell.s.output", "Outputs (one number per job)");
    for (0..d.outputs.len) |r| {
        const o = try d.record(p.a, .at(.outputs, @intCast(r)));
        const id = try p.f("cell.output.{d}", .{r});
        const blk = try p.block(id);
        try p.input(try p.f("{s}.name", .{id}), "name", o.fields[0], blk);
        const ex = if (o.fields.len > 1) o.fields[1] else "";
        try p.input(try p.f("{s}.expr", .{id}), "expr", ex, blk);
        try problem(p, id, "expr", ex, .calc, blk);
        try p.input(try p.f("{s}.unit", .{id}), "unit", ops.attrOf(&o, "unit") orelse "", blk);
        try p.act(try p.f("{s}.del", .{id}), "Delete output", "cell.delete", "", blk);
    }
    const tip = "Add an output expression";
    try p.act("cell.add.output", "+ Output", "cell.add_bench", tip, "cell.page");
}

/// What is wrong with expression `src` of field `key`, a line under it: it was taken as typed.
fn problem(
    p: P,
    id: []const u8,
    key: []const u8,
    src: []const u8,
    mode: @import("../../entity/expr/expr.zig").Mode,
    blk: []const u8,
) Error!void {
    if (src.len == 0) return;
    const why = switch (try run.plan.compile(p.a, src, mode)) {
        .ok => return,
        .err => |why| why,
    };
    const row = try p.f("{s}.{s}.bad", .{ id, key });
    try p.node(row, "label", blk);
    try p.attr("label", try p.f("{s}: {s}", .{ key, why }));
    try p.attr("style", "check-error");
}

fn specs(p: P, d: *const Document) Error!void {
    try p.section("cell.s.spec", "Specs");
    for (0..d.specs.len) |r| {
        const s = try d.record(p.a, .at(.specs, @intCast(r)));
        const id = try p.f("cell.spec.{d}", .{r});
        const blk = try p.block(id);
        try p.title(try p.f("{s}.title", .{id}), blk, s.fields[0]);
        for ([_][]const u8{ "min", "max" }) |k| {
            const v = ops.attrOf(&s, k) orelse "";
            try p.input(try p.f("{s}.{s}", .{ id, k }), k, v, blk);
            try problem(p, id, k, v, .scalar, blk);
        }
        try p.act(try p.f("{s}.del", .{id}), "Delete spec", "cell.delete", "", blk);
    }
    const free = try bench_ops.unspecified(p.a, d);
    if (free.len == 0) return p.note("cell.spec.none", if (d.outputs.len == 0)
        "A spec limits an output: add an output first."
    else
        "Every output has its spec.");
    try p.bar("cell.add.specs", "cell.page");
    try p.node("cell.add.spec", "dropdown", "cell.add.specs");
    try p.attr("label", "+ Spec");
    try p.attr("tooltip", "Limit an output");
    try p.attr("style", "cell-button");
    for (free) |o| {
        try p.node(try p.f("cell.add.spec.{s}", .{o}), "item", "cell.add.spec");
        try p.attr("label", o);
        try p.attr("command", "cell.add_bench");
    }
}

const OPT_HINT = "goals: `<output> min|max|target <expr> [weight <w>]`, separated by `;`. " ++
    "vary: docs variables (their bounds apply).";

fn optimizer(p: P, d: *const Document, r: usize) Error!void {
    assert(r < d.optimizes.len);
    const o = try d.record(p.a, .at(.optimizes, @intCast(r)));
    const id = try p.f("cell.opt.{d}", .{r});
    const blk = try p.block(id);
    try p.title(try p.f("{s}.title", .{id}), blk, try p.f("optimize {s}", .{o.fields[0]}));
    const algo = ops.attrOf(&o, "algo") orelse "nelder-mead";
    try p.dropdown(try p.f("{s}.algo", .{id}), "algo", algo, &ops.ALGOS, blk);
    const rows = [_][3][]const u8{
        .{ "goals", "goal", "; " },
        .{ "vary", "vary", " " },
        .{ "corners", "corner", " " },
        .{ "configs", "config", " " },
    };
    for (rows) |row| {
        var parts: std.ArrayList([]const u8) = .empty;
        for (o.attrs) |at| {
            if (!std.mem.eql(u8, at.key, row[1])) continue;
            try parts.append(p.a, try std.mem.join(p.a, " ", at.values));
        }
        const v = try std.mem.join(p.a, row[2], parts.items);
        try p.input(try p.f("{s}.{s}", .{ id, row[0] }), row[0], v, blk);
    }
    for ([_][]const u8{ "budget", "seed" }) |k| {
        try p.input(try p.f("{s}.{s}", .{ id, k }), k, ops.attrOf(&o, k) orelse "", blk);
    }
    try p.note(try p.f("{s}.hint", .{id}), OPT_HINT);
    try p.act(try p.f("{s}.del", .{id}), "Delete optimizer", "cell.delete", "", blk);
}
