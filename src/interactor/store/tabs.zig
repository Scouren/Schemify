//! The PDKs and Simulators tabs of the store overlay (simulator form spec): the session's half. A
//! PDK command (`Req.pdk`) runs on a lent task (`pdk.job`, which blocks on `ciel`, `git` and
//! `curl`), one at a time; its step shows in the tab while it runs, and its outcome lands in the
//! status line and the installs. The Simulators tab lists the built-ins and the installed wrappers
//! with the user's rows over them; its Save writes the tools file (`sims.zig`). Rows are read when
//! a tab shows and again after each command.
//!
//! Memory: `rows` is the arena of the texts the editor's `pdks` and `sims` rows point into,
//! reset whenever they are rebuilt; `known` keeps the versions `pdk.list_remote` listed.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const pdk = @import("../pdk/pdk.zig");
const run = @import("../run/run.zig");
const config = @import("../../entity/config/config.zig");
const packages = @import("../packages/packages.zig");
const platform = @import("../platform/platform.zig");
const editor = @import("../commands/editor.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const sims = @import("sims.zig");
const sim_probe = @import("sim_probe.zig");
const sim_check = @import("sim_check.zig");

const Editor = editor.Editor;
const view = store.view;

const BUSY = "a PDK command is running; wait for it";
const NO_ROOT = "the Simulators form needs a user config directory";
const SAVED = "Saved {s}";
const SAVED_RUNS = SAVED ++ ": the next run uses it";
const SAVED_OTHER = SAVED ++ ": choose it at Run simulations with, and runs use it";
const FORGOT = "Forgot your {s}";

/// What the tabs read of the session: the user's config, the project, the packages.
pub const In = struct {
    ctx: *const platform.Context,
    /// The user config root (`lua/tools.lua`); empty: none.
    user_root: []const u8 = "",
    /// The project directory, absolute.
    project: []const u8,
    /// The state directory (the remote trust list); empty: none.
    state: []const u8 = "",
    /// The config loaded at start; its rows lie under the tools file's.
    table: ?*const config.table.Table = null,
    /// The user's package specs (init.lua's, then the store file's) and where they live.
    hand: []const config.table.PackSpec = &.{},
    file: []const config.table.PackSpec = &.{},
    paths: ?*const packages.Paths = null,
    /// The plugin host's long jobs: `pdk.fetch` (ciel) runs there; null: no plugin offers it.
    jobs: ?pdk.Jobs = null,
    /// The plugin host: the child that writes netlists reads a saved grammar file too.
    host: ?*plugin_host.Bridge = null,
};

/// The tabs' state.
pub const Tabs = struct {
    gpa: Allocator,
    job: ?*pdk.job.Job = null,
    /// The `sim.probe` in flight: a program's version, or a simulator's small circuit.
    probe: ?*sim_probe.Job = null,
    check: ?*sim_check.Check = null,
    /// What the last one said (`Store.checked`'s texts).
    said: std.heap.ArenaAllocator,
    /// The texts of the editor's PDK rows; reset when a command lands.
    pdk_rows: std.heap.ArenaAllocator,
    /// The texts of the editor's Simulators rows; reset whenever they are read.
    sim_rows: std.heap.ArenaAllocator,
    /// The listed versions (`PdkFamily.versions` of the families that have any).
    known: std.heap.ArenaAllocator,
    known_rows: []const view.PdkFamily = &.{},
    /// The last command's outcome line, and whether it is why a kit's own directory was not taken.
    message: std.ArrayList(u8) = .empty,
    of_local: bool = false,
    /// The `<family> <directory>` being tried: kept in the tools file once it is installed.
    adding: []u8 = &.{},
    /// What the last `pdk.prune` listing showed, for its confirm (`plan_rows`' texts).
    plan: []const pdk.Fv = &.{},
    plan_rows: std.heap.ArenaAllocator,

    /// Tabs with nothing read yet.
    pub fn init(gpa: Allocator) Tabs {
        return .{
            .gpa = gpa,
            .pdk_rows = .init(gpa),
            .sim_rows = .init(gpa),
            .known = .init(gpa),
            .plan_rows = .init(gpa),
            .said = .init(gpa),
        };
    }

    /// Waits for a running command and frees every row.
    pub fn deinit(t: *Tabs) void {
        if (t.job) |j| j.destroy();
        if (t.probe) |j| j.destroy();
        if (t.check) |c| c.destroy();
        t.said.deinit();
        t.pdk_rows.deinit();
        t.sim_rows.deinit();
        t.known.deinit();
        t.plan_rows.deinit();
        t.message.deinit(t.gpa);
        t.gpa.free(t.adding);
    }

    /// Whether a command runs (the window should wake).
    pub fn busy(t: *const Tabs) bool {
        return t.job != null or t.probe != null or t.check != null;
    }

    /// Takes the tab requests among the editor's, then reads rows a tab needs and polls the
    /// command in flight.
    pub fn frame(t: *Tabs, e: *Editor, in: In) Allocator.Error!void {
        assert(e.store.reqs.items.len < 1 << 10);
        for (e.store.take()) |r| switch (r) {
            .pdk => |x| if (std.mem.eql(u8, x.name, "pdk.local.add"))
                try t.localAdd(e, in, x.args)
            else
                try t.start(e, in, x.name, x.args),
            .sim_save => |x| try t.simSave(e, in, x),
            .sim_forget => |x| try t.simForget(e, in, x.kind, x.host),
            .sim_probe => |x| try t.simProbe(e, in, x),
            else => {},
        };
        if (e.dialogs.open != .store) {
            e.store.pdks.loaded = false;
            e.store.sims.loaded = false;
        } else switch (e.store.view.tab) {
            .pdk => if (!e.store.pdks.loaded and t.job == null) try t.start(e, in, "", ""),
            .sim => if (!e.store.sims.loaded) try t.listSims(e, in),
            else => if (e.store.packTab() != null and !e.store.sims.loaded) try t.listSims(e, in),
        }
        try t.poll(e, in);
        try t.pollProbe(e);
    }

    /// Starts PDK command `name` (empty: only read the installs), refusing a second one.
    fn start(t: *Tabs, e: *Editor, in: In, name: []const u8, args: []const u8) !void {
        if (t.job != null) return e.say(BUSY);
        var tmp: std.heap.ArenaAllocator = .init(t.gpa);
        defer tmp.deinit();
        const roots = if (in.table) |x| x.pdk_roots.items else &.{};
        const env = try pdk.rootEnv(tmp.allocator(), roots);
        const state: ?[]const u8 = if (in.state.len > 0) in.state else null;
        const j = try pdk.job.create(t.gpa, .{
            .pctx = in.ctx,
            .root = in.project,
            .state = state,
            .env = env,
            .jobs = in.jobs,
            .name = name,
            .args = args,
        });
        j.plan = t.plan;
        j.task = in.ctx.io.concurrent(pdk.job.run, .{j}) catch blk: {
            pdk.job.run(j);
            break :blk null;
        };
        t.job = j;
        e.store.pdks.loaded = true;
        if (name.len > 0) try e.sayf("{s} {s}...", .{ name, args });
        assert(t.job != null);
    }

    fn poll(t: *Tabs, e: *Editor, in: In) Allocator.Error!void {
        const j = t.job orelse return;
        if (!j.done.load(.acquire)) {
            var buf: [pdk.job.STEP_MAX]u8 = undefined;
            const step = j.step(&buf);
            if (!std.mem.eql(u8, step, e.store.pdks.progress)) {
                e.store.pdks.progress = try t.pdk_rows.allocator().dupe(u8, step);
                e.flags.ui_stale = true;
            }
            return;
        }
        t.job = null;
        defer j.destroy();
        const o = &j.out;
        if (o.family.len > 0) try t.learn(o.family, o.versions);
        if (o.message.len > 0) {
            t.message.clearRetainingCapacity();
            try t.message.appendSlice(t.gpa, o.message);
            t.of_local = t.adding.len > 0 and o.failed;
            try e.say(o.message);
            // `pdk.use` wrote `schemify.project`: the app reads it again this frame. Not
            // through the command queue: the open store dialog gates every other command.
            if (o.reload) _ = try editor.opening.projectReload(e);
        }
        if (t.adding.len > 0) {
            if (!o.failed) try t.keepLocal(e, in);
            t.gpa.free(t.adding);
            t.adding = &.{};
        }
        if (std.mem.startsWith(u8, j.name, "pdk.prune")) try t.keepPlan(o.prune);
        _ = t.pdk_rows.reset(.retain_capacity);
        const a = t.pdk_rows.allocator();
        const installs = try a.alloc(view.PdkInstall, o.installs.len);
        for (installs, o.installs) |*r, x| {
            r.* = x;
            r.family = try a.dupe(u8, x.family);
            r.version = try a.dupe(u8, x.version);
        }
        const far = try a.alloc(view.PdkRemote, o.remotes.len);
        for (far, o.remotes) |*r, x| r.* = .{
            .family = try a.dupe(u8, x.family),
            .dest = try a.dupe(u8, x.dest),
            .models = try a.dupe(u8, x.models),
            .dialect = try a.dupe(u8, x.dialect),
            .trusted = x.trusted,
            .active = x.active,
        };
        e.store.pdks = .{
            .families = try pdk.job.families(a, t.known_rows),
            .installs = installs,
            .remotes = far,
            .unused = if (std.mem.startsWith(u8, j.name, "pdk.prune")) o.prune.len else 0,
            .message = if (t.of_local) "" else t.message.items,
            .local_why = if (t.of_local) t.message.items else "",
            .loaded = true,
        };
        e.flags.ui_stale = true;
        assert(e.store.pdks.families.len == pdk.recipe.RECIPES.len);
    }

    /// Keeps `plan` (a prune listing's installs) for the confirm.
    fn keepPlan(t: *Tabs, plan: []const pdk.Fv) Allocator.Error!void {
        _ = t.plan_rows.reset(.retain_capacity);
        const a = t.plan_rows.allocator();
        const own = try a.alloc(pdk.Fv, plan.len);
        for (own, plan) |*o, fv| {
            o.* = .{ .family = try a.dupe(u8, fv.family), .version = try a.dupe(u8, fv.version) };
        }
        t.plan = own;
    }

    /// Keeps `list` as family `family`'s versions.
    fn learn(t: *Tabs, family: []const u8, list: []const []const u8) Allocator.Error!void {
        const a = t.known.allocator();
        const own = try a.alloc([]const u8, list.len);
        for (own, list) |*o, v| o.* = try a.dupe(u8, v);
        var next: std.ArrayList(view.PdkFamily) = .empty;
        for (t.known_rows) |k| if (!std.mem.eql(u8, k.family, family)) try next.append(a, k);
        try next.append(a, .{ .family = try a.dupe(u8, family), .source = "", .versions = own });
        t.known_rows = next.items;
    }

    // ---- simulators ----

    fn listSims(t: *Tabs, e: *Editor, in: In) Allocator.Error!void {
        assert(e.dialogs.open == .store);
        _ = t.sim_rows.reset(.retain_capacity);
        const a = t.sim_rows.allocator();
        var found: run.wrappers.Found = .{ .descs = &.{}, .python_path = &.{}, .refused = &.{} };
        if (in.paths) |p| {
            const specs = try std.mem.concat(a, config.table.PackSpec, &.{ in.hand, in.file });
            const w = try packages.wrappers(in.ctx, a, specs, p, null, .simulator);
            const inst = try a.alloc(run.wrappers.Installed, w.installed.len);
            for (inst, w.installed) |*i, x| i.* = .{ .name = x.name, .dir = x.dir };
            found = try run.wrappers.discover(in.ctx.io, a, inst, w.consented);
        }
        const saved: config.tools.Tools = if (in.user_root.len > 0)
            try sims.read(in.ctx, a, in.user_root)
        else
            .{};
        e.store.sims = .{
            .rows = try sims.rows(in.ctx, a, &saved, in.table, found),
            .refused = found.refused,
            .loaded = true,
        };
        e.flags.ui_stale = true;
    }

    /// `pdk.local.add <family> <directory>`: installs the kit in that directory (a leading `~/`
    /// made absolute, one in the project as the project sees it) as the `local` kit
    /// (`pdk.install <family> local <directory>`), then keeps it (`keepLocal`).
    fn localAdd(t: *Tabs, e: *Editor, in: In, args: []const u8) Allocator.Error!void {
        assert(args.len < 1 << 16);
        if (in.user_root.len == 0) return e.say(NO_ROOT);
        if (t.job != null) return e.say(BUSY);
        const at = std.mem.indexOfScalar(u8, args, ' ') orelse
            return e.say("pdk.local.add: no directory");
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const home: config.tools.Home = .{
            .home = in.ctx.environ.get("HOME"),
            .userprofile = in.ctx.environ.get("USERPROFILE"),
        };
        const family = args[0..at];
        const whole = try config.tools.expandHome(a, args[at + 1 ..], home);
        const inside = if (std.mem.cutPrefix(u8, whole, in.project)) |x|
            x.len > 1 and x[0] == '/'
        else
            false;
        const path = if (inside) whole[in.project.len + 1 ..] else whole;
        const dir = try std.fs.path.resolve(a, &.{ in.project, path });
        if (!platform.fs.isDir(in.ctx.io, dir)) {
            return t.notLocal(e, try std.fmt.allocPrint(a, "There is no directory {s}", .{path}));
        }
        if (pdk.recipe.recipe(family)) |r| if (pdk.recipe.localRefusal(r, path)) |why| {
            return t.notLocal(e, try std.fmt.allocPrint(a, "{s}: {s}", .{ r.title, why }));
        };
        var line: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ family, "local", path }, 0..) |w, i| {
            if (i > 0) try line.append(a, ' ');
            try quote(a, &line, w);
        }
        try t.start(e, in, "pdk.install", line.items);
        t.adding = try std.fmt.allocPrint(t.gpa, "{s} {s}", .{ family, path });
    }

    /// Says why the kit's directory was not taken, under its field: nothing was kept.
    fn notLocal(t: *Tabs, e: *Editor, why: []const u8) Allocator.Error!void {
        assert(t.adding.len == 0);
        t.message.clearRetainingCapacity();
        try t.message.appendSlice(t.gpa, why);
        t.of_local = true;
        e.store.pdks.message = "";
        e.store.pdks.local_why = t.message.items;
        e.flags.ui_stale = true;
        try e.say(why);
    }

    /// Keeps the kit's directory that was installed as the family's `schemify.pdk_root` row.
    fn keepLocal(t: *Tabs, e: *Editor, in: In) Allocator.Error!void {
        const at = std.mem.indexOfScalar(u8, t.adding, ' ').?;
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        const row: config.tools.Row = .{ .pdk_root = .{
            .family = t.adding[0..at],
            .path = t.adding[at + 1 ..],
        } };
        const a = arena.allocator();
        const why = try sims.save(in.ctx, a, in.user_root, e.cfg, row) orelse return;
        try e.sayf("{s}: {s}", .{ t.adding[0..at], why });
    }

    /// Appends `w` as one line-record value: bare when it can be, else quoted.
    fn quote(a: Allocator, out: *std.ArrayList(u8), w: []const u8) Allocator.Error!void {
        if (w.len > 0 and std.mem.indexOfAny(u8, w, " \t\"\\#|") == null) {
            return out.appendSlice(a, w);
        }
        try out.append(a, '"');
        for (w) |c| {
            if (c == '"' or c == '\\') try out.append(a, '\\');
            try out.append(a, c);
        }
        try out.append(a, '"');
    }

    fn simSave(t: *Tabs, e: *Editor, in: In, req: view.SimSave) Allocator.Error!void {
        if (in.user_root.len == 0) return e.say(NO_ROOT);
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var row = try sims.rowOfSave(in.ctx.io, a, req);
        if (row == .ok and row.ok == .named) {
            if (try config.tools.namedRefusal(a, &row.ok.named)) |why| row = .{ .err = why };
        }
        const here = req.host.len == 0 and req.path.len > 0;
        if (row == .ok and here and !sims.present(in.ctx, req.path)) {
            _ = t.said.reset(.retain_capacity);
            const s = t.said.allocator();
            e.store.checked = .{ .name = try s.dupe(u8, req.kind) };
            const no = "Not saved: there is no program {s} on this computer";
            try t.checked(e, false, try std.fmt.allocPrint(a, no, .{req.path}));
            e.store.checked.result = .missing;
            return;
        }
        const why = switch (row) {
            .err => |m| m,
            .ok => |x| try sims.save(in.ctx, a, in.user_root, e.cfg, x),
        };
        if (why == null) {
            if (e.store.form_for == .new) e.store.form_for = .own;
            if (e.store.form_for == .tool_new) e.store.form_for = .tool;
            if (std.mem.eql(u8, req.kind, "openvaf")) e.sim.rig.openvaf =
                if (e.sim.rig.table) |x| editor.sim_pick.rigOf(x).openvaf else "openvaf";
            try readable(e, in, a, req.grammar);
            const own = for (req.checks) |c| {
                if (c.len > 0) break true;
            } else false;
            if (own and req.host.len == 0) if (in.host) |host| {
                var notes: std.ArrayList([]const u8) = .empty;
                const dir = std.fs.path.dirname(req.path) orelse req.path;
                try host.alsoRead(a, "layout.check", dir, &notes); // its file, for the next check
                for (notes.items) |n| try e.say(n);
            };
        }
        const sim = run.tools.builtin(req.kind) != null or req.grammar.len > 0;
        if (!sim) return done(e, SAVED, req.kind, why);
        const runs = std.mem.eql(u8, e.store.chosen.runs, req.kind);
        if (runs) return done(e, SAVED_RUNS, req.kind, why);
        try done(e, SAVED_OTHER, req.kind, why);
    }

    /// Has the child that writes netlists read grammar file `path` (a word is none).
    fn readable(e: *Editor, in: In, a: Allocator, path: []const u8) Allocator.Error!void {
        if (path.len == 0 or run.tools.builtin(path) != null) return;
        const host = in.host orelse return;
        var notes: std.ArrayList([]const u8) = .empty;
        try host.alsoRead(a, run.deck.CAPABILITY, path, &notes);
        for (notes.items) |n| try e.say(n);
    }

    /// Check: a simulator runs a small circuit as Simulate would; any other program starts once
    /// with the version flag of its row.
    fn simProbe(t: *Tabs, e: *Editor, in: In, req: view.SimSave) Allocator.Error!void {
        if (t.probe != null or t.check != null) return e.say("a check is running; wait for it");
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        var kept = false;
        defer if (!kept) arena.deinit();
        const a = arena.allocator();
        _ = t.said.reset(.retain_capacity);
        const s = t.said.allocator();
        e.store.checked = .{ .name = try s.dupe(u8, req.kind), .host = try s.dupe(u8, req.host) };
        const sim = switch (try simOf(a, e, in, req)) {
            .ok => |d| d,
            .err => |why| return t.checked(e, false, why),
        };
        if (sim) |d| {
            try readable(e, in, a, d.grammar);
            const command: run.tools.Command = .{
                .path = if (req.path.len > 0) try a.dupe(u8, req.path) else null,
                .args = if (req.args.len > 0) try dupeAll(a, req.args) else null,
                .env = try dupePairs(a, req.env),
            };
            const got: sim_check.In = .{
                .sim = d,
                .command = command,
                .host = try a.dupe(u8, req.host),
                .root = try a.dupe(u8, in.project),
                .deck = e.sim.rig.deck,
                .python_path = e.sim.rig.sprack,
                .ssh = e.sim.rig.ssh,
            };
            kept = true; // the check frees it
            t.check = sim_check.Check.create(t.gpa, in.ctx, arena, got) catch |x| switch (x) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return t.checked(e, false, @errorName(x)),
            };
            return e.sayf("Checking {s}...", .{req.kind});
        }
        const kind = config.table.SimKind.parse(req.kind) orelse
            return e.sayf("sim.probe: `{s}` is not a program", .{req.kind});
        const row = config.programs.program(kind);
        const j = try sim_probe.create(t.gpa, in.ctx, .{
            .name = req.kind,
            .program = if (req.path.len > 0) req.path else row.binary,
            .flag = row.version_flag orelse "",
            .host = req.host,
        });
        j.task = in.ctx.io.concurrent(sim_probe.work, .{j}) catch blk: {
            sim_probe.work(j);
            break :blk null;
        };
        t.probe = j;
        try e.sayf("Checking {s}...", .{req.kind});
    }

    /// The run description of the form's simulator (in `a`); null: it is no simulator.
    fn simOf(
        a: Allocator,
        e: *Editor,
        in: In,
        req: view.SimSave,
    ) Allocator.Error!platform.Res(?*const run.SimDesc) {
        assert(req.kind.len > 0);
        if (req.grammar.len == 0) {
            const cat = try editor.sim_pick.catalogue(a, &e.sim.rig);
            const entry = run.catalogue.find(cat, req.kind) orelse return .{ .ok = null };
            const d = try a.create(run.SimDesc);
            d.* = entry.desc.*;
            return .{ .ok = d };
        }
        const row = switch (try sims.rowOfSave(in.ctx.io, a, req)) {
            .ok => |x| x.named,
            .err => |why| return .{ .err = why },
        };
        if (try config.tools.namedRefusal(a, &row)) |why| return .{ .err = why };
        const list = try run.catalogue.definedOf(a, &[_]config.table.NamedSim{row});
        const d = try a.create(run.SimDesc);
        d.* = run.catalogue.descOf(list[0]) catch |x| return .{ .err = @errorName(x) };
        d.name = try a.dupe(u8, d.name);
        d.grammar = try a.dupe(u8, d.grammar);
        d.program = try a.dupe(u8, d.program);
        d.args = try dupeAll(a, d.args);
        d.raw = try dupeAll(a, d.raw);
        return .{ .ok = d };
    }

    fn pollProbe(t: *Tabs, e: *Editor) Allocator.Error!void {
        if (t.check) |c| {
            const got = try c.poll() orelse return;
            t.check = null;
            defer c.destroy();
            return t.checked(e, got.works, got.text);
        }
        const j = t.probe orelse return;
        if (!j.done.load(.acquire)) return;
        t.probe = null;
        defer j.destroy();
        return t.checked(e, !j.failed, j.answer);
    }

    /// Says what a check found, in the form and the status line.
    fn checked(t: *Tabs, e: *Editor, works: bool, text: []const u8) Allocator.Error!void {
        assert(text.len > 0);
        const c = &e.store.checked;
        // Another field was typed while it ran: the answer is not about the form any more.
        if (c.name.len > 0) {
            c.text = try t.said.allocator().dupe(u8, text);
            c.result = if (works) .works else .fails;
        }
        try e.say(text);
        e.flags.ui_stale = true;
    }

    fn simForget(t: *Tabs, e: *Editor, in: In, kind: []const u8, host: []const u8) !void {
        if (in.user_root.len == 0) return e.say(NO_ROOT);
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        const why = try sims.forget(in.ctx, arena.allocator(), in.user_root, e.cfg, kind, host);
        if (why == null) try editor.pdk_cmd.closeForm(e);
        try done(e, FORGOT, kind, why);
    }
};

fn dupeAll(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*o, x| o.* = try a.dupe(u8, x);
    return out;
}

fn dupePairs(a: Allocator, list: []const [2][]const u8) Allocator.Error![]const [2][]const u8 {
    const out = try a.alloc([2][]const u8, list.len);
    for (out, list) |*o, x| o.* = .{ try a.dupe(u8, x[0]), try a.dupe(u8, x[1]) };
    return out;
}

fn done(
    e: *Editor,
    comptime ok: []const u8,
    kind: []const u8,
    why: ?[]const u8,
) Allocator.Error!void {
    var buf: [320]u8 = undefined;
    const text = if (why) |w|
        std.fmt.bufPrint(&buf, "{s}: {s}", .{ kind, w }) catch kind
    else
        std.fmt.bufPrint(&buf, ok, .{kind}) catch kind;
    try e.say(text);
    e.store.sims.loaded = false; // the tab reads the file again
    e.store.tools_epoch +%= 1; // and so do the offered programs' rows
}
