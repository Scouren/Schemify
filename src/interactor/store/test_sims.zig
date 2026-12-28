//! SpiceRack as the app ships it, in the window: its Zig module draws the Simulators tab and asks
//! its Python child; a simulator of the person's own is added there, checked on a small circuit
//! here and on a test host (a local stand-in for ssh, never the network), saved and chosen; the
//! agent's `sim.list` says what the page says; a grammar that is no file is refused before
//! anything reads it. Skips without the Python bundle (`SCHEMIFY_SPRACK`).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(function-too-long) one story, from the empty form to the chosen simulator

const std = @import("std");
const t = std.testing;
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const platform = @import("../platform/platform.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const run = @import("../run/run.zig");
const doors = @import("../../app/doors.zig");
const replay = @import("lcgf_app").replay;
const overlay_test = @import("test_overlay.zig");

const World = overlay_test.World;
const has = std.mem.indexOf;
const cwd = std.Io.Dir.cwd();

/// Reads a `mini` netlist, says so when there is no divider in it, and writes v(out) = 0.5 V.
const SIM =
    \\#!/bin/sh
    \\grep -qi '^r1 in out 1k' "$1" && grep -q '^.dcop' "$1" || { echo 'no divider' >&2; exit 2; }
    \\[ -z "$LABSIM_OFF" ] || { echo 'no licence' >&2; exit 3; }
    \\printf 'Title: t\nPlotname: Operating Point\nFlags: real\n' > "$2"
    \\printf 'No. Variables: 2\nNo. Points: 1\n' >> "$2"
    \\printf 'Variables:\n 0 v(in) voltage\n 1 v(out) voltage\nValues:\n0 1\n 0.5\n' >> "$2"
    \\
;
const SSH =
    \\#!/bin/sh
    \\for last; do :; done
    \\while [ "$1" != "--" ]; do shift; done
    \\shift
    \\[ "$1" = nowhere ] && { echo 'ssh: No route to host' >&2; exit 255; }
    \\exec sh -c "$last"
    \\
;

const Fix = struct {
    w: World,
    b: *plugin_host.Bridge,
    cfg: config.Config,
    now: u64 = 0,

    fn init(f: *Fix, py: []const u8) !void {
        f.now = 0;
        try f.w.init();
        errdefer f.w.deinit();
        const a = f.w.arena.allocator();
        const e = &f.w.sc().ed;
        f.b = try plugin_host.Bridge.create(t.allocator);
        f.b.io.ctx = &f.w.ctx;
        var notes: std.ArrayList([]const u8) = .empty;
        _ = try f.b.enableProcesses(&f.w.ctx, a, f.w.root, .{
            .specs = &.{},
            .pydirs = &.{py},
            .always = &.{ "sprack_plugin", "checks_plugin" },
            .notes = &notes,
        });
        if (notes.items.len > 0) {
            std.debug.print("{s}\n", .{notes.items[0]});
            return error.NotStarted;
        }
        var out: std.ArrayList(config.Request) = .empty;
        const root = try f.w.path("user");
        f.cfg = try .fromSource(t.allocator, "", root, &.{}, a, &out);
        e.cfg = null;
        editor.settings_cmd.attach(e, &f.cfg);
        e.host = f.b.port();
        e.sim.ctx = &f.w.ctx;
        e.sim.rig = editor.sim_pick.rigOf(&f.cfg.table);
        e.sim.rig.sprack = try a.dupe([]const u8, &.{try a.dupe(u8, py)});
        e.sim.rig.deck = doors.deckDoor(f.b);
        e.sim.rig.ssh = try f.file("bin/ssh", SSH);
        const s = f.w.sc().store.?;
        s.setup.host = f.b;
        s.setup.table = &f.cfg.table;
    }

    fn deinit(f: *Fix) void {
        const sc = f.w.sc();
        sc.ed.host = null;
        sc.ed.cfg = null;
        sc.ed.sim.rig = .{};
        sc.store.?.setup.host = null;
        sc.store.?.setup.table = null;
        f.b.destroy();
        f.w.deinit();
        f.cfg.deinit();
    }

    /// An executable file of the world; its absolute path.
    fn file(f: *Fix, name: []const u8, text: []const u8) ![]const u8 {
        const at = try f.w.path(name);
        try cwd.createDirPath(t.io, std.fs.path.dirname(at).?);
        const flags: std.Io.Dir.CreateFileOptions = .{ .permissions = .executable_file };
        try cwd.writeFile(t.io, .{ .sub_path = at, .data = text, .flags = flags });
        return at;
    }

    /// What a click on `core.program.<node>` does, or typing `text` in that field.
    fn form(f: *Fix, node: []const u8, text: []const u8) !void {
        const id = try std.fmt.allocPrint(f.w.arena.allocator(), "core.program.{s}", .{node});
        try t.expect(f.composed(id));
        try f.w.cmd("sim.form", text, id);
        try f.until(always);
    }

    /// Frames a little later, until `done` (the child, a run and a page's turn take their time).
    fn until(f: *Fix, done: *const fn (*Fix) bool) !void {
        for (0..600) |_| {
            f.now += 100;
            var rec: [96]u8 = undefined;
            _ = try replay.run(&f.w.app, try std.fmt.bufPrint(&rec, "frame\ntime {d}.{d:0>3}\n" ++
                "viewport 800 600\nframe\n", .{ f.now / 1000, f.now % 1000 }));
            if (done(f)) return;
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
        errdefer std.debug.print("status: {s}\n", .{f.w.sc().ed.status()});
        return error.Timeout;
    }

    fn label(f: *Fix, name: []const u8) []const u8 {
        return overlay_test.labelOf(f.w.sc(), name);
    }

    fn composed(f: *Fix, name: []const u8) bool {
        const sc = f.w.sc();
        return sc.tables.nodes.find(sc.strings.find(name) orelse return false) != null;
    }

    /// Presses Check and waits for its sentence.
    fn check(f: *Fix) ![]const u8 {
        try f.w.cmd("sim.probe", "", "core.program.check");
        try f.until(struct {
            fn done(x: *Fix) bool {
                return x.w.sc().ed.store.checked.result != .runs;
            }
        }.done);
        try f.until(always);
        const text = f.w.sc().ed.store.checked.text;
        try t.expectEqualStrings(text, f.label("core.program.checked"));
        return f.w.arena.allocator().dupe(u8, text);
    }

    /// The store on SpiceRack's tab, its page drawn by the module.
    fn open(f: *Fix) !void {
        var s = try f.w.frame();
        s = try f.w.click(&s, "activity.packages");
        s = try f.w.frame();
        s = try f.w.click(&s, "core.store.tab.sim");
        try f.until(struct {
            fn done(x: *Fix) bool {
                return x.composed("ptab.sprack.split") and x.w.sc().ed.store.sims.loaded;
            }
        }.done);
    }

    fn mine(f: *Fix) !void {
        try f.w.cmd("ptab.sprack.pick.-", "", "ptab.sprack.own");
        try f.until(struct {
            fn done(x: *Fix) bool {
                return x.composed("core.program.new");
            }
        }.done);
    }
};

fn always(_: *Fix) bool {
    return true;
}

/// Reads its GDS, and reports one violation.
const CHECKER =
    \\#!/bin/sh
    \\[ -s "$1" ] || exit 2
    \\echo '{"clean": false, "by_rule": {"m1.w": 1}}' > "$2"
    \\
;

test "a layout tool added on the Layout page runs the check at once, without a restart" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(py);
    defer f.deinit();
    const a = f.w.arena.allocator();
    const e = &f.w.sc().ed;
    // Its folder and Python's alone: whatever checker this computer has stays out of it.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const search = f.w.env.get("PATH").?;
    const python = platform.process.onPath(t.io, &buf, "python3", search);
    try f.w.env.put("PATH", try a.dupe(u8, std.fs.path.dirname(python).?));
    try f.open();
    try f.w.cmd("store.tab.layout", "", "core.store.tab.layout");
    try f.until(struct {
        fn done(x: *Fix) bool {
            return x.composed("core.check.menu.drc") and x.composed("ptab.checks.own");
        }
    }.done);
    try t.expectEqualStrings("Nothing yet", f.label("core.check.menu.drc"));
    try f.w.cmd("ptab.checks.pick.-", "", "ptab.checks.own");
    try f.until(struct {
        fn done(x: *Fix) bool {
            return x.composed("core.program.tool.new");
        }
    }.done);
    try f.form("tool.new", "");
    try f.form("f.kind", "mydrc");
    try f.form("f.path", try f.file("tools/mydrc", CHECKER));
    try f.w.cmd("sim.save", "", "core.program.save");
    try t.expect(std.mem.endsWith(u8, e.status(), "give the arguments of at least one check"));
    try f.form("f.drc", "{gds} {report}");
    try f.w.cmd("sim.save", "", "core.program.save");
    try f.until(struct {
        fn done(x: *Fix) bool {
            return std.mem.eql(u8, x.label("core.check.menu.drc"), "mydrc");
        }
    }.done);
    try t.expectEqualStrings("Nothing yet", f.label("core.check.menu.lvs"));
    const saved = try f.w.tmp.dir.readFileAlloc(t.io, "user/lua/tools.lua", a, .limited(1 << 14));
    try t.expect(has(u8, saved, "drc = \"{gds} {report}\"") != null);

    const cell = std.fs.path.stem(e.session.docs.pathOf(e.active().?[0]).?);
    const gds = try std.fmt.allocPrint(a, "{s}/.schemify/tools/layout/{s}/{s}.gds", .{
        f.w.root, cell, cell,
    });
    try cwd.createDirPath(t.io, std.fs.path.dirname(gds).?);
    try cwd.copyFile("tests/fixtures/layout/dp_synth.gds", cwd, gds, t.io, .{});
    e.closeDialog();
    try f.w.cmd("layout.drc", "", "");
    try f.until(struct {
        fn done(x: *Fix) bool {
            return x.w.sc().ed.layout.call == null;
        }
    }.done);
    try t.expectEqualStrings("DRC: 1 violation, listed in the Layout view", e.status());
}

test "a simulator added on SpiceRack's tab works here and on a host, and is chosen" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(py);
    defer f.deinit();
    const a = f.w.arena.allocator();
    const e = &f.w.sc().ed;
    try f.open();
    try t.expectEqualStrings("Simulators", f.label("ptab.sprack.title"));
    // Its child answered the module: the page says what the library writes.
    try f.until(struct {
        fn done(x: *Fix) bool {
            return x.composed("ptab.sprack.p.w");
        }
    }.done);
    const says = overlay_test.valueOf(f.w.sc(), "ptab.sprack.p.w");
    try t.expect(has(u8, says, "Writes netlists for ") != null);
    try t.expect(has(u8, says, "ngspice") != null);

    try f.mine();
    try f.form("new", "");
    try f.form("f.kind", "ngspice");
    try f.w.cmd("sim.save", "", "core.program.save");
    try t.expectEqualStrings("ngspice is taken: give yours another name", e.status());
    const sim = try f.file("bin/labsim", SIM);
    const here = try std.process.currentPathAlloc(t.io, a);
    const mini = "builtin/sprack/docs/src/examples/mini.spgrammar";
    const grammar = try std.fs.path.join(a, &.{ here, mini });
    try f.form("f.kind", "lab");
    try f.form("f.path", sim);
    try f.form("reads.file", "");
    try f.form("f.grammar", grammar);
    try f.form("f.args", "{netlist} {raw}");
    try f.form("f.raw", "out.raw");
    const works = "It works: 1 V over two 1 kΩ resistors gave 0.5 V";
    try t.expectEqualStrings(works, try f.check());
    const log = ".schemify/runs/simulator-check/0/command.log";
    const ran = try f.w.tmp.dir.readFileAlloc(t.io, log, a, .limited(1 << 12));
    try t.expect(std.mem.startsWith(u8, ran, sim));
    // A simulator that fails says its own last line, and does not "work".
    try f.form("f.env", "LABSIM_OFF=1");
    try t.expect(has(u8, try f.check(), "no licence") != null);
    try f.form("f.env", "");
    // The same on a host, over ssh; and one that cannot be reached.
    try f.form("f.host", "nowhere");
    try t.expect(has(u8, try f.check(), "ssh to `nowhere` failed") != null);
    try f.form("f.host", "me@lab");
    try t.expectEqualStrings(works, try f.check());
    const far = try f.w.tmp.dir.readFileAlloc(t.io, log, a, .limited(1 << 12));
    try t.expect(std.mem.startsWith(u8, far, "ssh me@lab "));

    try f.w.cmd("sim.save", "", "core.program.save");
    try f.until(struct {
        fn done(x: *Fix) bool {
            return std.mem.startsWith(u8, x.w.sc().ed.status(), "Saved lab");
        }
    }.done);
    const saved = try f.w.tmp.dir.readFileAlloc(t.io, "user/lua/tools.lua", a, .limited(1 << 14));
    try t.expect(has(u8, saved, "schemify.sim(\"lab\", { host = \"me@lab\"") != null);
    try f.until(always);
    try f.until(always);
    try t.expect(f.composed("core.program.mine.6")); // its card, after the six built-ins
    // No restart: the menu offers it, and the project's runs go to that host.
    try t.expect(f.composed("core.choose.menu.lab"));
    try f.w.cmd("pkg.use_sim", "", "core.choose.menu.lab");
    try t.expectEqualStrings("lab is this project's simulator", e.status());
    try t.expectEqualStrings("\"lab\"", f.cfg.settings[1].get("simulator").?);
    try t.expectEqual(null, f.cfg.settings[0].get("simulator"));
    try f.until(always);
    try f.until(always);
    try t.expectEqualStrings("Simulator (lab)", f.label("core.choose"));
    const word = editor.DIALECTS[e.dialect];
    const picked = try editor.sim_pick.pick(&f.w.ctx, a, &e.sim.rig, &e.project, word);
    try t.expectEqualStrings("me@lab", picked.ok.remote.?.host);
    try t.expectEqualStrings(grammar, picked.ok.desc.grammar);

    try listEqualsPage(&f);
}

/// `sim.list` as the agent reads it against the page: the same simulators, in the same words.
fn listEqualsPage(f: *Fix) !void {
    const a = f.w.arena.allocator();
    const s = &f.w.sc().ed.store;
    var h = harness.Harness.init(t.allocator, .{
        .root = f.w.root,
        .ctx = &f.w.ctx,
        .config = &f.cfg,
        .choices = &s.choices,
        .chosen = &s.chosen,
    }, .{});
    defer h.deinit();
    const r = try h.call(a, "sim.list", "{}");
    const v = (try std.json.parseFromSliceLeaky(std.json.Value, a, r.done, .{})).object;
    try t.expectEqualStrings("lab", v.get("simulate_starts").?.string);
    var n: usize = 0;
    for ([_][]const u8{ "simulators", "not_ready" }) |key| for (v.get(key).?.array.items) |row| {
        n += 1;
        const name = row.object.get("name").?.string;
        const state = row.object.get("state").?.string;
        if (std.mem.eql(u8, name, "lab")) {
            try t.expectEqualStrings("On me@lab", state);
            continue;
        }
        const node = try std.fmt.allocPrint(a, "core.program.state.{s}", .{name});
        try t.expectEqualStrings(f.label(node), state);
    };
    try t.expectEqual(s.choices.len, n);
    var on_page: usize = 1; // the person's own
    for (s.offers) |o| on_page += @intFromBool(o.row.group == .simulator);
    try t.expectEqual(on_page, n);
}

test "hostile case 13: a grammar that never ends, or is 100 MB, is refused before it is read" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init(py);
    defer f.deinit();
    const a = f.w.arena.allocator();
    try f.open();
    try f.mine();
    const big = try f.file("big.spgrammar", "dialect big\n");
    const file = try cwd.openFile(t.io, big, .{ .mode = .read_write });
    try file.setLength(t.io, 100 << 20);
    file.close(t.io);
    const pipe = try f.w.path("pipe.spgrammar");
    var made = try platform.process.spawn(&f.w.ctx, f.w.root, &.{ "mkfifo", pipe }, "", &.{});
    made.deinit(t.allocator);
    const zero = try f.w.path("zero.spgrammar");
    try cwd.symLink(t.io, "/dev/zero", zero, .{});
    try f.form("new", "");
    try f.form("f.kind", "evil");
    try f.form("f.path", "/bin/true");
    try f.form("reads.file", "");
    for ([_][2][]const u8{
        .{ big, "over 1 MiB" },
        .{ pipe, "not a file" },
        .{ zero, "not a file" },
        .{ "relative.spgrammar", "full path" },
        .{ "/etc/passwd", "neither a simulator's netlists" },
    }) |x| {
        try f.form("f.grammar", x[0]);
        try f.form("f.raw", "out.raw");
        const said = try f.check();
        errdefer std.debug.print("{s}: {s}\n", .{ x[0], said });
        try t.expect(has(u8, said, x[1]) != null);
        try f.w.cmd("sim.save", "", "core.program.save");
        try f.until(always);
        try t.expect(has(u8, f.w.sc().ed.status(), x[1]) != null);
    }
    try t.expect(!f.w.exists("user/lua/tools.lua"));
    // A row written by hand is refused by the run too.
    f.cfg.table.named_sims = .empty;
    try f.cfg.table.named_sims.append(a, .{
        .name = "evil",
        .sim = .{ .path = "/bin/true", .grammar = zero, .args = &.{"{netlist}"} },
        .raw = &.{"out.raw"},
    });
    f.cfg.table.opts.simulator = "evil";
    const e = &f.w.sc().ed;
    const got = try editor.sim_pick.pick(&f.w.ctx, a, &e.sim.rig, &e.project, "ngspice");
    try t.expect(has(u8, got.err, "not a file") != null);
    f.cfg.table.named_sims = .empty;
    f.cfg.table.opts.simulator = "auto";
}
