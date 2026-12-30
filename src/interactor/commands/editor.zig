//! The editor's interactor state and its module root (`editor`): the tables one editing session
//! writes through the command spine. Dispatch, the queue, apply, the family arms, the pointer state
//! machine and the frame spine are the files this module re-exports; each writes these tables only.
//!
//! What leaves the editor for other owners goes out as request rows, never callbacks:
//! `out.events` (a plugin command event per plugin command dispatched), `out.lua` (a Lua
//! user command or keymap function to run), `reqs` (edit requests, applied by `apply`).
//! The plugin host drains them, the calls of the user config's Lua too.
//!
//! Invariants: `status` is the session's (`session.tabs.status`); a selection change sets
//! `flags.sel_moved`; `out.events.len ≤ QUEUED_MAX * 2`.
//! Allocation failure is the only error; misuse is an assert.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const keymap = @import("../../entity/keymap/keymap.zig");
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const selection = @import("../../entity/selection/selection.zig");
const session_mod = @import("../../entity/session/session.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const panes = @import("../../entity/panes/panes.zig");
const chat_mod = @import("../../entity/chat/port.zig");
const camera_mod = @import("../../entity/camera/camera.zig");
const canvas_mod = @import("../../entity/canvas/canvas.zig");
const router = @import("../../router/dialog.zig");
const ui = @import("../../entity/ui/ui.zig");
const scene_mod = @import("../../entity/scene/scene.zig");
const config = @import("../../entity/config/config.zig");
const spines = @import("../spines/spines.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");

pub const family = @import("family.zig");
pub const caller = @import("caller.zig");
pub const xform = @import("xform.zig");
pub const dispatch = @import("dispatch.zig");
pub const queue = @import("queue.zig");
pub const apply = @import("apply.zig");
pub const stage_port = @import("stage_port.zig");
pub const text_tab = @import("text_tab.zig");
pub const ui_port = @import("ui_port.zig");
pub const keys_port = @import("keys_port.zig");
pub const gesture = @import("gesture.zig");
pub const finish = @import("finish.zig");
pub const frame = @import("frame.zig");
pub const rpc = @import("rpc.zig");
pub const shell = @import("shell.zig");
pub const canvas_ops = @import("canvas_ops.zig");
pub const work_cmd = @import("work_cmd.zig");
pub const store_cmd = @import("store_cmd.zig");
pub const saving = @import("saving.zig");
pub const opening = @import("opening.zig");
pub const chores = @import("chores.zig");
pub const asks = @import("asks.zig");
pub const import_cmd = @import("import_cmd.zig");
pub const disk = @import("disk.zig");
pub const elab_step = @import("elab_step.zig");
pub const eval_text = @import("eval_text.zig");
const props_op = @import("props_op.zig");
pub const able = @import("able.zig");
pub const sim_pick = @import("sim_pick.zig");
pub const sim_choice = @import("sim_choice.zig");
pub const layout_choice = @import("layout_choice.zig");
pub const pdk_cmd = @import("pdk_cmd.zig");
pub const sim_state = @import("sim_state.zig");
pub const sim_cmd = @import("sim_cmd.zig");
pub const sim_follow = @import("sim_follow.zig");
pub const sim_optimize = @import("sim_optimize.zig");
pub const host_port = @import("host_port.zig");
pub const checks_cmd = @import("checks_cmd.zig");
pub const settings_rows = @import("settings_rows.zig");
pub const settings_cmd = @import("settings_cmd.zig");
pub const settings_tools = @import("settings_tools.zig");
pub const layout_cmd = @import("layout_cmd.zig");
pub const notice = @import("notice.zig");
pub const layout_bridge_cmd = @import("layout_bridge_cmd.zig");
pub const theme_cmd = @import("theme_cmd.zig");
pub const update_cmd = @import("update_cmd.zig");
pub const visual_cmd = @import("visual_cmd.zig");
pub const panes_cmd = @import("panes.zig");
pub const rename = @import("rename.zig");
pub const choose_pick = @import("choose_pick.zig");
pub const docs_cmd = @import("docs_cmd.zig");
pub const docs_plots = @import("docs_plots.zig");
pub const cell_cmd = @import("cell_cmd.zig");
pub const cell_ops = @import("cell_ops.zig");
pub const sync_ops = @import("sync_ops.zig");
pub const bench_ops = @import("bench_ops.zig");
pub const trust_cmd = @import("trust_cmd.zig");
pub const net_cmd = @import("net_cmd.zig");
pub const highlight_cmd = @import("highlight_cmd.zig");
const search_cmd = @import("search_cmd.zig");
pub const export_cmd = @import("export_cmd.zig");
pub const descend_cmd = @import("descend_cmd.zig");

/// See `commands.Cmd`.
pub const Cmd = commands.Cmd;
const DocHandle = doc.open.DocHandle;
const ObjKey = selection.ObjKey;
const View = session_mod.View;
const Project = doc.project.Project;

/// See `caller.Caller`.
pub const Caller = caller.Caller;
/// See `queue.QUEUED_MAX`.
pub const QUEUED_MAX = queue.QUEUED_MAX;
/// Edit requests one frame carries at most.
pub const REQUESTS_MAX = 1 << 10;
/// The netlist dialects' words in `netlist.cycle_dialect` order (`spines.DIALECTS`' rows).
pub const DIALECTS = blk: {
    var words: [spines.DIALECTS.len][]const u8 = undefined;
    for (spines.DIALECTS, &words) |row, *w| w.* = row.word;
    break :blk words;
};
/// The guide `help.guide` opens.
pub const GUIDE_URL = "https://github.com/Scouren/Schemify#readme";
/// User layers (layer 0 is the background).
pub const USER_LAYERS = 22;

/// A command event for the plugin that owns command `name`.
const PluginEvent = struct { owner: u32, name: []u8, arg: []u8 };
/// A plugin tool's pointer phase and button (plugin-abi `Event::Pointer`).
pub const Phase = enum(u8) { down, up, move };
/// See `Phase`.
pub const PointerButton = enum(u8) { left, none };
/// A canvas pointer event for the plugin whose tool owns the canvas (`at` snapped world).
const PointerEvent = struct {
    owner: u32,
    phase: Phase,
    button: PointerButton,
    at: [2]i32,
    mods: u8,
};
/// A Lua user command or keymap function to run with `arg`.
const LuaCall = struct { name: []u8, arg: []u8 };

/// What the editor asks of other owners this frame (all strings `gpa`-owned).
pub const Out = struct {
    events: std.ArrayList(PluginEvent) = .empty,
    lua: std.ArrayList(LuaCall) = .empty,
    /// URLs to open in the browser (`help.guide`).
    urls: std.ArrayList([]u8) = .empty,
    /// The text for the system's clipboard, until the window took it.
    clipboard: std.ArrayList(u8) = .empty,
    /// Pointer events for a plugin tool.
    pointer: std.ArrayList(PointerEvent) = .empty,
    /// Documents an applied edit changed (a plugin `DocChanged` event each).
    doc_changed: std.ArrayList(DocHandle) = .empty,
    /// Documents a save landed for (a plugin `Saved` event each).
    saved: std.ArrayList(DocHandle) = .empty,
    /// The shell panes' disk reads (≤ one per kind; answered by `shell.showFile` and
    /// `shell.searchWith`).
    pane_reads: std.ArrayList(shell.PaneRead) = .empty,

    fn deinit(o: *Out, gpa: Allocator) void {
        for (o.events.items) |e| freeBoth(gpa, e.name, e.arg);
        for (o.lua.items) |c| freeBoth(gpa, c.name, c.arg);
        o.events.deinit(gpa);
        o.lua.deinit(gpa);
        for (o.urls.items) |x| gpa.free(x);
        o.urls.deinit(gpa);
        o.clipboard.deinit(gpa);
        o.doc_changed.deinit(gpa);
        o.saved.deinit(gpa);
        o.pointer.deinit(gpa);
        for (o.pane_reads.items) |r| switch (r) {
            inline else => |x| gpa.free(x),
        };
        o.pane_reads.deinit(gpa);
    }
};

/// Frame flags.
pub const Flags = bitpack struct(u16) {
    /// The next frame composes before routing input.
    ui_stale: bool = true,
    /// The pointer moved and nothing else did: the status line alone is shown again.
    status_stale: bool = false,
    /// The selection moved: plugins are told `SelectionChanged`.
    sel_moved: bool = false,
    /// The Explorer's disk listing is stale.
    tree_stale: bool = true,
    /// Quit was confirmed.
    quit: bool = false,
    /// Netlist after the netlist command (`simulation.show_netlist…`).
    show_netlist: bool = true,
    /// Operating-point annotation is on.
    op_on: bool = true,
    /// The selection was made elsewhere: the canvas moves to it once it draws that document.
    reveal: bool = false,
    _: u8 = 0,
};

/// The editor's tables.
pub const Editor = struct {
    gpa: Allocator,
    project: Project,
    session: session_mod.Session,
    sel: selection.Selection = .{},
    g: tool_mod.Gesture = .{},
    opts: tool_mod.opts.EditOpts = .{},
    /// `(layer, 0xRRGGBB)`, one per layer at most.
    layer_colors: std.ArrayList([2]u32) = .empty,
    /// Index into `DIALECTS`.
    dialect: u8 = 0,
    commands: keymap.commands.Commands = .{},
    keymap: keymap.Keymap = .{},
    /// The composed UI's strings, which name the keymap's commands (null: no keymap).
    ui_strings: ?*const ui.Strings = null,
    /// The composed UI's tables (the palette lists their menu rows and keys; null: none).
    ui_tables: ?*const ui.UiTables = null,
    /// The commands no menu row titles, `(name, title)`: plugin `command` records, Lua user
    /// commands and described keymap functions, named layouts (their owners set it).
    palette_extra: []const [2][]const u8 = &.{},
    /// The theme's canvas palette (the app sets it when the theme composes): what exports start
    /// from.
    canvas_palette: canvas_mod.Palette = .xschemDark(),
    /// The declared panes (the composed UI's).
    panes: []const panes.docks.Pane = &.{},
    docks: panes.docks.Docks = .{},
    /// The docks before `view.zen` hid them.
    zen: ?panes.docks.Docks = null,
    explorer: panes.explorer.Explorer = .{},
    /// The Search pane (its hits live in `find_arena`).
    find: panes.find.Find = .{},
    find_arena: std.heap.ArenaAllocator.State = .{},
    /// The open palette's rows and the recent list.
    palette: panes.palette.Palette = .{},
    chat: chat_mod.ChatPort = .{},
    /// The store overlay's view, its listing and its requests.
    store: store_cmd.Store,
    dialogs: router.Dialogs,
    /// The properties form (`props_cmd.zig`).
    form: router.form.Form,
    /// The operating point the form shows (`props_op.zig`).
    op: props_op.State = .{},
    q: queue.Queue = .{},
    out: Out = .{},
    /// The saves, journal writes and file reads the app's pump answers (`saving.zig`).
    saves: saving.Saves = .{},
    /// Clipboard records, relative to the copy's pivot (`clip_arena`).
    clipboard: []const doc.RecordBuf = &.{},
    clip_arena: std.heap.ArenaAllocator,
    /// The slices the tool in progress carries (placement text, pasted records, points).
    tool_arena: std.heap.ArenaAllocator,
    /// Per-frame scratch: transactions' ops until they are applied.
    frame: std.heap.ArenaAllocator,
    /// The canvas rectangle, logical px.
    canvas: camera_mod.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
    /// Where the main area lies (the canvas, or two halves), and the pointer, both in the window.
    area: camera_mod.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
    /// The camera `canvas_ops.resize` set last: while it is the view's, it follows the canvas.
    refitted: ?camera_mod.Camera = null,
    /// The narrowest pane on screen there, px: what a view strip has to fit. 0 before a frame.
    narrowest: f64 = 0,
    window_at: [2]f32 = .{ 0, 0 },
    /// The active document drawn (`canvas_ops.refresh` keeps it current) and its symbol
    /// cache.
    scene: scene_mod.Scene = .{},
    syms: scene_mod.Symbols = .{},
    /// The active document's elab state and its findings (frame steps 15-16).
    elab: elab_step.Elab = .{},
    /// The simulation owner (frame step 17, `sim_cmd.zig`).
    sim: sim_state.Sim = .{},
    /// Who the edits pushed now are for: the caller of the command being dispatched, the person
    /// during the frame's gestures, null (nobody known) otherwise (`apply.pushReq`).
    who: ?Caller = null,
    /// What became of the agent's staged changes that it has to hear, a line each; the chat takes
    /// it (`harness.Harness.told`).
    told: std.ArrayList(u8) = .empty,
    /// The plugin host's steps (frame steps 10-11 and 21-22), once the app attached one.
    host: ?host_port.Port = null,
    /// The user's loaded config, which the Settings overlay reads and writes
    /// (`settings_cmd.attach`); null: none (the overlay says so).
    cfg: ?*config.Config = null,
    /// The package tool rows of this install, for the Settings Tools page (the app lends the
    /// plugin host's table); null: none.
    tools_dyn: ?*const toolcenter.Dynamic = null,
    /// What the Settings overlay shows while it is open.
    settings: settings_cmd.State = .{},
    /// The docks' split sizes the view reports and a layout asks for (`layout_cmd.zig`).
    dock_size: layout_cmd.Sizes = .{},
    /// The active theme and the installed ones, the view state (`theme_cmd.zig`).
    theme: theme_cmd.State = .{},
    /// The app's update check and its answer (`update_cmd.zig`).
    update: update_cmd.State = .{},
    /// The visual diff on the canvas (`visual_cmd.zig`).
    visual: visual_cmd.State = .{},
    /// The docs page's selection and open text editor (`docs_cmd.zig`).
    page: docs_cmd.Page = .{},
    /// The page's graphs (`docs_plots.zig`).
    plots: docs_plots.State = .{},
    /// The cell panel's pending port sync (`cell_cmd.zig`).
    cell: cell_cmd.State = .{},
    /// The project trust question and the digests the user trusted (`trust_cmd.zig`).
    trust: trust_cmd.State = .{},
    /// The highlighted nets and their marks (`highlight_cmd.zig`).
    hl: highlight_cmd.State = .{},
    /// What was last searched for (`search_cmd.zig`).
    last_search: search_cmd.Last = .{},
    /// The Layout workspace: the checks display, the layout view, the Ctrl+K bar
    /// (`layout_bridge_cmd.zig`).
    layout: layout_bridge_cmd.State = .{},
    /// The id generator new objects draw from.
    rng: format.IdRng = .init(1),
    /// Bumped on every applied edit of any document.
    generation: u32 = 0,
    now_ms: u64 = 0,
    /// When the person last did something in the window (`frame.zig`).
    touched_ms: u64 = 0,
    /// The status line's age: `Tabs.said` when a frame last found something new in it, and that
    /// frame's time (`frame.zig`).
    heard: struct { said: u32 = 0, ms: u64 = 0 } = .{},
    /// The word over the drawing (`notice.zig`).
    notice: notice.Notice = .{},
    /// When the app itself wrote a file of the person's config last; 0: it did not, or that was
    /// seen (`app/config_watch.zig`).
    config_written_ms: u64 = 0,
    flags: Flags = .{},

    /// An editor over `project` (moved in) with session tables `s` (moved in).
    pub fn init(gpa: Allocator, project: Project, s: session_mod.Session) Editor {
        assert(s.lib_dir.items.len >= 1);
        const e: Editor = .{
            .gpa = gpa,
            .project = project,
            .session = s,
            .dialogs = .init(gpa),
            .form = .init(gpa),
            .store = .init(gpa),
            .clip_arena = .init(gpa),
            .tool_arena = .init(gpa),
            .frame = .init(gpa),
        };
        assert(e.opts.snap > 0);
        assert(e.opts.grid > 0);
        return e;
    }

    /// Frees every table, the project included.
    pub fn deinit(e: *Editor) void {
        const gpa = e.gpa;
        assert(e.q.queued.items.len <= QUEUED_MAX);
        e.out.deinit(gpa);
        e.saves.deinit(gpa);
        e.q.deinit(gpa);
        e.dialogs.deinit();
        e.form.deinit();
        e.op.deinit(gpa);
        e.store.deinit(gpa);
        e.clip_arena.deinit();
        e.tool_arena.deinit();
        e.frame.deinit();
        e.chat.deinit(gpa);
        e.told.deinit(gpa);
        e.notice.deinit(gpa);
        e.explorer.deinit(gpa);
        e.find_arena.promote(gpa).deinit();
        e.palette.deinit(gpa);
        e.docks.deinit(gpa);
        if (e.zen) |*z| z.deinit(gpa);
        e.keymap.deinit(gpa);
        e.commands.deinit(gpa);
        e.layer_colors.deinit(gpa);
        e.sel.deinit(gpa);
        e.scene.deinit(gpa);
        e.syms.deinit(gpa);
        e.elab.deinit(gpa);
        e.visual.deinit(gpa);
        e.dock_size.deinit(gpa);
        e.update.deinit(gpa);
        e.theme.deinit(gpa);
        e.page.deinit(gpa);
        e.plots.deinit(gpa);
        e.cell.deinit(gpa);
        e.trust.deinit(gpa);
        e.hl.deinit(gpa);
        e.last_search.deinit(gpa);
        e.layout.deinit(gpa);
        e.sim.deinit();
        e.session.deinit(gpa);
        e.project.deinit(gpa);
        e.* = undefined;
    }

    /// Replaces the editor's project and session by `project` and `session` (the new project's:
    /// moved in). What names the old project goes (selection, scene, elab, the explorer, Search
    /// hits, queued edits, the dialog); what belongs to the person stays (the recent list, the
    /// docks, the keymap, options, clipboard, the plugin host, the chat). The request is done.
    pub fn replaceProject(e: *Editor, project: Project, session: session_mod.Session) void {
        const gpa = e.gpa;
        var next = session;
        std.mem.swap(session_mod.Recent, &next.recent, &e.session.recent);
        e.closeDialog();
        e.form.close();
        e.sel.deinit(gpa);
        e.sel = .{};
        e.g = .{};
        e.scene.deinit(gpa);
        e.scene = .{};
        e.syms.deinit(gpa);
        e.syms = .{};
        e.elab.deinit(gpa);
        e.elab = .{};
        e.op.deinit(gpa);
        e.op = .{};
        e.plots.deinit(gpa);
        e.plots = .{};
        // tidy: allow(swallowed-error) out of memory ends the run as it did before
        _ = @import("sim_keep.zig").leave(e) catch false;
        const ctx, const rig = .{ e.sim.ctx, e.sim.rig };
        e.sim.deinit();
        e.sim = .{ .ctx = ctx, .rig = rig };
        e.explorer.deinit(gpa);
        e.explorer = .{};
        e.find_arena.promote(gpa).deinit();
        e.find_arena = .{};
        e.find = .{};
        e.out.doc_changed.clearRetainingCapacity();
        e.out.saved.clearRetainingCapacity();
        e.saves.created.clearRetainingCapacity();
        e.saves.resave.clearRetainingCapacity();
        e.saves.reindex.clearRetainingCapacity();
        e.saves.dropFolders(gpa);
        e.session.deinit(gpa);
        e.session = next;
        e.project.deinit(gpa);
        e.project = project;
        e.generation +%= 1;
        e.saves.pending.dropSwitch(gpa);
        e.flags.ui_stale = true;
        e.flags.tree_stale = true;
        e.flags.sel_moved = true;
        assert(e.session.lib_dir.items.len >= 1);
    }

    /// The active level's document and view, if a tab is open.
    pub fn active(e: *const Editor) ?struct { DocHandle, View } {
        const l = e.session.tabs.level() orelse return null;
        assert(l.inst.len < 1 << 16);
        return .{ l.doc, l.view };
    }

    /// The active document's file kind, if it is open.
    pub fn activeKind(e: *const Editor) ?format.FileKind {
        const h, _ = e.active() orelse return null;
        const d = e.project.doc(h) orelse return null;
        assert(d.kind != .project);
        return d.kind;
    }

    /// Whether the person ran the command at hand, so that it may ask them.
    pub fn byHand(e: *const Editor) bool {
        return if (e.who) |w| w == .user else false;
    }

    /// The status line.
    pub fn status(e: *const Editor) []const u8 {
        assert(e.session.tabs.status.items.len <= session_mod.tabs.STATUS_MAX);
        return e.session.tabs.status.items;
    }

    /// Replaces the status line.
    pub fn say(e: *Editor, msg: []const u8) Allocator.Error!void {
        // Whoever says it, a job that ended with nothing else to show too: the window draws it.
        if (!std.mem.eql(u8, e.status(), msg)) e.flags.status_stale = true;
        try e.session.tabs.say(e.gpa, msg);
        assert(e.status().len <= session_mod.tabs.STATUS_MAX);
    }

    /// Replaces the status line with why something was not done: it is shown as such.
    pub fn refuse(e: *Editor, msg: []const u8) Allocator.Error!void {
        try e.say(msg);
        e.session.tabs.refused = true;
    }

    /// `refuse` with formatted text.
    pub fn refusef(e: *Editor, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try e.sayf(fmt, args);
        e.session.tabs.refused = true;
    }

    /// Document `h` became another by other means than an edit (`apply.zig` tells of those): what
    /// was built from it, the drawing first, is built again.
    pub fn changed(e: *Editor, h: doc.open.DocHandle) void {
        e.session.docs.bump(h);
        e.generation +%= 1;
        e.flags.ui_stale = true;
        e.flags.sel_moved = true;
    }

    /// Replaces the status line with formatted text.
    pub fn sayf(e: *Editor, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const msg = try std.fmt.allocPrint(e.gpa, fmt, args);
        defer e.gpa.free(msg);
        try e.say(msg);
    }

    /// The active level's selection (empty with no tab).
    pub fn selected(e: *const Editor) []const ObjKey {
        const slot = e.session.tabs.slot() orelse return &.{};
        return e.sel.keys(slot);
    }

    /// The active level's partial wire ends.
    pub fn partialEnds(e: *const Editor) []const selection.End {
        const slot = e.session.tabs.slot() orelse return &.{};
        return e.sel.ends(slot);
    }

    /// Replaces the active level's selection (sorted and deduplicated); a change sets
    /// `sel_moved`.
    pub fn setSelection(e: *Editor, keys: []const ObjKey) Allocator.Error!void {
        const slot = e.session.tabs.slot() orelse return;
        if (try e.sel.select(e.gpa, slot, keys)) {
            e.flags.sel_moved = true;
        }
        assert(std.sort.isSorted(ObjKey, e.selected(), {}, ObjKey.lessThan));
    }

    /// Replaces the active level's partial wire ends (wires only, sorted).
    pub fn setPartial(e: *Editor, ends: []const selection.End) Allocator.Error!void {
        const slot = e.session.tabs.slot() orelse return;
        try e.sel.setEnds(e.gpa, slot, ends);
        assert(e.partialEnds().len <= ends.len);
    }

    /// Opens `d` as dialog node `id`; every open ends the gesture in progress.
    pub fn showDialog(e: *Editor, d: router.Dialog, id: []const u8) void {
        e.g.tool = .idle;
        e.dialogs.show(d, id);
        e.flags.ui_stale = true;
        assert(e.dialogs.modal());
    }

    /// Closes the open dialog.
    pub fn closeDialog(e: *Editor) void {
        e.dialogs.close();
        e.flags.ui_stale = true;
        assert(!e.dialogs.modal());
    }

    /// Opens the enter-text dialog for `purpose` titled `title`.
    pub fn openText(e: *Editor, purpose: router.TextFor, title: []const u8) void {
        assert(title.len > 0);
        e.showDialog(.{ .text = .{ .purpose = purpose, .title = title } }, "dialog.enter_text");
        e.dialogs.focus_next = "dialog.enter_text.input";
        assert(e.g.tool == .idle);
    }

    /// The active level's camera (the default before the first fit).
    pub fn camera(e: *const Editor) camera_mod.Camera {
        const l = e.session.tabs.level() orelse return .default;
        return l.cam orelse .default;
    }

    /// Sets the active level's camera.
    pub fn setCamera(e: *Editor, cam: camera_mod.Camera) void {
        assert(cam.scale > 0);
        assert(std.math.isFinite(cam.cx));
        assert(std.math.isFinite(cam.cy));
        // The centre stays where every world coordinate of the view fits an i32.
        const far = camera_mod.Camera.CENTER_MAX;
        e.session.tabs.setCamera(.{
            .cx = std.math.clamp(cam.cx, -far, far),
            .cy = std.math.clamp(cam.cy, -far, far),
            .scale = cam.scale,
        });
    }

    /// The arena for a new tool's slices; the previous tool's are freed, so call it only
    /// right before the tool is replaced.
    pub fn toolArena(e: *Editor) Allocator {
        _ = e.tool_arena.reset(.retain_capacity);
        assert(e.tool_arena.queryCapacity() < 1 << 32);
        return e.tool_arena.allocator();
    }

    /// The pointer in world units, snapped to `opts.snap`.
    pub fn pointerWorld(e: *const Editor) selection.Pt {
        const p = e.g.pointer;
        const w = e.camera().toWorld(e.canvas, @floatCast(p[0]), @floatCast(p[1]));
        assert(e.opts.snap > 0);
        return .{ selection.snap(w[0], e.opts.snap), selection.snap(w[1], e.opts.snap) };
    }
};

/// The index of the netlist dialect spelled `word` in `DIALECTS`; null for another word.
pub fn dialectIndex(word: []const u8) ?u8 {
    for (DIALECTS, 0..) |d, i| if (std.mem.eql(u8, d, word)) return @intCast(i);
    return null;
}

fn freeBoth(gpa: Allocator, a: []u8, b: []u8) void {
    gpa.free(a);
    gpa.free(b);
}

test "dialectIndex finds each core dialect and refuses another word" {
    for (DIALECTS, 0..) |word, i| {
        try std.testing.expectEqual(@as(?u8, @intCast(i)), dialectIndex(word));
    }
    try std.testing.expectEqual(@as(?u8, null), dialectIndex("vacask"));
    try std.testing.expectEqual(@as(?u8, null), dialectIndex(""));
}

test {
    std.testing.refAllDecls(@This());
    // A test binary that links `config` references its Lua exports (see entity/tool).
    std.testing.refAllDecls(@import("../../entity/config/config.zig").Config);
    _ = family;
    _ = caller;
    _ = xform;
    _ = dispatch;
    _ = queue;
    _ = apply;
    _ = @import("arms.zig");
    _ = @import("node_id.zig");
    _ = @import("text_tab.zig");
    _ = gesture;
    _ = finish;
    _ = frame;
    _ = rpc;
    _ = saving;
    _ = opening;
    _ = elab_step;
    _ = eval_text;
    _ = sim_cmd;
    _ = @import("test/files_test.zig");
    _ = @import("test/open_test.zig");
    _ = @import("test/export_test.zig");
    _ = @import("test/choosers_test.zig");
    _ = @import("test/search_test.zig");
    std.testing.refAllDecls(shell);
    _ = @import("palette.zig");
    _ = @import("test/dispatch_test.zig");
    _ = @import("test/all_commands_test.zig");
    _ = @import("test/gesture_test.zig");
    _ = @import("test/edits_cmd_test.zig");
    _ = canvas_ops;
    _ = store_cmd;
    _ = @import("test/store_test.zig");
    _ = @import("test/sim_test.zig");
    _ = @import("test/sim_optimize_test.zig");
    _ = @import("results_cmd.zig");
    _ = @import("test/results_test.zig");
    _ = @import("results_state.zig");
    _ = @import("test/sim_va_test.zig");
    _ = @import("test/sim_named_test.zig");
    _ = settings_rows;
    _ = settings_cmd;
    _ = checks_cmd;
    _ = docs_cmd;
    _ = cell_cmd;
    _ = cell_ops;
    _ = sync_ops;
    _ = bench_ops;
    _ = trust_cmd;
    _ = net_cmd;
    _ = @import("test/net_test.zig");
    _ = @import("test/net_hl_test.zig");
    _ = @import("test/script_test.zig");
    _ = @import("test/settings_test.zig");
    _ = @import("test/checks_test.zig");
    _ = @import("test/trust_test.zig");
    _ = layout_cmd;
    _ = layout_bridge_cmd;
    _ = @import("layout_bridge_ops.zig");
    _ = @import("layout_bridge_state.zig");
    _ = @import("test/layout_bridge_test.zig");
    _ = theme_cmd;
    _ = update_cmd;
    _ = visual_cmd;
    _ = @import("visual_compare.zig");
    _ = @import("visual_text.zig");
    _ = @import("visual_draw.zig");
    _ = @import("test/view_state_test.zig");
    _ = @import("test/visual_test.zig");
    _ = @import("test/props_test.zig");
    _ = @import("props_rows.zig");
    _ = @import("test/props_op_test.zig");
    _ = @import("vertex_cmd.zig");
    _ = @import("test/bench_test.zig");
    _ = @import("test/pkg_test.zig");
    _ = @import("test/subckt_test.zig");
}
