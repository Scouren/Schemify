//! The window's app. The layers under `src/`:
//!
//!     entity/      the tables (plain data, no LCGF)
//!     interactor/  the only writer of those tables
//!     presenter/   pure: entity -> the rows the view draws
//!     view/gui/    LCGF: draws those rows, returns the frame's intents
//!     router/      which dialog is open
//!
//! The editor screen: router (the open dialog) →
//! present (the state contribution's tree records composed, its values patched in place; the
//! scene and the canvas model) → draw → interact (the view's
//! intents become routed commands, key chords and canvas gestures through
//! `editor.frame.step`). No callbacks: the view returns intents and this file hands them to
//! the interactor, as LCGF hands input rows to its host (LCGF docs/DESIGN.md). An idle frame
//! recomposes nothing and rebuilds no scene; the window sleeps until input or `wakeMs`.
//!
//! Around the spine (`Screen.present`, `Screen.frame`) the files of `app/` hold what it calls:
//! `compose` (the UI presented and composed), `canvas_area` (the canvas, waves and layout
//! presenters), `projects` (opening, switching, saves and the state files), `answers` (the files
//! a pane reads, links), `boot` (start-up and the plugin host's wiring), `doors` (the plugin
//! ports), `focus` (the field with the keyboard), `appearance` (the system's light or dark) and
//! `dev` (dev builds' frame hooks).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lcgf = @import("lcgf");
const lcgf_app = @import("lcgf_app");
const ui = @import("entity/ui/ui.zig");
const keymap = @import("entity/keymap/keymap.zig");
const editor = @import("interactor/commands/editor.zig");
const presenter_editor = @import("presenter/editor/contribution.zig");
const presenter_canvas = @import("presenter/canvas/canvas.zig");
const canvas = @import("entity/canvas/canvas.zig");
const session_mod = @import("entity/session/session.zig");
const panes = @import("entity/panes/panes.zig");
const spines = @import("interactor/spines/spines.zig");
const platform = @import("interactor/platform/platform.zig");
const config = @import("entity/config/config.zig");
const gui = @import("view/gui/gui.zig");
const plugin_host = @import("interactor/plugin/bridge/bridge.zig");
const interactor = struct {
    const chat = @import("interactor/chat/chat.zig");
    const store = @import("interactor/store/overlay.zig");
    const update = @import("interactor/update/session.zig");
};
const theme_rows = @import("theme_rows.zig");
const sel_marks = @import("sel_marks.zig");
const sim_rig = @import("sim_rig.zig");
const appearance = @import("app/appearance.zig");
const boot = @import("app/boot.zig");
const canvas_area = @import("app/canvas_area.zig");
const compose = @import("app/compose.zig");
const dev = @import("app/dev.zig");
const doors = @import("app/doors.zig");
const focus = @import("app/focus.zig");
const projects = @import("app/projects.zig");
const view = struct {
    const ui = gui.ui;
    const keys = gui.keys;
    const field = gui.field;
    const canvas = gui.canvas;
};

const Frame = lcgf.frame.Frame;
const Events = lcgf.shell_iface.Events;
const Editor = editor.Editor;
const Request = editor.dispatch.Request;

pub const App = struct {
    /// The editor screen, once `openEditor` made it.
    ed: ?*Screen = null,
    /// Canvas labels in the window's fonts: `lcgf_app.run` fills it before the first frame.
    labels: lcgf_app.Labels = .{},
    /// The frame's tree, laid out once `build` returned (tests: `laid`).
    tree: ?*const lcgf.tree.Tree = null,

    pub fn build(app: *App, f: *Frame, _: *const Events) void {
        app.tree = f.tree();
        app.ed.?.build(f, app.labels) catch |e| {
            // ponytail: out of memory drops the frame; the next input retries.
            std.log.err("editor frame: {s}", .{@errorName(e)});
        };
        // `file.quit`, its questions answered: the window ends, `run` returns, and `deinit` waits
        // for the saves still queued.
        f.ctx.platform.close = app.ed.?.ed.flags.quit;
    }

    /// The person closed the window: `file.quit`, which asks about unsaved work first and is the
    /// one that ends it. The next frame runs it.
    pub fn closing(app: *App) bool {
        const s = app.ed orelse return true;
        s.closing = true;
        return false;
    }

    /// The window's images: the icon atlas (`gui.icons.TEXTURE`, texture 1), then the prose
    /// pictures (`gui.pictures`, textures 2..).
    pub fn images(app: *App) []const lcgf_app.Image {
        // The window asks for the images right after the frame's layout.
        if (@import("builtin").is_test) if (app.tree) |tree| {
            laid = tree.*;
            if (app.ed) |ed| if (ed.shown) |list| {
                drawn_sets = canvas_area.shapeSets(list);
            };
        };
        const s = app.ed orelse return &.{};
        return s.pictures.images(&s.images, s.icons.image());
    }

    /// Frees the editor screen.
    pub fn deinit(app: *App) void {
        if (app.ed) |s| s.destroy();
        app.* = undefined;
    }
};

/// The GUI mode (main.zig's GUI-HOST): opens the editor on `argv`'s file (else an untitled
/// schematic) and runs the window until it closes. Returns the exit code.
pub fn run(
    init: std.process.Init,
    argv: []const []const u8,
    project: ?[]const u8,
    build: config.options.Build,
) !u8 {
    assert(argv.len < 1 << 16);
    const a = init.arena.allocator();
    // tidy: allow(global-allocator-in-library) the GUI host picks the process allocator
    const gpa = std.heap.smp_allocator;
    const launch = switch (try config.cli.GuiLaunch.parse(a, argv)) {
        .ok => |l| l,
        .err => |msg| {
            std.log.err("{s}", .{msg});
            return 2;
        },
    };
    const ctx: platform.Context = .{
        .io = init.io,
        .gpa = gpa,
        .environ = init.environ_map,
        .project_override = project,
    };
    try platform.toolpath.apply(&ctx, a); // programs the store installed come first on PATH
    var app: App = .{ .ed = try Screen.create(&ctx, a, launch.path) };
    defer app.deinit();
    assert(app.ed.?.ed.active() != null);
    const sc = app.ed.?;
    var set = try interactor.chat.setup.load(&ctx, a, sc.ed.session.root, build, launch.startup);
    const exe = std.process.executablePathAlloc(init.io, a) catch null;
    if (exe) |x| set.exe = x;
    var store_setup = try interactor.store.load(&ctx, a, set.config);
    try boot.storeTestKey(&ctx, a, build, &store_setup);
    var rig = try sim_rig.make(&ctx, a, set.config, exe);
    try boot.startHost(
        sc,
        &ctx,
        a,
        set.config,
        store_setup.paths,
        rig.sprack,
        store_setup.root,
    );
    boot.wirePorts(sc, &set, &rig, &store_setup);
    sc.chat = try .create(gpa, &ctx, &sc.ed, set);
    sc.chat.?.ui.grab = .{ .ctx = sc, .pixels = canvas_area.grabFrame };
    sc.chat.?.serve(@import("build_options").version);
    if (build == .dev) dev.fromEnv(sc, ctx.environ);
    store_setup.pydirs = rig.sprack;
    sc.store = try .create(gpa, &ctx, store_setup);
    if (launch.store_preview) |file| if (try sc.store.?.look(&sc.ed, file)) |why| {
        std.log.err("{s}", .{why});
        return 1;
    };
    editor.sim_cmd.attach(&sc.ed, &ctx, rig);
    try boot.sayCrash(sc, init.io, a, set.state);
    try boot.attachConfig(sc, &ctx, a, &set, store_setup.paths);
    // The window is LCGF's: the GPU where the build and the machine have one, else its
    // software window (`-Drender`, build.zig).
    try lcgf_app.run(App, &app, init, .{
        .title = "Schemify",
        .size = .{ 1280, 800 },
        .limits = LIMITS,
        .fonts = &gui.prose.FONTS,
        .text = TEXT,
        // The GPU window's canvas buffers: a 100k-primitive schematic with room (8 MB).
        .canvas = .{ .rows = 1 << 18, .verts = 1 << 17 },
    });
    return 0;
}

/// The window's text service. LCGF measures a run past `run_glyphs` or `run_lines` as empty (its
/// defaults, 1024 and 128, blanked every paragraph and code block longer than that): these hold
/// the longest block `prose` draws.
pub const TEXT: lcgf_app.text.Options = .{
    .quads = 1 << 15,
    .run_glyphs = gui.prose.TEXT_MAX,
    .run_lines = 1 << 13,
    .warm = "▸▾●",
};

/// Frame capacities: the default UI with its menus and a dialog open fits with room, with a field
/// of the longest text a field edits (a row a line).
pub const LIMITS: lcgf.context.Limits = .{
    .nodes = 8192,
    .texts = 4096,
    .customs = 96,
    .strings = 64 * 1024 + 2 * ui.FIELD_MAX,
};

// The plugin doors the agent's `Ports.plugin` takes, for the tests that wire a screen to a host.
pub const pluginCall = doors.pluginCall;
pub const pluginStart = doors.pluginStart;
pub const pluginPoll = doors.pluginPoll;
pub const pluginStop = doors.pluginStop;
pub const pluginReads = doors.pluginReads;
pub const pluginPackageDir = doors.pluginPackageDir;

/// The editor screen's tables: the composed UI, the editor, the scene and the view's chrome.
pub const Screen = struct {
    gpa: Allocator,
    strings: ui.Strings = .{},
    tables: ui.UiTables = .{},
    /// The state contribution the tables were composed or patched with (live strings): its
    /// tree records, then its values (`presenter_editor.Model.split`).
    state: [2]ui.Contribution = .{ .{}, .{} },
    state_names: [2]ui.Sym = .{ .none, .none },
    /// The tree records `state[0]` was parsed from, the values `state[1]` was.
    tree_text: std.ArrayList(u8) = .empty,
    data_text: std.ArrayList(u8) = .empty,
    /// The live strings after the last whole parse (`presentUi`).
    live_base: usize = 0,
    panes: std.ArrayList(panes.docks.Pane) = .empty,
    ed: Editor,
    pm: presenter_editor.Model,
    chrome: view.ui.Chrome = .{},
    /// The icon atlas (filled on compose) and the window's images over it.
    icons: gui.icons.Icons = .{},
    images: [1 + gui.pictures.SLOTS]lcgf_app.Image = undefined,
    pictures: gui.pictures.Pictures = .{},
    epochs: u64 = 0,
    cm: presenter_canvas.Model = .{},
    /// The selection's marks over the canvas (`sel_marks.zig`).
    sel: sel_marks.SelMarks = .{},
    /// The waves dock's packed plot (`results.dock` in the Results pane).
    wd: gui.waves.Draw = .{},
    /// The pointer over it as the dock was last built.
    waved: ?f32 = null,
    /// The graphs of the docs page on screen.
    gd: gui.waves.Draw = .{},
    /// The Layout view's picture of the block's GDS (`layout.canvas`).
    lv: gui.layout_preview.Draw = .{},
    pal: canvas.Palette = .xschemDark(),
    /// The list the window showed last (`composed`), and the window's size then, logical px
    /// and scale: `ui.screenshot` draws it again offscreen, in software (`grabFrame`).
    shown: ?*const lcgf.draw_list.DrawList = null,
    shown_size: [2]f32 = .{ 0, 0 },
    shown_scale: f32 = 1,
    /// 1 while the window has the size it had last frame.
    settled: u1 = 0,
    shot: std.ArrayList(u32) = .empty,
    /// The field `focus.take` chose in `present`, for `keyboard` in the frame.
    toolkit_focus: ?lcgf.types.Id = null,
    /// `Form.serial` of the rows the window shows: with other ones, the field that has the
    /// keyboard edits its own row's text, never what was typed in another's.
    form_serial: u32 = 0,
    form_visit: u32 = 0,
    /// Dev builds: `SCHEMIFY_DEV_IMAGES=<cell>` runs `ui.screenshot` and `doc.image` on that
    /// cell through the agent's door on frame `dev.DEV_FRAME`, once, and logs the replies.
    dev_images: []const u8 = "",
    /// Dev builds: `SCHEMIFY_DEV_CALLS`, lines of `<tool> <json args>`, run through the agent's
    /// door on frame `dev.DEV_FRAME + 20`, once, every ask answered yes; the replies are logged.
    dev_calls: []const u8 = "",
    /// The frames the two hooks above counted, up to `dev.DEV_FRAME + 21`.
    dev_frames: u8 = 0,
    /// The themes the picker lists (`theme_rows.zig`) and what the tables were composed with.
    themes: []const theme_rows.Row = &theme_rows.BUNDLED,
    composed_look: compose.Look = .{},
    /// The size of the interface the docks' splits are kept for (1: normal).
    docks_size: f32 = 1,
    /// `compose.zig`'s hash of the plugins' records the tables were composed with.
    composed_sets: u64 = 0,
    /// `Table.keymaps_epoch` of the person's config the tables were composed with.
    keymaps_epoch: ?u32 = null,
    /// The packages whose records the last composition dropped, already said (`compose.zig`).
    refused: std.ArrayList(compose.Refused) = .empty,
    rows: view.canvas.Rows = undefined,
    arena: std.heap.ArenaAllocator,
    /// The agent chat (`interactor/chat`), once the app or a test attached it.
    chat: ?*interactor.chat.Chat = null,
    /// The field that had the keyboard when the chat last ran.
    chat_focus: ui.Sym = .none,
    /// The field of the docs page that had the keyboard last frame (`focus.docsLeft`).
    docs_field: ui.Sym = .none,
    /// How often the UI was presented (tests: typing must not).
    presented: u32 = 0,
    /// The store overlay's session (`interactor/store/overlay.zig`), once attached.
    store: ?*interactor.store.Session = null,
    /// The update check's session (`interactor/update/session.zig`), once attached.
    update: ?*interactor.update.Session = null,
    /// The plugin host (`interactor/plugin/bridge`), once the app started it.
    host: ?*plugin_host.Bridge = null,
    /// The platform writer the editor's saves go through (`editor.saving.pump`), and 1 once
    /// it runs.
    writer: platform.Writer = undefined,
    writing: u1 = 0,
    /// The person closed the window: the next frame runs `file.quit` (`App.closing`).
    closing: bool = false,
    /// What the system was asked of light and dark (`app/appearance.zig`).
    appearance: appearance.Asked = .{},
    /// The process context `create` took (a project switch opens the other project with it).
    ctx: ?*const platform.Context = null,

    /// An editor over the project around `path` with `path` open, else an untitled cell.
    pub fn create(ctx: *const platform.Context, a: Allocator, arg: ?[]const u8) !*Screen {
        const gpa = ctx.gpa;
        const cwd = try std.process.currentPathAlloc(ctx.io, a);
        assert(cwd.len > 0);
        // `edit <project-dir>`: the directory is the project, opened on an untitled cell.
        const at = if (arg) |p| try platform.paths.absolute(a, cwd, p) else "";
        const dir = at.len > 0 and platform.fs.isDir(ctx.io, at);
        const path = if (dir) null else arg;
        const untitled = projects.UNTITLED;
        const inside = if (dir) try std.fs.path.join(a, &.{ arg.?, untitled }) else null;
        const probe = inside orelse path orelse untitled;
        // The project's root and libraries are the CLI's (`spines.load`), not the file's folder.
        const home = try platform.paths.absolute(
            a,
            cwd,
            try spines.load.projectRoot(ctx, a, cwd, probe),
        );
        const o = try projects.openProject(ctx, a, cwd, home, path);
        const project = o.project;
        const top = o.top;
        const session = try session_mod.Session.init(gpa, home, o.dirs);
        const s = try gpa.create(Screen);
        s.* = .{
            .gpa = gpa,
            .ed = .init(gpa, project, session),
            .pm = .init(gpa),
            .arena = .init(gpa),
        };
        errdefer s.destroy();
        try s.writer.init(ctx);
        s.writing = 1;
        s.ctx = ctx;
        s.icons.init();
        s.chrome.icons = &s.icons;
        s.chrome.pictures = &s.pictures;
        s.state_names = .{
            try s.strings.intern(gpa, "core.state"),
            try s.strings.intern(gpa, "core.state.data"),
        };
        // The documents are keyed by absolute path (the agent's stage port finds them so).
        const file = if (path) |p|
            try std.fs.path.resolveAlloc(a, &.{ cwd, p })
        else
            o.file;
        try projects.openTab(s, top, file, o.recovery);
        try projects.loadRecent(s, ctx, a, top);
        try compose.compose(s);
        if (s.ed.active() == null) {
            std.log.err("no document opened: {s}", .{s.ed.status()});
            return error.OpenFailed;
        }
        return s;
    }

    /// Frees every table and the screen.
    pub fn destroy(s: *Screen) void {
        const gpa = s.gpa;
        if (s.chat) |c| c.destroy();
        if (s.store) |st| st.destroy();
        if (s.update) |u| u.destroy();
        if (s.host) |h| h.destroy();
        s.appearance.deinit();
        if (s.writing == 1) s.writer.deinit(); // waits for the saves on the queue
        s.ed.deinit();
        s.pm.deinit();
        s.cm.deinit(gpa);
        s.pictures.deinit(gpa);
        s.sel.deinit(gpa);
        s.wd.deinit(gpa);
        s.gd.deinit(gpa);
        s.lv.deinit(gpa);
        s.panes.deinit(gpa);
        s.refused.deinit(gpa);
        for (&s.state) |*c| c.deinit(gpa);
        s.tree_text.deinit(gpa);
        s.data_text.deinit(gpa);
        s.tables.deinit(gpa);
        s.strings.deinit(gpa);
        s.arena.deinit();
        s.shot.deinit(gpa);
        gpa.destroy(s);
    }

    /// One frame in the whole window: `present`, then `frame`. `labels` is the window's canvas
    /// labels, available when it draws text in real faces.
    pub fn build(s: *Screen, f: *Frame, labels: lcgf_app.Labels) !void {
        gui.cut.real_text = labels.available();
        try s.present(f.in);
        try s.frame(f, labels);
        // What `ui.screenshot` draws again: the window's list, once the frame ended.
        s.shown = &f.ctx.draw;
    }

    /// A frame's present step: the UI presented and the view model made, for the window's
    /// input `in`.
    fn present(s: *Screen, in: *const lcgf.input.Input) !void {
        _ = s.arena.reset(.retain_capacity);
        const same = std.meta.eql(s.shown_size, in.viewport) and s.shown_scale == in.scale;
        s.settled = @intFromBool(same);
        s.chrome.fresh = s.chrome.resized or !same; // or composed, below
        s.chrome.resized = false;
        const keys = if (s.ed.cfg) |c| c.table.keymaps_epoch else null;
        if (s.ed.theme.stale or compose.lookOf(s) != s.composed_look or keys != s.keymaps_epoch) {
            s.ed.theme.stale = false; // a theme pick, light or dark, the size, a key
            try compose.compose(s);
            s.ed.flags.ui_stale = true;
        }
        if (s.ed.flags.status_stale and !s.ed.flags.ui_stale) try compose.presentStatus(s);
        s.ed.flags.status_stale = false;
        if (s.ed.flags.ui_stale) try compose.presentUi(s);
        focus.take(s);
        s.dockSizes();
        s.shown_size = in.viewport;
        s.shown_scale = in.scale;
    }

    /// The frame after `present`: draw, interact.
    fn frame(s: *Screen, f: *Frame, labels: lcgf_app.Labels) !void {
        if (f.ctx.canvas_hook == null) f.ctx.enableCanvas(&s.rows);
        var intents: view.ui.Intents = .{};
        s.keyboard(f);
        s.wd.labels = labels;
        s.gd.labels = labels;
        try canvas_area.presentWaves(s, f);
        try canvas_area.presentGraphs(s, f);
        try canvas_area.presentLayout(s, f);
        const vm = s.model();
        view.ui.draw(f, &vm, &s.chrome, &intents);
        s.ed.store.output.held = s.chrome.output_held;
        if (s.chrome.sized != .none and !f.in.buttons.left) try projects.saveSplit(s);
        view.keys.push(f.in, &s.chrome, &vm, &intents);
        // Escape leaves a page field, after the keymap saw it as typing (a dialog's closes the
        // dialog): its text goes back to the node's value.
        const popover = lcgf.widgets_popover;
        const leaves = vm.dialog == ui.NO_NODE and s.chrome.focus != .none;
        const in_menu = s.chrome.menus_was > 0; // its Escape is the popup's
        const escape = popover.keyPressed(f.in, popover.keys.escape);
        if (leaves and !in_menu and escape) {
            // In the properties form it is Cancel.
            if (focus.formClose(s)) |x| intents.push(.{ .command = .{ .node = x } });
            s.chrome.focus = .none;
            f.ctx.inter.focus = 0;
        }
        if (view.ui.windowOf(&s.tables) != null) {
            canvas_area.trackCanvas(s, f);
            canvas_area.trackWork(s, f);
        }
        s.ed.g.mods = view.keys.modsOf(f.in.mods); // Shift/Ctrl/Alt for this frame's gestures
        const applies = focus.docsLeft(s, intents.slice(), escape);
        try s.interact(intents.slice(), applies, @intFromFloat(@max(f.in.time, 0) * 1000));
        if (s.ed.out.clipboard.items.len > 0) { // the frame's, which the window reads after it
            f.ctx.platform.clipboard = try s.arena.allocator().dupe(u8, s.ed.out.clipboard.items);
            s.ed.out.clipboard.clearRetainingCapacity();
        }
        if (s.chat) |c| {
            assert(c.stage.e == &s.ed); // the chat drives this screen's editor
            // A running turn is polled every 50 ms until it ends (its stream and tools land
            // with no input), and new pane records want the next frame (`owedFrame`).
            // The composer draws the draft from the records when it has no keyboard, and a key
            // does not present them (`commands/chat.zig`): they are presented when focus moves.
            if (s.chat_focus != s.chrome.focus) c.key +%= 1;
            s.chat_focus = s.chrome.focus;
            const more = try c.frame(&s.ed);
            if (more) _ = lcgf.scheduler.timer(f, .from("sfy.chat"), 0.05, .repeat);
            if (c.agent) |agent| {
                const secs = @as(f32, @floatFromInt(agent.wakeMs())) / 1000;
                _ = lcgf.scheduler.timer(f, .from("sfy.agent"), secs, .repeat);
            }
        }
        if (s.store) |st| {
            // A fetch or an install runs on a lent task: poll it every 50 ms until it lands.
            if (try st.frame(&s.ed)) _ = lcgf.scheduler.timer(f, .from("sfy.store"), 0.05, .repeat);
        }
        if (s.update) |u| {
            // An update check runs on a lent task: poll it every 50 ms until it lands.
            if (try u.frame(&s.ed)) _ = lcgf.scheduler.timer(f, .from("sfy.update"), 0.05, .repeat);
        }
        try projects.pump(s);
        try appearance.follow(s, f);
        try canvas_area.presentCanvas(s, labels);
        dev.devHooks(s);
        if (editor.frame.wakeMs(&s.ed, .{})) |ms| {
            const secs = @as(f32, @floatFromInt(ms)) / 1000;
            // A repeat, not a one-shot: a one-shot that fires is dropped, so a save that is
            // still on the writer would wake nobody again.
            _ = lcgf.scheduler.timer(f, .from("sfy.wake"), secs, .repeat);
        }
        // Another program may write an open file while nothing happens here.
        const look = editor.disk.LOOK_MS / 1000;
        if (s.writing == 1) _ = lcgf.scheduler.timer(f, .from("sfy.disk"), look, .repeat);
        s.owedFrame(f);
        // A split's panes are sized by the room it had last frame.
        if (s.settled == 0) f.ctx.waker.post();
    }

    /// A frame that ends with `ui_stale` owes one more: the presenter reads the flag at the
    /// next frame's start, and the host sleeps until input unless a frame is asked for.
    /// A late write (a job that lands in `chat`, `store` or `pump`) used to be lost behind
    /// `timer(.., .once)`: that call returns true and drops the timer in the frame its
    /// deadline falls in, so the flag set in that same frame had no wake left. `waker` is
    /// LCGF's request for one more frame (`Output.wake` 0, `Pace.once`).
    fn owedFrame(s: *const Screen, f: *Frame) void {
        if (s.ed.flags.ui_stale or s.ed.flags.status_stale) f.ctx.waker.post();
        assert(!s.ed.flags.ui_stale or f.ctx.waker.flag.load(.monotonic));
    }

    /// Each shown dock's split starts at its pane's `size` until the person drags it, so a pane's
    /// content never sizes the dock. A layout's sizes (`ed.dock_size.want`) go into the splits, and
    /// the splits' sizes back to the editor (`ed.dock_size.px`) for "Save layout as...". A saved
    /// size is one of the interface at its normal size: the docks grow and shrink with it.
    fn dockSizes(s: *Screen) void {
        const splits = [_][]const u8{ "dock.left.split", "dock.right.split", "dock.bottom.split" };
        comptime assert(splits.len == panes.docks.Dock.COUNT);
        const size = @as(f32, @floatFromInt(s.ed.opts.ui_zoom)) / 100;
        const grown = size / s.docks_size;
        s.docks_size = size;
        for (std.enums.values(panes.docks.Dock)) |dock| {
            const i = @backingInt(dock);
            const split = s.strings.find(splits[i]) orelse continue;
            const was = s.chrome.kept(split, -1);
            if (was > 0 and grown != 1) s.chrome.keep(split, @round(was * grown));
            if (s.ed.dock_size.want[i]) |px| {
                s.chrome.keep(split, @as(f32, @floatFromInt(px)) * size);
                s.ed.dock_size.want[i] = null;
            }
            const id = s.ed.docks.shown(dock) orelse continue;
            const pane = s.strings.find(id) orelse continue;
            const row = s.tables.panes.find(pane) orelse continue;
            if (s.chrome.kept(split, 0) <= 0) { // never dragged, or a double click took it back
                const px = s.tables.panes.rows.items(.size)[row];
                assert(px > 0);
                s.chrome.keep(split, @as(f32, @floatFromInt(px)) * size);
            }
            const kept = s.chrome.kept(split, 0) / size;
            s.ed.dock_size.px[i] = @intFromFloat(std.math.clamp(@round(kept), 1, 4096));
        }
    }

    fn model(s: *const Screen) view.ui.Model {
        const d = &s.ed.dialogs;
        const sym = if (d.shown) |id| s.strings.find(id) else null;
        const node = if (sym) |x| s.tables.nodes.find(x) else null;
        return .{
            .t = &s.tables,
            .s = &s.strings,
            .dialog = node orelse ui.NO_NODE,
            .dialog_at = d.anchor,
            .light = d.light,
            .canvas = if (s.cm.scene.ready) &s.cm else null,
            .waves = &s.wd,
            .graphs = &s.gd,
            .layout = if (s.lv.ready()) &s.lv else null,
        };
    }

    /// Gives the toolkit's keyboard to the field `focus.take` chose (it needs the frame's context).
    fn keyboard(s: *Screen, f: *Frame) void {
        const id = s.toolkit_focus orelse return;
        s.toolkit_focus = null;
        f.ctx.inter.focus = @backingInt(id);
    }

    /// Hands this frame's intents to the editor's frame spine, after command `first`, if any.
    fn interact(
        s: *Screen,
        intents: []const view.ui.Intent,
        first: ?[]const u8,
        now: u64,
    ) !void {
        assert(intents.len <= view.ui.INTENTS_MAX);
        const a = s.arena.allocator();
        var routed: std.ArrayList(Request) = try .initCapacity(a, intents.len + 2);
        if (first) |name| routed.appendAssumeCapacity(.{ .command = name });
        if (s.closing) routed.appendAssumeCapacity(.{ .command = "file.quit" });
        var typed = s.closing;
        s.closing = false;
        var events: std.ArrayList(editor.gesture.InputEvent) = try .initCapacity(a, intents.len);
        var closed = false;
        for (intents) |i| switch (i) {
            .command => |c| routed.appendAssumeCapacity(s.request(c.node, .command, c.arg)),
            .input => |c| routed.appendAssumeCapacity(s.request(c.node, .input, c.text)),
            .close_dialog => closed = true,
            .menu => |x| routed.appendAssumeCapacity(s.request(x.node, .input, "")),
            .drop => |x| routed.appendAssumeCapacity(.{
                .command = "tab.move",
                .arg = try std.fmt.allocPrint(a, "{s} {s}", .{ s.place(x.node), s.place(x.to) }),
            }),
            .refused => |r| {
                const fmt = "no room for that text ({d} bytes): a field holds {d} KB. Nothing " ++
                    "was put in";
                try s.ed.refusef(fmt, .{ r.bytes, ui.FIELD_MAX >> 10 });
            },
            .canvas => |p| events.appendAssumeCapacity(pointerEvent(p)),
            .layout => |p| canvas_area.layoutPointer(s, p),
            .key => |k| if (s.keyCommand(k.chord, k.typing)) |name| {
                if (try editor.work_cmd.refusesKey(&s.ed, name)) continue;
                typed = typed or k.typing;
                routed.appendAssumeCapacity(.{ .command = name });
            },
        };
        // The first frame with a canvas and a scene fits the drawing.
        const fresh = s.ed.session.tabs.level() != null and s.ed.session.tabs.level().?.cam == null;
        // The scene must be the shown level's: a pushed level (descend) or a new tab shows
        // the previous scene for one frame and would be fitted to that.
        const drawn = if (s.ed.active()) |shown| if (s.ed.scene.built) |b|
            b.h.eql(shown[0]) and (b.view == .symbol) == (shown[1] == .symbol)
        else
            false else false;
        if (fresh and drawn and s.ed.canvas.x1 > s.ed.canvas.x0) {
            // An empty cell opens at 1 px per unit (a resistor ~60 px, as xschem opens), not
            // fitted: fitting the first object placed in it would zoom onto that one symbol,
            // and the next clicks would land on top of it.
            if (s.ed.scene.objs.len() == 0) {
                s.ed.setCamera(.{ .cx = 0, .cy = 0, .scale = 0.001 });
            } else editor.canvas_ops.fit(&s.ed, s.ed.scene.extent); // also under a dialog
        }
        // Saving or leaving from inside a field keeps what the field holds, a step before.
        if (typed) if (view.field.unsaved(&s.model(), &s.chrome)) |x| {
            const kept = s.request(x.command.node, .command, x.command.arg);
            _ = try editor.frame.step(&s.ed, .{ .routed = &.{kept} }, now);
        };
        if (s.ed.flags.reveal and drawn and !fresh) editor.canvas_ops.reveal(&s.ed);
        if (drawn) s.ed.flags.reveal = false;
        _ = try editor.frame.step(&s.ed, .{
            .routed = routed.items,
            .canvas = events.items,
            .ui_closed_dialog = closed,
        }, now);
        assert(routed.items.len <= intents.len + 2);
    }

    /// The place of tab `n` in the bar: its id is `tab.<place>`.
    fn place(s: *const Screen, n: ui.NodeIx) []const u8 {
        const id = s.strings.get(s.tables.nodes.items(.id)[n]);
        return id[if (std.mem.lastIndexOfScalar(u8, id, '.')) |dot| dot + 1 else 0..];
    }

    fn request(s: *const Screen, n: ui.NodeIx, p: ui.Prop, arg: []const u8) Request {
        const nodes = &s.tables.nodes;
        const id = s.strings.get(nodes.items(.id)[n]);
        return .{ .command = s.strings.get(nodes.prop(p)[n]), .node = id, .arg = arg };
    }

    /// The command the keymap binds to `chord` where the keyboard is (`activeContexts`).
    fn keyCommand(s: *const Screen, chord: keymap.Chord, typing: bool) ?[]const u8 {
        const modal = s.ed.dialogs.modal();
        const at: keymap.Focus = if (typing) .typing else if (modal) .dialog else .canvas;
        const active = keymap.activeContexts(at, s.ed.g.tool.context());
        const sym = s.ed.keymap.lookupIn(chord, active) orelse return null;
        return s.strings.get(@fromBackingInt(sym));
    }
};

fn pointerEvent(p: view.ui.Pointer) editor.gesture.InputEvent {
    const buttons = [_]editor.gesture.Button{ .left, .middle, .right };
    return switch (p) {
        .move => |at| .{ .move = at },
        .down => |d| .{ .down = .{ .at = d.at, .button = buttons[d.button] } },
        .up => |u| .{ .up = .{ .at = u.at, .button = buttons[u.button] } },
        .wheel => |w| .{ .wheel = .{ .at = w.at, .dy = w.dy } },
    };
}

/// Tests: the last frame's tree, kept by value. LCGF's `replay.Run` returns a pointer to it
/// inside the `Context` its call had on the stack, so reading `run.out.?.tree` (or `run.rect`)
/// after the run reads a dead frame: it happened to work in Debug and crashed in ReleaseSafe.
/// The tree's columns lie in the replay's static buffers, which outlive the run.
// ponytail: process-global, one window per process (as `gui.cut.real_text`).
var laid: ?std.meta.Child(@FieldType(lcgf.context.Output, "tree")) = null;

/// Tests: the canvas shape sets the last frame drew (`canvas_area.shapeSets`).
pub var drawn_sets: u32 = 0;

/// Tests: where node `id` is in the window after `played`, its last frame's; null when that frame
/// did not lay it out.
pub fn laidRect(played: *const lcgf_app.replay.Run, id: lcgf.types.Id) ?lcgf.types.Rect {
    const tree = if (laid) |*t| t else return null;
    const k = tree.find(id);
    if (k >= tree.len) return null;
    const r = tree.rect(k);
    const o = played.origin;
    return .{ .x0 = r.x0 + o[0], .y0 = r.y0 + o[1], .x1 = r.x1 + o[0], .y1 = r.y1 + o[1] };
}
