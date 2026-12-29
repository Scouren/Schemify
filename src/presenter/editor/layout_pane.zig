//! The Layout view as ui records: its head (the file, the kit, the probed net, Open in KLayout, the
//! baseline), the picture, and under it one line with the four checks and what each last said. A
//! click on a check opens its list under the line: the program that runs it, a link to Settings
//! (Layout) or Choose a tool, Run, the ideal parts' notice and the results. Rows run the `layout.*`
//! commands and `layout.pick` (a net row cross-probes the schematic and the layout); the view's own
//! controls are `layout.field` on their node. A geometry review takes the head's place while it is
//! open. Pure: the workspace tables in (`e.layout.b`), records out; the only errors are the
//! writer's and the allocator's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const editor = @import("../../interactor/commands/editor.zig");
const layout = @import("../../interactor/layout/layout.zig");
const rec = @import("records.zig");
const work = @import("work.zig");
const label = rec.label;
const panel = rec.panel;
const Editor = editor.Editor;
const workspace = layout.workspace;

/// A presenter's error: the writer's or the allocator's.
pub const Error = Writer.Error || Allocator.Error;
/// Per-net capacitance rows the PEX list shows.
const CAPS_SHOWN: usize = 16;
/// Lines of what differs the LVS list shows.
const DIFFERS_SHOWN: usize = 24;
/// Ideal parts a notice names before it says `, …`.
const NOTICE_NAMES: usize = 8;

/// The view under `work` (`kit`: the project's kit name; empty: none).
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor, kit: []const u8) Error!void {
    const b = &e.layout.b;
    assert(b.shown.rows.len <= layout.summary.LIST_MAX);
    const start = w.end;
    try panel(w, "layout.view", "work", "lay-area");
    // Open, the line and its list are the lower half of a split, which the divider sizes.
    const body = if (b.open) "layout.split" else "layout.view";
    if (b.open) {
        try rec.node(w, "layout.split", "split", "layout.view");
        try rec.attr(w, "style", "lay-split");
    }
    try rec.node(w, "layout.canvas", "canvas", body);
    if (e.layout.review == null) try title(w, a, e, kit);
    if (b.preview.flat == null and e.layout.review == null) try nothing(w, e);
    const under = if (b.open) "layout.box" else body;
    if (b.open) try panel(w, "layout.box", body, "lay-box");
    if (e.layout.review) |*r| try review(w, a, r, under);
    try line(w, a, b, under);
    if (!b.open) return;
    try list(w, a, b);
    assert(w.end > start);
}

/// What stands in the picture's place: why there is none, and where one would come from.
fn nothing(w: *Writer, e: *const Editor) Error!void {
    try panel(w, "layout.none", "layout.canvas", "lay-none");
    try rec.attr(w, "value", "middle");
    const lacks = editor.work_cmd.missing(e, .layout);
    const why = lacks orelse if (e.layout.b.shown.gds.len > 0)
        "This layout does not read"
    else
        "No layout of this cell yet";
    try label(w, "layout.none.why", "layout.none", why, "lay-none-why");
    if (lacks != null) return;
    const from = "Ask the agent in the chat to draw one";
    try label(w, "layout.none.from", "layout.none", from, "lay-none-from");
}

/// The head, in the picture's top corners: at the left the file and the kit, the probed net, at
/// the right what opens or keeps the file.
/// The file's name gives way; a narrow half shows the probed net in its place, and a short button
/// whose tooltip names the kit.
fn title(w: *Writer, a: Allocator, e: *const Editor, kit: []const u8) Error!void {
    const b = &e.layout.b;
    const s = &b.shown;
    assert(e.layout.review == null);
    assert(s.gds.len == 0 or s.block.len > 0);
    try panel(w, "layout.top", "layout.canvas", "lay-top");
    try rec.attr(w, "value", "top");
    try panel(w, "layout.head", "layout.top", "lay-chip");
    const file = std.fs.path.basename(s.gds);
    const name = if (file.len == 0) "Layout" else file;
    const narrow = work.tight(e);
    if (!narrow or b.net.len == 0) try label(w, "layout.file", "layout.head", name, "lay-file");
    if (kit.len > 0 and !narrow) try label(w, "layout.kit", "layout.head", kit, "lay-mono");
    if (b.net.len > 0) {
        const net = try std.fmt.allocPrint(a, "net {s}", .{b.net.get()});
        try label(w, "layout.net", "layout.head", net, "lay-net");
    }
    try panel(w, "layout.top.gap", "layout.top", "spacer");
    try panel(w, "layout.tools", "layout.top", "lay-chip");
    const none: ?[]const u8 = if (s.gds.len == 0) "there is no layout to open yet" else null;
    const of = if (narrow and kit.len > 0) try std.fmt.allocPrint(a, " ({s})", .{kit}) else "";
    const what = "The GDS in your KLayout{s}, the probed net marked";
    const help = try std.fmt.allocPrint(a, what, .{of});
    const open = if (narrow) "KLayout" else "Open in KLayout";
    try button(w, "layout.open", "layout.tools", .{ open, "layout.open" }, none, help);
    try rec.attr(w, "style", "lay-button");
    if (s.gds.len == 0) return;
    try rec.node(w, "layout.more", "dropdown", "layout.tools");
    try rec.attr(w, "label", "Compare");
    try rec.attr(w, "style", "lay-button");
    try rec.attr(w, "tooltip", "What changed in the saved file since a baseline you keep");
    try fieldItem(w, "layout.review.capture", "Capture baseline", false);
    const kept = e.layout.baseline_path.len > 0;
    try fieldItem(w, "layout.review.compare", "Compare with baseline", !kept);
}

/// A row of the head's menu: `layout.field` on node `id`.
fn fieldItem(w: *Writer, id: []const u8, name: []const u8, off: bool) Error!void {
    assert(id.len > 0);
    assert(name.len > 0);
    try rec.node(w, id, "item", "layout.more");
    try rec.attr(w, "label", name);
    try rec.attr(w, "command", "layout.field");
    if (off) try rec.attr(w, "disabled", "1");
}

/// The line under the picture: the four checks, each with what it last said, lit when its list is
/// open.
fn line(w: *Writer, a: Allocator, b: *const workspace.Bridge, parent: []const u8) Error!void {
    assert(b.tab < workspace.CHECKS.len);
    try panel(w, "layout.line", parent, "lay-line");
    try rec.node(w, "layout.fold", "button", "layout.line");
    try rec.attr(w, "label", if (b.open) "Fold" else "Open");
    try rec.attr(w, "icon", if (b.open) "M5 6.5 L8 9.5 L11 6.5" else "M6.5 5 L9.5 8 L6.5 11");
    try rec.attr(w, "command", "layout.field");
    try rec.attr(w, "style", "lay-fold");
    try rec.attr(w, "tooltip", if (b.open) "Fold the checks" else "Open the checks");
    for (workspace.CHECKS, 0..) |c, i| {
        const up = try std.ascii.allocUpperString(a, c);
        const said = try std.fmt.allocPrint(a, "{s} {s}", .{ up, try word(a, b, i) });
        try rec.node(w, try std.fmt.allocPrint(a, "layout.tab.{s}", .{c}), "button", "layout.line");
        try rec.attr(w, "label", said);
        try rec.attr(w, "command", "layout.field");
        try rec.attr(w, "checked", if (b.open and i == b.tab) "1" else "0");
        try rec.attr(w, "style", "lay-check");
    }
}

/// What check `i` last said, in a word: `3`, `ok`, `-` (never run), `old` (the layout or the
/// schematic changed since), `failed`, `?` (no verdict), `...` (running).
fn word(a: Allocator, b: *const workspace.Bridge, i: usize) Allocator.Error![]const u8 {
    assert(i < workspace.CHECKS.len);
    const names = [workspace.CHECKS.len][]const u8{ "DRC", "ERC", "LVS", "Extraction" };
    if (b.running) |r| if (std.mem.eql(u8, r, names[i])) return "...";
    if (b.failed[i].len > 0) return "failed";
    const s = &b.shown;
    switch (i) {
        0, 1 => {
            const v = (if (i == 0) s.drc else s.erc) orelse return "-";
            const got = v.got orelse return noWord(&v.why);
            return if (got.total == 0) "ok" else std.fmt.allocPrint(a, "{d}", .{got.total});
        },
        2 => {
            const v = s.lvs orelse return "-";
            const got = v.got orelse return noWord(&v.why);
            if (b.lvs_old) return "old";
            if (v.why.verdict() == .fail) {
                const n = got.mismatches.len;
                return if (n == 0) "differs" else std.fmt.allocPrint(a, "{d}", .{n});
            }
            return "ok";
        },
        else => {
            if (s.caps.len == 0) return if (s.pex) |v| noWord(&v.why) else "-";
            return std.fmt.allocPrint(a, "{d} nets", .{s.caps.len});
        },
    }
}

/// The word of a check that gave no result.
fn noWord(why: *const layout.report.Why) []const u8 {
    return switch (why.gone) {
        .no, .unrun => "-",
        .old => "old",
        .silent => "?",
    };
}

/// The open check's list, under the line.
fn list(w: *Writer, a: Allocator, b: *const workspace.Bridge) Error!void {
    assert(b.open);
    assert(b.tab < workspace.CHECKS.len);
    const s = &b.shown;
    const tab = b.tab;
    const check = workspace.CHECKS[tab];
    const up = try std.ascii.allocUpperString(a, check);
    try panel(w, "layout.run.row", "layout.box", "lay-actions");
    try runner(w, a, b, tab, up);
    try actions(w, a, b, check);
    if ((tab == 1 or tab == 2) and s.ideal.len > 0) {
        try label(w, "layout.ideal", "layout.box", try idealNotice(a, s.ideal, check), "lay-why");
    }
    try rec.node(w, "layout.page", "scroll", "layout.box");
    try rec.attr(w, "style", "pkg-page");
    const failed = b.failed[tab].get();
    if (failed.len > 0) {
        // A deck to choose, or a program: its place is one click away.
        const choose = std.mem.indexOf(u8, failed, "Settings, Layout") != null;
        if (choose) {
            try item(w, "layout.verdict", failed, "", "", "lay-bad");
            try panel(w, "layout.choose.row", "layout.page", "lay-actions");
            const help = "Settings, Layout: the program and the deck of each check";
            const go = [2][]const u8{ "Choose…", SETTINGS };
            try button(w, "layout.choose", "layout.choose.row", go, null, help);
            try rec.attr(w, "style", "lay-button");
        } else try failure(w, "It could not run", failed);
    } else if (!try noResult(w, a, b)) switch (tab) {
        0 => try findings(w, a, b, s.drc.?, "violation"),
        1 => try findings(w, a, b, s.erc.?, "issue"),
        2 => try lvs(w, a, b),
        else => try pex(w, a, b),
    };
    if (b.running) |r| {
        const text = try std.fmt.allocPrint(a, "{s}: running...", .{r});
        try label(w, "layout.running", "layout.box", text, "lay-why");
    } else if (b.message.len > 0 and failed.len == 0) {
        try label(w, "layout.message", "layout.box", b.message.get(), "lay-why");
    }
}

/// The open check's list when there is no result to show: why, and what to do. False: there is one.
fn noResult(w: *Writer, a: Allocator, b: *const workspace.Bridge) Error!bool {
    const s = &b.shown;
    const why = switch (@min(b.tab, 3)) {
        0 => if (s.drc) |v| v.why else null,
        1 => if (s.erc) |v| v.why else null,
        2 => if (s.lvs) |v| v.why else null,
        else => if (s.pex) |v| v.why else null,
    } orelse {
        try item(w, "layout.row.none", "Not run yet", "", "", "lay-dim");
        return true;
    };
    const old = b.tab == 2 and b.lvs_old;
    const line_ = switch (why.gone) {
        .no => if (old)
            "The schematic changed since this check ran: run it again"
        else
            return false,
        .unrun => "Not run yet",
        .old => "The layout changed since this check ran: run it again",
        .silent => {
            try failure(w, "It ran and gave no verdict", try plain(a, first(why.lines.items, "")));
            return true;
        },
    };
    try item(w, "layout.row.none", line_, "", "", "lay-dim");
    return true;
}

/// A failure in the list: `head`, and what the program said, whole, to mark and copy.
fn failure(w: *Writer, head: []const u8, text: []const u8) Error!void {
    try item(w, "layout.verdict", head, "", "", "lay-bad");
    try rec.node(w, "layout.said", "prose", "layout.page");
    try rec.attr(w, "value", text);
    try rec.attr(w, "style", "text-view-body");
}

/// A reader's line without the file it is about: the pane is about one check of one block.
fn plain(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, text, ".schemify/")) return text;
    _, const rest = std.mem.cut(u8, text, ": ") orelse return text;
    return a.dupe(u8, rest);
}

/// The Run button, Show in KLayout on the LVS list and Back-annotate on the PEX list: greyed with
/// the reason.
fn actions(w: *Writer, a: Allocator, b: *const workspace.Bridge, check: []const u8) Error!void {
    const tab = @min(b.tab, 3);
    const row = "layout.run.row";
    assert(std.mem.eql(u8, check, workspace.CHECKS[tab]));
    const none: ?[]const u8 = if (b.shown.block.len == 0) "open a cell" else null;
    const busy: ?[]const u8 = if (b.running != null) "a check is running" else null;
    const no_tool: ?[]const u8 = if (b.tools[tab] == null) "choose a tool first" else null;
    const up = try std.ascii.allocUpperString(a, check);
    const run = [2][]const u8{
        try std.fmt.allocPrint(a, "Run {s}", .{up}),
        try std.fmt.allocPrint(a, "layout.{s}", .{check}),
    };
    const help = "Run the check on the block's exported GDS, on a worker";
    try button(w, "layout.run", row, run, none orelse no_tool orelse busy, help);
    try rec.attr(w, "style", "lay-button");
    if (tab == 2) {
        const report = if (b.shown.lvs) |v| if (v.got) |g| g.by.report else "" else "";
        const none_yet = flagged(b) == 0 and report.len == 0;
        const why: ?[]const u8 = if (none_yet) "nothing to show: run LVS first" else null;
        const show = [2][]const u8{ "Show in KLayout", "layout.mismatches" };
        const what = "The comparison and the nets it flagged, in your KLayout";
        try button(w, "layout.mismatches", row, show, none orelse why orelse busy, what);
        try rec.attr(w, "style", "lay-button");
    }
    if (tab != 3) return;
    const stage = "Stage the extraction as the pex view and post configs";
    const annotate = [2][]const u8{ "Back-annotate", "layout.annotate" };
    try button(w, "layout.annotate", row, annotate, none orelse busy, stage);
    try rec.attr(w, "style", "lay-button");
}

/// How many nets LVS flagged: those with no partner and the open ones.
fn flagged(b: *const workspace.Bridge) usize {
    const n = b.shown.mismatched.len;
    const l = b.shown.lvs orelse return n;
    const got = l.got orelse return n;
    return n + if (got.open_nets) |nets| nets.len else 0;
}

/// Where the program link goes: Settings on its Layout section.
const SETTINGS = "view.settings.layout";

/// Who runs the check (a link to Settings, Layout) or Choose a tool, and whether it is found.
fn runner(
    w: *Writer,
    a: Allocator,
    b: *const workspace.Bridge,
    tab: usize,
    up: []const u8,
) Error!void {
    assert(tab < 4);
    assert(up.len > 0);
    if (b.tools[tab]) |t| {
        try label(w, "layout.runs", "layout.run.row", "Runs on", "pkg-dim");
        const help = "Settings, Layout: the program, deck and host of each check";
        try button(w, "layout.tool", "layout.run.row", .{ t.name, SETTINGS }, null, help);
        try rec.attr(w, "style", "lay-button");
        if (t.found.len > 0) {
            const style = if (std.mem.eql(u8, t.found, "found"))
                "pkg-ok"
            else if (std.mem.eql(u8, t.found, "not found")) "pkg-bad" else "pkg-dim";
            try label(w, "layout.found", "layout.run.row", t.found, style);
        }
        return;
    }
    const why = try std.fmt.allocPrint(a, "No program runs {s}", .{up});
    try label(w, "layout.runs", "layout.run.row", why, "pkg-dim");
    const help = "Settings, Layout: pick the program of each check (the store installs one)";
    const choose = [2][]const u8{ "Choose a tool", SETTINGS };
    try button(w, "layout.tool", "layout.run.row", choose, null, help);
    try rec.attr(w, "style", "lay-button");
}

/// Under the picture while a comparison is open: its file, then the shown layer's exact additions
/// and removals in physical units, and the pages of the changed layers.
fn review(
    w: *Writer,
    a: Allocator,
    r: *const layout.geometry_review.Review,
    parent: []const u8,
) Error!void {
    const pane = "layout.review";
    assert(parent.len > 0);
    try panel(w, pane, parent, "lay-review");
    try panel(w, "layout.head", pane, "lay-head");
    try label(w, "layout.review.title", "layout.head", "Geometry review", "lay-title");
    try label(w, "layout.review.file", "layout.head", r.name, "lay-mono");
    try panel(w, "layout.head.spacer", "layout.head", "spacer");
    try fieldButton(w, "layout.review.close", "layout.head", "Close review");
    const scope = "Area only · excludes labels, properties, connectivity and checks";
    if (r.layers.len == 0) {
        const same = "No filled geometry changed on any layer.";
        try label(w, "layout.review.same", pane, same, "lay-why");
        return label(w, "layout.review.scope", pane, scope, "lay-why");
    }
    assert(r.layer < r.layers.len);
    const row = r.layers[r.layer];
    try panel(w, "layout.review.pages", pane, "lay-head");
    const info = try std.fmt.allocPrint(a, "Layer {d}/{d} · changed layer {d} of {d}", .{
        row.layer[0], row.layer[1], r.layer + 1, r.layers.len,
    });
    try label(w, "layout.review.info", "layout.review.pages", info, "lay-title");
    const legend = "− Removed (red)     + Added (green)";
    try label(w, "layout.review.legend", "layout.review.pages", legend, "lay-title");
    for ([_]isize{ -1, 1 }, [_][]const u8{ "Previous layer", "Next layer" }) |step, caption| {
        const i = @as(isize, @intCast(r.layer)) + step;
        if (i < 0 or i >= r.layers.len) continue;
        const id = try std.fmt.allocPrint(a, "layout.review.layer.{d}", .{i});
        try fieldButton(w, id, "layout.review.pages", caption);
    }
    const coords = "Bounds ({d:.4}, {d:.4}) to ({d:.4}, {d:.4}) µm · {s}";
    const bounds = try std.fmt.allocPrint(a, coords, .{
        @as(f64, @floatFromInt(r.bounds[0])) * r.dbu,
        @as(f64, @floatFromInt(r.bounds[1])) * r.dbu,
        @as(f64, @floatFromInt(r.bounds[2])) * r.dbu,
        @as(f64, @floatFromInt(r.bounds[3])) * r.dbu,
        scope,
    });
    try label(w, "layout.review.bounds", pane, bounds, "lay-why");
}

fn fieldButton(w: *Writer, id: []const u8, parent: []const u8, name: []const u8) Error!void {
    try button(w, id, parent, .{ name, "layout.field" }, null, name);
    try rec.attr(w, "style", "lay-button");
}

// ---- private ----

/// The first of `lines`, else `none`.
fn first(lines: []const []const u8, none: []const u8) []const u8 {
    return if (lines.len > 0) lines[0] else none;
}

/// The notice of the cell's schematic-only parts on the LVS and ERC tabs: never a mismatch,
/// never silent (`3 ideal parts are schematic-only and are not compared (V1, R5, E1)`).
fn idealNotice(
    a: Allocator,
    ideal: []const [2][]const u8,
    check: []const u8,
) Allocator.Error![]const u8 {
    assert(ideal.len > 0);
    var names: std.ArrayList(u8) = .empty;
    for (ideal[0..@min(ideal.len, NOTICE_NAMES)], 0..) |p, i| {
        if (i > 0) try names.appendSlice(a, ", ");
        try names.appendSlice(a, p[0]);
    }
    const more = if (ideal.len > NOTICE_NAMES) ", ..." else "";
    const many = ideal.len != 1;
    const n = if (many)
        try std.fmt.allocPrint(a, "{d} ideal parts are", .{ideal.len})
    else
        "1 ideal part is";
    const verb = if (many) "are" else "is";
    const what = if (std.mem.eql(u8, check, "lvs"))
        try std.fmt.allocPrint(a, "{s} not compared", .{verb})
    else
        try std.fmt.allocPrint(a, "in a cell meant for layout: they {s} not laid out", .{verb});
    return std.fmt.allocPrint(a, "{s} schematic-only and {s} ({s}{s})", .{
        n, what, names.items, more,
    });
}

/// DRC's or ERC's rows: the verdict line, then each check with its count (a click marks the places
/// in the picture).
fn findings(
    w: *Writer,
    a: Allocator,
    b: *const workspace.Bridge,
    v: workspace.Verdict(layout.report.Drc),
    noun: []const u8,
) Error!void {
    assert(noun.len > 0);
    const d = v.got.?; // `noResult`
    const clean = v.why.verdict() == .pass;
    const s = if (d.total == 1) "" else "s";
    const text = if (clean) "Clean" else try std.fmt.allocPrint(a, "{d} {s}{s}", .{
        d.total, noun, s,
    });
    const line_ = try std.mem.concat(a, u8, &.{ text, try ranBy(a, d.by) });
    try item(w, "layout.verdict", line_, "", "", if (clean) "lay-ok" else "lay-bad");
    for (d.rules, 0..) |r, i| {
        const picked = b.rule != null and b.rule.? == i;
        const rs = if (picked) "lay-rule-on" else if (r.n == 0) "lay-ok" else "lay-bad";
        const id = try std.fmt.allocPrint(a, "layout.rule.{d}", .{i});
        const cmd = if (r.n == 0) "" else "layout.pick";
        try item(w, id, r.name, try std.fmt.allocPrint(a, "{d}", .{r.n}), cmd, rs);
    }
}

/// `, by KLayout`: the program that gave a verdict, when it is known.
fn ranBy(a: Allocator, by: layout.report.By) Allocator.Error![]const u8 {
    if (by.tool.len == 0) return "";
    const known = @import("../../entity/config/config.zig").table.SimKind.parse(by.tool);
    const programs = @import("../../entity/config/config.zig").programs;
    const name = if (known) |k| programs.program(k).name else by.tool;
    return std.fmt.allocPrint(a, ", by {s}", .{name});
}

/// LVS's list: the verdict, what differs, then the table when the report has one: a row per
/// comparison, both sides beside each other, what differs in red. A click on a net's row
/// cross-probes it; the picked net's row is marked.
fn lvs(w: *Writer, a: Allocator, b: *const workspace.Bridge) Error!void {
    const s = &b.shown;
    assert(s.rows.len <= layout.summary.LIST_MAX);
    const got = s.lvs.?.got.?; // `noResult`
    const by = try ranBy(a, got.by);
    const head = if (got.matched)
        "The layout matches the schematic"
    else
        "The layout does not match the schematic";
    const line_ = try std.mem.concat(a, u8, &.{ head, by });
    try item(w, "layout.verdict", line_, "", "", if (got.matched) "lay-ok" else "lay-bad");
    var n: usize = 0;
    // What a match does not say: open nets, sizes the check left out.
    const notes = if (got.matched) s.lvs.?.why.lines.items else got.mismatches;
    for (notes[0..@min(notes.len, DIFFERS_SHOWN)]) |text| {
        const id = try std.fmt.allocPrint(a, "layout.differs.{d}", .{n});
        try item(w, id, try plain(a, text), "", "", if (got.matched) "lay-dim" else "lay-bad");
        n += 1;
    }
    if (s.rows.len == 0) return;
    try panel(w, "layout.th", "layout.page", "lay-tr");
    const heads = [_][2][]const u8{
        .{ "LVS item", "lay-th-item" }, .{ "schematic", "lay-th" }, .{ "layout", "lay-th" },
    };
    for (heads, 0..) |h, k| {
        try label(w, try std.fmt.allocPrint(a, "layout.th.{d}", .{k}), "layout.th", h[0], h[1]);
    }
    for (s.rows, 0..) |r, i| {
        const row = try std.fmt.allocPrint(a, "layout.row.{d}", .{i});
        const net = netOf(r.item);
        const picked = net != null and std.mem.eql(u8, net.?, b.net.get());
        try panel(w, row, "layout.page", if (picked) "lay-tr-sel" else "lay-tr");
        if (net != null) try rec.attr(w, "command", "layout.pick");
        try label(w, try std.fmt.allocPrint(a, "{s}.0", .{row}), row, r.item, "lay-td-item");
        try label(w, try std.fmt.allocPrint(a, "{s}.1", .{row}), row, r.schematic, "lay-td");
        const style = if (r.matches()) "lay-td" else "lay-td-bad";
        try label(w, try std.fmt.allocPrint(a, "{s}.2", .{row}), row, r.layout, style);
    }
}

/// PEX's rows: the extraction read and its per-net capacitance (a row cross-probes).
fn pex(w: *Writer, a: Allocator, b: *const workspace.Bridge) Error!void {
    const s = &b.shown;
    assert(CAPS_SHOWN > 0);
    if (s.pex_file.len == 0) return item(w, "layout.row.none", "Not run yet", "", "", "lay-dim");
    const at = std.mem.lastIndexOfScalar(u8, s.pex_file, '/');
    const name = if (at) |i| s.pex_file[i + 1 ..] else s.pex_file;
    try item(w, "layout.pex.file", name, "", "", "pkg-row");
    for (s.caps[0..@min(s.caps.len, CAPS_SHOWN)], 0..) |c, i| {
        const ff = try std.fmt.allocPrint(a, "{d:.1} fF", .{c.f * 1e15});
        const id = try std.fmt.allocPrint(a, "layout.cap.{d}", .{i});
        try item(w, id, c.net, ff, "layout.pick", "pkg-row");
    }
}

/// A row: a label, or, running `cmd`, a button; the right-hand word `accel` follows the text.
fn item(
    w: *Writer,
    id: []const u8,
    text: []const u8,
    accel: []const u8,
    cmd: []const u8,
    style: []const u8,
) Error!void {
    assert(id.len > 0);
    assert(style.len > 0);
    try rec.node(w, id, if (cmd.len == 0) "label" else "button", "layout.page");
    try w.writeAll("  label \"");
    try rec.escape(w, text);
    if (accel.len > 0) {
        try w.writeAll("  ");
        try rec.escape(w, accel);
    }
    try w.writeAll("\"\n");
    if (cmd.len > 0) try rec.attr(w, "command", cmd);
    try rec.attr(w, "style", style);
}

/// `net X pins` as `X`.
fn netOf(item_text: []const u8) ?[]const u8 {
    const lead = "net ";
    const tail = " pins";
    if (!std.mem.startsWith(u8, item_text, lead) or !std.mem.endsWith(u8, item_text, tail)) {
        return null;
    }
    if (item_text.len <= lead.len + tail.len) return null;
    return item_text[lead.len .. item_text.len - tail.len];
}

/// A button running `cmd`, greyed with `why` as its tooltip when refused, else `help`.
fn button(
    w: *Writer,
    id: []const u8,
    parent: []const u8,
    lc: [2][]const u8,
    why: ?[]const u8,
    help: []const u8,
) Error!void {
    try rec.node(w, id, "button", parent);
    try rec.attr(w, "label", lc[0]);
    try rec.attr(w, "command", lc[1]);
    if (why != null) try rec.attr(w, "disabled", "1");
    try rec.attr(w, "tooltip", why orelse help);
}
