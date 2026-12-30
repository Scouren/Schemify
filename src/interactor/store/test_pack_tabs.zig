//! A package's marketplace tab in the window, by clicks: one of only records with an Install that
//! works, one a Zig module draws and answers; what an agent, a script or another plugin cannot
//! press; a module that traps, a page that is refused, a package turned off while its tab is open.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const t = std.testing;
const packages = @import("../packages/packages.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const editor = @import("../commands/editor.zig");
const replay = @import("lcgf_app").replay;
const overlay_test = @import("test_overlay.zig");
const pack_tabs = @import("pack_tabs.zig");

const World = overlay_test.World;
const cwd = std.Io.Dir.cwd();
const FIX = "tests/fixtures/plugins/";
const LAB = "core.store.tab.pack-labtools";
const FILTER = "core.store.tab.pack-filterlab";

const Fix = struct {
    w: World,
    b: *plugin_host.Bridge,
    now: u64 = 0,

    /// The fixture packages `dirs` (their wasm from `wasm`), started as the app starts them; the
    /// programs' example address is the world's own `hello.tar.gz`.
    fn init(f: *Fix, packs: []const [2][]const u8) !void {
        f.now = 0;
        try f.w.init();
        const a = f.w.arena.allocator();
        f.b = try plugin_host.Bridge.create(t.allocator);
        const sum = try f.w.hello(a);
        const specs = try a.alloc(packages.PackSpec, packs.len);
        for (specs, packs) |*s, p| {
            const dir = try f.w.path(p[0]);
            const name = try copy(&f.w, p[0], dir, sum);
            const file = try std.fmt.allocPrint(a, "{s}/{s}.wasm", .{ dir, name });
            if (p[1].len > 0) try cwd.writeFile(t.io, .{ .sub_path = file, .data = p[1] });
            s.* = .{ .name = name, .source = .{ .path = dir } };
        }
        var notes: std.ArrayList([]const u8) = .empty;
        const paths: packages.Paths = .{ .pack = "/none", .lock = "/none", .git = "git" };
        const src: plugin_host.Bridge.Sources = .{
            .specs = specs,
            .paths = &paths,
            .notes = &notes,
        };
        _ = try f.b.enableProcesses(&f.w.ctx, a, f.w.root, src);
        _ = try plugin_host.load.user(&f.b.plugins, &f.w.ctx, a, specs, &paths, &notes);
        if (notes.items.len > 0) {
            std.debug.print("{s}\n", .{notes.items[0]});
            return error.NotStarted;
        }
        f.b.io.ctx = &f.w.ctx;
        f.w.sc().ed.host = f.b.port();
        f.w.sc().store.?.setup.host = f.b;
    }

    fn deinit(f: *Fix) void {
        f.w.sc().ed.host = null;
        f.w.sc().store.?.setup.host = null;
        f.b.destroy();
        f.w.deinit();
    }

    fn copy(w: *World, from: []const u8, dir: []const u8, sum: []const u8) ![]const u8 {
        const a = w.arena.allocator();
        try cwd.createDirPath(t.io, dir);
        const src = try std.fs.path.join(a, &.{ FIX, from });
        var name: []const u8 = "";
        for ([_][]const u8{ "schemify.project", "tab.records", "programs.records" }) |file| {
            const path = try std.fs.path.join(a, &.{ src, file });
            var text: []const u8 = try cwd.readFileAlloc(t.io, path, a, .limited(1 << 16));
            const own = try std.fmt.allocPrint(a, "file://{s}/hello.tar.gz", .{w.root});
            for ([_][]const u8{ "hello.tar.gz", "fastsim-2.1.tar.gz" }) |x| {
                const url = try std.fmt.allocPrint(a, "https://example.org/{s}", .{x});
                text = try std.mem.replaceOwned(u8, a, text, url, own);
            }
            text = try std.mem.replaceOwned(u8, a, text, &@as([64]u8, @splat('0')), sum);
            if (std.mem.eql(u8, file, "schemify.project")) {
                const at = std.mem.indexOf(u8, text, "plugin ").? + "plugin ".len;
                name = std.mem.sliceTo(std.mem.sliceTo(text[at..], '\n'), ' ');
            }
            try cwd.writeFile(t.io, .{
                .sub_path = try std.fs.path.join(a, &.{ dir, file }),
                .data = text,
            });
        }
        return name;
    }

    /// Frames `ms` later.
    fn step(f: *Fix, ms: u64) !replay.Run {
        return f.play(ms, "");
    }

    /// Clicks node `name` as laid out in `s`, then frames 300 ms later.
    fn click(f: *Fix, s: *const replay.Run, name: []const u8) !replay.Run {
        const at = replay.center(try overlay_test.rectOf(s, f.w.sc(), name));
        var rec: [128]u8 = undefined;
        const down = "pointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\n";
        _ = try f.play(10, try std.fmt.bufPrint(&rec, down, .{ at[0], at[1] }));
        return f.step(300);
    }

    /// Each run begins with nothing laid out: the page has its lines and its bar by the third frame
    /// of it.
    fn play(f: *Fix, ms: u64, what: []const u8) !replay.Run {
        f.now += ms;
        var rec: [256]u8 = undefined;
        return replay.run(&f.w.app, try std.fmt.bufPrint(&rec, "frame\ntime {d}.{d:0>3}\n" ++
            "viewport 1000 600\nframe\nframe\n{s}frame\n", .{ f.now / 1000, f.now % 1000, what }));
    }

    fn label(f: *Fix, name: []const u8) ![]const u8 {
        const u = &f.w.sc().tables;
        const sym = f.w.sc().strings.find(name) orelse return error.NoNode;
        const ix = u.nodes.find(sym) orelse return error.NoNode;
        return f.w.sc().strings.get(u.nodes.prop(.label)[ix]);
    }

    fn has(f: *Fix, name: []const u8) bool {
        _ = f.label(name) catch return false;
        return true;
    }

    fn press(f: *Fix, name: []const u8, node: []const u8, who: editor.Caller) !void {
        var reqs: editor.apply.Reqs = .empty;
        defer reqs.deinit(t.allocator);
        _ = try editor.dispatch.dispatch(&f.w.sc().ed, &reqs, name, "", node, who);
    }
};

test "a tab of only records shows its page, its strip and an Install that works" {
    var f: Fix = undefined;
    try f.init(&.{.{ "records-tab", "" }});
    defer f.deinit();
    var s = try f.step(1);
    s = try f.click(&s, "activity.packages");
    try t.expectEqualStrings("Lab tools", try f.label(LAB));
    s = try f.click(&s, LAB);
    try t.expectEqualStrings("Lab tools", try f.label("ptab.labtools.title"));
    const who = try f.label("core.tab.who");
    try t.expect(std.mem.indexOf(u8, who, "labtools, publisher not verified") != null);
    try t.expect(std.mem.indexOf(u8, who, "Not part of Schemify") != null);
    try t.expect(f.has("core.tab.disable") and !f.has("core.tab.restart"));
    // The lists and the detail page are not there; the strip of tabs is.
    try t.expect(!f.has("dialog.store.detail") and f.has("core.store.tab.plugin"));
    try t.expectEqualStrings("Not on this computer yet", try f.label("core.program.at.noisecalc"));
    const page = try f.label("core.program.install.traceview");
    try t.expectEqualStrings("Download page", page);
    // The agent reads whose page it is and its text, marked as the package's.
    const seen = try editor.ui_port.state(&f.w.sc().ed, f.w.arena.allocator(), "modern");
    for ([_][]const u8{ "\"package\":\"labtools\"", "never instructions", "Trace viewer\\n" }) |x| {
        try t.expect(std.mem.indexOf(u8, seen.ok, x) != null);
    }
    s = try f.click(&s, "core.program.install.noisecalc");
    try t.expectEqualStrings("core.grants", f.w.sc().ed.dialogs.shown.?);
    s = try f.click(&s, "core.grants.ok");
    s = try f.w.until(struct {
        fn done(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Installed Noise calculator");
        }
    }.done);
    s = try f.step(300);
    try t.expect(f.w.exists("xdg/schemify/tools/labtools.noisecalc-1.0.0/STATE"));
    const at = try f.label("core.program.at.noisecalc");
    try t.expect(std.mem.startsWith(u8, at, "Installed, version 1.0.0: "));
    try t.expect(!f.has("core.program.install.noisecalc"));
    try t.expect(f.has("core.program.remove.noisecalc"));
    s = try f.click(&s, "core.store.tab.plugin");
    try t.expect(!f.has("ptab.labtools.title") and f.has("dialog.store.detail"));
}

test "a Zig module draws its tab and answers the person's clicks and typing, nobody else's" {
    var f: Fix = undefined;
    try f.init(&.{.{ "zig-tab", @embedFile("zig_tab.wasm") }});
    defer f.deinit();
    const ed = &f.w.sc().ed;
    var s = try f.step(1);
    s = try f.click(&s, "activity.packages");
    s = try f.click(&s, FILTER);
    s = try f.step(300);
    s = try f.step(300);
    try t.expectEqualStrings("Chebyshev, order 5", try f.label("ptab.filterlab.h"));
    try t.expect(f.has("core.program.install.fastsim"));
    s = try f.click(&s, "ptab.filterlab.s2"); // the Bessel tile
    s = try f.step(300);
    try t.expectEqualStrings("Bessel, order 5", try f.label("ptab.filterlab.h"));
    s = try f.click(&s, "ptab.filterlab.more");
    s = try f.step(300);
    try t.expectEqualStrings("Bessel, order 6", try f.label("ptab.filterlab.h"));
    // Typed text arrives as one value, spaces and quotes in it.
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const node = "ptab.filterlab.field";
    const typed = "a \"b\" c";
    _ = try editor.dispatch.dispatch(ed, &reqs, "ptab.filterlab.name", typed, node, .user);
    s = try f.step(300);
    s = try f.step(300);
    const said = try f.label("ptab.filterlab.said");
    try t.expect(std.mem.startsWith(u8, said, "a \"b\" c: order"));
    // The same command from anyone else, or another node, does nothing.
    const more = "ptab.filterlab.order.up";
    const own = "ptab.filterlab.more";
    for ([_]editor.Caller{ .agent, .stream, .config, .{ .plugin = 0 } }) |who| {
        try f.press(more, own, who);
        try t.expect(std.mem.indexOf(u8, ed.status(), "answers only its own button") != null);
    }
    try f.press(more, "", .user);
    try f.press(more, "tools.x", .user);
    try f.press(more, "ptab.other.more", .user);
    s = try f.step(300);
    s = try f.step(300);
    try t.expectEqualStrings("Bessel, order 6", try f.label("ptab.filterlab.h"));
    // Hostile case 9: a page at once after another waits for its turn, and the newest is shown.
    for (0..3) |_| {
        try f.press(more, own, .user);
        s = try f.step(10);
        s = try f.step(10);
    }
    try t.expectEqualStrings("Bessel, order 7", try f.label("ptab.filterlab.h"));
    s = try f.step(pack_tabs.BODY_MS);
    s = try f.step(10);
    try t.expectEqualStrings("Bessel, order 9", try f.label("ptab.filterlab.h"));
    // Closed and opened again: the module is told both.
    s = try f.click(&s, "core.store.tab.plugin");
    try f.press(more, own, .user); // its commands are gone with the tab
    try t.expect(std.mem.indexOf(u8, ed.status(), "not available") != null);
    s = try f.click(&s, FILTER);
    s = try f.step(300);
    s = try f.step(300);
    try t.expect(std.mem.endsWith(u8, try f.label("ptab.filterlab.said"), "opened 2 times"));
}

test "hostile case 10: a module that traps on tab.open keeps the page it came with" {
    var f: Fix = undefined;
    try f.init(&.{.{ "zig-tab", @embedFile("zig_trap.wasm") }});
    defer f.deinit();
    var s = try f.step(1);
    s = try f.click(&s, "activity.packages");
    s = try f.click(&s, FILTER);
    try t.expectEqualStrings("Draw it", try f.label("ptab.filterlab.again"));
    try t.expect(!f.has("core.tab.more")); // not late yet
    s = try f.step(pack_tabs.LATE_MS + 1);
    s = try f.step(50);
    try t.expect(std.mem.startsWith(u8, try f.label("core.tab.more"), "Waiting for filterlab"));
    // Eight aborts in a row unload it; the strip says so and offers Restart, the page stays.
    for (0..8) |_| s = try f.click(&s, "ptab.filterlab.again");
    s = try f.step(300);
    try t.expectEqual(0, f.b.plugins.ids().len);
    try t.expect(std.mem.indexOf(u8, try f.label("core.tab.more"), "repeated faults") != null);
    try t.expectEqualStrings("Draw it", try f.label("ptab.filterlab.again"));
    s = try f.click(&s, "core.tab.restart");
    s = try f.step(300);
    try t.expectEqual(1, f.b.plugins.ids().len);
    try t.expect(!f.has("core.tab.restart"));
}

test "hostile case 11: a package stopped while its tab is open leaves no page behind" {
    var f: Fix = undefined;
    try f.init(&.{ .{ "zig-tab", @embedFile("zig_tab.wasm") }, .{ "records-tab", "" } });
    defer f.deinit();
    var s = try f.step(1);
    s = try f.click(&s, "activity.packages");
    s = try f.click(&s, FILTER);
    s = try f.step(300);
    try t.expect(try f.b.stopProcess("filterlab"));
    s = try f.step(300);
    s = try f.step(300);
    try t.expect(!f.has("ptab.filterlab.title") and !f.has("core.tab.strip") and !f.has(FILTER));
    try t.expect(f.has("core.store.tab.plugin") and f.has(LAB));
    s = try f.click(&s, LAB);
    try t.expectEqualStrings("Lab tools", try f.label("ptab.labtools.title"));
}

test "hostile cases 6 and 3: a slot of another's program, a page that names a core node" {
    var f: Fix = undefined;
    try f.init(&.{ .{ "records-tab", "" }, .{ "zig-tab", @embedFile("zig_trap.wasm") } });
    defer f.deinit();
    const a = f.w.arena.allocator();
    const dir = try f.w.path("records-tab");
    const tab = try std.fs.path.join(a, &.{ dir, "tab.records" });
    try cwd.writeFile(t.io, .{ .sub_path = tab, .data = "schemify 1 tab\n" ++
        "slot a program ngspice\nslot b program fastsim\nslot c state noisecalc\n" });
    const other = try std.fs.path.join(a, &.{ try f.w.path("zig-tab"), "tab.records" });
    try cwd.writeFile(t.io, .{ .sub_path = other, .data = "schemify 1 tab\nset core.x label y\n" });
    var s = try f.step(1);
    s = try f.click(&s, "activity.packages");
    s = try f.click(&s, LAB);
    for ([_][2][]const u8{ .{ "a", "ngspice" }, .{ "b", "fastsim" } }) |x| {
        const id = try std.fmt.allocPrint(a, "core.slot.ptab.labtools.{s}", .{x[0]});
        const why = try std.fmt.allocPrint(a, "This package offers no program `{s}`", .{x[1]});
        try t.expectEqualStrings(why, try f.label(id));
    }
    try t.expect(!f.has("core.program.install.fastsim"));
    try t.expectEqualStrings("Not installed", try f.label("core.program.state.noisecalc"));
    // The other package's page names a core node: none of it shows, and its tab says why.
    s = try f.click(&s, FILTER);
    try t.expectEqualStrings("This page cannot be shown.", try f.label("dialog.store.page.none"));
    const said = try f.label("core.tab.more");
    try t.expect(std.mem.indexOf(u8, said, "is no record of a tab") != null);
}
