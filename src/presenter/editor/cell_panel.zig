//! The cell settings panel as ui records: the active document's header attributes, pins, params and
//! impls (with their bodies), the pending port sync's diff, and a bench's outputs, specs and
//! optimizers, each field a node whose id names its target (`interactor/commands/cell_ops.zig`
//! decodes it). Under the plugin-declared `cell.page`, or `remove cell.pane` while the tab hides
//! it.
//!
//! Texts are ASCII (the view's bundled font draws nothing else): the arrows and dots are `Up`,
//! `Down`, `-`, `->`. Pure: tables in, records out; the only errors are the writer's and the
//! allocator's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const doc = @import("../../entity/doc/doc.zig");
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const ops = editor.cell_ops;
const sync_ops = editor.sync_ops;
const Editor = editor.Editor;
const Document = doc.Document;

/// A presenter's error: the writer's or the allocator's.
pub const Error = Writer.Error || Allocator.Error;

/// The sink and the arena every row of the panel shares.
const P = struct {
    w: *Writer,
    a: Allocator,

    fn f(p: P, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(p.a, fmt, args);
    }

    fn node(p: P, id: []const u8, kind: []const u8, parent: []const u8) Error!void {
        try rec.node(p.w, id, kind, parent);
    }

    fn attr(p: P, key: []const u8, value: []const u8) Error!void {
        try rec.attr(p.w, key, value);
    }

    fn section(p: P, id: []const u8, heading: []const u8) Error!void {
        assert(std.mem.startsWith(u8, id, "cell.s."));
        try p.node(id, "label", "cell.page");
        try p.attr("label", heading);
        try p.attr("style", "cell-section");
    }

    fn note(p: P, id: []const u8, text: []const u8) Error!void {
        try p.node(id, "label", "cell.page");
        try p.attr("label", text);
        try p.attr("style", "docs-hint");
    }

    /// A block panel `id` under the page.
    fn block(p: P, id: []const u8) Error![]const u8 {
        try p.node(id, "panel", "cell.page");
        try p.attr("style", "cell-block");
        return id;
    }

    fn title(p: P, id: []const u8, parent: []const u8, text: []const u8) Error!void {
        try p.node(id, "label", parent);
        try p.attr("label", text);
        try p.attr("style", "cell-title");
    }

    /// A `key  [value]` row: Enter submits `cell.set` with the typed text.
    fn input(p: P, id: []const u8, key: []const u8, v: []const u8, parent: []const u8) Error!void {
        assert(std.mem.startsWith(u8, id, "cell."));
        const row = try p.f("{s}.row", .{id});
        try p.node(row, "panel", parent);
        try p.attr("style", "cell-row");
        try p.node(try p.f("{s}.key", .{id}), "label", row);
        try p.attr("label", key);
        try p.attr("style", "cell-key");
        try p.node(id, "text_input", row);
        try p.attr("value", v);
        try p.attr("command", "cell.set");
        try p.attr("style", "cell-input");
    }

    /// A `key  [choice v]` row: each choice item runs `cell.set` from id `<id>=<choice>`.
    fn dropdown(
        p: P,
        id: []const u8,
        key: []const u8,
        cur: []const u8,
        ch: []const []const u8,
        par: []const u8,
    ) Error!void {
        assert(ch.len > 0);
        const row = try p.f("{s}.row", .{id});
        try p.node(row, "panel", par);
        try p.attr("style", "cell-row");
        try p.node(try p.f("{s}.key", .{id}), "label", row);
        try p.attr("label", key);
        try p.attr("style", "cell-key");
        try p.node(id, "dropdown", row);
        try p.attr("label", if (cur.len == 0) "(none)" else cur);
        try p.attr("style", "cell-input");
        for (ch) |c| {
            try p.node(try p.f("{s}={s}", .{ id, c }), "item", id);
            try p.attr("label", c);
            try p.attr("command", "cell.set");
            try p.attr("checked", if (std.mem.eql(u8, c, cur)) "1" else "0");
        }
    }

    fn button(
        p: P,
        id: []const u8,
        label: []const u8,
        cmd: []const u8,
        tip: []const u8,
        par: []const u8,
    ) Error!void {
        assert(std.mem.startsWith(u8, id, "cell."));
        try p.node(id, "button", par);
        try p.attr("label", label);
        try p.attr("command", cmd);
        if (tip.len > 0) try p.attr("tooltip", tip);
    }

    fn bar(p: P, id: []const u8, parent: []const u8) Error!void {
        try p.node(id, "panel", parent);
        try p.attr("style", "cell-bar");
    }
};

/// Appends the cell panel (or its removal) to `w`.
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const h, _ = e.active() orelse return w.writeAll("remove cell.pane\n");
    const d = e.project.doc(h) orelse return w.writeAll("remove cell.pane\n");
    if (!editor.work_cmd.onScreen(e, .settings)) return w.writeAll("remove cell.pane\n");
    const p: P = .{ .w = w, .a = a };
    const cellish = d.kind == .shprim or d.kind == .shcomp;
    const impls = try ops.names(a, d, .impls);
    try p.section("cell.s.hdr", "Cell");
    try header(p, d, cellish, impls);
    if (d.kind == .shbench) try benchSections(p, d);
    if (!cellish) return;
    assert(d.kind != .shbench);
    try pins(p, d);
    try params(p, d);
    try implRows(p, d, impls, e.cell.pending(e, h));
}

fn header(p: P, d: *const Document, cellish: bool, impls: []const []const u8) Error!void {
    const keys: []const []const u8 = if (cellish)
        &.{ "doc", "category", "prefix" }
    else if (d.kind == .shbench)
        &.{ "doc", "category", "corner", "config" }
    else
        &.{ "doc", "category" };
    for (keys) |k| {
        try p.input(try p.f("cell.hdr.{s}", .{k}), k, d.headerValue(k) orelse "", "cell.page");
    }
    if (cellish and impls.len > 1) {
        const cur = d.headerValue("default") orelse "";
        try p.dropdown("cell.hdr.default", "default", cur, impls, "cell.page");
    }
}

fn pins(p: P, d: *const Document) Error!void {
    try p.section("cell.s.pins", "Pins (file order = port order)");
    for (0..d.pins.len) |r| {
        const pin = try d.record(p.a, .at(.pins, @intCast(r)));
        const blk = try p.block(try p.f("cell.pin.{d}", .{r}));
        const id = try p.f("cell.pin.{d}", .{r});
        try p.input(try p.f("{s}.name", .{id}), "name", pin.fields[0], blk);
        try p.dropdown(try p.f("{s}.dir", .{id}), "dir", pin.fields[1], &ops.PIN_DIRS, blk);
        const dom = ops.attrOf(&pin, "domain") orelse "analog";
        try p.dropdown(try p.f("{s}.domain", .{id}), "domain", dom, &ops.PIN_DOMAINS, blk);
        const bar = try p.f("{s}.bar", .{id});
        try p.bar(bar, blk);
        try p.button(try p.f("{s}.up", .{id}), "Up", "cell.pin_up", "Earlier port", bar);
        try p.button(try p.f("{s}.down", .{id}), "Down", "cell.pin_down", "Later port", bar);
    }
    if (d.pins.len == 0) try p.note("cell.pins.none", "No pins: draw them in the Symbol view.");
}

fn params(p: P, d: *const Document) Error!void {
    assert(d.params.len <= 1 << 8);
    try p.section("cell.s.params", "Parameters");
    for (0..d.params.len) |r| {
        const pr = try d.record(p.a, .at(.params, @intCast(r)));
        const id = try p.f("cell.param.{d}", .{r});
        const blk = try p.block(id);
        try p.input(try p.f("{s}.name", .{id}), "name", pr.fields[0], blk);
        const default = if (pr.fields.len > 1) pr.fields[1] else "";
        try p.input(try p.f("{s}.default", .{id}), "default", default, blk);
        const kind = ops.attrOf(&pr, "kind") orelse "number";
        try p.dropdown(try p.f("{s}.kind", .{id}), "kind", kind, &ops.PARAM_KINDS, blk);
        for (ops.PARAM_ATTRS) |k| {
            const v = if (pr.findAttr(k)) |at| try std.mem.join(p.a, " ", at.values) else "";
            try p.input(try p.f("{s}.{s}", .{ id, k }), k, v, blk);
        }
        try p.button(try p.f("{s}.del", .{id}), "Delete parameter", "cell.delete", "", blk);
    }
    try p.button("cell.add_param", "+ Parameter", "cell.add_param", "Add a parameter", "cell.page");
}

fn implRows(
    p: P,
    d: *const Document,
    impls: []const []const u8,
    sync: ?editor.cell_cmd.PortSync,
) Error!void {
    assert(impls.len == d.impls.len);
    try p.section("cell.s.impls", "Implementations");
    for (impls, 0..) |name, r| {
        const im = try d.record(p.a, .at(.impls, @intCast(r)));
        const lang = if (im.fields.len > 1) im.fields[1] else "";
        const id = try p.f("cell.impl.{d}", .{r});
        const blk = try p.block(id);
        try p.title(try p.f("{s}.title", .{id}), blk, try p.f("{s} - {s}", .{ name, lang }));
        if (!std.mem.eql(u8, lang, "schematic")) {
            try leafImpl(p, d, .{ .name = name, .rec = &im, .id = id, .blk = blk });
            if (sync) |s| if (s.impl_row == r) {
                const plan = (try sync_ops.syncOps(p.a, d, s.ports)).plan;
                try syncRows(p, plan, s.ports, blk);
            };
        }
        try p.button(try p.f("{s}.del", .{id}), "Delete implementation", "cell.delete", "", blk);
    }
    try p.bar("cell.add_impl", "cell.page");
    const labels = [_][]const u8{ "+ Schematic", "+ SPICE", "+ Verilog-A", "+ Verilog" };
    for (ops.ADD_LANGS, labels) |l, label| {
        if ((try ops.addImplOps(p.a, d, l[0])) == .err) continue;
        const id = try p.f("cell.add_impl.{s}", .{l[0]});
        try p.button(id, label, "cell.add_impl", "", "cell.add_impl");
    }
}

/// One impl's identity in the panel.
const Impl = struct {
    name: []const u8,
    rec: *const doc.RecordBuf,
    id: []const u8,
    blk: []const u8,
};

/// A leaf impl's model, file, dialect templates, body and its port buttons.
fn leafImpl(p: P, d: *const Document, im: Impl) Error!void {
    assert(im.id.len > 0);
    const model = ops.attrOf(im.rec, "model") orelse "";
    try p.input(try p.f("{s}.model", .{im.id}), "model", model, im.blk);
    const file = ops.attrOf(im.rec, "file") orelse "";
    try p.input(try p.f("{s}.file", .{im.id}), "file", file, im.blk);
    for (ops.DIALECTS) |dia| {
        var v: []const u8 = "";
        for (im.rec.attrs) |at| {
            const mine = std.mem.eql(u8, at.key, "format") and at.values.len > 1;
            if (mine and std.mem.eql(u8, at.values[0], dia)) v = at.values[1];
        }
        const id = try p.f("{s}.format.{s}", .{ im.id, dia });
        try p.input(id, try p.f("format {s}", .{dia}), v, im.blk);
    }
    try p.node(try p.f("{s}.body", .{im.id}), "text_area", im.blk);
    try p.attr("value", try ops.bodyText(p.a, d, im.name));
    try p.attr("command", "cell.set");
    try p.attr("tooltip", "Definition text (Verilog-A, Verilog, SPICE); Enter applies, " ++
        "Shift+Enter a new line");
    try p.attr("style", "cell-body");
    if (try ops.bodyRow(p.a, d, im.name) == null) return;
    const bar = try p.f("{s}.ports", .{im.id});
    try p.bar(bar, im.blk);
    const tip = "Make the pins match the body's port list (shows the changes first)";
    const sync = try p.f("{s}.sync", .{im.id});
    try p.button(sync, "Sync pins from ports", "cell.sync_ports", tip, bar);
    const tip2 = "Regenerate the symbol (pins, box, labels) from the body's ports";
    const sym = try p.f("{s}.symbol", .{im.id});
    try p.button(sym, "Symbol from ports", "cell.symbol_from_ports", tip2, bar);
}

/// The pending sync's diff rows and its Apply / Cancel buttons, under `parent`.
fn syncRows(
    p: P,
    plan: sync_ops.Plan,
    ports: []const sync_ops.Port,
    parent: []const u8,
) Error!void {
    assert(ports.len <= 1 << 12);
    var k: usize = 0;
    if (plan.isEmpty()) try syncRow(p, &k, "Pins already match the ports.", "docs-hint", parent);
    for (plan.add) |x| {
        const text = try p.f("+ pin {s} {s}", .{ x.name, x.dir.asStr() });
        try syncRow(p, &k, text, "check-info", parent);
    }
    for (plan.remove) |n| try syncRow(p, &k, try p.f("- pin {s}", .{n}), "check-error", parent);
    for (plan.redir) |x| {
        const text = try p.f("pin {s}: {s} -> {s}", .{ x.name, x.from.asStr(), x.to.asStr() });
        try syncRow(p, &k, text, "check-warning", parent);
    }
    if (plan.reorder) {
        var order: std.ArrayList(u8) = .empty;
        for (ports) |x| try order.print(p.a, " {s}", .{x.name});
        try syncRow(p, &k, try p.f("order:{s}", .{order.items}), "check-warning", parent);
    }
    try p.bar("cell.sync.bar", parent);
    if (!plan.isEmpty()) {
        const tip = "Apply these pin changes (one undo)";
        try p.button("cell.sync.apply", "Apply", "cell.sync_apply", tip, "cell.sync.bar");
    }
    const tip = "Leave the pins as they are";
    try p.button("cell.sync.cancel", "Cancel", "cell.sync_cancel", tip, "cell.sync.bar");
}

fn syncRow(p: P, k: *usize, text: []const u8, style: []const u8, parent: []const u8) Error!void {
    try p.node(try p.f("cell.sync.{d}", .{k.*}), "label", parent);
    try p.attr("label", text);
    try p.attr("style", style);
    k.* += 1;
}

/// The bench's own SPICE text, a block each: what drives the circuit and what is simulated.
fn codeBlocks(p: P, d: *const Document) Error!void {
    try p.section("cell.s.code", "Sources and analyses");
    try p.note("cell.code.hint", "SPICE text that goes into the netlist as it is written.");
    for (0..d.codes.len) |r| {
        const c = try d.record(p.a, .at(.codes, @intCast(r)));
        const id = try p.f("cell.code.{d}", .{r});
        const blk = try p.block(id);
        try p.input(try p.f("{s}.name", .{id}), "name", c.fields[0], blk);
        try p.node(try p.f("{s}.text", .{id}), "text_area", blk);
        try p.attr("value", try std.mem.join(p.a, "\n", c.verbatim));
        try p.attr("command", "cell.set");
        try p.attr("tooltip", "Enter applies, Shift+Enter a new line");
        try p.attr("style", "cell-body");
        try p.button(try p.f("{s}.del", .{id}), "Delete block", "cell.delete", "", blk);
    }
    try p.bar("cell.add.code", "cell.page");
    for (ops.CODE) |c| {
        const id = try p.f("cell.add.code.{s}", .{c[0]});
        try p.button(id, try p.f("+ {s}", .{c[1]}), "cell.add_bench", c[2], "cell.add.code");
    }
}

/// The analyses, Outputs, Specs and Optimizers sections of a `.shbench`.
fn benchSections(p: P, d: *const Document) Error!void {
    assert(d.kind == .shbench);
    try codeBlocks(p, d);
    try p.section("cell.s.output", "Outputs (one number per job)");
    for (0..d.outputs.len) |r| {
        const o = try d.record(p.a, .at(.outputs, @intCast(r)));
        const id = try p.f("cell.output.{d}", .{r});
        const blk = try p.block(id);
        try p.input(try p.f("{s}.name", .{id}), "name", o.fields[0], blk);
        const ex = if (o.fields.len > 1) o.fields[1] else "";
        try p.input(try p.f("{s}.expr", .{id}), "expr", ex, blk);
        try p.input(try p.f("{s}.unit", .{id}), "unit", ops.attrOf(&o, "unit") orelse "", blk);
        try p.button(try p.f("{s}.del", .{id}), "Delete output", "cell.delete", "", blk);
    }
    const out_tip = "Add an output expression";
    try p.button("cell.add.output", "+ Output", "cell.add_bench", out_tip, "cell.page");
    try p.section("cell.s.spec", "Specs");
    for (0..d.specs.len) |r| {
        const s = try d.record(p.a, .at(.specs, @intCast(r)));
        const id = try p.f("cell.spec.{d}", .{r});
        const blk = try p.block(id);
        try p.title(try p.f("{s}.title", .{id}), blk, s.fields[0]);
        for ([_][]const u8{ "min", "max" }) |k| {
            try p.input(try p.f("{s}.{s}", .{ id, k }), k, ops.attrOf(&s, k) orelse "", blk);
        }
        try p.button(try p.f("{s}.del", .{id}), "Delete spec", "cell.delete", "", blk);
    }
    const spec_tip = "Add a spec for an output without one";
    try p.button("cell.add.spec", "+ Spec", "cell.add_bench", spec_tip, "cell.page");
    try p.section("cell.s.opt", "Optimizers");
    for (0..d.optimizes.len) |r| try optimizer(p, d, r);
    const opt_tip = "Add an optimizer setup";
    try p.button("cell.add.opt", "+ Optimizer", "cell.add_bench", opt_tip, "cell.page");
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
    try p.button(try p.f("{s}.del", .{id}), "Delete optimizer", "cell.delete", "", blk);
}
