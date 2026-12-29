//! The layout bridge's commands that do not run a deck: Open in KLayout, Show LVS mismatches, the
//! net pick, Back-annotate, the frame's refresh of what the pane shows, and the waves cross-probe
//! (`Alt+G`). The deck runner and the dispatch are `layout_bridge_cmd.zig`. Allocation failure is
//! the only error; a refusal is the text in the status line and the pane.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const import_ = @import("../import/import.zig");
const layout = @import("../layout/layout.zig");
const netlist = @import("../netlist/netlist.zig");
const platform = @import("../platform/platform.zig");
const disk = @import("disk.zig");
const net_elab = @import("net_elab.zig");
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const apply = @import("apply.zig");
const st = @import("layout_bridge_state.zig");
const highlight_cmd = @import("highlight_cmd.zig");
const sim_cmd = @import("sim_cmd.zig");
const stage_port = @import("stage_port.zig");
const work_cmd = @import("work_cmd.zig");
const Editor = ed.Editor;
const setup = layout.setup;
const workspace = layout.workspace;
const say = st.say;
const sayf = st.sayf;

/// Where the block's files are, project-relative.
const TOOLS = ".schemify/tools";

/// The project's kit (the manifest's `PDK` and `PDK_ROOT`, then the environment's).
pub fn kit(e: *const Editor, a: Allocator) Allocator.Error!platform.Res(setup.Kit) {
    assert(e.session.root.len > 0);
    return setup.kit(a, e.session.root, e.project.manifest.sets, e.sim.rig.env);
}

// ---- refresh ----

/// Reads the view's verdicts again while it is shown and the active cell changed, a file behind
/// them did (KLayout saved the layout, a check ended) or the pane just opened; keeps the ideal
/// parts, the programs and the age of the LVS current.
pub fn refresh(e: *Editor) Allocator.Error!void {
    const s = &e.layout;
    assert(s.b.tab < workspace.CHECKS.len);
    if (!work_cmd.onScreen(e, .layout)) {
        if (s.b.shown.cell.len > 0) s.b.forget(); // read again when it opens
        return;
    }
    const ctx = e.sim.ctx orelse return;
    const a = e.frame.allocator();
    const stamp = [2]u32{ e.generation, if (st.table(e)) |t| t.epoch else 0 };
    if (!std.mem.eql(u32, &stamp, &s.seen) or s.b.shown.cell.len == 0) {
        s.seen = stamp;
        try s.b.setIdeal(e.gpa, try st.idealParts(e, a));
        try s.b.setTools(e.gpa, try tools(e, a));
    }
    const ab = (try st.activeBlock(e, a)) orelse {
        if (s.b.shown.block.len > 0) s.b.clearShown();
        return;
    };
    const at = [3][]const u8{ ab.cell, ab.block, std.fs.path.stem(ab.cell) };
    const same = std.mem.eql(u8, ab.cell, s.b.shown.cell);
    if (same and e.now_ms -| s.b.looked_ms < disk.LOOK_MS) return lvsAge(e, a);
    const files: layout.files.Files = .{ .io = ctx.io, .root = e.session.root };
    const stamps = try stampsOf(a, files, at);
    s.b.looked_ms = e.now_ms;
    if (same and std.meta.eql(stamps, s.b.stamps)) return lvsAge(e, a);
    const shown = &s.b.shown;
    if (!std.mem.eql(u8, shown.block, at[1]) or !std.mem.eql(u8, shown.stem, at[2])) s.b.leave();
    s.b.stamps = stamps;
    try s.b.read(e.gpa, ctx.io, e.session.root, at);
    _ = try s.b.refreshPreview(e.gpa, ctx.io, e.session.root);
    s.lvs_at = null;
    try lvsAge(e, a);
}

/// When the block's GDS and the result of each check were last written.
fn stampsOf(a: Allocator, files: layout.files.Files, at: [3][]const u8) Allocator.Error![5]?i96 {
    var out: [5]?i96 = undefined;
    out[0] = try files.mtime(a, try layout.runs.gdsRel(a, at[1], at[2]));
    for (std.enums.values(layout.evidence.Check), out[1..]) |check, *o| {
        o.* = try files.mtime(a, try layout.evidence.rel(a, check, at[1]));
    }
    return out;
}

/// Whether the shown LVS is of the schematic as it is now, looked at once an edit: its netlist's
/// hash against the one the run compared.
fn lvsAge(e: *Editor, a: Allocator) Allocator.Error!void {
    const s = &e.layout;
    const verdict = s.b.shown.lvs orelse return;
    const got = verdict.got orelse return;
    if (got.netlist.len == 0 or s.lvs_at == e.generation) return;
    s.lvs_at = e.generation;
    const now = switch (try lvsText(e, a)) {
        .ok => |text| !std.mem.eql(u8, &layout.evidence.hashOf(text), got.netlist),
        .err => true, // it does not netlist any more: it was changed
    };
    if (now == s.b.lvs_old) return;
    s.b.lvs_old = now;
    s.b.message.set(""); // it told of the run
    s.b.epoch +%= 1;
}

/// The active cell's netlist as LVS compares it (CDL), in `a`; or why there is none.
pub fn lvsText(e: *Editor, a: Allocator) Allocator.Error!platform.Res([]const u8) {
    const h, _ = e.active().?;
    const ctx = e.sim.ctx.?;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    var made = switch (try net_elab.elaborate(e, arena.allocator(), h, .cdl)) {
        .err => |m| return .{
            .err = try std.fmt.allocPrint(a, "the cell does not netlist: {s}", .{m}),
        },
        .ok => |x| x,
    };
    defer made.deinit(ctx.gpa);
    if (made.violations.blocking()) return .{
        .err = "the cell does not netlist: Simulation, Checks says why",
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(e.gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(e.gpa);
    try netlist.emit(e.gpa, &arena, &made, .cdl, &text, &map);
    return .{ .ok = try a.dupe(u8, text.items) };
}

/// Who runs each check: an installed program only (none installed: no row, the store has them).
fn tools(e: *const Editor, a: Allocator) Allocator.Error![4]?workspace.Tool {
    var out: [4]?workspace.Tool = @splat(null);
    const at = try st.where(e, a) orelse return out;
    for (config.programs.Role.CHECKS, &out) |role, *o| {
        const word = try setup.checkWord(a, at, role) orelse continue;
        const kind = config.table.SimKind.parse(word);
        const name = if (kind) |k| config.programs.program(k).name else word;
        const pick = if (kind != null) word else try std.fmt.allocPrint(a, "tool:{s}", .{word});
        // A step on a host runs there: the pane says where, nothing is looked up here.
        const host = setup.hostOf(at, role);
        const found = if (host.len > 0)
            try std.fmt.allocPrint(a, "on {s}", .{host})
        else
            try setup.foundWord(a, at, try setup.launchOf(a, at, word));
        o.* = .{
            .name = name,
            .link = try std.fmt.allocPrint(a, "view.store.layout:{s}", .{pick}),
            .found = found,
        };
    }
    return out;
}

// ---- open ----

/// `layout.open`: the active cell's generated layout (the newest of its blocks) in the
/// person's KLayout through the `layout.view` provider, the highlighted nets marked at their
/// labels.
pub fn openLayout(e: *Editor) Allocator.Error!void {
    const a = e.frame.allocator();
    const h, _ = e.active() orelse return;
    const path = e.session.docs.pathOf(h) orelse return;
    const stem = std.fs.path.stem(path);
    assert(stem.len > 0);
    const ctx = e.sim.ctx orelse {
        return say(e, "layout.open: the editor cannot run programs (no rig)");
    };
    const block = try setup.newestBlock(a, ctx.io, e.session.root, stem) orelse
        return e.sayf("no layout of {s} yet: ask the agent in the chat to draw one", .{stem});
    try view(e, a, .{ block, stem }, try highlight_cmd.localNames(e, a));
}

/// The report of the open check's own program, which KLayout shows beside the layout; "" for none.
fn reportOf(e: *const Editor) []const u8 {
    const b = &e.layout.b;
    if (!b.open) return "";
    if (b.tab == 2) return if (b.shown.lvs) |v| if (v.got) |g| g.by.report else "" else "";
    const v = (if (b.tab == 0) b.shown.drc else if (b.tab == 1) b.shown.erc else null) orelse
        return "";
    return if (v.got) |g| g.by.report else "";
}

/// Asks the `layout.view` provider to open block `at` = {block, stem}'s GDS with `nets` marked
/// at their labels and the open check's report; the status line says how it went.
fn view(
    e: *Editor,
    a: Allocator,
    at: [2][]const u8,
    nets: []const []const u8,
) Allocator.Error!void {
    const block, const stem = at;
    assert(block.len > 0);
    var o: std.ArrayList(u8) = .empty;
    const gds = try layout.runs.gdsRel(a, block, stem);
    try o.print(a, "{{\"layout\":{s},\"top\":{s}", .{
        try st.q(a, gds), try st.q(a, stem),
    });
    const report = reportOf(e);
    if (report.len > 0) try o.print(a, ",\"report\":{s}", .{try st.q(a, report)});
    if (nets.len > 0) {
        try o.appendSlice(a, ",\"nets\":[");
        for (nets, 0..) |n, i| {
            if (i > 0) try o.append(a, ',');
            try o.appendSlice(a, try st.q(a, n));
        }
        try o.append(a, ']');
    }
    switch (try kit(e, a)) {
        .ok => |k| try o.print(a, ",\"pdk\":{s},\"kit_dir\":{s}", .{
            try st.q(a, k.name), try st.q(a, k.dir),
        }),
        .err => {},
    }
    try o.append(a, '}');
    const call: st.Call = .{
        .cap = "layout.view",
        .ticket = 0,
        .what = "layout.open",
        .check = null,
        .block = @constCast(block),
    };
    if (try st.callStart(e, a, "layout.view", o.items, call)) |why| {
        return sayf(e, "layout.open: {s}", .{why});
    }
}

/// Layout → Show LVS mismatches: KLayout on the GDS with the nets the last LVS run flagged
/// (the nets Netgen pairs with nothing, the open nets) marked.
pub fn showMismatches(
    e: *Editor,
    a: Allocator,
    cell: []const u8,
    block: []const u8,
) Allocator.Error!void {
    assert(cell.len > 0);
    assert(block.len > 0);
    const s = &e.layout.b.shown;
    var nets: std.ArrayList([]const u8) = .empty;
    try nets.appendSlice(a, s.mismatched);
    if (s.lvs) |l| if (l.got) |g| try nets.appendSlice(a, g.open_nets orelse &.{});
    if (nets.items.len == 0 and reportOf(e).len == 0) return say(e, "run LVS first");
    try view(e, a, .{ block, std.fs.path.stem(cell) }, nets.items);
}

// ---- pick, annotate, probe ----

/// An LVS net row (`layout.row.<i>`, or a script's net name in `arg`) or a parasitics row
/// (`layout.cap.<i>`): that net highlighted in the schematic and in the picture. A DRC or ERC row
/// (`layout.rule.<i>`): the places that break the rule, marked in the picture.
pub fn pickRow(e: *Editor, a: Allocator, node: []const u8, arg: []const u8) Allocator.Error!void {
    const b = &e.layout.b;
    if (node_id.suffixIndex(node, "layout.rule.")) |i| {
        if (b.pickRule(std.math.cast(u16, i) orelse return)) return;
        return say(e, "The report says no place for this rule: Open in KLayout shows it whole");
    }
    assert(b.shown.rows.len <= layout.summary.LIST_MAX);
    var net: ?[]const u8 = null;
    if (node_id.suffixIndex(node, "layout.row.")) |i| {
        if (i < b.shown.rows.len) net = netOfItem(b.shown.rows[i].item);
    }
    if (net == null) if (node_id.suffixIndex(node, "layout.cap.")) |i| {
        if (i < b.shown.caps.len) net = b.shown.caps[i].net;
    };
    const picked = net orelse std.mem.trim(u8, arg, " \t\r\n");
    if (picked.len == 0) return; // a stale row: the pane is redrawn next frame
    const key = try highlight_cmd.netKey(e, a, picked);
    e.hl.clear(e.gpa);
    try e.hl.add(e.gpa, key);
    b.net.set(picked);
    const line = "net {s}: highlighted in the schematic and the layout";
    b.message.set(try std.fmt.allocPrint(a, line, .{picked}));
    b.epoch +%= 1;
}

/// `net X pins` as `X`.
fn netOfItem(item: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, item, "net ") or !std.mem.endsWith(u8, item, " pins")) return null;
    if (item.len <= "net  pins".len) return null;
    return item["net ".len .. item.len - " pins".len];
}

/// Layout → Back-annotate extraction: `schemify annotate`'s ops on the extraction, staged on
/// every file they touch for the person to accept (Edit → Accept staged).
pub fn annotate(
    e: *Editor,
    reqs: *apply.Reqs,
    a: Allocator,
    cell: []const u8,
    block: []const u8,
) Allocator.Error!void {
    assert(cell.len > 0);
    assert(block.len > 0);
    const ctx = e.sim.ctx orelse {
        return say(e, "Back-annotate: the editor cannot run programs (no rig)");
    };
    const root = e.session.root;
    // The extraction the provider answered with, else where the person's tool leaves it.
    const known = e.layout.b.shown.pex_file;
    const net = if (std.mem.endsWith(u8, known, ".spice")) known else try std.fmt.allocPrint(
        a,
        "{s}/pex/{s}/{s}.spice",
        .{ TOOLS, block, std.fs.path.stem(cell) },
    );
    if (!platform.fs.exists(ctx.io, try std.fs.path.join(a, &.{ root, net }))) {
        return say(e, "Back-annotate: run the extraction first");
    }
    const files = switch (try import_.annotate.ops(ctx, a, root, cell, net, e.now_ms | 1)) {
        .ok => |x| x,
        .err => |why| return sayf(e, "Back-annotate: {s}", .{why}),
    };
    for (files) |f| {
        const abs = if (std.fs.path.isAbsolute(f.path))
            f.path
        else
            try std.fs.path.join(a, &.{ root, f.path });
        if (!std.mem.startsWith(u8, abs, root) or abs.len <= root.len + 1) {
            return sayf(e, "Back-annotate: {s}: outside the project", .{abs});
        }
        if (try opened(e, a, abs)) |why| return sayf(e, "Back-annotate: {s}", .{why});
        if (try stage_port.stage(e, reqs, a, abs, f.ops, "post-layout extraction")) |why| {
            return sayf(e, "Back-annotate: {s}", .{why});
        }
    }
    const done = "Back-annotate: staged on {d} file(s); Edit -> Accept staged takes it";
    try sayf(e, done, .{files.len});
}

/// Opens the project file `abs` in a tab when the editor has not (null, or why not).
fn opened(e: *Editor, a: Allocator, abs: []const u8) Allocator.Error!?[]const u8 {
    assert(std.mem.startsWith(u8, abs, e.session.root));
    if (e.session.docs.handleOf(&e.project, abs) != null) return null;
    const ctx = e.sim.ctx.?;
    const max: std.Io.Limit = .limited(64 << 20);
    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, abs, a, max) catch |err| {
        return try std.fmt.allocPrint(a, "{s}: {t}", .{ abs, err });
    };
    return stage_port.open(e, a, abs, abs[e.session.root.len + 1 ..], bytes);
}

/// `Alt+G` and Ctrl+Shift+X: `v(<net>)` added to the waves for every highlighted net (level
/// paths skipped), opening the waves of the selected job when none are open.
pub fn sendToViewer(e: *Editor) Allocator.Error!bool {
    const s = &e.sim;
    assert(e.active() != null);
    if (e.hl.list().len == 0) {
        try e.say("no highlighted nets (k highlights)");
        return true;
    }
    if (s.waves_job == null) _ = try sim_cmd.run(e, .results_waves, "", "");
    if (s.waves_job == null or s.waves_note.items.len > 0 or s.plots.items.len == 0) {
        try e.say("send to viewer: no waves open (simulate first)");
        return true;
    }
    const plot = &s.plots.items[@min(s.plot, s.plots.items.len - 1)];
    const a = e.frame.allocator();
    var sent: std.ArrayList(u8) = .empty;
    var failed: usize = 0;
    for (e.hl.list()) |key| {
        if (std.mem.startsWith(u8, key, "/")) continue;
        const want = try std.fmt.allocPrint(a, "v({s})", .{key});
        const col = for (plot.vars, 0..) |v, i| {
            if (std.ascii.eqlIgnoreCase(v.name, want)) break i;
        } else {
            failed += 1; // ground and nets the simulator did not save
            continue;
        };
        const known = std.mem.indexOfScalar(u32, s.shown.items, @intCast(col)) != null;
        if (!known) try s.shown.append(e.gpa, @intCast(col));
        try sent.print(a, "{s}{s}", .{ if (sent.items.len > 0) " " else "", want });
    }
    s.epoch +%= 1;
    e.flags.ui_stale = true;
    try e.sayf("sent to viewer: {s} ({d} not in the data)", .{ sent.items, failed });
    return true;
}
