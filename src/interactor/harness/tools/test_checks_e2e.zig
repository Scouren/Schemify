//! The layout checks end to end as the in-app agent runs them: a `python.run` rla script draws a
//! sky130 inverter with pin labels and stages its GDS at the block's path, the person accepts,
//! and `layout.drc`, `layout.lvs`, `layout.erc` and `layout.pex` run through the real checks
//! plugin (`builtin/checks`, started by the process host) with each tool word: magic (and
//! netgen), klayout, calibre. The cell is netlisted as the editor's LVS does.
//!
//! Runs only where the tools are: `SCHEMIFY_SPRACK` (the Python bundle: rla), a kit root that rla
//! reads (`SCHEMIFY_TEST_PDK_ROOT`, holding `sky130A`), and `magic`, `netgen`, `klayout` on PATH
//! (each tool's cases skip without it). Calibre runs only with `SCHEMIFY_TEST_CALIBRE_HOST`
//! (and `SCHEMIFY_TEST_CALIBRE_SETUP`, the script the host sources), on the small decks of
//! tests/fixtures/checks (Schemify's own, written for these tests: no PDK ships a sky130 Calibre
//! deck). `SCHEMIFY_TEST_VERBOSE` prints every result.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures
// tidy: allow-file(function-too-long) one end-to-end scenario
// tidy: allow-file(line-too-long) the agent's scripts are verbatim Python

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const config = @import("../../../entity/config/config.zig");
const process = @import("../../plugin/process/process.zig");
const sheets = @import("../../packages/packages.zig").sheets;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call = @import("call.zig");
const ports = @import("ports.zig");

const PACKAGE = "builtin/checks";

/// The rla script the agent writes: the inverter of Secular's examples/inverter, pins labelled,
/// its GDS staged at the block's path.
const SCRIPT =
    \\import os
    \\import rla, rla.verify
    \\from rla import Bundle, In, InOut, Io, Length, Out, Rect, Shape, Span, Transform, block, layout, nm
    \\from rla.sky130 import LEFT, SKY130, NmosTile, NtapTile, PmosTile, PtapTile
    \\@block(io=Io(vdd=InOut, vss=InOut, din=In, dout=Out))
    \\class Inv:
    \\    nw: Length
    \\    pw: Length
    \\@layout(Inv, SKY130)
    \\def inv_layout(self, cell):
    \\    n = cell.generate(NmosTile(self.nw, 1, LEFT))
    \\    p = cell.generate(PmosTile(self.pw, 1, LEFT))
    \\    n.transform(Transform.reflect_vert())
    \\    p.align_mut("above", p.bbox, n.bbox, 600 * nm)
    \\    dout = Shape("li1", n.io.sd[1].bounding_union(p.io.sd[1])); cell.draw(dout)
    \\    din = Shape("li1", n.io.g[0].bounding_union(p.io.g[0])); cell.draw(din)
    \\    nt = cell.generate(NtapTile(2, 2))
    \\    nt.align_mut("above", nt.bbox, p.bbox); nt.align_mut("center_horizontal", nt.bbox, p.bbox)
    \\    pt = cell.generate(PtapTile(2, 2))
    \\    pt.align_mut("beneath", pt.bbox, n.bbox, -20 * nm); pt.align_mut("center_horizontal", pt.bbox, n.bbox)
    \\    vdd, vss = nt.io.vpb, pt.io.vnb
    \\    s = n.io.sd[0].bbox; cell.draw(Shape("li1", Rect.from_spans(s.hspan(), Span(vss.bbox.b, s.t))))
    \\    s = p.io.sd[0].bbox; cell.draw(Shape("li1", Rect.from_spans(s.hspan(), Span(s.b, vdd.bbox.t))))
    \\    return Bundle(vdd=vdd, vss=vss, din=din, dout=dout)
    \\cell = rla.Library(SKY130).layout(Inv(nw=1200 * nm, pw=2400 * nm))
    \\os.makedirs("out/.schemify/tools/layout/inv", exist_ok=True)
    \\rla.verify.write_gds(cell, "out/.schemify/tools/layout/inv/inv.gds", "inv", rla.verify.pins_of(cell))
    \\
;

/// The agent's rla script for ASAP7: Secular's examples/asap7 inverter (rla.asap7 tiles).
const SCRIPT_ASAP7 =
    \\import os, rla.verify
    \\from rla import Bundle, In, InOut, Io, Library, Out, Rect, Shape, Transform, block, layout
    \\from rla.asap7 import ASAP7, BOUND_B, FIN_P, SEL_V, NmosFin, NtapFin, PmosFin, PtapFin
    \\def m1(cell, a, b):
    \\    return cell.draw(Shape("m1", Rect(a.l, min(a.b, b.b), a.r, max(a.t, b.t))))
    \\@block(io=Io(vdd=InOut, vss=InOut, din=In, dout=Out))
    \\class Inv:
    \\    nfin: int = 3
    \\@layout(Inv, ASAP7)
    \\def inv_layout(t, cell):
    \\    a = FIN_P * t.nfin
    \\    n = cell.generate(NmosFin(t.nfin)).transform(Transform.reflect_vert())
    \\    p = cell.generate(PmosFin(t.nfin)).transform(Transform("R0", 0, -2 * BOUND_B))
    \\    pt = cell.generate(PtapFin(1, 1)).transform(Transform("R0", 0, -(a + SEL_V) - (FIN_P + SEL_V)))
    \\    nt = cell.generate(NtapFin(1, 1)).transform(Transform("R0", 0, -2 * BOUND_B + a + 2 * SEL_V))
    \\    dout = m1(cell, n.io.sd[1].bbox, p.io.sd[1].bbox)
    \\    m1(cell, n.io.sd[0].bbox, pt.io.vnb.bbox)
    \\    m1(cell, p.io.sd[0].bbox, nt.io.vpb.bbox)
    \\    return Bundle(vdd=nt.io.vpb, vss=pt.io.vnb, din=n.io.g, dout=dout)
    \\cell = Library(ASAP7).layout(Inv())
    \\os.makedirs("out/.schemify/tools/layout/inv", exist_ok=True)
    \\rla.verify.write_gds(cell, "out/.schemify/tools/layout/inv/inv.gds", "inv", rla.verify.pins_of(cell))
    \\
;

/// One kit's scenario: where its kit is, the agent's script, the person's step rows.
const Scenario = struct {
    pdk_root: []const u8,
    pdk: []const u8,
    script: []const u8,
    init: []const u8,
    /// The letter of the kit's transistor cards: SKY130's import writes subcircuits.
    card: []const u8 = "X",
    /// The inverter's transistors, n then p: what follows a card's four nodes.
    fets: [2][]const u8 = .{
        "sky130_fd_pr__nfet_01v8 w=1.2 l=0.15",
        "sky130_fd_pr__pfet_01v8 w=2.4 l=0.15",
    },
    /// Directories of the step rows' decks outside the project (read only, as the app gives it).
    decks: []const []const u8 = &.{},
};

/// The inverter: `layout.lvs` netlists it, so its ports are its pins and its devices are there.
const CELL = "schemify 1 shcomp\n\npin vdd inout 0 0\npin vss inout 0 20\n" ++
    "pin din in 0 40\npin dout out 0 60\n\nimpl sch schematic\n\n" ++
    "inst m00001 ./n\n  at 0 0 R0\n  name nmos\ninst m00002 ./p\n  at 200 0 R0\n  name pmos\n\n" ++
    "label n00001 200 0 R0 dout\nlabel n00002 200 20 R0 din\nlabel n00003 0 60 R0 vss\n" ++
    "label n00004 200 60 R0 vdd\n\n" ++
    "port p00001 0 0 R0 dout\nport p00002 0 20 R0 din\nport p00003 0 40 R0 vss\n" ++
    "port p00004 200 40 R0 vdd\n";

/// A transistor of it.
const FET = "schemify 1 shprim\n\npin d inout 0 0\npin g in 0 20\npin s inout 0 40\n" ++
    "pin b inout 0 60\n\nimpl spice spice\n" ++
    "  format cdl \"{s}{{name}} {{d}} {{g}} {{s}} {{b}} {s}\"\n";

/// The checks plugin under the process host, as the app starts it, and the harness's door.
const Checks = struct {
    host: *process.Host,
    tools: []const u8,

    fn start(a: Allocator, root: []const u8, env: *const std.process.Environ.Map, kit_root: []const u8, decks: []const []const u8) !Checks {
        const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = env };
        const tools = (try sheets.read(&ctx, a, .tools, PACKAGE ++ "/config/tools.lua")).ok;
        const ssh = try std.fs.path.join(a, &.{ env.get("HOME") orelse "/", ".ssh" });
        const host = try process.Host.create(t.allocator, t.io, root, env);
        errdefer host.destroy();
        const why = try host.add(.{
            .name = "checks",
            .prefix = "checks",
            .argv = &.{ "python3", "src/plugin.py" },
            .dir = PACKAGE,
            .tools = tools,
            .consented = true,
            .grants = &.{
                "read_project", "write_project", "spawn:klayout",      "spawn:magic",
                "spawn:netgen", "spawn:ssh",     "read:SSH_AUTH_SOCK", "network",
            },
            // As the app gives it: the kit and ~/.ssh, read only (no home directory).
            .ro = try std.mem.concat(a, []const u8, &.{ &.{ kit_root, ssh }, decks }),
        });
        if (why) |text| {
            std.debug.print("checks plugin: {s}\n", .{text});
            return error.PluginNotStarted;
        }
        return .{ .host = host, .tools = tools };
    }

    fn door(c: *Checks) ports.Plugin {
        return .{ .ctx = c.host, .call = callTool, .start = begin, .poll = poll };
    }

    fn callTool(ctx: *anyopaque, a: Allocator, package: u32, _: u32, name: []const u8, args: []const u8) Allocator.Error!platform.Res([]const u8) {
        const host: *process.Host = @ptrCast(@alignCast(ctx));
        return host.callTool(a, package, name, args);
    }

    fn begin(ctx: *anyopaque, _: Allocator, package: u32, name: []const u8, args: []const u8) Allocator.Error!platform.Res(u32) {
        const host: *process.Host = @ptrCast(@alignCast(ctx));
        return host.startTool(package, name, args);
    }

    fn poll(ctx: *anyopaque, a: Allocator, package: u32, ticket: u32) Allocator.Error!?platform.Res([]const u8) {
        const host: *process.Host = @ptrCast(@alignCast(ctx));
        return host.pollTool(a, package, ticket);
    }
};

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn onPath(env: *const std.process.Environ.Map, name: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return std.mem.startsWith(u8, platform.process.onPath(t.io, &buf, name, env.get("PATH")), "/");
}

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    cfg: config.Config,
    dyn: toolcenter.Dynamic,
    checks: Checks,
    h: call.Harness,
    verbose: bool,

    fn a(fx: *Fx) Allocator {
        return fx.arena.allocator();
    }

    /// Runs long tool `tool` with `args` and ticks until it settles: the task's text, the
    /// refusal, or the failure.
    fn run(fx: *Fx, tool: []const u8, args: []const u8) ![]const u8 {
        const r = try fx.h.call(fx.a(), tool, args);
        const d = switch (r) {
            .done => |d| d,
            .err => |e| return e,
            .ask => |q| (try fx.h.answer(fx.a(), q.id, true)).done,
            .pending => return "pending",
        };
        const at = std.mem.indexOf(u8, d, "\"task\":\"") orelse return d;
        const id = d[at + 8 .. at + 8 + std.mem.indexOfScalar(u8, d[at + 8 ..], '"').?];
        const q = try std.fmt.allocPrint(fx.a(), "{{\"task\":\"{s}\"}}", .{id});
        for (0..120_000) |_| {
            try fx.h.tick();
            const s = (try fx.h.call(fx.a(), "task.status", q)).done;
            if (!has(s, "\"state\":\"running\"")) return s;
            t.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return error.NeverEnded;
    }

    fn check(fx: *Fx, tool: []const u8, word: []const u8) ![]const u8 {
        const args = try std.fmt.allocPrint(fx.a(), "{{\"block\":\"inv\",\"tool\":\"{s}\"}}", .{word});
        const got = try fx.run(tool, args);
        if (fx.verbose) std.debug.print("{s} tool={s}: {s}\n", .{ tool, word, got });
        return got;
    }
};

/// A project on kit `kit_root`/sky130A with the inverter cell, the GDS drawn by the agent's rla
/// script and accepted, and the checks plugin.
fn setUp(fx: *Fx, py: []const u8, sc: Scenario) !void {
    const kit_root, const init = .{ sc.pdk_root, sc.init };
    fx.arena = .init(t.allocator);
    fx.tmp = t.tmpDir(.{});
    const a = fx.a();
    const root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
    const manifest = try std.fmt.allocPrint(a, "schemify 1 project\n\nset PDK {s}\nset PDK_ROOT {s}\n", .{ sc.pdk, kit_root });
    try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/flow");
    for ([_][2][]const u8{
        .{ "schemify.project", manifest },
        .{ "inv.shcomp", CELL },
        .{ ".schemify/tools/flow/gates.records", "gates 1\nblock inv inv.shcomp\n" },
        .{ "n.shprim", try std.fmt.allocPrint(a, FET, .{ sc.card, sc.fets[0] }) },
        .{ "p.shprim", try std.fmt.allocPrint(a, FET, .{ sc.card, sc.fets[1] }) },
    }) |f| try fx.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
    try fx.tmp.dir.createDirPath(t.io, "decks");
    for ([_][]const u8{ "m1.svrf", "mos.lvs" }) |d| {
        const from = try std.fmt.allocPrint(a, "tests/fixtures/checks/{s}", .{d});
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 16));
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "decks/{s}", .{d}), .data = bytes });
    }
    fx.env = try t.environ.createMap(a);
    fx.verbose = fx.env.get("SCHEMIFY_TEST_VERBOSE") != null;
    try fx.env.put("SCHEMIFY_SPRACK", py);
    fx.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &fx.env };
    var reqs: std.ArrayList(config.Request) = .empty;
    const src: config.Sources = .{ .init = init, .root = root };
    fx.cfg = try config.Config.load(t.allocator, .user, &src, .{}, a, &reqs);
    for (reqs.items) |r| if (r == .notify) std.debug.print("init: {s}\n", .{r.notify.text});
    fx.cfg.table.opts.agent_python = 2; // ask-unsandboxed: the test answers yes
    fx.dyn = .empty;
    fx.checks = try Checks.start(a, root, &fx.env, kit_root, sc.decks);
    _ = (try fx.dyn.add(t.allocator, 0, fx.checks.tools, .read)).ok;
    fx.h = call.Harness.init(t.allocator, .{
        .root = root,
        .ctx = &fx.ctx,
        .config = &fx.cfg,
        .dyn = &fx.dyn,
        .plugin = fx.checks.door(),
    }, .{});
    if (sc.script.len == 0) return; // the caller places the GDS
    // The agent draws the layout: python.run, the GDS staged at the block's path, Accept.
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "{\"script\":");
    try json.writeStr(sc.script, a, &body);
    try body.appendSlice(a, ",\"stage\":[\".schemify/tools/layout/inv/inv.gds\"],\"timeout_s\":600}");
    const drawn = try fx.run("python.run", body.items);
    if (!has(drawn, "\"bytes\":")) std.debug.print("python.run: {s}\n", .{drawn});
    try t.expect(has(drawn, "{\"path\":\".schemify/tools/layout/inv/inv.gds\",\"bytes\":"));
    var said: std.ArrayList(u8) = .empty;
    try @import("test_call.zig").acceptShown(&fx.h, a, &said);
    _ = try fx.tmp.dir.statFile(t.io, ".schemify/tools/layout/inv/inv.gds", .{});
}

fn tearDown(fx: *Fx) void {
    fx.h.deinit();
    fx.checks.host.destroy();
    fx.dyn.deinit(t.allocator);
    fx.cfg.deinit();
    fx.tmp.cleanup();
    fx.arena.deinit();
}

test "sky130: an rla inverter checked by magic and netgen, klayout, and refusals that name the fix" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const kit_root = t.environ.getPosix("SCHEMIFY_TEST_PDK_ROOT") orelse return error.SkipZigTest;
    var fx: Fx = undefined;
    try setUp(&fx, py, .{ .pdk_root = kit_root, .pdk = "sky130A", .script = SCRIPT, .init = "" });
    defer tearDown(&fx);
    if (onPath(&fx.env, "magic") and onPath(&fx.env, "netgen")) {
        try t.expect(has(try fx.check("layout.drc", "magic"), "\"verdict\":\"pass\""));
        try t.expect(has(try fx.check("layout.lvs", "magic"), "\"verdict\":\"pass\""));
        const pex = try fx.check("layout.pex", "magic");
        try t.expect(has(pex, "\"verdict\":\"pass\"") and has(pex, "coupling_cards"));
        try t.expect(has(try fx.check("layout.erc", "magic"), "magic does not run ERC: klayout, gpurify, calibre can"));
    }
    if (onPath(&fx.env, "klayout")) {
        try t.expect(has(try fx.check("layout.drc", "klayout"), "\"verdict\":\"pass\""));
        // The kit's KLayout LVS runset gives its own verdict, read back, never invented. Under the
        // plugin's sandbox sky130.lvs dies in its memory logger (it runs `pmap`, which reads
        // /proc): the answer is no verdict, with the runset's own error as the reason.
        const lvs = try fx.check("layout.lvs", "klayout");
        const said = has(lvs, "\"verdict\":\"pass\"") or has(lvs, "\"verdict\":\"fail\"");
        try t.expect(said or (has(lvs, "\"verdict\":\"open\"") and has(lvs, "sky130.lvs")));
        try t.expect(has(try fx.check("layout.pex", "klayout"), "no PEX script configured"));
        try t.expect(has(try fx.check("layout.erc", "klayout"), "no KLayout ERC script"));
    }
    try t.expect(has(try fx.check("layout.drc", "calibre"), "calibre"));
}

test "calibre on the configured host: DRC, LVS and ERC through the step rows" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const kit_root = t.environ.getPosix("SCHEMIFY_TEST_PDK_ROOT") orelse return error.SkipZigTest;
    const host = t.environ.getPosix("SCHEMIFY_TEST_CALIBRE_HOST") orelse return error.SkipZigTest;
    const setup = t.environ.getPosix("SCHEMIFY_TEST_CALIBRE_SETUP") orelse "";
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var init: std.ArrayList(u8) = .empty;
    for ([_][2][]const u8{ .{ "drc", "decks/m1.svrf" }, .{ "lvs", "decks/mos.lvs" }, .{ "erc", "decks/m1.svrf" }, .{ "pex", "decks/mos.lvs" } }) |s| {
        try init.print(arena.allocator(), "schemify.step(\"{s}\", {{ tool = \"calibre\", deck = \"{s}\", host = \"{s}\", setup = \"{s}\" }})\n", .{ s[0], s[1], host, setup });
    }
    var fx: Fx = undefined;
    try setUp(&fx, py, .{ .pdk_root = kit_root, .pdk = "sky130A", .script = SCRIPT, .init = init.items, .card = "M" });
    defer tearDown(&fx);
    const drc = try fx.check("layout.drc", "calibre");
    try t.expect(has(drc, "\"verdict\":\"pass\""));
    const lvs = try fx.check("layout.lvs", "calibre");
    try t.expect(has(lvs, "\"verdict\":\"pass\""));
    try t.expect(has(try fx.check("layout.erc", "calibre"), "\"verdict\":\"pass\""));
    // An LVS deck has no extraction tables: xRC refuses on the host, and the answer says so.
    const pex = try fx.check("layout.pex", "calibre");
    try t.expect(has(pex, "\"state\":\"done\"") or has(pex, "\"state\":\"failed\""));
}

test "asap7: an rla inverter by the KLayout stand-ins (DRC, LVS, PEX); Calibre refuses without a deck" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const kit = t.environ.getPosix("SCHEMIFY_TEST_ASAP7_KIT") orelse return error.SkipZigTest;
    const host = t.environ.getPosix("SCHEMIFY_TEST_CALIBRE_HOST") orelse "nohost";
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    // The person's rows: the ASAP7 example's KLayout decks; Calibre on the host has no deck
    // (ASAP7's Calibre decks come from asap.asu.edu and are not installed).
    const dir = try std.Io.Dir.cwd().realPathFileAlloc(t.io, "examples/asap7/kit/klayout", aa);
    var init: std.ArrayList(u8) = .empty;
    for ([_][2][]const u8{ .{ "drc", "asap7_drc.rb" }, .{ "lvs", "asap7_lvs.lvs" }, .{ "pex", "asap7_pex.lvs" } }) |r| {
        try init.print(aa, "schemify.step(\"{s}\", {{ tool = \"klayout\", deck = \"{s}/{s}\" }})\n", .{ r[0], dir, r[1] });
    }
    try init.print(aa, "schemify.step(\"erc\", {{ tool = \"calibre\", host = \"{s}\" }})\n", .{host});
    var fx: Fx = undefined;
    try setUp(&fx, py, .{
        .pdk_root = std.fs.path.dirname(kit).?,
        .pdk = std.fs.path.basename(kit),
        .script = SCRIPT_ASAP7,
        .init = init.items,
        .card = "M",
        .fets = .{ "nmos_rvt w=81n l=20n nfin=3", "pmos_rvt w=81n l=20n nfin=3" },
        // The example's DRC wrapper reads ORFS's deck through a link to the ORFS checkout.
        .decks = &.{ dir, std.Io.Dir.cwd().realPathFileAlloc(t.io, "examples/asap7/kits/orfs-asap7", aa) catch dir },
    });
    defer tearDown(&fx);
    if (!onPath(&fx.env, "klayout")) return error.SkipZigTest;
    try t.expect(has(try fx.check("layout.drc", "klayout"), "\"verdict\":\"pass\""));
    const lvs = try fx.check("layout.lvs", "klayout");
    try t.expect(has(lvs, "\"verdict\":\"pass\"") or has(lvs, "\"verdict\":\"fail\""));
    const pex = try fx.check("layout.pex", "klayout");
    try t.expect(has(pex, "\"extraction\":\".schemify/tools/pex/inv/reports/inv.spice\""));
    // The stand-in writes coupling cards, so the PEX gate's coupling check passes.
    try t.expect(has(pex, "\"verdict\":\"pass\"") and has(pex, "coupling_cards"));
    try t.expect(has(try fx.check("layout.erc", "calibre"), "no Calibre ERC deck"));
}

test "calibre with a kit's own DRC deck on the host: real rules, counts back" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const host = t.environ.getPosix("SCHEMIFY_TEST_CALIBRE_HOST") orelse return error.SkipZigTest;
    const deck = t.environ.getPosix("SCHEMIFY_TEST_CALIBRE_KIT") orelse return error.SkipZigTest;
    const setup = t.environ.getPosix("SCHEMIFY_TEST_CALIBRE_SETUP") orelse "";
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const init = try std.fmt.allocPrint(arena.allocator(), "schemify.step(\"drc\", {{ tool = " ++
        "\"calibre\", deck = \"{s}\", host = \"{s}\", setup = \"{s}\" }})\n", .{ deck, host, setup });
    var fx: Fx = undefined;
    try setUp(&fx, py, .{ .pdk_root = "/usr", .pdk = "kit", .script = "", .init = init });
    defer tearDown(&fx);
    const gds = try std.Io.Dir.cwd().readFileAlloc(t.io, "tests/fixtures/checks/fp15_m1.gds", fx.a(), .limited(1 << 16));
    try fx.tmp.dir.createDirPath(t.io, ".schemify/tools/layout/inv");
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = ".schemify/tools/layout/inv/inv.gds", .data = gds });
    // The deck's path is the host's (it is not on this machine): it never leaves the host.
    const got = try fx.check("layout.drc", "calibre");
    try t.expect(has(got, "\"verdict\":\"fail\"") and has(got, "violations"));
}
