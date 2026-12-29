//! Settings → Agent → Tools over a real editor and the composed default UI (run from the
//! repository root): the section button, a word for each effect, the tools an agent is offered, a
//! package's among them, the search filter, and nothing of it on another section.
// tidy: allow-file(missing-assertion) test fixtures

const std = @import("std");
const t = std.testing;
const editor = @import("../../../interactor/commands/editor.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;

const PKG =
    \\schemify 1 tools
    \\tool netlist.import2
    \\  effect read
    \\  runs plugin
    \\  doc "Import a SPICE netlist."
    \\  example "{}"
    \\
;

/// Fails unless the formatted record line is in `a`.
fn has(a: []const u8, comptime f: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, f, args);
    if (!pt.has(a, line)) {
        std.debug.print("missing: {s}\n", .{line});
        return error.Missing;
    }
}

test "the page of the agent's tools says what it may do, and lists its tools and packages' ones" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var dyn: toolcenter.Dynamic = .empty;
    defer dyn.deinit(gpa);
    _ = (try dyn.addOf(gpa, 7, .{ .name = "importer" }, PKG, .read)).ok;
    e.tools_dyn = &dyn;
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try pt.run(&e, "view.settings", "");
    try pt.run(&e, "settings.group", "tools");
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try has(a, "node dialog.settings.nav.Tools button\n", .{});
    try has(a, "  label \"What the agent may do\"\n", .{});
    for ([_][]const u8{ "Freely", "Asks you", "Never" }) |word| {
        try has(a, "  label \"{s}\"\n", .{word});
    }
    // The tools as an agent is offered them, not the rows behind them; a package with its own, and
    // nothing of what a row tells the agent.
    try has(a, "  label \"netlist_stage\"\n", .{});
    try t.expect(!pt.has(a, "  label \"netlist.stage\"\n"));
    try has(a, "  value \"Proposes a changed circuit\"\n", .{});
    try has(a, "  label \"importer\"\n", .{});
    try has(a, "  value \"Its tools: import2\"\n", .{});
    try t.expect(!pt.has(a, "Import a SPICE netlist."));
    // The search filters the tools; nothing else shows.
    try pt.run(&e, "settings.search", "import2");
    const found = try pt.present(&shell, &e, &m);
    try t.expect(pt.has(found, "  label \"importer\"\n"));
    try t.expect(!pt.has(found, "  label \"netlist_stage\"\n"));
    try t.expect(!pt.has(found, "  label \"What the agent may do\"\n"));
    // Another section shows no tool.
    try pt.run(&e, "settings.search", "");
    try pt.run(&e, "settings.group", "all");
    try t.expect(!pt.has(try pt.present(&shell, &e, &m), "dialog.settings.tools."));
}
