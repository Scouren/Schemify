//! The Layout view's records over a real editor and the composed default UI (run from the
//! repository root): one check per thing that must hold: that nothing the two old
//! panes had is lost. Every contribution must parse as live ui records with no rejected line.

// tidy: allow-file(allocation-in-loop) fixtures built once per test
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const t = std.testing;
const layout = @import("../../../interactor/layout/layout.zig");
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;
const has = pt.has;

const World = struct {
    shell: pt.Shell = .{},
    e: pt.Editor = undefined,
    m: root.Model = undefined,

    /// The view open on a cell whose layout is `ota.gds`.
    fn init(w: *World) !void {
        try w.shell.init();
        w.e = try pt.open(&w.shell, "ota5t.shcomp");
        w.m = .init(gpa);
        try pt.run(&w.e, "view.open", "layout");
        w.e.layout.b.shown.block = "ota";
        w.e.layout.b.shown.gds = ".schemify/tools/layout/ota/ota.gds";
        w.e.layout.b.tools = .{
            .{ .name = "Magic", .link = "view.store.layout:magic" },
            null,
            .{ .name = "Netgen", .link = "view.store.layout:netgen", .found = "not found" },
            .{ .name = "Magic", .link = "view.store.layout:magic", .found = "found" },
        };
    }

    fn deinit(w: *World) void {
        w.m.deinit();
        w.e.deinit();
        w.shell.deinit();
    }

    /// The contribution with the list of check `tab` open.
    fn list(w: *World, tab: []const u8) ![]const u8 {
        try t.expect(w.e.layout.b.field(tab));
        return pt.present(&w.shell, &w.e, &w.m);
    }
};

fn row(item: []const u8, s: []const u8, l: []const u8) layout.summary.LvsRow {
    return .{ .item = item, .schematic = s, .layout = l };
}

/// A DRC verdict of `rules`, failed when there is one.
fn verdict(rules: []const layout.evidence.Rule, why: *std.ArrayList([]const u8)) !Drc {
    var total: u32 = 0;
    for (rules) |r| total += r.n;
    if (total > 0) try why.append(gpa, "met1.2: 2 violations");
    const got: layout.report.Drc = .{ .report = "r", .total = total, .rules = rules };
    return .{ .why = .{ .lines = why.*, .failed = total > 0 }, .got = got };
}
const Drc = layout.workspace.Verdict(layout.report.Drc);

test "the head: file, probed net, Open in KLayout, and the baseline's menu" {
    var w: World = .{};
    try w.init();
    defer w.deinit();
    var a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "node layout.file label\n  parent layout.head\n  label \"ota.gds\"\n"));
    try t.expect(!has(a, "node layout.net "));
    try t.expect(has(a, "  label \"Open in KLayout\"\n  command \"layout.open\"\n"));
    try t.expect(has(a, "node layout.review.capture item\n  parent layout.more\n" ++
        "  label \"Capture baseline\"\n  command \"layout.field\"\n"));
    const compare = "  label \"Compare with baseline\"\n  command \"layout.field\"\n";
    try t.expect(has(a, compare ++ "  disabled \"1\"\n")); // none is kept
    w.e.layout.b.net.set("tail");
    w.e.layout.baseline_path = try gpa.dupe(u8, "/p/ota.gds");
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "node layout.net label\n  parent layout.head\n  label \"net tail\"\n"));
    try t.expect(has(a, compare) and !has(a, compare ++ "  disabled"));
    try t.expect(has(a, "node tools.layout_open item\n"));
    w.e.narrowest = 320;
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "  label \"KLayout\"\n  command \"layout.open\"\n"));
    try t.expect(!has(a, "node layout.kit "));
}

test "the line says what each check last said, and a click opens its list" {
    var w: World = .{};
    try w.init();
    defer w.deinit();
    const b = &w.e.layout.b;
    var why: std.ArrayList([]const u8) = .empty;
    defer why.deinit(gpa);
    b.shown.drc = try verdict(&.{.{ .name = "met1.2", .n = 2 }}, &why);
    b.shown.erc = .{ .why = .{}, .got = .{ .report = "r", .total = 0, .rules = &.{} } };
    b.shown.caps = &.{ .{ .net = "VOUT", .f = 18.4e-15 }, .{ .net = "tail", .f = 9.1e-15 } };
    var a = try pt.present(&w.shell, &w.e, &w.m);
    const tab = "node layout.tab.{s} button\n  parent layout.line\n  label \"{s}\"\n" ++
        "  command \"layout.field\"\n  checked \"0\"\n";
    inline for (.{
        .{ "drc", "DRC 2" }, .{ "erc", "ERC ok" }, .{ "lvs", "LVS -" }, .{ "pex", "PEX 2 nets" },
    }) |x| try t.expect(has(a, std.fmt.comptimePrint(tab, x)));
    try t.expect(!has(a, "layout.box") and !has(a, "layout.split"));
    b.shown.lvs = .{ .why = .{ .gone = .old }, .got = null };
    b.running = "DRC";
    a = try w.list("layout.tab.lvs");
    try t.expect(has(a, "label \"DRC ...\"") and has(a, "label \"LVS old\""));
    try t.expect(has(a, "node layout.split split\n  parent layout.view\n"));
    try t.expect(has(a, "node layout.canvas canvas\n  parent layout.split\n"));
    try t.expect(has(a, "node layout.box panel\n  parent layout.split\n"));
    a = try w.list("layout.fold");
    try t.expect(!has(a, "layout.box"));
}

test "DRC and ERC: who runs it, Run, the verdict, the rules, what runs and the last message" {
    var w: World = .{};
    try w.init();
    defer w.deinit();
    const b = &w.e.layout.b;
    var a = try w.list("layout.tab.drc");
    try t.expect(has(a, "node layout.tool button\n  parent layout.run.row\n  label \"Magic\"\n" ++
        "  command \"view.settings.layout\""));
    try t.expect(has(a, "node layout.run button\n  parent layout.run.row\n" ++
        "  label \"Run DRC\"\n  command \"layout.drc\"\n  tooltip"));
    try t.expect(has(a, "node layout.row.none label\n  parent layout.page\n" ++
        "  label \"Not run yet\"\n  style \"lay-dim\"\n"));
    try t.expect(!has(a, "node layout.annotate button\n"));
    var why: std.ArrayList([]const u8) = .empty;
    defer why.deinit(gpa);
    const Rule = layout.evidence.Rule;
    const two = [_]Rule{ .{ .name = "met1.2", .n = 2 }, .{ .name = "li.3", .n = 0 } };
    b.shown.drc = try verdict(&two, &why);
    b.message.set("DRC: finished");
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "node layout.verdict label\n  parent layout.page\n" ++
        "  label \"2 violations\"\n  style \"lay-bad\"\n"));
    try t.expect(has(a, "node layout.rule.0 button\n  parent layout.page\n" ++
        "  label \"met1.2  2\"\n  command \"layout.pick\"\n  style \"lay-bad\"\n"));
    try t.expect(has(a, "  label \"li.3  0\"\n  style \"lay-ok\"\n")); // nothing to show
    try t.expect(has(a, "node layout.message label\n  parent layout.box\n" ++
        "  label \"DRC: finished\""));
    b.failed[0].set("No DRC deck is set. Choose one in Settings, Layout: DRC, Deck.");
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "label \"DRC failed\"") and !has(a, "layout.rule.0"));
    try t.expect(has(a, "node layout.choose button\n") and !has(a, "layout.message"));
    b.failed[0].set("KLayout stopped");
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "node layout.said prose\n  parent layout.page\n" ++
        "  value \"KLayout stopped\"\n"));
    b.running = "DRC";
    b.shown.ideal = &.{ .{ "V1", "core:vsource" }, .{ "R5", "core:res" } };
    a = try w.list("layout.tab.erc");
    try t.expect(has(a, "label \"No program runs ERC\"") and has(a, "label \"Choose a tool\""));
    try t.expect(has(a, "  command \"layout.erc\"\n  disabled \"1\"\n" ++
        "  tooltip \"choose a tool first\""));
    try t.expect(has(a, "label \"2 ideal parts are schematic-only and in a cell meant for layout"));
    try t.expect(has(a, "node layout.running label\n  parent layout.box\n" ++
        "  label \"DRC: running...\""));
}

test "LVS: one table with both sides, the picked net marked, its rows probe" {
    var w: World = .{};
    try w.init();
    defer w.deinit();
    const b = &w.e.layout.b;
    b.shown.rows = &.{ row("net tail pins", "4", "3"), row("devices", "5", "5") };
    const by: layout.report.By = .{ .tool = "magic" };
    var lines: [1][]const u8 = .{"netgen says they differ"};
    b.shown.lvs = .{ .why = .{ .lines = .fromOwnedSlice(&lines), .failed = true }, .got = .{
        .report = "r",
        .matched = false,
        .property_errors = null,
        .open_nets = null,
        .by = by,
    } };
    b.shown.ideal = &.{ .{ "V1", "core:vsource" }, .{ "R5", "core:res" } };
    b.net.set("tail");
    var a = try w.list("layout.tab.lvs");
    try t.expect(has(a, "node layout.th.1 label\n  parent layout.th\n  label \"schematic\"\n"));
    try t.expect(has(a, "node layout.row.0 panel\n  parent layout.page\n  style \"lay-tr-sel\"\n" ++
        "  command \"layout.pick\"\n"));
    try t.expect(has(a, "node layout.row.0.2 label\n  parent layout.row.0\n  label \"3\"\n" ++
        "  style \"lay-td-bad\"\n"));
    try t.expect(has(a, "node layout.row.1 panel\n  parent layout.page\n  style \"lay-tr\"\n" ++
        "node layout.row.1.0 label\n")); // no command: it is no net
    const notice = "2 ideal parts are schematic-only and are not compared (V1, R5)";
    try t.expect(has(a, "label \"" ++ notice ++ "\""));
    try t.expect(has(a, "node layout.found label\n  parent layout.run.row\n" ++
        "  label \"not found\"\n" ++
        "  style \"pkg-bad\"\n"));
    const show = "  label \"Show in KLayout\"\n  command \"layout.mismatches\"\n";
    try t.expect(has(a, show ++ "  disabled \"1\"\n" ++
        "  tooltip \"nothing to show: run LVS first\""));
    const differs = "label \"The layout does not match the schematic, by Magic\"";
    try t.expect(has(a, differs));
    b.shown.mismatched = &.{"tail"};
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, show ++ "  tooltip"));
    b.shown.rows = &.{}; // a tool that has no table: its lines
    b.shown.lvs.?.got.?.mismatches = &.{"net da: 4 vs 3"};
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "node layout.differs.0 label\n  parent layout.page\n" ++
        "  label \"net da: 4 vs 3\"\n"));
    b.shown.lvs = .{ .why = .{}, .got = .{
        .report = "r",
        .matched = true,
        .property_errors = false,
        .open_nets = &.{},
    } };
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "label \"The layout matches the schematic\"\n  style \"lay-ok\"\n"));
    try t.expect(has(a, "label \"LVS ok\""));
    b.lvs_old = true;
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "label \"LVS old\"") and has(a, "The schematic changed since"));
}

test "PEX: the extraction, its nets, which probe, and Back-annotate" {
    var w: World = .{};
    try w.init();
    defer w.deinit();
    const b = &w.e.layout.b;
    var a = try w.list("layout.tab.pex");
    try t.expect(has(a, "label \"Not run yet\""));
    b.shown.pex = .{ .why = .{}, .got = null };
    b.shown.caps = &.{ .{ .net = "VOUT", .f = 18.4e-15 }, .{ .net = "tail", .f = 9.1e-15 } };
    b.shown.pex_file = ".schemify/tools/pex/ota/ota.spice";
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "label \"ota.spice\""));
    try t.expect(has(a, "node layout.cap.0 button\n  parent layout.page\n" ++
        "  label \"VOUT  18.4 fF\"\n  command \"layout.pick\"\n"));
    try t.expect(has(a, "node layout.annotate button\n  parent layout.run.row\n" ++
        "  label \"Back-annotate\"\n  command \"layout.annotate\"\n  tooltip"));
}

test "a geometry review has the head's place: pages, legend, bounds, Close" {
    var w: World = .{};
    try w.init();
    defer w.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"dbu\":0.001,\"layers\":[{\"layer\":[68,20],\"removed\":[[[10,0],[20,0]," ++
        "[20,10]]]," ++
        "\"added\":[]},{\"layer\":[69,20],\"removed\":[],\"added\":[[[0,0],[9,0],[0,10]]]}]}";
    w.e.layout.review = try .read(arena.allocator(), "ota.gds · proposal 3", json);
    defer w.e.layout.review = null;
    const a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "label \"Geometry review\"") and has(a, "label \"ota.gds · proposal 3\""));
    try t.expect(has(a, "label \"Layer 68/20 · changed layer 1 of 2\""));
    try t.expect(has(a, "Removed (red)") and has(a, "Bounds (0.0100, 0.0000) to (0.0200, 0.0100)"));
    try t.expect(has(a, "labels, properties, connectivity and checks"));
    try t.expect(has(a, "node layout.review.layer.1 button\n") and !has(a, "Previous layer"));
    try t.expect(has(a, "node layout.review.close button\n  parent layout.head\n"));
    try t.expect(has(a, "node layout.canvas canvas\n") and !has(a, "layout.none"));
}

test "without a layout the picture's place says why, and the sidebar has no Layout button" {
    var w: World = .{};
    try w.init();
    defer w.deinit();
    w.e.layout.b.shown.gds = "";
    var a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(has(a, "node layout.none panel\n  parent layout.canvas\n"));
    try t.expect(has(a, "label \"No layout of this cell yet\""));
    try t.expect(has(a, "  disabled \"1\"\n  tooltip \"there is no layout to open yet\""));
    try t.expect(!has(a, "layout.more") and !has(a, "klayout."));
    try pt.run(&w.e, "view.split", "close");
    a = try pt.present(&w.shell, &w.e, &w.m);
    try t.expect(!has(a, "layout.view"));
}
