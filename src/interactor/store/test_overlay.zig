//! Replay tests of the store overlay: LCGF recordings drive the app over the fixture project with a
//! signed index served from a local `file://` (never the internet). The person opens the Store from
//! the activity bar, searches, opens a package's page (its README loads off the frame), clicks
//! Install, sees every grant with its reason, cancels (nothing is written), installs (the spec
//! lands in a file of `lua/plugins/`, the package under the data directory), sees it installed and
//! uninstalls it.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const replay = @import("lcgf_app").replay;
const gui = @import("../../view/gui/gui.zig");
const signed = @import("../../entity/signed/signed.zig");
const store = @import("../../entity/store/store.zig");
const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const sims = @import("sims.zig");
const app_mod = @import("../../app.zig");
const overlay = @import("overlay.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
const Ed25519 = std.crypto.sign.Ed25519;

/// 2026-11-06 00:00 UTC.
pub const NOW: i64 = 1_793_923_200;
const program_os = @tagName(@import("builtin").os.tag);
const program_arch = @tagName(@import("builtin").cpu.arch);
const WASM = "\x00asm\x01\x00\x00\x00";
const README = "## What it adds\n\nLookup tables of gm/Id.\n\n![plot](top.png)\n";

fn sha256(bytes: []const u8) [32]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return d;
}

fn pair() Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(9)) catch unreachable;
}

/// The app over the fixture project, its store session on a local signed index.
pub const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    app: App,
    root: []const u8,

    pub fn init(w: *World) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
            const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "sizer.wasm", .data = WASM });
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "README.md", .data = README });
        try w.tmp.dir.createDirPath(t.io, "user/lua");
        // In the arena: `toolpath.apply` leaks the PATH text it replaces on purpose (a worker
        // may still read it), which the test allocator would report.
        w.env = try t.environ.createMap(a);
        try w.env.put("XDG_DATA_HOME", try std.fs.path.join(a, &.{ w.root, "xdg" }));
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "index", .data = try w.index(a) });
        const cell = try std.fs.path.join(a, &.{ w.root, "amp.shcomp" });
        w.app = .{ .ed = try Screen.create(&w.ctx, a, cell) };
        w.sc().store = try .create(t.allocator, &w.ctx, .{
            .root = try w.path("user"),
            .url = try std.fmt.allocPrint(a, "file://{s}/index", .{w.root}),
            .keys = try a.dupe(store.Key, &.{.{ .id = 1, .public = pair().public_key.toBytes() }}),
            .state = try w.path("state"),
            .paths = .{
                .pack = try w.path("data/pack"),
                .lock = try w.path("user/schemify-pack.lock"),
                .git = "git",
            },
            .now = NOW,
        });
    }

    /// A signed index of `netlist-import` and `sizer` (one release, one grant, a README).
    fn index(w: *World, a: std.mem.Allocator) ![]const u8 {
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(WASM, &sha, .{});
        const hello_tool = try w.hello(a);
        const body = try std.fmt.allocPrint(a,
            \\schemify-index 1
            \\serial 1
            \\published 2026-11-01
            \\expires 2099-12-31
            \\entry hello
            \\publisher openfat
            \\kind tool
            \\license MIT
            \\categories simulation
            \\summary A tiny fake program.
            \\readme
            \\release 1.0.0 url file://{s}/hello.tar.gz {s}
            \\build {s}-{s} file://{s}/hello.tar.gz {s}
            \\grant spawn:hello Runs hello when you ask it to
            \\entry netlist-import
            \\publisher openfat
            \\kind plugin
            \\license Apache-2.0
            \\categories interop
            \\summary Draw schematics from SPICE netlists.
            \\readme
            \\release 0.9.2 url https://example.org/netlist-import.wasm {s}
            \\grant read_project Reads the netlists it draws
            \\entry sizer
            \\publisher openfat
            \\kind plugin
            \\license MIT
            \\categories sizing docs
            \\summary gm/Id lookup tables, sizing and design-centering.
            \\readme file://{s}/README.md
            \\release 0.4.1 url file://{s}/sizer.wasm {s}
            \\grant read_project Needed to read_project for the sizing tables
            \\key 1
            \\
        , .{
            w.root,                    hello_tool,
            program_os,                program_arch,
            w.root,                    hello_tool,
            &@as([64]u8, @splat('4')), w.root,
            w.root,                    &std.fmt.bytesToHex(sha, .lower),
        });
        return signed.sign(pair(), body, try a.alloc(u8, body.len + 139));
    }

    /// `hello.tar.gz` (a top directory, `bin/hello`) in the root; its sha256 in hex.
    pub fn hello(w: *World, a: std.mem.Allocator) ![]const u8 {
        const sh = "mkdir -p hello-1.0.0/bin && printf '#!/bin/sh\\necho hi\\n' > hello-1.0.0/bin/hello" ++
            " && chmod +x hello-1.0.0/bin/hello && tar -czf hello.tar.gz hello-1.0.0";
        var out = try platform.process.spawn(&w.ctx, w.root, &.{ "sh", "-c", sh }, "", &.{});
        defer out.deinit(t.allocator);
        try t.expectEqual(@as(i32, 0), out.status);
        const bytes = try w.tmp.dir.readFileAlloc(t.io, "hello.tar.gz", a, .limited(1 << 20));
        return a.dupe(u8, &std.fmt.bytesToHex(sha256(bytes), .lower));
    }

    pub fn deinit(w: *World) void {
        w.app.deinit();
        w.env.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    pub fn sc(w: *World) *Screen {
        return w.app.ed.?;
    }

    pub fn path(w: *World, rel: []const u8) ![]const u8 {
        return std.fs.path.join(w.arena.allocator(), &.{ w.root, rel });
    }

    pub fn exists(w: *World, rel: []const u8) bool {
        return platform.fs.exists(t.io, w.path(rel) catch unreachable);
    }

    pub fn frame(w: *World) !replay.Run {
        return replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    }

    /// Frames until `done` holds (the fetch or install runs on a lent task), at most ~5 s.
    pub fn until(w: *World, done: *const fn (*World) bool) !replay.Run {
        var s = try w.frame();
        var n: usize = 0;
        while (!done(w)) : (n += 1) {
            if (n == 1000) {
                const e = &w.sc().ed;
                std.debug.print("status: {s}\nnote: {s}\n", .{ e.status(), e.store.note });
                return error.Timeout;
            }
            try t.io.sleep(.fromMilliseconds(5), .awake);
            s = try w.frame();
        }
        return s;
    }

    /// Clicks node `name` as laid out in `s`.
    pub fn click(w: *World, s: *const replay.Run, name: []const u8) !replay.Run {
        const at = replay.center(try rectOf(s, w.sc(), name));
        var rec: [512]u8 = undefined;
        return replay.run(&w.app, try replay.clicks(&rec, &.{at}));
    }

    /// Clicks field `name` and types `text`.
    fn typeIn(w: *World, s: *const replay.Run, name: []const u8, text: []const u8) !replay.Run {
        const at = replay.center(try rectOf(s, w.sc(), name));
        var rec: [512]u8 = undefined;
        const r = try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\nframe\npointer {d} {d}\n" ++
            "frame\nbuttons left\nframe\nbuttons\nframe\ntext {s}\nframe\nframe\n", .{ at[0], at[1], text });
        return replay.run(&w.app, r);
    }

    /// The tile id of package `name` in the listing.
    fn tile(w: *World, name: []const u8) ![]const u8 {
        const list = w.sc().ed.store.items;
        const it = store.items.byNameIn(list, name) orelse return error.NotListed;
        const i = (@intFromPtr(it) - @intFromPtr(list.ptr)) / @sizeOf(store.items.Item);
        return std.fmt.allocPrint(w.arena.allocator(), "dialog.store.item.{d}", .{i});
    }

    /// Runs command `name` as the person with `arg`, from node `node`.
    pub fn cmd(w: *World, name: []const u8, arg: []const u8, node: []const u8) !void {
        var reqs: editor.apply.Reqs = .empty;
        defer reqs.deinit(t.allocator);
        _ = try editor.dispatch.dispatch(&w.sc().ed, &reqs, name, arg, node, .user);
    }

    fn projectFile(w: *World) ![]const u8 {
        const p = try w.path("schemify.project");
        return switch (try platform.fs.read(t.io, w.arena.allocator(), p)) {
            .ok => |b| b,
            .err => "",
        };
    }

    fn toolsFile(w: *World) ![]const u8 {
        const p = try w.path("user/lua/tools.lua");
        return switch (try platform.fs.read(t.io, w.arena.allocator(), p)) {
            .ok => |b| b,
            .err => "",
        };
    }

    pub fn storeFile(w: *World) ![]const u8 {
        const files = @import("test_plugin_files.zig");
        return files.allText(&w.ctx, w.arena.allocator(), try w.path("user"));
    }
};

/// The layout rect of UI node `name` in the smoke run's last frame.
pub fn rectOf(s: *const replay.Run, sc: *const Screen, name: []const u8) !lcgf.types.Rect {
    const sym = sc.strings.find(name) orelse return error.NoSuchNode;
    const i = sc.tables.nodes.find(sym) orelse return error.NoSuchNode;
    const id = gui.ui.idOf(&sc.tables, i);
    if (app_mod.laidRect(s, id)) |r| return r;
    return error.NotLaidOut;
}

fn composed(sc: *const Screen, name: []const u8) bool {
    const sym = sc.strings.find(name) orelse return false;
    return sc.tables.nodes.find(sym) != null;
}

pub fn labelOf(sc: *const Screen, name: []const u8) []const u8 {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    return sc.strings.get(sc.tables.nodes.items(.label)[i]);
}

pub fn valueOf(sc: *const Screen, name: []const u8) []const u8 {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    return sc.strings.get(sc.tables.nodes.prop(.value)[i]);
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "open, search, a page, install with consent (deny, then allow), installed, remove" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    try t.expectEqualStrings("dialog.store", w.sc().ed.dialogs.shown.?);
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.store.note, "Index serial 1");
        }
    }.f);
    const until = "Index serial 1, valid through 2099-12-31";
    try t.expectEqualStrings(until, valueOf(w.sc(), "dialog.store.note"));
    try t.expect(!composed(w.sc(), "dialog.store.preview")); // a live index: no banner
    // Search narrows the list to the one package that matches.
    s = try w.typeIn(&s, "dialog.store.search", "sizer");
    try t.expectEqualStrings("sizer", w.sc().ed.store.view.query);
    try t.expect(composed(w.sc(), try w.tile("sizer")));
    try t.expect(!composed(w.sc(), try w.tile("netlist-import")));
    // Its page: the README arrives off the frame, its image inert.
    s = try w.click(&s, try w.tile("sizer"));
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "dialog.store.d.readme") and
                std.mem.startsWith(u8, valueOf(x.sc(), "dialog.store.d.readme"), "## What");
        }
    }.f);
    try t.expect(has(valueOf(w.sc(), "dialog.store.d.readme"), store.IMAGE_NOTE));
    try t.expectEqualStrings("Install", labelOf(w.sc(), "core.store.install"));
    // Install asks in the core dialog, each grant with its reason; Cancel writes nothing.
    s = try w.click(&s, "core.store.install");
    s = try w.frame();
    try t.expectEqualStrings("core.grants", w.sc().ed.dialogs.shown.?);
    try t.expectEqualStrings(
        "read_project: Needed to read_project for the sizing tables",
        labelOf(w.sc(), "core.grants.row.0"),
    );
    try t.expectEqualStrings("Install sizer 0.4.1: it asks for", labelOf(w.sc(), "core.grants.title"));
    s = try w.click(&s, "core.grants.cancel");
    try t.expectEqualStrings("nothing installed", w.sc().ed.status());
    try t.expectEqualStrings("", try w.storeFile());
    try t.expectEqualStrings("dialog.store", w.sc().ed.dialogs.shown.?);
    // Allow: the spec lands in its plugin file and the package under the data directory.
    s = try w.frame();
    s = try w.click(&s, "core.store.install");
    s = try w.frame();
    s = try w.click(&s, "core.grants.ok");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Installed sizer 0.4.1");
        }
    }.f);
    const file = try w.storeFile();
    try t.expect(has(file, "index = \"sizer\"") or has(file, "sizer"));
    try t.expect(has(file, "read_project"));
    try t.expect(w.exists("data/pack/sizer"));
    const act = try std.mem.replaceOwned(u8, w.arena.allocator(), try w.tile("sizer"), ".item.", ".it.");
    try t.expectEqualStrings("Installed", labelOf(w.sc(), try std.mem.concat(w.arena.allocator(), u8, &.{ act, ".act" })));
    try t.expectEqualStrings("Uninstall", labelOf(w.sc(), "core.store.uninstall"));
    // Remove: the spec and the package's files go.
    s = try w.click(&s, "core.store.uninstall");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Uninstalled sizer");
        }
    }.f);
    try t.expectEqualStrings("", try w.storeFile());
    try t.expect(!w.exists("data/pack/sizer"));
    try t.expect(composed(w.sc(), "core.store.install"));
}

test "without an index the overlay lists what is here, and invents nothing" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.sc().store.?.setup.url = "";
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try w.frame();
    const said = valueOf(w.sc(), "dialog.store.note");
    try t.expect(std.mem.startsWith(u8, said, "No Marketplace address is set"));
    try t.expect(!composed(w.sc(), "dialog.store.preview"));
    try t.expect(w.sc().ed.store.items.len > 0);
    for (w.sc().ed.store.items) |*it| try t.expect(it.entry == null);
}

test "an author's own listing opens on its page, and nothing installs from it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    _ = try w.frame();
    const sc = w.sc();
    const why = try sc.store.?.look(&sc.ed, "src/entity/store/sample.index");
    try t.expectEqual(@as(?[]const u8, null), why);
    _ = try w.frame();
    try t.expect(composed(sc, "dialog.store.preview"));
    try t.expectEqualStrings("analog-autoplace", sc.ed.store.view.pick);
    try w.cmd("core.store.install", "", "core.store.install");
    _ = try w.frame();
    const said = "analog-autoplace: this is a preview: publish the listing first";
    try t.expectEqualStrings(said, sc.ed.status());
}

test "an off built-in turns on from Enable or Install with consent, whatever the index" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    // The index is signed by a key this app does not trust: the overlay lists what is here.
    const other = Ed25519.KeyPair.generateDeterministic(@splat(7)) catch unreachable;
    const keys = [_]store.Key{.{ .id = 1, .public = other.public_key.toBytes() }};
    w.sc().store.?.setup.keys = try w.arena.allocator().dupe(store.Key, &keys);
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try w.until(struct {
        fn f(x: *World) bool {
            const why = "The Marketplace's index was not read: ";
            return std.mem.startsWith(u8, x.sc().ed.store.note, why);
        }
    }.f);
    try t.expect(w.sc().ed.store.list == .here);
    try w.cmd("store.pick", "gmid", "store.pick");
    s = try w.frame();
    // The strip's Enable is live without an index, and asks for the grants first.
    try t.expectEqualStrings("Enable", labelOf(w.sc(), "core.store.enable"));
    s = try w.click(&s, "core.store.enable");
    s = try w.frame();
    try t.expectEqualStrings("core.grants", w.sc().ed.dialogs.shown.?);
    try t.expectEqualStrings("Enable", w.sc().ed.store.consent.?.verb);
    s = try w.click(&s, "core.grants.cancel");
    try t.expectEqualStrings("", try w.storeFile());
    // Install on the built-in is the same Enable: no refusal, no fetch.
    s = try w.frame();
    try w.cmd("core.store.install", "", "core.store.install");
    s = try w.frame();
    try t.expectEqualStrings("core.grants", w.sc().ed.dialogs.shown.?);
    try t.expectEqualStrings("gmid", w.sc().ed.store.consent.?.name);
    s = try w.click(&s, "core.grants.ok");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Enabled gmid");
        }
    }.f);
    try t.expect(has(try w.storeFile(), "builtin = \"gmid\""));
    try t.expectEqualStrings("Disable", labelOf(w.sc(), "core.store.disable"));
}

test "a tab click switches the store's tab (PDKs, Simulators)" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try w.frame();
    s = try w.click(&s, "core.store.tab.pdk");
    try t.expectEqual(.pdk, w.sc().ed.store.view.tab);
    // The click's frame ended with the view stale: the next frame is owed at once, with no
    // timer (`Screen.owedFrame`), so the tab repaints without a mouse move: the replay builds
    // that frame itself, and the view is fresh when it returns.
    try t.expect(!w.sc().ed.flags.ui_stale);
    s = try w.frame();
    try w.cmd("store.tab.sim", "", "core.store.tab.sim"); // its plugin is off: no tab
    s = try w.frame();
    try t.expectEqual(.sim, w.sc().ed.store.view.tab);
}

test "the PDKs tab reads the project's installs; a refused command says why" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try w.frame();
    s = try w.click(&s, "core.store.tab.pdk");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.store.pdks.families.len == 5 and x.sc().ed.store.pdks.progress.len == 0;
        }
    }.f);
    s = try w.frame();
    try t.expect(composed(w.sc(), "dialog.store.pdk.list.sky130"));
    try t.expect(composed(w.sc(), "dialog.store.pdk.now"));
    // A click on a kit shows it; a version or an export with dots in it stays whole.
    try w.cmd("pdk.local.field", "", "dialog.store.pdk.pick.asap7");
    try t.expectEqualStrings("asap7", w.sc().ed.store.pdk_pick);
    try w.cmd("pdk.export", "", "dialog.store.pdk.export.sky130.1.2.3.xschem");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            const said = "pdk.export sky130 1.2.3: refused: not installed";
            return std.mem.startsWith(u8, x.sc().ed.status(), said);
        }
    }.f);
    try t.expectEqual(0, w.sc().ed.store.pdks.installs.len);
    try w.cmd("pdk.use", "sky130 latest", "");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.indexOf(u8, x.sc().ed.status(), "never `latest`") != null;
        }
    }.f);
    try t.expect(!w.exists("schemify.project.bak"));
}

test "pdk.use reloads the project: the kit's library is live without reopening it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    // A local kit (no program runs): the install generates its cells in the project.
    try w.tmp.dir.createDirPath(t.io, "ext/FreePDK45");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "ext/FreePDK45/.keep", .data = "" });
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try w.frame();
    s = try w.click(&s, "core.store.tab.pdk");
    const e = &w.sc().ed;
    const kit = try std.fmt.allocPrint(w.arena.allocator(), "freepdk45 ncsu {s}/ext", .{w.root});
    try w.cmd("pdk.install", kit, "");
    s = try w.until(struct {
        fn f(x: *World) bool {
            const p = &x.sc().ed.store.pdks;
            return p.installs.len == 1 and p.progress.len == 0;
        }
    }.f);
    const libs = e.project.libs.rows.len;
    try w.cmd("pdk.use", "freepdk45 ncsu", "");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.indexOf(u8, x.sc().ed.status(), "project reloaded: ") != null;
        }
    }.f);
    try t.expect(!e.saves.project_reload);
    try t.expect(e.project.libs.rows.len > libs);
    try t.expect(has(try w.projectFile(), "set PDK_ROOT "));
    try t.expect(!has(e.status(), "reopen"));
}

test "the Simulators tab lists the built-ins and a consented wrapper; Save writes the HSPICE row" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const here = try std.process.currentPathAlloc(t.io, a);
    const mini: config.table.PackSpec = .{
        .name = "minisim",
        .source = .{ .path = try std.fmt.allocPrint(a, "{s}/tests/fixtures/run/wrapper_mini", .{here}) },
        .grant = &.{"run_python"},
    };
    w.sc().store.?.setup.hand = &.{mini};
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try w.frame();
    try w.cmd("store.tab.sim", "", "core.store.tab.sim"); // its plugin is off: no tab
    s = try w.frame();
    s = try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.store.sims.loaded;
        }
    }.f);
    const rows = w.sc().ed.store.sims.rows;
    // Six built-ins and the wrapper; a missing fixture fails here, not by indexing.
    try t.expectEqual(@as(usize, 7), rows.len);
    try t.expectEqualStrings("ngspice", rows[0].name);
    try t.expectEqualStrings("hspice", rows[4].name);
    try t.expectEqualStrings("vacask", rows[5].name);
    try t.expectEqualStrings("built-in", rows[5].origin);
    try t.expectEqualStrings("minisim", rows[6].name);
    try t.expectEqualStrings("wrapper", rows[6].origin);
    s = try w.frame();
    // No package draws the page in this world: it says so.
    try t.expect(composed(w.sc(), "dialog.store.sim.off"));
    // The HSPICE row of the owner's remote host, as TODO.md gives it.
    const path = "/CMC/tools/synopsys/hspice_vY-2026.03-SP2-1/hspice/Y-2026.03-SP2-1/hspice/bin/hspice";
    const lic = "/CMC/tools/licenses/synopsys.license";
    try w.cmd("sim.form", "", "core.program.own.hspice");
    try w.cmd("sim.form", path, "core.program.f.path");
    try w.cmd("sim.form", "lab1", "core.program.f.host");
    try w.cmd("sim.form", "SNPSLMD_LICENSE_FILE=" ++ lic, "core.program.f.env");
    try w.cmd("sim.save", "", "core.program.save");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Saved hspice");
        }
    }.f);
    const want = "schemify.sim(\"hspice\", { host = \"lab1\", path = \"" ++ path ++
        "\", env = { SNPSLMD_LICENSE_FILE = \"" ++ lic ++ "\" } })\n";
    try t.expect(std.mem.endsWith(u8, try w.toolsFile(), want));
    // Read back: the config's row is the same sim, and the tab lists it under its host.
    var notes: std.ArrayList([]const u8) = .empty;
    const back = try config.tools.Tools.parse(a, try w.toolsFile(), &notes);
    var table: config.table.Table = .{};
    try config.tools.apply(a, &back, &table, .{});
    const got = table.simOn(.hspice, "lab1").?;
    try t.expectEqualStrings(path, got.path);
    try t.expectEqualStrings("SNPSLMD_LICENSE_FILE", got.env[0].name);
    _ = try w.until(struct {
        fn f(x: *World) bool {
            const r = x.sc().ed.store.sims;
            return r.loaded and r.rows.len == 8 and std.mem.eql(u8, r.rows[5].host, "lab1");
        }
    }.f);
    try w.cmd("sim.forget", "", "core.program.forget");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Forgot your hspice");
        }
    }.f);
    _ = sims;
}

test "sim.probe answers on a worker, sim.install says why not" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try w.frame();
    try w.cmd("store.tab.sim", "", "core.store.tab.sim"); // its plugin is off: no tab
    s = try w.frame();
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return x.sc().ed.store.sims.loaded;
        }
    }.f);
    // A program that is not there: the answer names it; nothing is saved.
    w.sc().ed.store.form[0] = try t.allocator.dupe(u8, "openvaf");
    try w.cmd("sim.form", "/nonexistent/openvaf-nope", "core.program.f.path");
    try w.cmd("sim.probe", "", "core.program.check");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.indexOf(u8, x.sc().ed.status(), "not found on PATH") != null;
        }
    }.f);
    try w.cmd("sim.install", "espice", "");
    try t.expectEqualStrings(
        "sim.install: espice: its store page has the Install button",
        w.sc().ed.status(),
    );
    _ = sims;
}

test "a program installs from the Simulators tab with consent, reaches PATH, and removes" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.env.put("PATH", "/usr/bin:/bin");
    var s = try w.frame();
    s = try w.click(&s, "activity.packages");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.store.note, "Index serial 1");
        }
    }.f);
    try w.cmd("store.tab.sim", "", "core.store.tab.sim"); // its plugin is off: no tab
    s = try w.frame();
    s = try w.frame();
    // The program tiles sit below the simulator rows, past the 600 px viewport: pick by name.
    try w.cmd("store.pick", "hello", "");
    s = try w.frame();
    // Install asks for the grants; Cancel installs and changes nothing.
    s = try w.click(&s, "core.store.install");
    s = try w.frame();
    try t.expectEqualStrings("core.grants", w.sc().ed.dialogs.shown.?);
    try t.expect(has(labelOf(w.sc(), "core.grants.row.0"), "spawn:hello"));
    s = try w.click(&s, "core.grants.cancel");
    try t.expect(!w.exists("xdg/schemify/tools"));
    s = try w.frame();
    s = try w.click(&s, "core.store.install");
    s = try w.frame();
    s = try w.click(&s, "core.grants.ok");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Installed hello 1.0.0");
        }
    }.f);
    try t.expect(w.exists("xdg/schemify/tools/hello-1.0.0/bin/hello"));
    try t.expect(w.exists("xdg/schemify/tools/hello-1.0.0/STATE"));
    try t.expect(std.mem.startsWith(u8, w.env.get("PATH").?, try w.path("xdg/schemify/tools/hello-1.0.0/bin:")));
    try t.expectEqualStrings("", try w.storeFile()); // no spec: the tools directory is the record
    try t.expectEqualStrings("Uninstall", labelOf(w.sc(), "core.store.uninstall"));
    s = try w.click(&s, "core.store.uninstall");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return std.mem.startsWith(u8, x.sc().ed.status(), "Removed hello");
        }
    }.f);
    try t.expect(!w.exists("xdg/schemify/tools/hello-1.0.0"));
    try t.expectEqualStrings("/usr/bin:/bin", w.env.get("PATH").?);
}
