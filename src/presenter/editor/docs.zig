//! The docs page as ui records: one `docs.b.<row>` panel per block of the active document under the
//! plugin-declared `docs.page`, or `remove docs.pane` while the tab hides it.
//!
//! A prose block is its rendered segments (prose nodes and ```plot slots) or, with the source
//! toggle, its verbatim text in a fence; one open in the editor is a `text_area` with its live
//! preview. A var block is `name = [expr] = value unit` with the value elab computed for it, its
//! bound status and the `unverified` mark. The view draws the Markdown, math and images of a prose
//! node (`view/gui/prose.zig`). ponytail: a plot slot always says "no results yet". Pure: tables
//! in, records out; the only errors are the writer's and the allocator's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const doc = @import("../../entity/doc/doc.zig");
const editor = @import("../../interactor/commands/editor.zig");
const elab = @import("../../entity/elab/elab.zig");
const expr = @import("../../entity/expr/expr.zig");
const wave = @import("../../entity/wave/wave.zig");
const rec = @import("records.zig");
const Editor = editor.Editor;
const docs_cmd = editor.docs_cmd;
const eval_text = editor.eval_text;

/// A presenter's error: the writer's or the allocator's.
pub const Error = Writer.Error || Allocator.Error;

/// Shown for a plot slot with no data.
const NO_RESULTS = "no results yet: run the bench to fill this graph";

/// One piece of a prose source after `splitPlots`.
pub const Segment = union(enum) { prose: []const u8, plot: []const u8 };

/// What the page's writers share: the sink, the arena, the document and its elab state.
const Page = struct {
    w: *Writer,
    a: Allocator,
    d: *const doc.Document,
    cell: ?*const elab.CellState,
    page: *const docs_cmd.Page,
    source: bool,

    fn id(p: Page, comptime f: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(p.a, f, args);
    }
};

/// Appends the docs page (or its removal) to `w`.
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const h, _ = e.active() orelse return w.writeAll("remove docs.pane\n");
    const d = e.project.doc(h) orelse return w.writeAll("remove docs.pane\n");
    if (!editor.work_cmd.onScreen(e, .docs)) return w.writeAll("remove docs.pane\n");
    const t = &e.session.tabs;
    const none: docs_cmd.Page = .{};
    const own = e.page.doc != null and e.page.doc.?.eql(h);
    const p: Page = .{
        .w = w,
        .a = a,
        .d = d,
        .cell = e.elab.current(e),
        .page = if (own) &e.page else &none,
        .source = t.tabs.items[t.active].docs_source,
    };
    const kinds = d.doc_blocks.items(.kind);
    assert(kinds.len <= 1 << 12);
    if (kinds.len == 0) {
        try rec.node(w, "docs.empty", "label", "docs.page");
        try rec.attr(w, "label", "No docs yet: + Text adds a text block, + Var a variable.");
        try rec.attr(w, "style", "docs-hint");
    }
    var v: usize = 0;
    for (kinds, 0..) |kind, r| {
        const id = try p.id("docs.b.{d}", .{r});
        try rec.node(w, id, "panel", "docs.page");
        const sel = p.page.sel != null and p.page.sel.? == r;
        try rec.attr(w, "style", if (sel) "docs-block-sel" else "docs-block");
        switch (kind) {
            .prose => try proseBlock(p, id, @intCast(r)),
            .@"var" => {
                try varRow(p, id, r, v);
                v += 1;
            },
            else => {},
        }
    }
    const on = p.source;
    try w.print("set docs.source label {s}\n", .{if (on) "Source" else "Rendered"});
    try w.print("set docs.source style {s}\n", .{if (on) "docs-toggle-on" else "docs-toggle"});
    try w.print("set docs.source checked {d}\n", .{@intFromBool(on)});
    assert(v <= kinds.len); // vars are a subset of the blocks
}

fn proseBlock(p: Page, id: []const u8, row: u32) Error!void {
    const w = p.w;
    assert(docs_cmd.kindOf(p.d, row) == .prose);
    if (p.page.editing != null and p.page.editing.? == row) {
        return editing(p, id, row);
    }
    const text = try docs_cmd.proseText(p.a, p.d, row);
    if (p.source) return sourceNode(p, id, text);
    const parts = try splitPlots(p.a, text);
    if (parts.len == 0) {
        try rec.node(w, try p.id("{s}.0", .{id}), "prose", id);
        try rec.attr(w, "value", "*(empty text block: click to edit)*");
        try rec.attr(w, "command", "docs.edit");
    }
    for (parts, 0..) |part, k| {
        const pid = try p.id("{s}.{d}", .{ id, k });
        switch (part) {
            .prose => |src| {
                try rec.node(w, pid, "prose", id);
                try rec.attr(w, "value", std.mem.trimEnd(u8, src, " \t\r\n"));
                try rec.attr(w, "command", "docs.edit");
            },
            .plot => |ex| try plotSlot(p, pid, id, ex),
        }
    }
}

/// A plot slot: its expression and why it is empty.
fn plotSlot(p: Page, pid: []const u8, parent: []const u8, ex: []const u8) Error!void {
    const w = p.w;
    assert(pid.len > parent.len);
    try rec.panel(w, pid, parent, "docs-plot");
    try rec.node(w, try p.id("{s}.expr", .{pid}), "label", pid);
    try rec.attr(w, "label", try p.id("plot  {s}", .{ex}));
    try rec.node(w, try p.id("{s}.none", .{pid}), "label", pid);
    try rec.attr(w, "label", NO_RESULTS);
    try rec.attr(w, "style", "docs-hint");
}

/// The open editor of block `id`, its live preview and the hint.
fn editing(p: Page, id: []const u8, row: u32) Error!void {
    const w = p.w;
    assert(p.page.editing.? == row);
    const typed = p.page.typed.items;
    var buf: [32]u8 = undefined;
    try rec.node(w, docs_cmd.editorId(&buf, row), "text_area", id);
    try rec.attr(w, "value", typed);
    try rec.attr(w, "command", "docs.prose_ok");
    try rec.attr(w, "input", "field.typed");
    try rec.node(w, try p.id("{s}.preview.cap", .{id}), "label", id);
    try rec.attr(w, "label", "Preview");
    try rec.attr(w, "style", "docs-preview-cap");
    try rec.node(w, try p.id("{s}.preview", .{id}), "prose", id);
    const shown = std.mem.trimEnd(u8, typed, " \t\r\n");
    const blank = std.mem.trim(u8, shown, " \t\r\n").len == 0;
    try rec.attr(w, "value", if (blank) "*(empty: applying deletes this block)*" else shown);
    try rec.attr(w, "style", "docs-preview");
    try rec.node(w, try p.id("{s}.hint", .{id}), "label", id);
    try rec.attr(w, "label", "Markdown with $math$. Ctrl+Enter or a click elsewhere applies, " ++
        "Escape drops it");
    try rec.attr(w, "style", "docs-hint");
}

/// A prose block as its source: the text inside a fence it does not use.
fn sourceNode(p: Page, id: []const u8, text0: []const u8) Error!void {
    const w = p.w;
    try rec.node(w, try p.id("{s}.0", .{id}), "prose", id);
    try rec.attr(w, "command", "docs.edit");
    try rec.attr(w, "style", "docs-source");
    const text = std.mem.trimEnd(u8, text0, " \t\r\n");
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        return rec.attr(w, "value", "*(empty text block: click to edit)*");
    }
    // ponytail: a block using both ``` and ~~~ fences shows the rest rendered; a longer
    // fence than the text's longest run lifts that ceiling.
    var fenced = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        fenced = fenced or std.mem.startsWith(u8, std.mem.trimStart(u8, l, " \t"), "~~~");
    }
    const fence = if (fenced) "```" else "~~~";
    try rec.attr(w, "value", try p.id("{s}\n{s}\n{s}", .{ fence, text, fence }));
}

/// A var row: `name = [expr] = value unit` plus the bound and marks.
fn varRow(p: Page, id: []const u8, row: usize, v: usize) Error!void {
    const w = p.w;
    assert(row < p.d.doc_blocks.len);
    const d = p.d;
    const f = d.doc_blocks.items(.fields)[row];
    const name = d.strings.get(f[0]);
    const attrs = d.doc_blocks.items(.attrs)[row];
    const row_id = try p.id("{s}.row", .{id});
    try rec.panel(w, row_id, id, "docs-var");
    try rec.attr(w, "command", "docs.select"); // a click beside its fields
    try field(p, .{ id, row_id, "name", "docs-var-name" }, name);
    if (attr(d, attrs, "doc")) |help| try rec.attr(w, "tooltip", help);
    try rec.node(w, try p.id("{s}.eq", .{id}), "label", row_id);
    try rec.attr(w, "label", "=");
    try field(p, .{ id, row_id, "expr", "docs-expr" }, d.strings.get(f[1]));
    try varValue(p, id, row_id, .{ .name = name, .attrs = attrs, .v = v });
    if (p.page.sel == null or p.page.sel.? != row) return;
    const more = try p.id("{s}.more", .{id});
    try rec.panel(w, more, id, "docs-var");
    for (docs_cmd.ATTRS) |x| {
        const word = @tagName(x[0]);
        try rec.node(w, try p.id("{s}.{s}.l", .{ id, word }), "label", more);
        try rec.attr(w, "label", x[1]);
        try rec.attr(w, "style", "docs-hint");
        const class = if (x[0] == .doc) "docs-expr" else "docs-attr";
        try field(p, .{ id, more, word, class }, attr(d, attrs, word) orelse "");
    }
}

/// A field of a var row: `(the block's id, its parent, what it is, its class)`.
fn field(p: Page, at: [4][]const u8, value: []const u8) Error!void {
    const w = p.w;
    try rec.node(w, try p.id("{s}.{s}", .{ at[0], at[2] }), "text_input", at[1]);
    try rec.attr(w, "value", value);
    try rec.attr(w, "command", "docs.var_ok");
    try rec.attr(w, "input", "field.typed");
    try rec.attr(w, "style", at[3]);
}

/// The value elab computed for a var, its bound and marks, in its row.
fn varValue(
    p: Page,
    id: []const u8,
    row_id: []const u8,
    x: struct { name: []const u8, attrs: doc.Span, v: usize },
) Error!void {
    const w = p.w;
    const name, const attrs, const v = .{ x.name, x.attrs, x.v };
    const c = p.cell orelse return;
    const g = &c.graph;
    if (v >= g.var_name.items.len) return;
    if (!std.mem.eql(u8, c.names.get(g.var_name.items[v]), name)) return;
    const node = g.params + v;
    if (node >= g.vals.items.len) return;
    const val = g.vals.items[node];
    const shown = try valueLine(p, val, attrs);
    try rec.node(w, try p.id("{s}.val", .{id}), "label", row_id);
    try rec.attr(w, "label", shown.text);
    try rec.attr(w, "style", if (shown.ok) "docs-value" else "docs-value-bad");
    if (node < g.unverified.items.len and g.unverified.items[node]) {
        try rec.node(w, try p.id("{s}.unverified", .{id}), "label", row_id);
        try rec.attr(w, "label", "unverified (cached; plugin not loaded)");
        try rec.attr(w, "style", "docs-unverified");
        try rec.attr(w, "tooltip", UNVERIFIED_WHY);
    }
}

const UNVERIFIED_WHY = "The plugin this value needs is missing; " ++
    "the value stored in the file is shown";

/// A var's value as the row shows it, and whether it is inside its bounds.
const Line = struct { text: []const u8, ok: bool };

fn valueLine(p: Page, val: elab.Val, attrs: doc.Span) Allocator.Error!Line {
    const c = p.cell.?;
    assert(attrs.end() <= p.d.pool.attr_key.items.len);
    switch (val) {
        .err => |e| {
            const t = try p.id("{s} {s}", .{ @tagName(e.code), c.names.get(e.msg) });
            return .{ .text = t, .ok = false };
        },
        .upstream => return .{ .text = "(an input has an error)", .ok = false },
        else => {},
    }
    const unit = attr(p.d, attrs, "unit") orelse "";
    const shown = try eval_text.shown(p.a, val.value(&c.names).?, unit);
    const lo, const hi = .{ attr(p.d, attrs, "min"), attr(p.d, attrs, "max") };
    const why = try boundStatus(p.a, c, val, lo, hi) orelse {
        return .{ .text = try p.id("= {s}", .{shown}), .ok = true };
    };
    return .{ .text = try p.id("= {s}  ({s})", .{ shown, why }), .ok = false };
}

fn attr(d: *const doc.Document, span: doc.Span, key: []const u8) ?[]const u8 {
    const vals = d.pool.findAttr(&d.strings, span, key) orelse return null;
    return if (vals.len == 0) null else d.strings.get(vals[0]);
}

/// Bound status of a var against its `min`/`max` (expressions in the cell scope): null when inside,
/// else why not.
fn boundStatus(
    a: Allocator,
    c: *const elab.CellState,
    val: elab.Val,
    min: ?[]const u8,
    max: ?[]const u8,
) Allocator.Error!?[]const u8 {
    const x = val.asF64() orelse return null;
    const bounds = [_]struct { ?[]const u8, bool }{ .{ min, true }, .{ max, false } };
    for (bounds) |bnd| {
        const src = bnd[0] orelse continue;
        const b = try evalIn(a, c, src) orelse
            return try std.fmt.allocPrint(a, "bound `{s}` does not evaluate", .{src});
        if ((bnd[1] and x < b) or (!bnd[1] and x > b)) {
            var buf: [wave.si_max]u8 = undefined;
            const which = if (bnd[1]) "below min" else "above max";
            return try std.fmt.allocPrint(a, "{s} {s}", .{ which, wave.formatSi(&buf, b, 4) });
        }
    }
    return null;
}

/// Evaluates a scalar expression over the cell's scope; null when it is no number.
fn evalIn(a: Allocator, c: *const elab.CellState, src: []const u8) Allocator.Error!?f64 {
    assert(src.len > 0);
    var d: expr.Diag = .init(a);
    const v = eval_text.eval(a, a, c, src, elab.no_funcs, &d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return null,
    };
    return switch (v) {
        .num => |x| x,
        .int => |i| @floatFromInt(i),
        else => null,
    };
}

/// Splits `src` at
/// ```plot fences, so the page puts a graph where the fence is and renders the text around it as
/// prose. An unclosed fence runs to the end; whitespace-only prose between fences is dropped (the
/// `markdown::split_plots`).
fn splitPlots(a: Allocator, src: []const u8) Allocator.Error![]const Segment {
    assert(src.len < 1 << 24);
    var out: std.ArrayList(Segment) = .empty;
    var from: usize = 0;
    var at: usize = 0;
    var fence: ?struct { plot: bool, body: usize } = null;
    while (at < src.len) {
        const start = at;
        const nl = std.mem.indexOfScalarPos(u8, src, at, '\n');
        at = if (nl) |i| i + 1 else src.len;
        const t = std.mem.trim(u8, src[start..at], " \t\r\n");
        const is_fence = std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~");
        if (fence) |f| {
            if (!is_fence) continue;
            if (f.plot) {
                try out.append(a, .{ .plot = std.mem.trim(u8, src[f.body..start], " \t\r\n") });
                from = at;
            }
            fence = null;
        } else if (is_fence) {
            const plot = std.mem.eql(u8, std.mem.trim(u8, t[3..], " \t"), "plot");
            if (plot) try pushProse(a, &out, src[from..start]);
            fence = .{ .plot = plot, .body = at };
        }
    }
    if (fence) |f| if (f.plot) {
        try out.append(a, .{ .plot = std.mem.trim(u8, src[f.body..], " \t\r\n") });
        from = src.len;
    };
    try pushProse(a, &out, src[from..]);
    return out.items;
}

fn pushProse(a: Allocator, out: *std.ArrayList(Segment), s: []const u8) Allocator.Error!void {
    if (std.mem.trim(u8, s, " \t\r\n").len > 0) try out.append(a, .{ .prose = s });
}

test "plots split the prose around them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parts = try splitPlots(arena.allocator(), "# T\n\n```plot\nv(out)\n```\nafter\n");
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("v(out)", parts[1].plot);
    try std.testing.expectEqualStrings("after\n", parts[2].prose);
    const open = try splitPlots(arena.allocator(), "x\n```plot\nv(a)");
    try std.testing.expectEqualStrings("v(a)", open[1].plot);
    try std.testing.expectEqual(@as(usize, 0), (try splitPlots(arena.allocator(), "  \n")).len);
}
