//! What the executors reach: the project root, the editor the commands run in, the package rows and
//! the loaded packages (name, version, skill), the drawing worker's program, and how an `ask` is
//! answered. Concrete owners only (contracts rule 1): no vtable. Every pointer is the caller's and
//! outlives the harness; a missing port makes its tools answer that they need it, never crash.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../../entity/commands/cmd.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const platform = @import("../../platform/platform.zig");
const config = @import("../../../entity/config/config.zig");
const doc = @import("../../../entity/doc/doc.zig");
const elab = @import("../../../entity/elab/elab.zig");
const run_mod = @import("../../run/run.zig");
const store = @import("../../../entity/store/store.zig");
const raster = @import("../../../presenter/raster/raster.zig");

/// One loaded package: its name, version (`x.y.z`, "" unknown) and header ("" none), the
/// directory its `skills/` is in ("" unknown), and the package id its tool rows carry in `Dynamic`
/// (null: no tools, a header or Python only).
pub const Listed = struct {
    name: []const u8,
    version: []const u8 = "",
    skill: []const u8 = "",
    dir: []const u8 = "",
    tools: ?u32 = null,
};

/// The plugin host's loaded packages: `list` answers them in `a` (texts may borrow the host's
/// until its next load), skill-only packages included.
pub const Plugins = struct {
    ctx: *anyopaque,
    list: *const fn (ctx: *anyopaque, a: Allocator) Allocator.Error![]const Listed,
};

/// A result's `content` cap (the gateway's 413 rule).
pub const CONTENT_MAX: usize = 16 << 10;

/// Who answers an `ask`: the person (the chat), or an unattended run's script.
pub const Unattended = enum { person, yes, no };

/// What the executors reach; every port is optional and says so when missing.
pub const Ports = struct {
    /// The project directory: the root of every project-relative path.
    root: []const u8,
    /// The process context (files, children, HTTP); null in pure tests.
    ctx: ?*const platform.Context = null,
    /// The editor's command door `commands.run` dispatches through as `Caller.agent`
    /// (`command.EditorDoor`; null in a run with no editor).
    door: ?Door = null,
    /// Package rows.
    dyn: ?*const toolcenter.Dynamic = null,
    /// The loaded packages (`packages.list`, their skills); null: none.
    plugins: ?Plugins = null,
    /// The chat's Ask mode: only `read` rows run.
    ask_mode: bool = false,
    unattended: Unattended = .person,
    /// The drawing program the engine falls back to; sent to the plugin that provides `draw` with
    /// each request.
    draw_program: []const u8 = "",
    /// Stages op text on an open cell; null: not wired.
    stage: ?Stage = null,
    /// The simulator `sim.run`, `sim.sweep` and `sim.mc` start (the person's sim rows,
    /// picked by the app as Simulate picks it); null: those tools say it is not set up.
    sim: ?Sim = null,
    /// Why `sim` is null, when the person's choice cannot run; "" none was made.
    sim_why: []const u8 = "",
    /// The person's environment and the Python packages, for the tools that start no simulator.
    env: []const doc.Assignment = &.{},
    python_path: []const []const u8 = &.{},
    /// Runs before each call; null: `sim` stays as it was set.
    pick_sim: ?PickSim = null,
    /// The installed simulator wrappers (`sim.list`); the app reads them as Simulate does.
    sims: []const run_mod.SimDesc = &.{},
    /// The simulators as the Simulators tab lists them (the editor's `Store.choices`), and which
    /// one runs; null: no window.
    choices: ?*const []const store.view.Choice = null,
    chosen: ?*const store.view.Chosen = null,
    /// The app's store (`store.*`, `packages.enable`): the kind's own dialog asks for grants
    /// after the harness's ask; null: the store is not reachable from this run.
    store: ?Store = null,
    /// The plugin host's tool door; null: package tools that run in a plugin say so.
    plugin: ?Plugin = null,
    /// Where a package's files are, for a `runs python <script>` row; null: package scripts say
    /// they are not available here.
    package_dir: ?PackageDir = null,
    /// The plugin host's function registry (`<prefix>.f(...)` of the plugins); null: no
    /// plugin functions are loaded in this run.
    funcs: ?elab.Funcs = null,
    /// The editor's selection, session and pending-stage tables (`select.get`, `select.set`,
    /// `ui.state`, `edit.show`); null: no editor in this run.
    ui: ?Ui = null,
    /// The loaded config `settings.set` writes through; null: no config in this run.
    config: ?*config.Config = null,
    /// The directories holding the user's and the project's `init.lua` and
    /// `lua/settings.lua`, by `config.settings.Scope`; "" when that scope has none.
    config_dirs: [2][]const u8 = .{ "", "" },
    /// The directory whose `skills/` folder holds the person's own skills; "" none (theirs in
    /// `~/.agents/skills` are not read then either).
    skills_root: []const u8 = "",
    /// The person trusts the project (the editor's trust dialog, `Editor.trust.granted`): its
    /// skills are the model's to open too. The app sets it each frame.
    trusted: bool = false,
    /// The app's state folder; "" none.
    state: []const u8 = "",

    /// The core command `name` names (with its `.word` suffix), as the editor resolves it.
    pub fn commandOf(p: *const Ports, name: []const u8) ?commands.Cmd {
        if (p.door) |d| return d.resolve(d.ctx, name);
        return commands.lookup(name);
    }
};

/// The editor's command door. A seam, not a second implementation: the harness module
/// never names the editor's type (the app's module graph holds `router` once), so the
/// chat interactor hands it `command.EditorDoor(editor)` over its editor.
pub const Door = struct {
    ctx: *anyopaque,
    /// Runs command `name` with `arg` as `Caller.agent`, applies its edits, and returns
    /// the status line it left (borrowed until the next call).
    run: *const fn (ctx: *anyopaque, name: []const u8, arg: []const u8) Allocator.Error![]const u8,
    /// The core command `name` resolves to in the editor's table (a `.word` suffix kept).
    resolve: *const fn (ctx: *anyopaque, name: []const u8) ?commands.Cmd,
};

/// The editor's stage door: `run` applies `ops` to the staged text of project-relative `cell` as
/// one `Mode.stage` transaction labelled `label`, marked atomic, on the ones that wait. Null when
/// staged, else the refusal the model reads.
pub const Stage = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        cell: []const u8,
        ops: []const u8,
        label: []const u8,
    ) Allocator.Error!?[]const u8,
    /// The staged text of project-relative `cell` (as the editor has it open, unsaved edits
    /// included, the pending stages applied), in `a`; null when it is not open (the file on disk
    /// is the truth then).
    text: *const fn (ctx: *anyopaque, a: Allocator, cell: []const u8) Allocator.Error!?[]const u8,
    /// The staged view: every document whose staged text is not its file's, paths project-relative
    /// (absolute outside the project), or why a stage no longer applies. Null: a door that knows
    /// one cell at a time (`text`).
    overlay: ?*const fn (ctx: *anyopaque, a: Allocator) Allocator.Error!Overlay = null,
};

/// A document of the staged view.
pub const Cell = struct { path: []const u8, bytes: []const u8 };

/// What `Stage.overlay` answers.
pub const Overlay = platform.Res([]const Cell);

/// A run's simulator as the app picked it (`commands/sim_pick.zig`): every slice
/// outlives the harness.
pub const Sim = struct {
    desc: *const run_mod.SimDesc,
    command: run_mod.tools.Command = .{},
    /// The deck step's `PYTHONPATH` (wrapper packages, then SPRack).
    python_path: []const []const u8,
    /// The door to the plugin that writes the netlist (`netlist.emit`); null: none of its own.
    deck: ?run_mod.deck.Door = null,
    workers: u16 = 1,
    /// The person's environment assignments the run's netlist sees.
    env: []const doc.Assignment = &.{},
    /// The person's Verilog-A compiler, and the ssh client.
    openvaf: []const u8 = "openvaf",
    ssh: []const u8 = "ssh",
    /// Where the jobs run when not here, and whether the kit's model files travel.
    host: ?[]const u8 = null,
    send_models: bool = false,
};

/// Sets `Ports.sim` to what the window's Simulate would start now, or `sim_why` to why nothing.
pub const PickSim = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque) std.mem.Allocator.Error!void,
};

/// The app's store door. `start` begins `verb` on package `name` of `kind` (`arg`: a version,
/// or `yes`/`no` for `enable`) as the person's store would, its own grants dialog included,
/// and `poll` answers it once the store's worker is done: an install, an update or a removal
/// lands over frames, and a cold `store.list`/`store.info` waits for the index fetch.
pub const Store = struct {
    /// What the store is asked to do.
    pub const Verb = enum { install, update, remove, enable, list, info };
    ctx: *anyopaque,
    /// Starts `verb`; the ticket `poll` answers, or why the store refuses it at once. Null:
    /// only `run` (a door whose answers are all immediate).
    start: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        verb: Verb,
        kind: []const u8,
        name: []const u8,
        arg: []const u8,
    ) Allocator.Error!platform.Res(u32) = null,
    /// The answer of `ticket` (the reply's JSON, or the failure), null while it runs. Asked
    /// once per frame; an answer is given once.
    poll: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        ticket: u32,
    ) Allocator.Error!?platform.Res([]const u8) = null,
    /// Whether the index `store.list` and `store.info` read is loaded; null: always.
    loaded: ?*const fn (ctx: *anyopaque) bool = null,
    /// The one-call form for a door without `start`: the answer now, or the refusal.
    run: *const fn (
        ctx: *anyopaque,
        a: Allocator,
        verb: Verb,
        kind: []const u8,
        name: []const u8,
        arg: []const u8,
    ) Allocator.Error!platform.Res([]const u8),
    /// `store.list`: the rows the person could install, as the reply's JSON (an object with
    /// `rows`: kind, name, version, summary, installed). Null: not wired.
    list: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
    ) Allocator.Error!platform.Res([]const u8) = null,
    /// `store.info`: one package's page as the reply's JSON (publisher, versions, licence,
    /// price, grants and why, what it adds). Null: not wired.
    info: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        kind: []const u8,
        name: []const u8,
    ) Allocator.Error!platform.Res([]const u8) = null,
    /// `packages.list`: the installed packages of `kind` ("" = every kind) as the reply's
    /// JSON (version, source, lock row, on or off, grants, health, what each adds). Null:
    /// not wired.
    installed: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        kind: []const u8,
    ) Allocator.Error!platform.Res([]const u8) = null,
    /// `store.outdated`: the installed packages with a newer release in the loaded index, as
    /// the reply's JSON (kind, name, version, latest). Null: not wired.
    outdated: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
    ) Allocator.Error!platform.Res([]const u8) = null,
    /// `pdk.list`: the installed kits by family and version (active, locked, state) and the
    /// known families, as the reply's JSON. Null: not wired.
    kits: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
    ) Allocator.Error!platform.Res([]const u8) = null,
};

/// The editor's read door over its selection, session and stage tables. Every answer is the reply's
/// JSON or the refusal the model reads; `select_set` is the one write, and it changes only what the
/// screen shows.
pub const Ui = struct {
    /// What `select.set` asks: words as the row's enums spell them; "" = not given.
    pub const Pick = struct {
        path: []const u8 = "",
        ids: []const []const u8 = &.{},
        net: []const u8 = "",
        connected: []const u8 = "",
        mode: []const u8 = "replace",
        zoom: bool = false,
    };
    /// What `waves.show` asks: a job's raw file as the harness read it, and the vectors to
    /// chart from it.
    pub const Waves = struct {
        bench: []const u8,
        job: u32,
        raw: []const u8,
        vectors: []const []const u8,
    };
    const Answer = Allocator.Error!platform.Res([]const u8);
    /// One binding of the composed keymap (`keymap.list`).
    pub const KeyRow = struct { chord: []const u8, command: []const u8, context: []const u8 };
    ctx: *anyopaque,
    /// `select.get`: the active document, its level and the selected objects.
    select_get: *const fn (ctx: *anyopaque, a: Allocator) Answer,
    select_set: *const fn (ctx: *anyopaque, a: Allocator, pick: Pick) Answer,
    /// `ui.state`: tabs, docks, dialog, theme, zoom, status line.
    state: *const fn (ctx: *anyopaque, a: Allocator) Answer,
    /// `edit.show`: the open stages of project-relative `path`.
    edit_show: *const fn (ctx: *anyopaque, a: Allocator, path: []const u8) Answer,
    /// `waves.show`: puts the vectors in the Results pane's chart.
    waves_show: *const fn (ctx: *anyopaque, a: Allocator, w: Waves) Answer,
    /// `keymap.list`: the composed keymap's rows (the default UI's and the plugins'); null:
    /// not wired.
    keymap_rows: ?*const fn (ctx: *anyopaque, a: Allocator) Allocator.Error![]const KeyRow = null,
    /// `ui.screenshot`: the window's last frame; null: this door has no window.
    screenshot: ?*const fn (ctx: *anyopaque, a: Allocator) Allocator.Error!Snap = null,
};

/// What `Ui.screenshot` answers: the frame, or why there is none.
pub const Snap = platform.Res(Shot);

/// The window's last frame and the project-relative path of the document it shows ("" when
/// none), valid until the editor's next frame.
pub const Shot = struct { pixels: raster.Pixels, shown: []const u8 };

/// Where the app keeps its window's pixels (`EditorUi.grab`): null before the first frame.
pub const Grab = struct {
    ctx: *anyopaque,
    pixels: *const fn (ctx: *anyopaque) ?raster.Pixels,
};

/// The plugin host's tool door. `call` sends event `tool_call <id> <name>` with the
/// verbatim JSON arguments to the package that declared row `name` (`package`, the row's
/// source id) and returns its `tool_result`: `ok` with JSON, or the error text (the host's
/// own when the guest is quarantined or gives no result within its timeout). The result
/// is untrusted data: the harness scrubs and caps it like any reply, and it never turns a
/// gate green.
pub const Plugin = struct {
    ctx: *anyopaque,
    call: *const fn (
        ctx: *anyopaque,
        a: Allocator,
        package: u32,
        id: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res([]const u8),
    /// A long job (a `long` row): sends the call and answers its ticket at once; `poll` then
    /// answers the result (or the failure) once it came, null while it runs. Null `start`: the
    /// door answers every call at once.
    start: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        package: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32) = null,
    poll: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        package: u32,
        ticket: u32,
    ) Allocator.Error!?platform.Res([]const u8) = null,
    /// `start` of a short tool: it is stopped as soon as `call` would stop it, and refused while a
    /// job of its package runs. Null: every short tool is `call`ed.
    short: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        package: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32) = null,
    /// Whether a call of `package` waits for nothing but its answer: its child is up; or why that
    /// could not start. One that does not run is started, and `early` counts the call. Null: `call`
    /// waits for it.
    ready: ?*const fn (ctx: *anyopaque, package: u32) platform.Res(bool) = null,
    /// How many calls came too early (their child, or the one an expression needs, was starting),
    /// and whether a child is starting now: once none is, such a call is worth making again.
    early: ?*const fn (ctx: *anyopaque) Early = null,
    /// Stops the job `ticket` (its person or model cancelled it) once it is the one the package
    /// works on; `poll` then answers its failure. Null: a job runs to its answer.
    stop: ?*const fn (ctx: *anyopaque, package: u32, ticket: u32) void = null,
    /// The kit-learn report: the absolute paths the package's guest read since the last call
    /// (taken, cleared; deduplicated, capped by the host). The harness fingerprints the kit files
    /// among them, so the last pass scrubs their text from a result no deck named. Null: the host
    /// reports nothing.
    reads: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        package: u32,
    ) Allocator.Error![]const []const u8 = null,
};

/// What `Plugin.early` answers.
pub const Early = struct { calls: u32 = 0, starting: bool = false };

/// A package's directory by id (the plugin host or the store knows it).
pub const PackageDir = struct {
    ctx: *anyopaque,
    dir: *const fn (ctx: *anyopaque, package: u32) ?[]const u8,
};

/// What one tool call answered; strings in the call's allocator.
pub const Reply = union(enum) {
    /// The result, as JSON text.
    done: []const u8,
    /// A tool error the model reads and corrects: what is wrong and the fix.
    err: []const u8,
    /// The person must answer first (`Harness.answer` with `id`); `why` says what.
    ask: struct { id: u32, why: []const u8 },
    /// Runs over the next frames: the task id.
    pending: u32,

    /// Whether the model reads it as a success.
    pub fn ok(r: Reply) bool {
        return r == .done or r == .pending;
    }

    /// The result content the model reads.
    pub fn content(r: Reply, a: Allocator) Allocator.Error![]const u8 {
        const out = switch (r) {
            .done => |d| d,
            .err => |e| e,
            .ask => |q| try std.fmt.allocPrint(a, "waiting for the person: {s}", .{q.why}),
            .pending => |t| try std.fmt.allocPrint(
                a,
                "{{\"task\":\"t{d}\",\"state\":\"pending\"}}",
                .{t},
            ),
        };
        assert(out.len <= CONTENT_MAX + 1024 or r == .err);
        return out;
    }
};
