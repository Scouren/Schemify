//! The package commands through the editor's frame: `tools.package_status` shows the user's
//! `schemify.pack.add` specs in a `packages` text tab: none, and a package that is not installed.
//! Run from the repository root.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const config = @import("../../../entity/config/config.zig");
const sim = @import("sim_test.zig");
const net = @import("net_test.zig");
const gpa = t.allocator;

const GHOST = "schemify.pack.add { { path = '/nonexistent/ghost-pkg', name = 'ghost' } }";

fn shown(b: *const sim.Bed) *const @import("../../../entity/session/session.zig").tabs.TextView {
    return b.e.session.tabs.textView() orelse @panic("no text tab");
}

/// The `packages` tab body after `tools.package_status` over init text `source` (null: no
/// user config).
fn status(source: ?[]const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var b: sim.Bed = undefined;
    try net.open(&b, arena.allocator(), null);
    defer b.deinit();
    var reqs: std.ArrayList(config.Request) = .empty;
    const init = source orelse "";
    var cfg = try config.Config.fromSource(gpa, init, b.root, &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    if (source != null) b.e.cfg = &cfg;
    try b.env.put("XDG_DATA_HOME", b.root);
    try net.run(&b, "tools.package_status", "");
    const v = shown(&b);
    try t.expectEqualStrings("packages", v.title);
    return gpa.dupe(u8, v.body);
}

test "package status with no specs says how to add one" {
    const body = try status("");
    defer gpa.free(body);
    const want = "no user packages (`schemify.pack.add` in init.lua)";
    try t.expect(std.mem.indexOf(u8, body, want) != null);
}

test "package status lists a package that is not installed and how many are broken" {
    const body = try status(GHOST);
    defer gpa.free(body);
    try t.expect(std.mem.indexOf(u8, body, "ghost: path - missing\n") != null);
    const want = "1 package(s) missing or broken: run `schemify pack sync`";
    try t.expect(std.mem.indexOf(u8, body, want) != null);
}

test "package status without a user config has nothing to list" {
    const body = try status(null);
    defer gpa.free(body);
    try t.expect(std.mem.indexOf(u8, body, "no user config") != null);
}

const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const ed = @import("../editor.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");

fn bare() !ed.Editor {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    const s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    return .init(gpa, p, s);
}

fn send(e: *ed.Editor, name: []const u8, arg: []const u8, node: []const u8) !void {
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try dispatch.dispatch(e, &reqs, name, arg, node, .user);
}

test "pkg.pick opens the overlay on a layout tool's page, pkg.way sets the install mode" {
    var e = try bare();
    defer e.deinit();
    try send(&e, "pkg.way", "", "store.mode.ssh.row"); // no overlay: nothing
    try t.expect(e.store.view.way == .download);
    try send(&e, "pkg.pick", "", "layout.tool.klayout");
    try t.expect(e.dialogs.open == .store);
    try t.expect(e.store.view.tab == .layout);
    try t.expectEqualStrings("klayout", e.store.view.pick);
    try send(&e, "pkg.way", "", "store.mode.ssh.row");
    try t.expect(e.store.view.way == .remote);
    try send(&e, "pkg.way", "", "store.mode.root.row");
    try t.expect(e.store.view.way == .existing);
    try send(&e, "pkg.pick", "", "layout.tool.ngspice");
    try t.expect(e.store.view.tab == .sim);
}

test "pdk.local.add asks the session to keep the kit's directory and install it" {
    var e = try bare();
    defer e.deinit();
    try send(&e, "view.store", "pdk", "");
    try send(&e, "pdk.local.add", "", "");
    try t.expectEqualStrings("pick a family and type the kit's directory", e.status());
    try send(&e, "pdk.local.field", "", "dialog.store.pdk.pick.sky130.2025.01");
    try send(&e, "pdk.local.field", " /opt/pdks/sky130 ", "dialog.store.pdk.local.path");
    try send(&e, "pdk.local.add", "", "dialog.store.pdk.local.add");
    const r = e.store.reqs.items[e.store.reqs.items.len - 1].pdk;
    try t.expectEqualStrings("pdk.local.add", r.name);
    try t.expectEqualStrings("sky130 /opt/pdks/sky130", r.args);
    try send(&e, "pdk.local.add", "gf180mcu /k", "");
    const last = e.store.reqs.items[e.store.reqs.items.len - 1];
    try t.expectEqualStrings("gf180mcu /k", last.pdk.args);
}
