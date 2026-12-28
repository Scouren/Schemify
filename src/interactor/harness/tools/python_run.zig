//! The `runs python` executor and its job: `python.run`, the agent's own script, and a package tool
//! declared `runs python <script>`. Both start the one runner: `python3 -I` of a script in an
//! operation directory under the project's `.schemify` (`python_op.zig`), an empty environment
//! (plus the active kit's `PDK_ROOT`, readable only), limits and the OS sandbox where it exists
//! (`platform/sandbox.zig`). The run is a job: `{task, state: running}` at once, one `step` a
//! frame, settled by `task.status`. The `out/` files a `python.run` call lists in `stage` are
//! staged into the project at the same path when it ends (`Harness.stageFile`), written on the
//! person's Accept.
//!
//! Who may run what. `python.run` needs option `agent_python`: `off` refuses (before any
//! ask), `ask` needs the OS sandbox, `ask-unsandboxed` runs with the person's own rights.
//! The gate asks on every call (effect `exec`; Ask mode refuses). A package's script is
//! contained the same way and runs only where the sandbox exists, or where the person chose
//! `ask-unsandboxed`: an untrusted package is never run bare.
//!
//! ponytail: the package's grants are not read here; its effect floor already makes the
//! gate ask, and the sandbox gives every script the same view. Per-grant views (a project
//! write grant mapping to `out/` staging) come with the grants store's lookup.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const platform = @import("../../platform/platform.zig");
const sandbox = platform.sandbox;
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const jobs = @import("jobs.zig");
const op_mod = @import("python_op.zig");
const fixed = @import("python_fixed.zig");
const reads = @import("reads.zig");
const design = @import("design.zig");
const edit = @import("edit.zig");
const layout = @import("../../layout/layout.zig");
const json = @import("../../../entity/json/json.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;

/// A call's timeout when it names none, and the most it may name (seconds).
const TIMEOUT_DEFAULT = 120;
const TIMEOUT_MAX = 1800;

/// What option `agent_python` allows.
pub const Mode = enum { off, ask, ask_unsandboxed };

/// The answer of a call refused because the option is `off`.
pub const OFF_WHY = "off: python.run is off; the person turns on agent Python in " ++
    "Settings → Agent (option agent_python)";

/// A run in flight: its child, its directory and the `out/` files to stage when it ends.
pub const Wait = struct {
    child: platform.child.Child,
    op: op_mod.Op,
    stage: []const op_mod.Staged = &.{},
};

/// Option `agent_python` as the person set it; `off` with no config.
pub fn mode(h: *const Harness) Mode {
    const c = h.ports.config orelse return .off;
    const m: Mode = switch (c.table.opts.agent_python) {
        1 => .ask,
        2 => .ask_unsandboxed,
        else => .off,
    };
    assert(m == .off or h.ports.config != null);
    return m;
}

/// Runs row `t` (the gate allowed it): `python.run`, or a package's script.
pub fn run(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(t.runs == .python);
    if (std.mem.eql(u8, t.name, "python.run")) return agent(h, a, t, args);
    if (t.source == .package) return package(h, a, t, args);
    if (try fixed.start(h, a, t, args)) |r| return r; // netlist.translate, netlist.to_script
    if (std.mem.eql(u8, t.name, "netlist.draw")) return @import("draw_preview.zig").run(h, a, args);
    return reply.notYet(a, t.name);
}

/// What the ask shows for `python.run`: the script itself, the inputs, and what it runs with.
pub fn card(h: *const Harness, a: Allocator, args: Args) Allocator.Error![]const u8 {
    const script = args.str("script");
    const shown = script[0..@min(script.len, 8192)];
    const cut = if (shown.len < script.len) "\n… (the rest is not shown)" else "";
    const with = if (sandbox.available() and mode(h) == .ask)
        "It runs in a sandbox: its own folder only, no network."
    else
        "There is no sandbox: it runs with your own rights and can read your files.";
    return std.fmt.allocPrint(a, "run this Python script? {s} Inputs copied in: {d}. Files " ++
        "it may stage for you to accept: {d}.\n\n{s}{s}", .{
        with, args.list("inputs").len, args.list("stage").len, shown, cut,
    });
}

fn agent(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    const m = mode(h);
    if (m == .off) return .{ .err = OFF_WHY };
    if (m == .ask and !sandbox.available()) return .{ .err = "python.run: option agent_python " ++
        "is `ask`, which needs the OS sandbox, and this machine has none; the person sets " ++
        "`ask-unsandboxed` to run scripts with their own rights" };
    const script = args.str("script");
    if (script.len == 0 or script.len > op_mod.SCRIPT_MAX) {
        return .{ .err = "python.run: the script is empty or over 1 MiB" };
    }
    const items = args.list("inputs");
    const inputs = try a.alloc([]const u8, items.len);
    for (items, inputs) |n, *s| s.* = args.tree.asStr(n).?;
    const secs = std.math.clamp(args.int("timeout_s", TIMEOUT_DEFAULT), 1, TIMEOUT_MAX);
    const stage = switch (try stageList(h, a, args)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    return start(h, a, t, .{
        .script = script,
        .inputs = inputs,
        .timeout_s = @intCast(secs),
        .require_sandbox = m == .ask,
        .python_path = try pythonPath(h, a),
        .pdk_root = try pdkRoot(h, a),
        .stage = stage,
    });
}

/// `python.run`'s `stage`: each a path under `out/` and the project file it is staged as,
/// refused before anything runs when it climbs out, names Schemify's or the person's own
/// file, or a design document. One place under Schemify's state is allowed: a block's GDS at
/// `.schemify/tools/layout/<block>/<cell>.gds`, where the layout checks read it.
fn stageList(
    h: *Harness,
    a: Allocator,
    args: Args,
) Allocator.Error!platform.Res([]const op_mod.Staged) {
    const items = args.list("stage");
    if (items.len > call_mod.FILES_MAX) return .{ .err = try std.fmt.allocPrint(
        a,
        "python.run: at most {d} files to stage",
        .{call_mod.FILES_MAX},
    ) };
    const out = try a.alloc(op_mod.Staged, items.len);
    for (items, out) |n, *o| {
        const rel = args.tree.asStr(n).?;
        if (!safeRel(rel)) return .{ .err = try std.fmt.allocPrint(a, "python.run: stage " ++
            "{s}: a path under out/, project-relative, with no ..", .{rel}) };
        if (!isBlockGds(rel)) if (edit.notStageable(rel)) |why| return .{
            .err = try std.fmt.allocPrint(a, "python.run: stage {s}: {s}", .{ rel, why }),
        };
        o.* = .{ .rel = rel, .abs = switch (try reads.resolve(h, a, rel)) {
            .ok => |p| p,
            .err => |e| return .{ .err = e },
        } };
    }
    return .{ .ok = out };
}

/// Whether `rel` is a block's GDS where the layout checks read it (`layout.runs.gdsRel`).
fn isBlockGds(rel: []const u8) bool {
    const dir = ".schemify/tools/layout/";
    if (!std.mem.startsWith(u8, rel, dir) or !std.mem.endsWith(u8, rel, ".gds")) return false;
    return std.mem.count(u8, rel[dir.len..], "/") == 1;
}

/// The active kit's `PDK_ROOT`, absolute: the directory holding the project's kit (`kitOf`),
/// else the environment's; "" when the project uses none. The script may read it, so it
/// becomes a kit root of the session and its models and decks are fingerprinted
/// (`Kits.learnKit`): what the script prints of them is scrubbed from what the agent reads.
pub fn pdkRoot(h: *Harness, a: Allocator) Allocator.Error![]const u8 {
    const ctx = h.ports.ctx orelse return "";
    const kit = try kitOf(h, a);
    const env_root = ctx.environ.get("PDK_ROOT") orelse "";
    const given = if (kit) |x| std.fs.path.dirname(x.dir) orelse "" else env_root;
    if (given.len == 0) return "";
    const root = std.Io.Dir.cwd().realPathFileAlloc(ctx.io, given, a) catch return "";
    try h.ensureKits();
    const k = if (h.kits) |*kits| kits else return root;
    try k.addRoot(ctx.io, root);
    if (kit) |x| {
        try k.learnKit(ctx.io, a, x.dir);
        return root;
    }
    var names: std.ArrayList([]const u8) = .empty;
    var d = std.Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true }) catch return root;
    defer d.close(ctx.io);
    var it = d.iterate();
    // Bounded by the root's entries: one kit directory each.
    for (0..1 << 10) |_| {
        const e = (it.next(ctx.io) catch break) orelse break;
        if (e.kind == .directory) try names.append(a, try std.fs.path.join(a, &.{ root, e.name }));
    }
    for (names.items) |n| try k.learnKit(ctx.io, a, n);
    return root;
}

/// The project's kit: the manifest's `PDK` and `PDK_ROOT` (`${NAME}` from the environment),
/// else the environment's; null when the project uses none or does not load.
pub fn kitOf(h: *Harness, a: Allocator) Allocator.Error!?layout.setup.Kit {
    const ctx = h.ports.ctx orelse return null;
    const Var = struct { name: []const u8, value: []const u8 };
    var env: std.ArrayList(Var) = .empty;
    var it = ctx.environ.iterator();
    while (it.next()) |e| try env.append(a, .{ .name = e.key_ptr.*, .value = e.value_ptr.* });
    var l = switch (try design.loadProject(h, a, "python.run")) {
        .ok => |l| l,
        .err => return null,
    };
    defer design.dropProject(h, &l);
    return switch (try layout.setup.kit(a, h.ports.root, l.project.manifest.sets, env.items)) {
        // The name is the manifest's text, freed with the project: kept in `a`.
        .ok => |k| .{ .dir = try a.dupe(u8, k.dir), .name = try a.dupe(u8, k.name) },
        .err => null,
    };
}

/// A package tool: its `runs python <script>` file is read from the package's directory,
/// the call's arguments go in as `in/args.json`, and a declared `inputs` list is copied in.
fn package(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    const m = mode(h);
    if (!sandbox.available() and m != .ask_unsandboxed) return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: a package's Python runs only where the OS sandbox exists, or when the person " ++
            "sets agent_python to `ask-unsandboxed`",
        .{t.name},
    ) };
    const door = h.ports.package_dir orelse return reply.notYet(a, t.name);
    const dir = door.dir(door.ctx, t.source.package) orelse {
        const why = "{s}: the package has no directory";
        return .{ .err = try std.fmt.allocPrint(a, why, .{t.name}) };
    };
    if (!safeRel(t.script)) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: bad script path", .{t.name}) };
    }
    const path = try std.fs.path.join(a, &.{ dir, t.script });
    const io = h.ports.ctx.?.io;
    const limit: std.Io.Limit = .limited(op_mod.SCRIPT_MAX);
    const script = std.Io.Dir.cwd().readFileAlloc(io, path, a, limit) catch |e| {
        return .{ .err = try platform.fail(a, t.script, e) };
    };
    var text: std.ArrayList(u8) = .empty;
    try @import("../../../entity/json/json.zig").write(args.tree, args.node, a, &text);
    var inputs: []const []const u8 = &.{};
    for (t.fields) |f| if (std.mem.eql(u8, f.name, "inputs") and f.ty == .str_list) {
        const items = args.list("inputs");
        const list = try a.alloc([]const u8, items.len);
        for (items, list) |n, *s| s.* = args.tree.asStr(n).?;
        inputs = list;
    };
    return start(h, a, t, .{
        .script = script,
        .inputs = inputs,
        .args = text.items,
        .timeout_s = TIMEOUT_DEFAULT,
        .require_sandbox = m != .ask_unsandboxed,
        .python_path = try pythonPath(h, a),
    });
}

/// A script path inside its package: relative, no `..`.
fn safeRel(p: []const u8) bool {
    if (p.len == 0 or p[0] == '/') return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

/// The directories holding the app's Python modules (SPRack and the wrappers): the run's
/// own, set where `sim_rig.zig` resolved them, else `SCHEMIFY_SPRACK`.
pub fn pythonPath(h: *const Harness, a: Allocator) Allocator.Error![]const []const u8 {
    if (h.ports.sim) |s| if (s.python_path.len > 0) return s.python_path;
    if (h.ports.python_path.len > 0) return h.ports.python_path;
    const ctx = h.ports.ctx orelse return &.{};
    const bundle = ctx.environ.get("SCHEMIFY_SPRACK") orelse return &.{};
    return a.dupe([]const u8, &.{bundle});
}

/// Starts the job of `req`.
pub fn start(
    h: *Harness,
    a: Allocator,
    t: *const Tool,
    req: op_mod.Req,
) Allocator.Error!Reply {
    const ctx = h.ports.ctx orelse {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: needs a project", .{t.name}) };
    };
    const job = switch (try jobs.open(h, a, t.name, .python, h.tasks.next, 0)) {
        .job => |j| j,
        .refused => |r| return r,
    };
    const ja = job.arena.allocator();
    const stamp = platform.env.unixMs(ctx.io);
    const id = try std.fmt.allocPrint(ja, "p{x}-{d}", .{ stamp, h.tasks.next });
    const op = switch (try op_mod.prepare(h, ja, req, id)) {
        .ok => |o| o,
        .err => |e| return jobs.abandon(h, job, a, "{s}: {s}", .{ t.name, e }),
    };
    const child = op_mod.spawn(h, ja, op, req) catch |e|
        return jobs.abandon(h, job, a, "{s}: python3: {t}", .{ t.name, e });
    const stage = try ja.alloc(op_mod.Staged, req.stage.len);
    for (stage, req.stage) |*o, x| {
        o.* = .{ .rel = try ja.dupe(u8, x.rel), .abs = try ja.dupe(u8, x.abs) };
    }
    job.work = .{ .python = .{ .child = child, .op = op, .stage = stage } };
    const key_text = try std.fmt.allocPrint(a, "{{\"dir\":\"{s}\"}}", .{op.rel});
    return jobs.begin(h, job, a, t.name, key_text);
}

/// One frame of a run; true once its row is settled.
pub fn step(h: *Harness, job: *jobs.Job) Allocator.Error!bool {
    assert(job.work == .python);
    assert(job.task != 0);
    const w = &job.work.python;
    if (h.tasks.cancelRequested(job.task)) {
        w.child.kill();
        try h.tasks.finish(h.gpa, job.task, .cancelled, "cancelled: the script was killed");
        return true;
    }
    const outcome = w.child.poll(h.ports.ctx.?.io) orelse return false;
    const a = job.arena.allocator();
    const headline = switch (outcome) {
        .timed_out => |ms| try std.fmt.allocPrint(a, "timed out after {d} s: the script was " ++
            "killed", .{ms / 1000}),
        .wait_failed => |e| try std.fmt.allocPrint(a, "waiting for the script failed: {t}", .{e}),
        .status => |s| switch (s) {
            .exited => |c| if (c == 0) "" else try std.fmt.allocPrint(a, "exit status: {d}", .{c}),
            .signal => |g| try std.fmt.allocPrint(a, "killed by signal {d}", .{g}),
        },
    };
    const l = try op_mod.left(h, a, w.op);
    if (headline.len == 0 and l.returned) {
        const out = try op_mod.resultJson(h, a, w.op, l, try stageOuts(h, a, w));
        try h.tasks.finish(h.gpa, job.task, .done, out);
        return true;
    }
    const why = if (headline.len > 0) headline else "the script ended the interpreter without " ++
        "returning (os._exit?)";
    const files = try op_mod.artifacts(h, a, w.op);
    const text = try std.fmt.allocPrint(a, "{s}\nartifacts: {s}\nstderr: {s}\nstdout: {s}", .{
        why, files, try op_mod.text(a, l.stderr), try op_mod.text(a, l.stdout),
    });
    try h.tasks.finish(h.gpa, job.task, .failed, text);
    return true;
}

/// Stages each of `w.stage` from `out/` for the person's Accept: `,"staged":[...]`, each
/// `{path, bytes}` or `{path, not_staged}`; "" when the call listed none.
fn stageOuts(h: *Harness, a: Allocator, w: *const Wait) Allocator.Error![]const u8 {
    if (w.stage.len == 0) return "";
    const io = h.ports.ctx.?.io;
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, ",\"staged\":[");
    for (w.stage, 0..) |s, i| {
        if (i > 0) try o.append(a, ',');
        try o.appendSlice(a, "{\"path\":");
        try json.writeStr(s.rel, a, &o);
        const src = try std.fs.path.join(a, &.{ "out", s.rel });
        const got = try platform.fs.readOwn(io, a, w.op.dir, src, op_mod.OUTPUT_BYTES);
        const bytes = switch (got) {
            .ok => |b| b,
            .err => |e| {
                try o.appendSlice(a, ",\"not_staged\":");
                const why = "not a file the script wrote under out/ (at most 8 MiB): {s}";
                try json.writeStr(try std.fmt.allocPrint(a, why, .{e}), a, &o);
                try o.append(a, '}');
                continue;
            },
        };
        if (try edit.fileLoses(h, a, s.abs, bytes)) |why| {
            try o.appendSlice(a, ",\"not_staged\":");
            try json.writeStr(why, a, &o);
            try o.append(a, '}');
            continue;
        }
        if (try h.stageFile(s.rel, s.abs, bytes, "python.run output (agent)") == null) {
            const busy = "the person has files to accept or reject first";
            try o.appendSlice(a, ",\"not_staged\":\"" ++ busy ++ "\"}");
            continue;
        }
        try o.print(a, ",\"bytes\":{d}}}", .{bytes.len});
    }
    try o.appendSlice(a, "],\"note\":\"staged files are written when the person accepts\"");
    return o.items;
}
