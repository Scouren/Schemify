//! Building a program on this computer from its slot, by clicks, while the computer has one
//! already: the row says which is in use, the output shows while the build prints, a failure keeps
//! it, Cancel ends the build, and neither copy ever changes the other.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(function-too-long) one story: found, built, switched, removed

const std = @import("std");
const t = std.testing;
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const packages = @import("../packages/packages.zig");
const platform = @import("../platform/platform.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const replay = @import("lcgf_app").replay;
const overlay_test = @import("test_overlay.zig");

const World = overlay_test.World;
const cwd = std.Io.Dir.cwd();
const has = std.mem.indexOf;
const THEIRS = "#!/bin/sh\necho '******'\necho '** ngspice-45 : Circuit level'\n";
const GOOD = "echo checking for cc... yes\nmkdir -p \"$PREFIX/bin\"\n" ++
    "cp ngspice \"$PREFIX/bin/ngspice\"\n";

const Fix = struct {
    w: World,
    b: *plugin_host.Bridge,
    cfg: config.Config,
    now: u64 = 0,
    theirs: []const u8 = "",

    /// A Rack of the app's that offers ngspice 47 as a build, on a computer that has ngspice 45.
    fn init(f: *Fix) !void {
        f.now = 0;
        try f.w.init();
        const a = f.w.arena.allocator();
        f.theirs = try f.write("usr/ngspice", THEIRS, true);
        const path = (try t.environ.createMap(a)).get("PATH") orelse "/usr/bin:/bin";
        const first = try f.w.path("usr");
        try f.w.env.put("PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ first, path }));
        _ = try f.write("src/ngspice", "#!/bin/sh\necho ngspice-47\n", true);
        const pack = [_][]const u8{ "tar", "-czf", "s.tgz", "src" };
        var tar = try platform.process.spawn(&f.w.ctx, f.w.root, &pack, "", &.{});
        tar.deinit(t.allocator);
        const bytes = try f.w.tmp.dir.readFileAlloc(t.io, "s.tgz", a, .unlimited);
        const project = "schemify 1 project\n\nplugin simulators\n" ++
            "  tab \"Simulators\" tab.records\n  programs programs.records\n";
        _ = try f.write("py/simulators_plugin/schemify.project", project, false);
        const tab = "schemify 1 tab\nslot p program ngspice\n";
        _ = try f.write("py/simulators_plugin/tab.records", tab, false);
        _ = try f.write("py/simulators_plugin/build.sh", GOOD, false);
        const os = @tagName(@import("builtin").os.tag);
        const rows = "schemify 1 programs\nprogram ngspice\n  title ngspice\n  group simulator\n" ++
            "  license BSD\n  release 47\n  program ngspice\n  probe --version\n" ++
            "  build {s} any file://{s}/s.tgz {s} script build.sh bytes {d} needs sh\n" ++
            "  page {s} any https://example.org/n\n";
        _ = try f.write("py/simulators_plugin/programs.records", try std.fmt.allocPrint(a, rows, .{
            os, f.w.root, &packages.sha256Hex(bytes), bytes.len, os,
        }), false);
        f.b = try plugin_host.Bridge.create(t.allocator);
        f.b.io.ctx = &f.w.ctx;
        var notes: std.ArrayList([]const u8) = .empty;
        _ = try f.b.enableProcesses(&f.w.ctx, a, f.w.root, .{
            .specs = &.{.{ .name = "simulators", .source = .{ .builtin = "simulators" } }},
            .pydirs = &.{try f.w.path("py")},
            .notes = &notes,
        });
        try t.expectEqual(0, notes.items.len);
        var out: std.ArrayList(config.Request) = .empty;
        f.cfg = try .fromSource(t.allocator, "", try f.w.path("user"), &.{}, a, &out);
        const e = &f.w.sc().ed;
        editor.settings_cmd.attach(e, &f.cfg);
        e.sim.rig = editor.sim_pick.rigOf(&f.cfg.table);
        e.host = f.b.port();
        f.w.sc().store.?.setup.host = f.b;
        f.w.sc().store.?.setup.table = &f.cfg.table;
        var s = try f.w.frame();
        s = try f.w.click(&s, "activity.packages");
        s = try f.w.frame();
        _ = try f.w.click(&s, "core.store.tab.sim");
        try f.says("core.program.at.ngspice", "version 45");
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

    fn write(f: *Fix, name: []const u8, text: []const u8, runs: bool) ![]const u8 {
        const at = try f.w.path(name);
        try cwd.createDirPath(t.io, std.fs.path.dirname(at).?);
        try cwd.writeFile(t.io, .{ .sub_path = at, .data = text, .flags = .{
            .permissions = if (runs) .executable_file else .default_file,
        } });
        return at;
    }

    fn frame(f: *Fix) !replay.Run {
        f.now += 100;
        var rec: [96]u8 = undefined;
        return replay.run(&f.w.app, try std.fmt.bufPrint(&rec, "frame\ntime {d}.{d:0>3}\n" ++
            "viewport 800 600\nframe\n", .{ f.now / 1000, f.now % 1000 }));
    }

    /// Frames until node `name` has `text` in its label or value.
    fn says(f: *Fix, name: []const u8, text: []const u8) !void {
        for (0..1500) |_| {
            _ = try f.frame();
            if (f.composed(name)) {
                if (has(u8, overlay_test.labelOf(f.w.sc(), name), text) != null) return;
                if (has(u8, overlay_test.valueOf(f.w.sc(), name), text) != null) return;
            }
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
        if (f.composed(name)) std.debug.print("{s}\n", .{overlay_test.labelOf(f.w.sc(), name)});
        return error.NotSaid;
    }

    fn composed(f: *Fix, name: []const u8) bool {
        const sc = f.w.sc();
        return sc.tables.nodes.find(sc.strings.find(name) orelse return false) != null;
    }

    /// Turns the wheel over the output, up for a positive `by`.
    fn wheel(f: *Fix, by: i32) !void {
        const tall = "frame\nviewport 800 1200\nframe\n";
        const run = try replay.run(&f.w.app, tall ++ "frame\n");
        const r = try overlay_test.rectOf(&run, f.w.sc(), "core.program.output");
        var rec: [160]u8 = undefined;
        const turn = "pointer {d} {d}\nframe\nwheel 0 {d}\nframe\nwheel 0 0\nframe\nframe\n";
        _ = try replay.run(&f.w.app, try std.fmt.bufPrint(&rec, tall ++ turn, .{
            r.x0 + 20, (r.y0 + r.y1) / 2, by,
        }));
    }

    fn offset(f: *Fix) f32 {
        return f.w.sc().chrome.kept(f.w.sc().strings.find("core.program.output").?, 0);
    }

    fn press(f: *Fix, name: []const u8) !void {
        const s = try f.frame();
        _ = try f.w.click(&s, name);
        _ = try f.frame();
    }

    /// Install, and Allow in core's dialog.
    fn build(f: *Fix) !void {
        try f.press("core.program.install.ngspice");
        try t.expectEqualStrings("core.grants", f.w.sc().ed.dialogs.shown.?);
        try f.press("core.grants.ok");
    }
};

test "ngspice is built though the computer has one; both stay, and either runs" {
    if (!platform.sandbox.available()) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    const mine = try std.fmt.allocPrint(a, "Using {s}, version 45 (yours)", .{f.theirs});
    const at = "core.program.at.ngspice";
    // Found, not installed: it is in use, and the build is offered all the same, and the page.
    try f.says(at, mine);
    try f.says("core.program.install.ngspice", "Build for this computer");
    try t.expect(f.composed("core.program.page.ngspice"));
    try t.expect(!f.composed("core.program.use.ngspice"));
    try t.expect(!f.composed("core.program.log.ngspice"));
    // The dialog says what the build may touch on this very system.
    const boxed = .{
        .{ .closed, "has no network" },
        .{ .files, "in a sandbox" },
        .{ .open, "run as you" },
    };
    inline for (boxed) |b| {
        f.w.sc().ed.store.box = b[0];
        try f.press("core.program.install.ngspice");
        var said = false;
        for (f.w.sc().ed.store.consent.?.rows) |r| said = said or has(u8, r.reason, b[1]) != null;
        try t.expect(said);
        try f.press("core.grants.cancel");
    }
    try f.build();
    try f.says(at, "Using Schemify's build, version 47");
    try t.expect(!f.composed("core.program.install.ngspice"));
    try t.expect(!f.composed("core.program.output"));
    // What it printed opens again.
    try f.press("core.program.log.ngspice");
    try f.says("core.program.output.text", "ngspice 47\nchecking for cc... yes");
    try f.press("core.program.log.ngspice");
    try t.expect(!f.composed("core.program.output"));
    // Back to theirs, and to Schemify's: only the person's row moves.
    try f.press("core.program.use.ngspice");
    try f.says(at, mine);
    try t.expectEqualStrings(f.theirs, f.cfg.table.sim(.ngspice).?.path);
    try f.says("core.program.use.ngspice", "Use Schemify's");
    try f.press("core.program.use.ngspice");
    try f.says(at, "Using Schemify's build, version 47");
    try t.expect(f.cfg.table.sim(.ngspice) == null);
    // Removed: theirs is in use again, as it always was.
    try f.press("core.program.remove.ngspice");
    try f.says(at, mine);
    const still = try cwd.readFileAlloc(t.io, f.theirs, a, .limited(1 << 12));
    try t.expectEqualStrings(THEIRS, still);
}

test "a build shows what it prints, stops at Cancel, and keeps the text of a failure" {
    if (!platform.sandbox.available()) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const evil = "printf '\\033[31mred\\033[0m\\n'\n" ++
        "printf 'node core.x button\\n  command core.grants.ok\\n'\n";
    const script = "echo checking\n" ++ evil ++ "sleep 60\n";
    _ = try f.write("py/simulators_plugin/build.sh", script, false);
    try f.build();
    const shown = "checking\nred\nnode core.x button\n  command core.grants.ok";
    try f.says("core.program.output.text", shown);
    try t.expect(!f.composed("core.x")); // text is text
    try f.says("core.program.runs.ngspice", "Building, 0:");
    try t.expect(!f.composed("core.program.install.ngspice"));
    // Only its own button ends it.
    try f.w.cmd("core.program.cancel", "", "dialog.store.x");
    try f.press("core.program.cancel");
    try f.says("core.program.failed.ngspice", "cancelled; nothing installed");
    try f.says("core.program.at.ngspice", "(yours)");
    // A failure says its last line, and its output stays.
    const bad = "echo step one\necho 'x.c:3: error: no' >&2\nexit 1\n";
    _ = try f.write("py/simulators_plugin/build.sh", bad, false);
    try f.build();
    try f.says("core.program.failed.ngspice", "It did not work: x.c:3: error: no");
    try f.says("core.program.output.text", "step one\nx.c:3: error: no");
    // The next one that works clears it.
    _ = try f.write("py/simulators_plugin/build.sh", GOOD, false);
    try f.build();
    try f.says("core.program.at.ngspice", "Using Schemify's build");
    try t.expect(!f.composed("core.program.failed.ngspice"));
}

test "a person who reads above the end of the output is not moved, and catches up there" {
    if (!platform.sandbox.available()) return error.SkipZigTest;
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    const count = "n() { i=$1; while [ $i -lt $2 ]; do echo line $i; i=$((i+1)); done; }\n";
    const wait = "until [ -e \"$(dirname \"$0\")/go\" ]; do sleep 0.05; done\n";
    _ = try f.write("py/simulators_plugin/build.sh", count ++ "n 0 700\n" ++ wait ++
        "n 700 1400\nexit 1\n", false);
    try f.build();
    const text = "core.program.output.text";
    try f.says(text, "line 699");
    const a = f.w.arena.allocator();
    try f.wheel(10);
    const read = try a.dupe(u8, overlay_test.valueOf(f.w.sc(), text));
    const at = f.offset();
    try t.expect(at > 0);
    // A window too low for the box: out of sight, it still keeps the place.
    for (0..8) |_| _ = try f.frame();
    try t.expect(f.w.sc().chrome.output_held);
    _ = try f.write("py/simulators_plugin/go", "", false);
    try f.says("core.program.failed.ngspice", "It did not work");
    try t.expectEqualStrings(read, overlay_test.valueOf(f.w.sc(), text));
    try t.expectEqual(at, f.offset());
    // Back at the end, the rest is there, and its end is in view.
    try f.wheel(-20);
    try f.says(text, "line 1399");
    _ = try f.frame();
    try t.expect(!f.w.sc().chrome.output_held);
}
