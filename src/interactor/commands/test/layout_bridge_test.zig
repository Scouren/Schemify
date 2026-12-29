//! The layout bridge's editor commands through the editor's frame, on the `inv` fixture and a
//! fake host whose `layout.check` and `layout.view` providers answer canned JSON (what the
//! checks plugin answers), over a fixture GDS at the block's path: DRC, LVS with its netlist,
//! PEX, the net pick, Open in KLayout with the marked nets, and the refusals (no provider, no
//! layout, no kit). No command generates a layout. Run from the repository root.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const commands = @import("../../../entity/commands/cmd.zig");
const doc = @import("../../../entity/doc/doc.zig");
const panes = @import("../../../entity/panes/panes.zig");
const config = @import("../../../entity/config/config.zig");
const platform = @import("../../platform/platform.zig");
const ed = @import("../editor.zig");
const frame = @import("../frame.zig");
const host_port = @import("../host_port.zig");
const apply = @import("../apply.zig");
const layout = @import("../../layout/layout.zig");
const base = @import("net_test.zig");
const sim = @import("sim_test.zig");
const Allocator = std.mem.Allocator;
const gpa = t.allocator;

/// Where the picture of a layout would be: nowhere to dock it.
const PANES = [_]panes.docks.Pane{.{ .id = "agent", .title = "Agent", .dock = .right }};

/// What the fake providers answer, per stage.
const DRC = "{\"clean\":false,\"by_rule\":{\"met1.2\":2,\"met1.1\":1}," ++
    "\"markers\":[{\"rule\":\"met1.2\",\"box_nm\":[0,0,100,50]}]}";
const LVS = "{\"clean\":false,\"mismatches\":[\"net da: 4 vs 3\"],\"opens\":[\"db\"]}";
const PEX = "{\"clean\":true,\"caps\":{\"coupling\":2,\"ground\":3,\"coupling_f\":3e-15," ++
    "\"ground_f\":1e-14},\"conly_caps\":{\"coupling\":0,\"ground\":1,\"coupling_f\":0," ++
    "\"ground_f\":2e-14},\"netlist\":\".schemify/tools/pex/top/top.spice\"}";
const VIEW = "{\"opened\":\"top.gds\",\"markers\":null,\"marked\":1}";

/// The fake host: records each call's capability and request, answers after one empty poll.
const Fake = struct {
    /// The project directory.
    root: []const u8,
    drc: []const u8 = DRC,
    calls: std.ArrayList([2][]const u8) = .empty,
    polled: bool = false,

    fn start(
        ctx: *anyopaque,
        _: Allocator,
        cap: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32) {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        try f.calls.append(gpa, .{ try gpa.dupe(u8, cap), try gpa.dupe(u8, args) });
        f.polled = false;
        return .{ .ok = @intCast(f.calls.items.len) };
    }

    fn poll(
        ctx: *anyopaque,
        _: Allocator,
        cap: []const u8,
        _: u32,
    ) Allocator.Error!?platform.Res([]const u8) {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (!f.polled) {
            f.polled = true;
            return null; // the provider is still working
        }
        const args = f.calls.items[f.calls.items.len - 1][1];
        if (std.mem.eql(u8, cap, "layout.view")) return .{ .ok = VIEW };
        const answer = for ([_][2][]const u8{
            .{ "\"stage\":\"drc\"", f.drc }, .{ "\"stage\":\"lvs\"", LVS },
            .{ "\"stage\":\"pex\"", PEX },
        }) |row| {
            if (std.mem.indexOf(u8, args, row[0]) != null) break row[1];
        } else "{\"clean\":null,\"why\":\"no erc deck\"}";
        return .{ .ok = answer };
    }

    fn deliver(_: *anyopaque, _: *ed.Editor, _: *apply.Reqs, _: u64) Allocator.Error!bool {
        return false;
    }

    fn sync(_: *anyopaque, _: *ed.Editor) Allocator.Error!bool {
        return false;
    }

    fn wake(_: *const anyopaque, _: u64) host_port.Wake {
        return .{};
    }

    fn port(f: *Fake) host_port.Port {
        return .{
            .ctx = f,
            .deliver = deliver,
            .sync = sync,
            .wake = wake,
            .cap_start = start,
            .cap_poll = poll,
        };
    }

    fn deinit(f: *Fake) void {
        for (f.calls.items) |c| {
            gpa.free(c[0]);
            gpa.free(c[1]);
        }
        f.calls.deinit(gpa);
    }

    fn last(f: *const Fake) []const u8 {
        return f.calls.items[f.calls.items.len - 1][1];
    }
};

/// The manifest's `PDK` and `PDK_ROOT`, and the panes.
fn rig(b: *sim.Bed) !void {
    const a = b.arena.allocator();
    b.e.project.manifest.sets = try a.dupe(doc.Assignment, &.{
        .{ .name = "PDK", .value = "sky130A" },
        .{ .name = "PDK_ROOT", .value = "kits" },
    });
    b.e.panes = &PANES;
    // The installed programs: a check runs only on one of these (`setup.checkWord`).
    try b.tmp.dir.createDirPath(t.io, "bin");
    for ([_][]const u8{ "bin/magic", "bin/netgen", "bin/klayout" }) |exe| {
        const f = try b.tmp.dir.createFile(t.io, exe, .{ .permissions = .fromMode(0o755) });
        f.close(t.io);
    }
    try b.env.put("PATH", try std.fs.path.join(a, &.{ b.root, "bin" }));
}

fn open(b: *sim.Bed, a: std.mem.Allocator) !void {
    try base.open(b, a, null);
    try rig(b);
}

fn cmd(b: *sim.Bed, name: []const u8, arg: []const u8, node: []const u8) !void {
    _ = try frame.step(&b.e, .{ .routed = &.{.{ .command = name, .arg = arg, .node = node }} }, 3);
}

/// Frames until no call is in flight.
fn drive(b: *sim.Bed) !void {
    for (0..100) |i| {
        _ = try frame.step(&b.e, .{}, 4 + i);
        if (b.e.layout.call == null) return;
    }
    return error.CallNeverFinished;
}

/// The block's GDS where a layout script would put it (a fixture), and the fake host.
fn placeGds(b: *sim.Bed, fake: *Fake) !void {
    b.e.host = fake.port();
    const fixture = "tests/fixtures/layout/dp_synth.gds";
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, fixture, gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    try b.tmp.dir.createDirPath(t.io, ".schemify/tools/layout/top");
    const rel = ".schemify/tools/layout/top/top.gds";
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = bytes });
}

test "every layout command answers a line, none is a stub; no provider is said, not crashed" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator());
    defer b.deinit();
    const names = [_][]const u8{
        "layout.drc",      "layout.erc",        "layout.lvs",  "layout.pex",
        "layout.annotate", "layout.mismatches", "layout.open", "layout.pick",
    };
    for (names) |name| {
        try cmd(&b, name, "", "");
        try t.expect(b.e.status().len > 0);
        try t.expect(std.mem.indexOf(u8, b.e.status(), "not yet ported") == null);
    }
    try cmd(&b, "layout.drc", "", "");
    const no_gds = "DRC: no layout of top yet: ask the agent in the chat to draw one";
    try t.expectEqualStrings(no_gds, b.e.status());
    var drawn: Fake = .{ .root = b.root };
    defer drawn.deinit();
    try placeGds(&b, &drawn);
    b.e.host = null;
    try cmd(&b, "layout.drc", "", "");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "DRC: no package provides layout.check"));
    try t.expect(b.e.layout.call == null);
    try cmd(&b, "layout.open", "", "");
    const no_view = "layout.open: no package provides layout.view";
    try t.expect(std.mem.startsWith(u8, b.e.status(), no_view));
    try cmd(&b, "layout.annotate", "", "");
    try t.expectEqualStrings("Back-annotate: run the extraction first", b.e.status());
    try cmd(&b, "layout.mismatches", "", "");
    try t.expectEqualStrings("run LVS first", b.e.status());
    try cmd(&b, "layout.field", "", "");
    try cmd(&b, "layout.field", "x", "layout.gen.nothing");
    try t.expect(commands.lookup("layout.generate") == null);
    try t.expect(commands.lookup("layout.ask") == null);
}

test "DRC, LVS and PEX go to the layout.check provider and read back as evidence" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator());
    defer b.deinit();
    var fake: Fake = .{ .root = b.root };
    defer fake.deinit();
    try cmd(&b, "view.pane", "layout", "");
    try t.expect(b.e.session.tabs.area().?.half(.layout) == 1); // the old name, at the right
    try placeGds(&b, &fake);
    try cmd(&b, "layout.drc", "", "");
    try t.expectEqualStrings("DRC: running on top...", b.e.status());
    try t.expectEqualStrings("DRC", b.e.layout.b.running.?);
    try t.expectEqualStrings("layout.check", fake.calls.items[0][0]);
    const want = "{\"tool\":\"klayout\",\"stage\":\"drc\",\"layout\":" ++
        "\".schemify/tools/layout/top/top.gds\",\"top\":\"top\",\"pdk\":\"sky130A\",\"kit_dir\":";
    try t.expect(std.mem.startsWith(u8, fake.last(), want));
    const programs = "\"magic\":{\"path\":\"\",\"host\":\"\"";
    try t.expect(std.mem.indexOf(u8, fake.last(), programs) != null);
    try cmd(&b, "layout.lvs", "", "");
    try t.expectEqual(@as(usize, 1), fake.calls.items.len); // one call at a time
    try drive(&b);
    try t.expectEqualStrings("DRC: 3 violations, listed in the Layout view", b.e.status());
    _ = try frame.step(&b.e, .{}, 200);
    const s = &b.e.layout.b.shown;
    try t.expectEqual(@as(u32, 3), s.drc.?.got.?.total);
    try t.expect(s.drc.?.why.verdict() == .fail);
    try cmd(&b, "layout.drc", "klayout", "");
    try t.expect(std.mem.indexOf(u8, fake.last(), "\"tool\":\"klayout\"") != null);
    try drive(&b);
    try cmd(&b, "layout.lvs", "", "");
    const lvs_req = "\"tool\":\"klayout\",\"stage\":\"lvs\"";
    try t.expect(std.mem.indexOf(u8, fake.last(), lvs_req) != null);
    const net = "\"netlist\":\".schemify/tools/lvs/top/work/";
    try t.expect(std.mem.indexOf(u8, fake.last(), net) != null);
    try drive(&b);
    try t.expectEqualStrings("LVS: 1 mismatch, listed in the Layout view", b.e.status());
    _ = try frame.step(&b.e, .{}, 201);
    try t.expect(s.lvs.?.why.verdict() == .fail);
    try t.expectEqualStrings("db", s.lvs.?.got.?.open_nets.?[0]);
    // The netlist the LVS call names is the cell's CDL.
    const rel = ".schemify/tools/lvs/top/work/top.schematic.spice";
    const cdl = try std.fs.path.join(gpa, &.{ b.root, rel });
    defer gpa.free(cdl);
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, cdl, gpa, .limited(1 << 20));
    defer gpa.free(text);
    try t.expect(std.ascii.findIgnoreCase(text, ".subckt") != null);
    const spice = try std.fs.path.join(gpa, &.{ b.root, ".schemify/tools/pex/top/top.spice" });
    defer gpa.free(spice);
    try std.Io.Dir.cwd().createDirPath(t.io, std.fs.path.dirname(spice).?);
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = spice, .data = "* x\nC1 da db 1f\n" });
    try cmd(&b, "layout.pex", "", "");
    try drive(&b);
    _ = try frame.step(&b.e, .{}, 202);
    try t.expectEqualStrings(".schemify/tools/pex/top/top.spice", s.pex_file);
    // The net pick highlights it in the schematic and says so in the pane.
    try cmd(&b, "layout.field", "", "layout.tab.lvs");
    try t.expectEqual(@as(u8, 2), b.e.layout.b.tab);
    try cmd(&b, "layout.pick", "db", "");
    try t.expectEqualStrings("db", b.e.layout.b.net.get());
    try t.expectEqual(@as(usize, 1), b.e.hl.list().len);
    const picked = "net db: highlighted in the schematic and the layout";
    try t.expectEqualStrings(picked, b.e.layout.b.message.get());
    try t.expect(b.e.layout.b.preview.flat != null);
    try t.expect(b.e.layout.b.preview.flat.?.shapes.items.len > 0);
}

test "a verdict is old once the schematic or the layout is another, and a failure is kept" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator());
    defer b.deinit();
    var fake: Fake = .{ .root = b.root };
    defer fake.deinit();
    try cmd(&b, "view.pane", "layout", "");
    try placeGds(&b, &fake);
    for ([_][]const u8{ "layout.lvs", "layout.drc" }) |check| {
        try cmd(&b, check, "", "");
        try drive(&b);
        _ = try frame.step(&b.e, .{}, 200);
    }
    const w = &b.e.layout.b;
    try t.expect(w.shown.lvs.?.got != null and !w.lvs_old);
    // A rule of the open list is marked where it is broken, and the view goes there.
    try cmd(&b, "layout.field", "", "layout.tab.drc");
    w.follow = .person;
    const rules = w.shown.drc.?.got.?.rules;
    const at = for (rules, 0..) |r, i| {
        if (r.at.len > 0) break i;
    } else rules.len;
    const node = try std.fmt.allocPrint(arena.allocator(), "layout.rule.{d}", .{at});
    try cmd(&b, "layout.pick", "", node);
    try t.expect(w.rule != null and w.rule.? == at and w.follow == .marks);
    const marks = try w.marks(arena.allocator());
    try t.expectEqual(@as(usize, 1), marks.len);
    try t.expect(marks[0][1] < 0 and marks[0][3] == 0); // y down
    // A part of another size: the netlist is another one.
    const h, _ = b.e.active().?;
    var reqs: @import("../apply.zig").Reqs = .empty;
    defer reqs.deinit(gpa);
    const edit = "set_attr inst x00001 wp 9\n";
    const ops = (try doc.optext.opsFromText(arena.allocator(), edit, .shcomp)).ok;
    try @import("../apply.zig").commit(&b.e, &reqs, h, "size", ops);
    _ = try @import("../apply.zig").applyReqs(&b.e, &reqs);
    _ = try frame.step(&b.e, .{}, 210);
    try t.expect(w.lvs_old);
    // Another program writes the layout: both are old, by themselves.
    const rel = ".schemify/tools/layout/top/top.gds";
    const other = "tests/fixtures/layout/foundry_clear.gds";
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, other, gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = bytes });
    _ = try frame.step(&b.e, .{}, 210 + 2 * @import("../disk.zig").LOOK_MS);
    try t.expectEqual(layout.report.Gone.old, w.shown.drc.?.why.gone);
    try t.expectEqual(layout.report.Gone.old, w.shown.lvs.?.why.gone);
    // Without its layout a check cannot run, and its list says so.
    try b.tmp.dir.deleteFile(t.io, rel);
    try cmd(&b, "layout.drc", "", "");
    try t.expect(std.mem.startsWith(u8, w.failed[0].get(), "no layout of top yet"));
}

test "the person's DRC finds what is drawn over a foundry cell, as the agent's does" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator());
    defer b.deinit();
    var fake: Fake = .{ .root = b.root, .drc = "{\"clean\":true,\"by_rule\":{}}" };
    defer fake.deinit();
    try cmd(&b, "view.pane", "layout", "");
    try placeGds(&b, &fake);
    try b.tmp.dir.createDirPath(t.io, "kits/sky130A/libs.ref/sc/maglef");
    const listed = "kits/sky130A/libs.ref/sc/maglef/stdinv.mag";
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = listed, .data = "" });
    for ([_]bool{ true, false, true }) |crosses| {
        const from = if (crosses) "foundry_over.gds" else "foundry_clear.gds";
        const path = try std.fs.path.join(b.arena.allocator(), &.{ "tests/fixtures/layout", from });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const rel = ".schemify/tools/layout/top/top.gds";
        try b.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = bytes });
        try cmd(&b, "layout.drc", "", "");
        try drive(&b);
        _ = try frame.step(&b.e, .{}, 400);
        const drc = &b.e.layout.b.shown.drc.?;
        try t.expectEqual(crosses, drc.why.verdict() == .fail);
        try t.expectEqual(@as(u32, @intFromBool(crosses)), drc.got.?.total);
    }
}

test "Open in KLayout asks the layout.view provider; mismatches mark the flagged nets" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator());
    defer b.deinit();
    var fake: Fake = .{ .root = b.root };
    defer fake.deinit();
    b.e.host = fake.port();
    try cmd(&b, "layout.open", "", "");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "no layout of top yet"));
    try placeGds(&b, &fake);
    try b.e.hl.add(gpa, "out");
    try cmd(&b, "layout.open", "", "");
    try drive(&b);
    try t.expectEqualStrings("layout.view", fake.calls.items[0][0]);
    const gds = "\"layout\":\".schemify/tools/layout/top/top.gds\"";
    try t.expect(std.mem.indexOf(u8, fake.last(), gds) != null);
    try t.expectEqualStrings("opened in KLayout, 1 marked", b.e.status());
    // Mismatches need an LVS run first; with one, its open nets are marked.
    try cmd(&b, "layout.mismatches", "", "");
    try t.expectEqualStrings("run LVS first", b.e.status());
    try cmd(&b, "view.pane", "layout", "");
    try cmd(&b, "layout.lvs", "", "");
    try drive(&b);
    _ = try frame.step(&b.e, .{}, 300);
    try cmd(&b, "layout.mismatches", "", "");
    try drive(&b);
    try t.expect(std.mem.indexOf(u8, fake.last(), "\"nets\":[\"db\"]") != null);
}

test "the two panes' old names open the Layout view at their side, and so does a saved layout" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator());
    defer b.deinit();
    const tabs = &b.e.session.tabs;
    try cmd(&b, "view.pane.klayout", "", "");
    try t.expect(tabs.area().?.half(.layout) == 1 and !tabs.area().?.stacked);
    try cmd(&b, "view.pane.layout", "", "");
    try t.expect(tabs.area().?.half(.layout) == null);
    try cmd(&b, "view.pane_left.klayout", "", "");
    try t.expect(tabs.area().?.half(.layout) == 0);
    try cmd(&b, "view.pane_bottom.layout", "", "");
    try t.expect(tabs.area().?.half(.layout) == 1 and tabs.area().?.stacked);
    var reqs: std.ArrayList(config.Request) = .empty;
    const lua = "schemify.layout.define(\"two\", { right = \"klayout\", bottom = \"layout\" })";
    var cfg = try config.Config.fromSource(gpa, lua, null, &.{}, arena.allocator(), &reqs);
    defer cfg.deinit();
    b.e.cfg = &cfg;
    defer b.e.cfg = null;
    try cmd(&b, "view.layout.two", "", "");
    try t.expect(tabs.area().?.half(.layout) == 1 and !tabs.area().?.stacked);
    try t.expect(!std.mem.startsWith(u8, b.e.status(), "view.layout"));
}

test "send to viewer needs highlighted nets and open waves" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator());
    defer b.deinit();
    try cmd(&b, "highlight.send_selected_net_pins_to_viewer", "", "");
    try t.expectEqualStrings("no highlighted nets (k highlights)", b.e.status());
    try b.e.hl.add(gpa, "out");
    try cmd(&b, "simulation.send_highlighted_nets_to_viewer", "", "");
    try t.expectEqualStrings("send to viewer: no waves open (simulate first)", b.e.status());
}

test "manual layout review captures the saved GDS then compares without changing either input" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try open(&b, a);
    defer b.deinit();
    var fake: Fake = .{ .root = b.root };
    defer fake.deinit();
    try placeGds(&b, &fake);
    try cmd(&b, "view.pane", "layout", "");
    try cmd(&b, "layout.field", "", "layout.review.capture");
    try t.expect(b.e.layout.baseline.len > 0);
    const before = try a.dupe(u8, b.e.layout.baseline);
    const rel = ".schemify/tools/layout/top/top.gds";
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = "changed" });
    try cmd(&b, "layout.field", "", "layout.review.compare");
    const call = b.e.layout.call.?;
    try t.expectEqualStrings("layout.compare", call.cap);
    const dir = try a.dupe(u8, call.block);
    const cwd = std.Io.Dir.cwd();
    const p = try std.fs.path.join(a, &.{ dir, "before.gds" });
    try t.expectEqualSlices(u8, before, try cwd.readFileAlloc(t.io, p, a, .limited(1 << 20)));
    const q = try std.fs.path.join(a, &.{ dir, "after.gds" });
    try t.expectEqualStrings("changed", try cwd.readFileAlloc(t.io, q, a, .limited(64)));
    const result = try std.fs.path.join(a, &.{ dir, "geometry.json" });
    try cwd.writeFile(t.io, .{ .sub_path = result, .data = "{\"dbu\":0.001,\"layers\":[]}" });
    try drive(&b);
    try t.expect(b.e.layout.review != null);
    try t.expect(b.e.session.tabs.area().?.half(.layout) != null); // it opened to show it
    try t.expectError(error.FileNotFound, cwd.access(t.io, q, .{}));
    try t.expectEqualStrings("changed", try b.tmp.dir.readFileAlloc(t.io, rel, a, .limited(64)));
    try cmd(&b, "layout.field", "", "layout.review.close");
    try t.expect(b.e.layout.review == null);
    try t.expectEqualSlices(u8, before, b.e.layout.baseline);
}
