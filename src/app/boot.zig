//! The app's start-up: the plugin host started on the screen with the paths its children may
//! read, the dev store's test key, the host wired into the agent, the simulator rig and the
//! store, and the view state (themes, zoom, update check) attached.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../interactor/commands/editor.zig");
const presenter_editor = @import("../presenter/editor/contribution.zig");
const platform = @import("../interactor/platform/platform.zig");
const config = @import("../entity/config/config.zig");
const plugin_host = @import("../interactor/plugin/bridge/bridge.zig");
const theme_rows = @import("../theme_rows.zig");
const doors = @import("doors.zig");
const crash = @import("../interactor/crash/crash.zig");

const interactor = struct {
    const store = @import("../interactor/store/overlay.zig");
    const chat = @import("../interactor/chat/chat.zig");
};
const Screen = @import("../app.zig").Screen;

/// The `.spgrammar` files of the user's simulators (`schemify.sim(name, { grammar = ... })`).
fn grammarPaths(a: Allocator, t: *const config.table.Table) Allocator.Error![]const []const u8 {
    const cat = @import("../interactor/run/run.zig").catalogue;
    return cat.grammarPaths(a, try cat.definedOf(a, t.named_sims.items));
}

/// The directory holding the project's kit (the manifest's `PDK` and `PDK_ROOT`), for the
/// plugin children to read; none when the project uses no kit.
fn kitRoot(a: Allocator, sc: *const Screen) Allocator.Error![]const []const u8 {
    const e = &sc.ed;
    const sets = e.project.manifest.sets;
    const setup = @import("../interactor/layout/layout.zig").setup;
    const k = switch (try setup.kit(a, e.session.root, sets, e.sim.rig.env)) {
        .ok => |x| x,
        .err => return &.{},
    };
    const root = std.fs.path.dirname(k.dir) orelse return &.{};
    return a.dupe([]const u8, &.{root});
}

/// The directories of the layout step rows' absolute decks (`schemify.step`), read only for
/// the checks child; a project-relative deck is the project's (read_project), and a path that is
/// not here is a Calibre host's own.
fn stepDecks(
    ctx: *const platform.Context,
    a: Allocator,
    t: *const config.table.Table,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (t.steps) |row| {
        const s = row orelse continue;
        if (!std.fs.path.isAbsolute(s.deck)) continue;
        const d = std.fs.path.dirname(s.deck) orelse continue;
        if (platform.fs.isDir(ctx.io, d)) try out.append(a, d);
    }
    return out.items;
}

/// The directories of the person's own layout programs (`schemify.tool`, a `path` row), read only:
/// the checks child starts them.
fn ownPrograms(
    ctx: *const platform.Context,
    a: Allocator,
    t: *const config.table.Table,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (t.custom.items) |c| if (c.host == null) try out.append(a, c.path);
    for (&config.programs.PROGRAMS) |*p| if (p.group == .layout or p.group == .signoff) {
        if (t.sim(p.kind)) |s| try out.append(a, s.path);
    };
    var n: usize = 0;
    for (out.items) |path| {
        const dir = std.fs.path.dirname(path) orelse continue;
        if (!std.fs.path.isAbsolute(dir) or !platform.fs.isDir(ctx.io, dir)) continue;
        out.items[n] = dir;
        n += 1;
    }
    return out.items[0..n];
}

/// `~/.ssh` when it exists: ssh's config, known hosts and keys, read only, for the checks
/// child's Calibre runs on a host (ssh finds it through the password database, not `HOME`).
fn sshDir(ctx: *const platform.Context, a: Allocator) Allocator.Error![]const []const u8 {
    const home = ctx.environ.get("HOME") orelse return &.{};
    const dir = try std.fs.path.join(a, &.{ home, ".ssh" });
    if (!platform.fs.isDir(ctx.io, dir)) return &.{};
    return a.dupe([]const u8, &.{dir});
}

/// The parts of the app that are packages, by folder; the last wants a program beside the app.
const PARTS = [_][]const u8{
    "cktimg_plugin", "simulators_plugin", "checks_plugin", "interop_plugin",
};

/// Starts the plugin host on `sc`: the user's installed code packages load, and the editor's
/// frame steps reach it (`Editor.host`). A package that cannot load is a warning, not a stop.
pub fn startHost(
    sc: *Screen,
    ctx: *const platform.Context,
    a: Allocator,
    cfg: ?*const config.Config,
    paths: ?@import("../interactor/packages/packages.zig").Paths,
    pydirs: []const []const u8,
    store_root: []const u8,
) !void {
    assert(sc.host == null);
    const host = try plugin_host.Bridge.create(ctx.gpa);
    sc.host = host;
    sc.ed.host = host.port();
    host.io.ctx = ctx;
    // ponytail: the filler lives as long as the process; the session-state tables are its.
    const filler = try ctx.gpa.create(presenter_editor.state_snapshot.Filler);
    filler.* = .init(ctx.gpa);
    host.state = .{ .ctx = filler, .fill = presenter_editor.state_snapshot.fillHook };
    const c = cfg orelse return;
    for (c.table.providers.items) |p| if (!host.dynamic.choose(p.cap, p.package)) {
        std.log.warn("tools.lua: provider: `{s}` is no capability", .{p.cap});
    };
    var notes: std.ArrayList([]const u8) = .empty;
    const specs = try plugin_host.hot.on(a, c.table.packs.items, c.store.off.items);
    const root = sc.ed.session.root;
    // A build with no `schemify-interop` beside it (a plain `zig build`) goes without that part.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const name = "schemify-interop";
    const at = platform.process.onPath(ctx.io, &buf, name, ctx.environ.get("PATH"));
    const interop = !std.mem.eql(u8, at, name);
    _ = try host.enableProcesses(ctx, a, root, .{
        .specs = specs,
        .paths = if (paths) |*x| x else null,
        .pydirs = pydirs,
        .engine = true,
        .always = if (interop) &PARTS else PARTS[0 .. PARTS.len - 1],
        // Every child reads the user's simulator grammars, wherever they lie; one granted
        // `read:PDK_ROOT` the project's kit; the checks child ~/.ssh (Calibre's host) and decks.
        .ro = try grammarPaths(a, &c.table),
        .kit = try kitRoot(a, sc),
        .checks = try std.mem.concat(a, []const u8, &.{
            try sshDir(ctx, a), try stepDecks(ctx, a, &c.table), try ownPrograms(ctx, a, &c.table),
        }),
        .notes = &notes,
    });
    const p = paths orelse return;
    const n = try plugin_host.load.user(&host.plugins, ctx, a, specs, &p, &notes);
    try plugin_host.lazy.hold(host, specs, &p, false);
    for (notes.items) |note| std.log.warn("plugin: {s}", .{note});
    assert(n <= host.plugins.ids().len);
    // The store installs and removes packages while the app runs: load and unload them.
    if (store_root.len == 0) return;
    const store_file = try std.fs.path.join(a, &.{ store_root, config.store.FILE });
    try plugin_host.hot.watch(host, ctx, store_file, c.table.packs.items, p, pydirs);
    host.hot.?.policy = c.table.policy;
}

/// Says once, at the first start after it, that the app crashed and where its report is.
pub fn sayCrash(sc: *Screen, io: std.Io, a: Allocator, state: []const u8) !void {
    if (state.len == 0) return;
    const reports = try std.fs.path.join(a, &.{ state, crash.DIR });
    const path = try crash.takeNotice(io, a, reports) orelse return;
    try sc.ed.sayf("Schemify crashed last time. The report stays here: {s}", .{path});
}

/// Dev builds only (as `pack mirror`'s): also trusts the key in `SCHEMIFY_STORE_TEST_KEY`, to
/// check the store against a locally signed index.
pub fn storeTestKey(
    ctx: *const platform.Context,
    a: Allocator,
    build: config.options.Build,
    store_setup: *interactor.store.Setup,
) !void {
    if (build == .dev) if (ctx.environ.get("SCHEMIFY_STORE_TEST_KEY")) |hex| {
        // Id 2: `signed.check` takes the first key of an id, and id 1 is the store's own.
        const keys = @import("../entity/store/store.zig").KEYS;
        const extra = try a.alloc(@import("../entity/signed/signed.zig").Key, keys.len + 1);
        @memcpy(extra[0..keys.len], keys);
        if (@import("../entity/signed/signed.zig").unhex(32, hex)) |public| {
            extra[keys.len] = .{ .id = 2, .public = public };
            store_setup.keys = extra;
        }
    };
}

/// Hands the started plugin host to the agent, the simulator rig and the PDK store: the
/// agent's tool registry and dynamic tools, its plugin doors, the deck step (a plugin job) and
/// the store's ciel steps (`pdk.fetch` runs as a plugin job on the host's job API).
pub fn wirePorts(
    sc: *Screen,
    set: *interactor.chat.setup.Setup,
    rig: *editor.sim_pick.Rig,
    store_setup: *interactor.store.Setup,
) void {
    assert(sc.host != null);
    set.funcs = sc.host.?.registry();
    if (sc.host.?.procs != null) {
        set.dyn = sc.host.?.dyn();
        sc.ed.tools_dyn = set.dyn;
        set.plugin = .{
            .ctx = sc.host.?,
            .call = doors.pluginCall,
            .start = doors.pluginStart,
            .poll = doors.pluginPoll,
            .stop = doors.pluginStop,
            .reads = doors.pluginReads,
        };
        set.package_dir = .{ .ctx = sc.host.?, .dir = doors.pluginPackageDir };
        rig.deck = doors.deckDoor(sc.host.?); // Simulate's deck step is a plugin job
        store_setup.dyn = &sc.host.?.dynamic;
        store_setup.host = sc.host.?;
        store_setup.jobs = .{ .ctx = sc.host.?, .run = doors.pdkJob };
    }
    set.sims = rig.wrappers.descs;
    set.plugins = interactor.chat.setup.pluginsOf(plugin_host.Bridge, sc.host.?);
}

/// The loaded user config reaches the editor: its options, what `init.lua` asked for as it was
/// read, and the view (`attachView`).
pub fn attachConfig(
    s: *Screen,
    ctx: *const platform.Context,
    a: Allocator,
    set: *const interactor.chat.setup.Setup,
    paths: ?@import("../interactor/packages/packages.zig").Paths,
) !void {
    if (set.config) |c| editor.settings_cmd.attach(&s.ed, c);
    try plugin_host.user.asked(&s.ed, set.asked);
    try attachView(s, ctx, a, set.config, paths);
}

/// The themes the picker lists, the view state (`<state>/view`: theme, zoom, light) and
/// the update check's session; the editor's theme state is attached.
fn attachView(
    s: *Screen,
    ctx: *const platform.Context,
    a: Allocator,
    cfg: ?*const config.Config,
    paths: ?@import("../interactor/packages/packages.zig").Paths,
) !void {
    var notes: std.ArrayList([]const u8) = .empty;
    const specs = if (cfg) |c| c.table.packs.items else &.{};
    const rows = try theme_rows.load(ctx, a, specs, paths, &notes);
    for (notes.items) |note| std.log.warn("theme: {s}", .{note});
    s.themes = rows;
    const ids = try a.alloc([]const u8, rows.len - theme_rows.BUNDLED.len);
    for (ids, rows[theme_rows.BUNDLED.len..]) |*d, r| d.* = r.id;
    const dir = try platform.env.stateDir(ctx, a);
    var text: ?[]const u8 = null;
    if (dir) |d| switch (try platform.fs.read(ctx.io, a, try std.fs.path.join(a, &.{
        d, editor.theme_cmd.VIEW_FILE,
    }))) {
        .ok => |bytes| text = bytes,
        .err => {}, // no view state yet
    };
    try editor.theme_cmd.attach(&s.ed, dir, ids, text);
    editor.sim_choice.follow(&s.ed);
    try editor.layout_cmd.syncPalette(&s.ed);
    s.update = try .create(s.gpa, ctx, .{ .state = dir orelse "" });
    if (cfg) |c| if (c.table.opts.check_app_updates) try s.update.?.startup(&s.ed);
}
