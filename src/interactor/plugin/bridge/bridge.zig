//! The plugin host as the app runs it: the plugin table with the tables its frame spine owns
//! (events, snapshots, request queues), the function registry over it (the expression engine calls
//! it), and the three editor steps behind `Editor.host` (`host_port.zig`):
//!
//!   10-11  `deliver`: due timers → events; the editor's rows → events (`feed.zig`); up to
//!          `ROUNDS_MAX` rounds of `plugin.deliver` → drain the queues into the editor
//!          (`drain.zig`) → apply the edits, so a plugin sees this frame's `DocChanged` and
//!          its answers land in the same frame
//!   21-22  `sync`: the snapshot is refilled when what it reads moved (`snapshot.zig`), so
//! the next delivery finds it current; the marks are the
//!          presenters', over the composition
//!   1      the snapshot's due flag is `sync`'s key compare: nothing to take at the start
//!
//! Pinned: the registry and the port point at the bridge (`create`/`destroy`). Everything runs
//! on the frame thread, as the plugin table requires of a synchronous plugin; a worker
//! plugin's events run on its own thread inside the plugin module.
//! Allocation failure is the only error; a plugin's misbehaviour is its health report.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const plugin = @import("../plugin.zig");
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const editor = @import("../../commands/editor.zig");
const keymap = @import("../../../entity/keymap/keymap.zig");
const platform = @import("../../platform/platform.zig");
const process = @import("../process/process.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
pub const funcs = @import("funcs.zig");
pub const load = @import("load.zig");
pub const jobs = @import("jobs.zig");
const feed = @import("feed.zig");
const drain = @import("drain.zig");
const snapshot = @import("snapshot.zig");
const io = @import("io.zig");
const sets = @import("sets.zig");
const plugin_marks = @import("marks.zig");
const proc_events = @import("proc_events.zig");
pub const hot = @import("hot.zig");
const trusted = @import("trusted.zig");
pub const lazy = @import("lazy.zig");
pub const user = @import("user.zig");
const runs = @import("runs.zig");
const packs = @import("packs.zig");

/// Test support: a hand-assembled gm/Id plugin (the app's tests load it too).
pub const test_guest = @import("test_guest.zig");

const Editor = editor.Editor;
const Port = editor.host_port.Port;

/// Ms between two looks at what works beside the window: a child, a run a plugin asked for.
const POLL_MS = 10;

/// Delivery rounds per frame.
pub const ROUNDS_MAX = 2;

/// The plugin table, its frame tables, and the editor-side state around them.
pub const Bridge = struct {
    gpa: Allocator,
    plugins: plugin.Plugins,
    events: plugin.PluginEvents = .{},
    snapshots: abi.Snapshots,
    queues: plugin.RequestQueues,
    scratch: funcs.Scratch,
    timers: std.ArrayList(drain.Timer) = .empty,
    /// The documents the events last saw open (`DocOpened`, `DocClosed`).
    docs: feed.Docs = .{},
    /// What the snapshots were filled from.
    key: snapshot.Key = .{},
    /// Fills the session-state tables (the app's; null: they stay empty).
    state: ?snapshot.State = null,
    /// Plugin I/O: the process context and the children.
    io: io.Host = .{},
    /// The `run` requests waiting and the jobs plugins asked for.
    runs: runs.Queue = .{},
    /// The trusted project's packages (`trusted.zig`).
    project: trusted.Project = .{},
    /// The command rows refused last (`setCommands`), by hash: said once.
    commands_refused: u64 = 0,
    /// The packages that load on first use (`lazy.zig`).
    lazy: lazy.Lazy,
    /// The store file watched for installs and removals (`hot.zig`).
    hot: ?hot.Hot = null,
    /// The `state` projections of the plugins that wrote one (they hear `StateChanged`).
    states: std.ArrayList(drain.StateProj) = .empty,
    /// The composed epoch the editor's plugin command rows were built from.
    commands_epoch: u32 = std.math.maxInt(u32),
    /// The commands of the marketplace tab that shows, and the module they reach (`gpa`-owned).
    tab_commands: std.ArrayList([]u8) = .empty,
    tab_owner: u32 = 0,
    /// What was done for the person's `init.lua` (`user.zig`).
    user: user.Seen = .{},
    /// Faults the status line already said.
    faults_seen: u64 = 0,
    /// A plugin logged an error.
    failed: bool = false,
    /// The warm package children (`enableProcesses`), the tool rows they declare, and the epoch
    /// of their answers the editor's elaboration last saw.
    procs: ?*process.Host = null,
    /// A frame was delivered: the window shows, and children may start by themselves.
    shown: bool = false,
    /// When the person last did something, as `packs.startDue` saw it.
    touched_ms: u64 = 0,
    /// The packages `enableProcesses` added (children, skills, Python), for the agent's
    /// prompt (`packageList`); texts in `packs_arena`.
    packs: std.ArrayList(Package) = .empty,
    packs_arena: std.heap.ArenaAllocator,
    /// Bumped whenever `packs` changes.
    packs_epoch: u32 = 0,
    procs_epoch: u32 = 0,
    dynamic: toolcenter.Dynamic = .empty,
    /// The frame's log lines, for the command answers.
    lines: std.ArrayList([]const u8) = .empty,
    lines_arena: std.heap.ArenaAllocator,

    /// A host with no plugin loaded. `gpa` must be thread-safe (workers allocate from it).
    pub fn create(gpa: Allocator) Allocator.Error!*Bridge {
        const b = try gpa.create(Bridge);
        errdefer gpa.destroy(b);
        b.* = .{
            .gpa = gpa,
            .plugins = .init(gpa),
            .snapshots = try .init(gpa),
            .queues = .init(gpa),
            .scratch = .{ .gpa = gpa },
            .lines_arena = .init(gpa),
            .packs_arena = .init(gpa),
            .lazy = .{ .arena = .init(gpa) },
        };
        b.io.plugins = &b.plugins;
        assert(b.plugins.ids().len == 0);
        return b;
    }

    /// Waits for the plugins' workers and frees everything.
    pub fn destroy(b: *Bridge) void {
        assert(b.plugins.ids().len <= plugin.plugins_max);
        const gpa = b.gpa;
        if (b.procs) |p| p.destroy();
        b.packs.deinit(gpa);
        b.packs_arena.deinit();
        b.dynamic.deinit(gpa);
        b.plugins.deinit();
        b.events.deinit(gpa);
        b.snapshots.deinit(gpa);
        b.queues.deinit();
        b.scratch.deinit();
        b.timers.deinit(gpa);
        for (b.tab_commands.items) |c| gpa.free(c);
        b.tab_commands.deinit(gpa);
        b.docs.deinit(gpa);
        b.io.deinit(gpa);
        b.runs.deinit(gpa);
        if (b.hot) |*h| h.deinit(gpa);
        b.project.deinit(gpa);
        b.lazy.deinit(gpa);
        for (b.states.items) |p| gpa.free(p.body);
        b.states.deinit(gpa);
        b.lines.deinit(gpa);
        b.lines_arena.deinit();
        gpa.destroy(b);
    }

    /// The registry for expressions: `ns.f` answers from the process plugins, then the loaded wasm
    /// plugins; null when none exports it (or its event runs on a worker).
    pub fn registry(b: *Bridge) elab.Funcs {
        assert(b.plugins.ids().len <= plugin.plugins_max);
        return .{ .ctx = b, .callFn = callFn };
    }

    /// The editor's three steps over this host (`Editor.host`), and the registry its
    /// elaboration calls.
    pub fn port(b: *Bridge) Port {
        return .{
            .ctx = b,
            .deliver = deliverStep,
            .sync = syncStep,
            .wake = wakeOf,
            .funcs = b.registry(),
            .marks = marksOf,
            .marks_epoch = marksEpoch,
            .cap_start = capStart,
            .cap_poll = capPoll,
        };
    }

    /// What `enableProcesses` reads (`load.Sources`).
    pub const Sources = load.Sources;
    /// One started package as the agent's prompt lists it (`packs.Package`).
    pub const Package = packs.Package;
    pub const packageList = packs.packageList;
    pub const enableProcesses = packs.enableProcesses;
    pub const runsProcess = packs.runsProcess;
    pub const processIndex = packs.processIndex;
    pub const stopProcess = packs.stopProcess;
    pub const moduleOf = packs.moduleOf;
    pub const faultOf = packs.faultOf;
    pub const restart = packs.restart;
    pub const alsoRead = packs.alsoRead;

    pub const Set = sets.Set;
    pub const uiSets = sets.uiSets;
    pub const stateSets = sets.stateSets;

    /// The absolute paths wasm plugin `id` read (`fs_read`, `fs_list`) since the last call, in
    /// `a`; the record is cleared. Process plugins read on their own: nothing is seen of them.
    pub fn takeReads(b: *Bridge, a: Allocator, id: u32) Allocator.Error![]const []const u8 {
        return b.io.takeReads(b.gpa, a, id);
    }

    /// The package tool rows (`Ports.dyn`).
    pub fn dyn(b: *const Bridge) *const toolcenter.Dynamic {
        return &b.dynamic;
    }

    /// Package `id`'s directory (`Ports.package_dir`); null when no process plugin has that id.
    pub fn packageDir(b: *const Bridge, id: u32) ?[]const u8 {
        const p = b.procs orelse return null;
        return if (id < p.count()) p.dirOf(id) else null;
    }

    /// Package `id`'s tool `name` with the verbatim JSON `args`: started (the ticket), polled,
    /// or called and waited for (a short tool).
    pub fn toolStart(
        b: *Bridge,
        id: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32) {
        const p = b.procs orelse return .{ .err = "no process plugin is running" };
        return p.startTool(id, name, args);
    }

    pub fn toolPoll(
        b: *Bridge,
        a: Allocator,
        id: u32,
        ticket: u32,
    ) Allocator.Error!?platform.Res([]const u8) {
        const p = b.procs orelse return .{ .err = "no process plugin is running" };
        return p.pollTool(a, id, ticket);
    }

    /// Stops job `ticket` of package `id` once it is the one its child works on.
    pub fn toolStop(b: *Bridge, id: u32, ticket: u32) void {
        if (b.procs) |p| p.stopTool(id, ticket);
    }

    pub fn toolCall(
        b: *Bridge,
        a: Allocator,
        id: u32,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res([]const u8) {
        const p = b.procs orelse return .{ .err = "no process plugin is running" };
        return p.callTool(a, id, name, args);
    }

    /// Whether anything waits for a delivery: events, host events (a fresh `load`), or a
    /// worker's event to take in.
    fn work(b: *const Bridge) bool {
        return b.events.len() > 0 or b.plugins.hasPending() or b.plugins.running() > 0;
    }

    /// Whether something works beside the window, to be looked at every `POLL_MS`.
    fn polls(b: *const Bridge) bool {
        const starts = if (b.procs) |p| p.starting() else false;
        return starts or b.io.children.items.len > 0 or b.io.asks.items.len > 0 or b.runs.busy();
    }

    /// Steps 10-11 (see the file header). Returns whether anything changed.
    pub fn deliver(
        b: *Bridge,
        e: *Editor,
        reqs: *editor.apply.Reqs,
        now_ms: u64,
    ) Allocator.Error!bool {
        _ = b.lines_arena.reset(.retain_capacity);
        b.lines.clearRetainingCapacity();
        packs.startDue(b, e);
        if (b.procs) |p| p.tick();
        try packs.sayFaults(b, e);
        if (b.procs) |p| if (p.epoch != b.procs_epoch) {
            b.procs_epoch = p.epoch;
            e.elab.key = null; // a plugin said its answers changed: every cached value is stale
            e.flags.ui_stale = true;
        };
        var loaded = try hot.tick(b, e) or try trusted.tick(b, e);
        loaded = try lazy.byCommand(b, e) or loaded;
        if (e.out.lua.items.len > 0) try b.refill(e);
        const lua = try user.calls(e, &b.user, &b.snapshots);
        const held = b.lazy.rows.items.len > 0; // waiting, or its command rows are to go
        const nobody = b.plugins.ids().len == 0 and b.procs == null and !held;
        if (nobody and !user.listens(e)) {
            try feed.discard(b.gpa, e, &b.docs);
            return lua;
        }
        var changed = try b.poll(now_ms) or loaded or lua;
        changed = try b.io.poll(b.gpa, &b.events) or changed;
        // What the editor asked this frame (an Undo, a gesture's commit) lands first, so a plugin
        // sees its `DocChanged` now and the early exit below leaves nothing pending.
        if (reqs.items.len > 0) changed = try editor.apply.applyReqs(e, reqs) or changed;
        for (0..ROUNDS_MAX) |_| {
            try feed.take(b.gpa, e, &b.events, &b.docs);
            changed = try lazy.byEvent(b, e) or changed;
            if (!b.work()) break;
            try b.refill(e);
            changed = try user.hear(e, &b.snapshots, &b.events) or changed;
            if (b.procs) |p| {
                try proc_events.notify(p, e.frame.allocator(), &b.snapshots, &b.events);
            }
            try plugin.deliver(&b.plugins, &b.events, &b.snapshots, &b.queues);
            b.events.clear();
            changed = try drain.run(b, e, reqs, now_ms) or changed;
            if (reqs.items.len > 0) changed = try editor.apply.applyReqs(e, reqs) or changed;
            b.queues.clear();
        }
        try b.after(e);
        assert(reqs.items.len == 0);
        return changed;
    }

    /// Steps 21-22: the snapshot, refilled when what it reads moved.
    pub fn sync(b: *Bridge, e: *Editor) Allocator.Error!bool {
        if (b.plugins.ids().len == 0 and !user.listens(e)) return false;
        try b.refill(e);
        // The run step (17) came before: serve what waited for it, tell what finished.
        const moved = try b.runs.serve(b.gpa, e);
        try b.runs.poll(b.gpa, e, &b.events);
        return moved;
    }

    /// The next frame's wait: the earliest timer, queued work, a look at what goes on beside.
    pub fn wake(b: *const Bridge, now_ms: u64) editor.host_port.Wake {
        var w: editor.host_port.Wake = .{ .work = b.work(), .timer_ms = packs.dueIn(b, now_ms) };
        if (b.polls()) w.timer_ms = @min(w.timer_ms orelse POLL_MS, POLL_MS);
        for (b.timers.items) |t| {
            const left: u32 = @intCast(@min(t.due -| now_ms, std.math.maxInt(u32)));
            w.timer_ms = if (w.timer_ms) |x| @min(x, left) else left;
        }
        return w;
    }

    /// Fires the due timers as `Timer` events (step 10).
    fn poll(b: *Bridge, now_ms: u64) Allocator.Error!bool {
        assert(b.timers.items.len <= drain.TIMERS_MAX);
        var fired = false;
        var i: usize = 0;
        while (i < b.timers.items.len) {
            const t = b.timers.items[i];
            if (t.due > now_ms) {
                i += 1;
                continue;
            }
            _ = b.timers.orderedRemove(i);
            const ev: abi.Event = .{ .timer = .{ .id = t.id } };
            // refused (the plugin went away or the table is full): the timer drops
            if (!try b.events.offer(b.gpa, t.plugin, &ev)) continue;
            fired = true;
        }
        assert(!fired or b.events.len() > 0);
        return fired;
    }

    /// Refills the snapshot groups whose source moved since the last fill; a change of the
    /// session-state tables is `StateChanged` for the plugins that subscribed.
    fn refill(b: *Bridge, e: *Editor) Allocator.Error!void {
        const a = e.frame.allocator();
        try snapshot.fill(&b.snapshots, b.gpa, e, a, &b.key, try snapshot.keyOf(e));
        const hook = b.state orelse return;
        const opts = try sets.pluginOptions(b, a);
        if (!try hook.fill(hook.ctx, e, &b.snapshots, b.gpa, opts)) return;
        for (b.states.items) |p| {
            // refused (the plugin went away or the table is full): it hears the next one
            _ = try b.events.offer(b.gpa, p.plugin, &.state_changed);
        }
    }

    /// After a delivery: new faults on the status line, the plugin commands the composition
    /// holds, and the answers of the commands whose events finished.
    fn after(b: *Bridge, e: *Editor) Allocator.Error!void {
        assert(b.queues.total() == 0); // every round's rows were drained and cleared
        sets.pruneStates(b, e);
        const health = b.plugins.health();
        if (health.recorded() > b.faults_seen) {
            b.faults_seen = health.recorded();
            if (health.last()) |f| {
                const who = b.plugins.name(f.plugin) orelse "plugin";
                try e.sayf("{s}: {s}", .{ who, f.detail });
            }
        }
        if (b.plugins.composedEpoch() != b.commands_epoch) try b.setCommands(e);
        var counts: std.ArrayList(editor.queue.Counts) = .empty;
        try counts.ensureTotalCapacity(e.frame.allocator(), b.plugins.ids().len);
        for (b.plugins.ids()) |id| {
            const c = b.plugins.eventCounts(id) orelse continue;
            const name = b.plugins.name(id).?;
            counts.appendAssumeCapacity(.{
                .id = id,
                .name = name,
                .given = c.given,
                .finished = c.finished,
            });
        }
        try editor.queue.resolveSaid(e, b.lines.items, counts.items);
        assert(b.faults_seen == health.recorded());
    }

    /// Has the commands `names` of a marketplace tab reach module `owner`, in place of the last
    /// tab's. Only the tab that shows has any: its buttons are the only ones there are.
    pub fn setTabCommands(b: *Bridge, names: []const []const u8, owner: u32) Allocator.Error!void {
        for (b.tab_commands.items) |c| b.gpa.free(c);
        b.tab_commands.clearRetainingCapacity();
        for (names) |n| {
            assert(std.mem.startsWith(u8, n, keymap.commands.TAB_PREFIX));
            try b.tab_commands.ensureUnusedCapacity(b.gpa, 1);
            b.tab_commands.appendAssumeCapacity(try std.fmt.allocPrint(b.gpa, "command {s}", .{n}));
        }
        b.tab_owner = owner;
        b.commands_epoch = b.plugins.composedEpoch() -% 1; // the rows are made again
    }

    /// Says which plugin named a command of its own as one that answers for the person (the table
    /// left it out), once until those names change.
    fn sayRefused(b: *Bridge, e: *Editor, rows: []const keymap.commands.PluginRecord) !void {
        var h: std.hash.Wyhash = .init(0);
        var first: ?keymap.commands.PluginRecord = null;
        for (rows) |r| {
            if (!std.mem.startsWith(u8, r.key, "command ")) continue;
            if (!keymap.commands.personOnly(r.key["command ".len..])) continue;
            if (first == null) first = r;
            h.update(r.key);
        }
        const key = if (first == null) 0 else h.final();
        assert(rows.len > 0 or first == null);
        defer b.commands_refused = key;
        const r = first orelse return;
        if (key == b.commands_refused) return;
        const who = b.plugins.name(r.owner) orelse "plugin";
        const name = r.key["command ".len..];
        try e.sayf("{s}: {f}: only the editor's own buttons and keys run it; " ++
            "the record is dropped", .{ who, std.zig.fmtString(name[0..@min(name.len, 80)]) });
    }

    /// The editor's plugin command rows from the composed `commands` records.
    fn setCommands(b: *Bridge, e: *Editor) Allocator.Error!void {
        const recs = b.plugins.composed().of(.commands);
        const mine = b.tab_commands.items;
        const a = e.frame.allocator();
        var rows: std.ArrayList(keymap.commands.PluginRecord) = .empty;
        try lazy.commandRows(b, a, &rows); // first: a loaded plugin's row of that name wins
        try rows.ensureUnusedCapacity(a, recs.len + mine.len);
        for (recs) |c| rows.appendAssumeCapacity(.{ .key = c.key, .owner = c.owner });
        for (mine) |key| {
            rows.appendAssumeCapacity(.{ .key = key, .owner = b.tab_owner, .tab = true });
        }
        try e.commands.setPluginRows(e.gpa, a, rows.items);
        b.commands_epoch = b.plugins.composedEpoch();
        try b.sayRefused(e, rows.items);
        // The Explorer's file marks are the `explorer` scope of the composed annotations.
        const notes = b.plugins.composed().of(.annotations);
        const marks = try a.alloc([2][]const u8, notes.len);
        for (marks, notes) |*m, r| m.* = .{ r.scope, r.text };
        try editor.panes_cmd.setBadges(e, marks);
        e.flags.ui_stale = true;
    }
};

fn callFn(ctx: ?*anyopaque, name: []const u8, args: []const expr.Value) ?elab.values.FuncResult {
    const b: *Bridge = @ptrCast(@alignCast(ctx.?));
    if (b.procs) |p| if (p.funcs().call(name, args)) |res| return res;
    // tidy: allow(swallowed-error) out of memory is "no such function": the cached value stands
    if (funcs.call(&b.plugins, &b.scratch, name, args) catch null) |res| return res;
    if (b.procs) |p| p.want(name); // its child may have it: asked again once that is up
    return null;
}

fn deliverStep(
    ctx: *anyopaque,
    e: *Editor,
    reqs: *editor.apply.Reqs,
    now_ms: u64,
) Allocator.Error!bool {
    const b: *Bridge = @ptrCast(@alignCast(ctx));
    return b.deliver(e, reqs, now_ms);
}

fn marksOf(
    ctx: *anyopaque,
    e: *Editor,
    a: Allocator,
    out: *std.ArrayList(editor.host_port.Mark),
) Allocator.Error!void {
    const b: *const Bridge = @ptrCast(@alignCast(ctx));
    return plugin_marks.collect(b, e, a, out);
}

fn noProvider(a: Allocator, cap: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "no package provides {s}: install one from the store " ++
        "(Plugins tab) and reopen the project", .{cap});
}

/// Bits of a capability ticket that are the package's own ticket; the package is above them, so
/// a job is polled where it started when the person chooses another provider meanwhile.
const TICKET_BITS = 24;

comptime {
    assert(process.host.PLUGINS_MAX <= 1 << (32 - TICKET_BITS));
}

/// Starts capability `cap` at the package that provides it: the ticket `capPoll` answers.
pub fn capStart(
    ctx: *anyopaque,
    a: Allocator,
    cap: []const u8,
    args: []const u8,
) Allocator.Error!platform.Res(u32) {
    const b: *Bridge = @ptrCast(@alignCast(ctx));
    if (!toolcenter.row.isCapability(cap)) return .{ .err = try noProvider(a, cap) };
    const prov = b.dyn().provider(cap) orelse return .{ .err = try noProvider(a, cap) };
    const id = prov.source.package;
    const ticket = switch (try b.toolStart(id, prov.name, args)) {
        .ok => |t| t,
        .err => |why| return .{ .err = why },
    };
    if (ticket >= 1 << TICKET_BITS) return .{ .err = "reopen the project: too many calls" };
    return .{ .ok = (id << TICKET_BITS) | ticket };
}

/// The answer of a `capStart` ticket; null while it runs.
pub fn capPoll(
    ctx: *anyopaque,
    a: Allocator,
    cap: []const u8,
    ticket: u32,
) Allocator.Error!?platform.Res([]const u8) {
    const b: *Bridge = @ptrCast(@alignCast(ctx));
    assert(toolcenter.row.isCapability(cap)); // `capStart` gave the ticket
    return b.toolPoll(a, ticket >> TICKET_BITS, ticket & ((1 << TICKET_BITS) - 1));
}

fn marksEpoch(ctx: *const anyopaque) u32 {
    const b: *const Bridge = @ptrCast(@alignCast(ctx));
    return b.plugins.composedEpoch();
}

fn syncStep(ctx: *anyopaque, e: *Editor) Allocator.Error!bool {
    const b: *Bridge = @ptrCast(@alignCast(ctx));
    return b.sync(e);
}

fn wakeOf(ctx: *const anyopaque, now_ms: u64) editor.host_port.Wake {
    const b: *const Bridge = @ptrCast(@alignCast(ctx));
    return b.wake(now_ms);
}

test {
    // The Lua C glue's exports are linked once something references the config.
    std.testing.refAllDecls(@import("../../../entity/config/config.zig").Config);
    _ = @import("test_bridge.zig");
    _ = @import("test_gmid_plugin.zig");
    _ = @import("test_engine.zig");
    _ = @import("test_jobs.zig");
    _ = @import("test_providers.zig");
    _ = @import("test_interop_plugin.zig");
    _ = @import("test_host.zig");
    _ = plugin_marks;
    _ = @import("test_requests.zig");
    _ = @import("test_proc_events.zig");
    _ = @import("test_load.zig");
    _ = @import("test_checks_plugin.zig");
    _ = @import("test_shim.zig");
    _ = @import("test_ask.zig");
}
