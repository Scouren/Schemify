//! The script commands of the `net` family (SPRack scripts in the window):
//! `script.edit [<path>]` opens a project `.py` in the edit-file text area, whose OK writes
//! the file through the pump (`saves.plain`); `script.run [<path>]` runs one through
//! the netlist engine and shows its `<stem>.log` in a text tab. It runs in a keeper of its own
//! (`run/kept_script.zig`), as long as it takes, whether the window stays or not: the Results pane
//! lists it, with Stop, and the next window shows its end. Without `Rig.keeper` it is the window's
//! own: capability `script.run`, a `door_job` polled each frame. A testbench names no simulator: it
//! reads `SCHEMIFY_SIMULATOR`, the one picked when it runs.
//!
//! `<path>` is a project path (relative to the root, or absolute inside it) ending in `.py`;
//! bare, it is the shown `.py` text tab's file (the Explorer opens one), else the script the
//! edit dialog has open. Scripts live in `sim/scripts/` by convention, not by rule.
//! Allocation failure is the only error; everything else is a status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const door_job = @import("door_job.zig");
const sim_pick = @import("sim_pick.zig");
const text_tab = @import("text_tab.zig");
const run_mod = @import("../run/run.zig");
const setup = @import("../layout/layout.zig").setup;
const project_file = @import("../spines/spines.zig").project_file;
const sim_keep = @import("sim_keep.zig");
const rs = @import("results_state.zig");
const kept_script = run_mod.kept_script;
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// The capability `script.run` asks.
pub const CAPABILITY = "script.run";
/// Seconds a script of the window's own may run before the engine stops it.
const TIMEOUT_S = 600;

/// Runs `script.edit` or `script.run` on `arg` (see the file doc).
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!void {
    assert(cmd == .script_edit or cmd == .script_run);
    const a = e.frame.allocator();
    const path = (try target(e, a, cmd.name(), std.mem.trim(u8, arg, " \t\r\n"))) orelse return;
    assert(std.mem.endsWith(u8, path, ".py"));
    if (cmd == .script_edit) return edit(e, a, path);
    if (e.sim.rig.keeper.len > 0) return keep(e, a, path);
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(a, "{\"path\":");
    try json.writeStr(path, a, &args);
    if (try picked(e, a)) |name| {
        try args.appendSlice(a, ",\"simulator\":");
        try json.writeStr(name, a, &args);
    }
    try args.print(a, ",\"timeout_s\":{d}}}", .{TIMEOUT_S});
    const name = std.fs.path.basename(path);
    const log = try logOf(a, path);
    const why = try door_job.start(e, .{
        .kind = .script,
        .cap = CAPABILITY,
        .args = args.items,
        .dir = path,
        .out = log,
        .what = name,
    });
    if (why) |m| return e.sayf("script.run: {s}", .{m});
    try e.sayf("script.run: {s} is running...", .{name});
}

/// Where the script `path` writes its output.
fn logOf(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    assert(std.mem.endsWith(u8, path, ".py"));
    return std.mem.concat(a, u8, &.{ path[0 .. path.len - ".py".len], ".log" });
}

/// Starts `path` in a keeper and watches it.
fn keep(e: *Editor, a: Allocator, path: []const u8) Allocator.Error!void {
    const ctx = e.sim.ctx orelse return e.say("script.run: no platform in this session");
    const name = std.fs.path.basename(path);
    const rig = &e.sim.rig;
    const cat = run_mod.catalogue;
    const grammars = if (rig.table) |t|
        try cat.grammarPaths(a, try cat.definedOf(a, t.named_sims.items))
    else
        &.{};
    const sets = e.project.manifest.sets;
    const kit = try setup.kitRoot(a, e.session.root, sets, rig.env);
    const started = switch (try kept_script.begin(ctx, a, rig.keeper, .{
        .path = path,
        .root = e.session.root,
        .simulator = try picked(e, a),
        .python_path = rig.sprack,
        .ro = try std.mem.concat(a, []const u8, &.{ grammars, kit }),
    })) {
        .ok => |s| s,
        .err => |why| return e.sayf("script.run {s}: {s}", .{ name, why }),
    };
    try watch(e, started.dir, started.pid);
    try sim_keep.refresh(e);
    try e.sayf("script.run: {s} is running (Results has Stop): closing the window leaves it " ++
        "running", .{name});
}

/// The end of the script kept in `dir` is this window's to show.
fn watch(e: *Editor, dir: []const u8, pid: ?i32) Allocator.Error!void {
    const gpa = e.sim.ctx.?.gpa;
    const list = &e.sim.rv.watched;
    for (list.items) |*w| if (std.mem.eql(u8, w.dir, dir)) {
        if (pid) |p| w.pid = p;
        return;
    };
    const own = try gpa.dupe(u8, dir);
    errdefer gpa.free(own);
    try list.append(gpa, .{ .dir = own, .pid = pid });
}

/// One frame: shows the end of each watched script that has one. Whether one had.
pub fn step(e: *Editor) Allocator.Error!bool {
    const rv = &e.sim.rv;
    var i: usize = 0;
    var any = false;
    while (i < rv.watched.items.len) {
        const w = &rv.watched.items[i];
        if (w.pid) |p| if (run_mod.kept.gone(p)) {
            w.pid = null;
        };
        if (!try show(e, w.dir, false)) {
            i += 1;
            continue;
        }
        any = true;
        e.sim.ctx.?.gpa.free(rv.watched.orderedRemove(i).dir);
    }
    if (any) try sim_keep.refresh(e);
    return any;
}

/// Shows the end of the script kept in `dir`, once; whether it has one. One that still runs has its
/// log so far shown with `now`.
pub fn show(e: *Editor, dir: []const u8, now: bool) Allocator.Error!bool {
    const io = e.sim.ctx.?.io;
    const a = e.frame.allocator();
    const s = try kept_script.read(io, a, dir) orelse return true;
    const name = std.fs.path.basename(s.path);
    const log = try logOf(a, s.path);
    const res: platform.Res([]const u8) = switch (try kept_script.state(io, a, dir, s)) {
        .running => {
            if (!now) return false;
            switch (try platform.fs.read(io, a, log)) {
                .ok => |b| try text_tab.open(e, std.fs.path.basename(log), log, text_tab.cut(b)),
                .err => {},
            }
            try watch(e, dir, null);
            try e.sayf("script.run: {s} is still running", .{name});
            return false;
        },
        .over => |text| .{ .ok = text },
        .lost => .{ .err = "it was ended before it was done: run it again" },
    };
    try kept_script.forget(io, a, dir);
    try runDone(e, .{
        .kind = .script,
        .dir = s.path,
        .out = log,
        .what = name,
        .show = true,
        .res = res,
    });
    return true;
}

/// Lists the project's scripts whose end nobody was shown.
pub fn rows(e: *Editor, a: Allocator, out: *std.ArrayList(rs.Kept)) Allocator.Error!void {
    const ctx = e.sim.ctx.?;
    const home = try kept_script.home(a, e.session.root);
    for (try platform.fs.children(ctx.io, a, home)) |id| {
        if (out.items.len == rs.RUNS_MAX) return;
        const dir = try std.fs.path.join(a, &.{ home, id });
        const s = try kept_script.read(ctx.io, a, dir) orelse continue;
        const st = try kept_script.state(ctx.io, a, dir, s);
        const what = switch (st) {
            .running => "running",
            .over => "finished",
            .lost => "stopped",
        };
        try out.append(ctx.gpa, .{
            .dir = dir,
            .bench = s.path,
            .select = "",
            .alive = st == .running,
            .script = true,
            .label = try std.fmt.allocPrint(a, "{s} {s}: {s}", .{
                id[0..@min(id.len, 8)], std.fs.path.basename(s.path), what,
            }),
        });
    }
}

/// The simulator a run would start now; null: none can be picked (a script may need none).
// ponytail: its name alone. One with a path or a host of its own runs from `PATH` in a script;
// hand its command over when somebody's testbench needs it.
fn picked(e: *Editor, a: Allocator) Allocator.Error!?[]const u8 {
    const ctx = e.sim.ctx orelse return null;
    const word = ed.DIALECTS[e.dialect];
    return switch (try sim_pick.pick(ctx, a, &e.sim.rig, &e.project, word)) {
        .ok => |x| x.desc.name,
        .err => null,
    };
}

/// The absolute path `arg` names (see the file doc), or null after saying why not.
fn target(e: *Editor, a: Allocator, what: []const u8, arg: []const u8) Allocator.Error!?[]const u8 {
    const root = e.session.root;
    assert(root.len > 0);
    const shown: []const u8 = if (e.session.tabs.textView()) |v| v.path else "";
    const given = if (arg.len > 0)
        arg
    else if (std.mem.endsWith(u8, shown, ".py"))
        shown
    else if (e.sim.door.editing.len > 0)
        e.sim.door.editing
    else {
        try e.sayf("{s}: name a project .py file (`{s} sim/scripts/sweep.py`)", .{ what, what });
        return null;
    };
    const path = if (std.fs.path.isAbsolute(given))
        given
    else
        try std.fs.path.join(a, &.{ root, given });
    const inside = std.mem.startsWith(u8, path, root) and path.len > root.len + 1 and
        path[root.len] == '/' and std.mem.indexOf(u8, path, "/../") == null;
    if (!inside or !std.mem.endsWith(u8, path, ".py")) {
        try e.sayf("{s}: {s} is not a .py file of the project", .{ what, given });
        return null;
    }
    return path;
}

/// Opens `path`, a script or the project file, in the edit-file dialog (an empty one when the file
/// is new).
pub fn edit(e: *Editor, a: Allocator, path: []const u8) Allocator.Error!void {
    const ctx = e.sim.ctx orelse return e.say("script.edit: no platform in this session");
    const text = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |b| b,
        .err => if (platform.fs.exists(ctx.io, path))
            return e.sayf("script.edit: {s} cannot be read", .{path})
        else
            "",
    };
    const s = &e.sim.door;
    ctx.gpa.free(s.editing);
    s.editing = try ctx.gpa.dupe(u8, path);
    // Not focused at open: a field focused by `focus_next` shows the chrome's empty buffer, not
    // its value (view/gui `field`); a click focuses it with the text.
    e.showDialog(.{ .file = try e.dialogs.strings().dupe(u8, text) }, "dialog.edit_file");
    assert(e.sim.door.editing.len > 0);
}

/// The edit-file dialog of a cell opens: it is no script's.
pub fn forget(e: *Editor) void {
    const s = &e.sim.door;
    if (s.editing.len == 0) return;
    e.sim.ctx.?.gpa.free(s.editing); // set only with a platform
    s.editing = &.{};
}

/// Whether the edit-file dialog shows a script (its OK is `saveEdit`'s).
pub fn editing(e: *const Editor) bool {
    return e.sim.door.editing.len > 0;
}

/// The edit-file dialog's OK on a script: `text` is written to it (the pump saves) and a
/// text tab showing it is refreshed. Closes the dialog.
pub fn saveEdit(e: *Editor, typed: []const u8) Allocator.Error!bool {
    assert(editing(e));
    const a = e.frame.allocator();
    const text = try a.dupe(u8, typed); // the dialog's strings go with it
    const path = e.sim.door.editing;
    const name = try a.dupe(u8, std.fs.path.basename(path));
    if (project_file.isName(name)) { // written now: the reload reads it in this frame
        if (try platform.fs.writeAtomic(e.sim.ctx.?.io, a, path, text)) |why| {
            try e.say(why);
            return true;
        }
        e.closeDialog();
        return @import("opening.zig").projectReload(e);
    }
    try saving.write(e, path, text);
    e.closeDialog();
    const shown = if (e.session.tabs.textView()) |v| std.mem.eql(u8, v.path, path) else false;
    if (shown) try text_tab.open(e, name, path, text_tab.cut(text));
    try e.sayf("script.edit: {s} saved (script.run runs it)", .{name});
    return true;
}

/// The answer of a `script.run` job: the log in a text tab and the exit in the status.
pub fn runDone(e: *Editor, done: door_job.Answer) Allocator.Error!void {
    assert(done.kind == .script);
    const a = e.frame.allocator();
    const text = switch (done.res) {
        .err => |m| return e.sayf("script.run {s}: {s}", .{ done.what, m }),
        .ok => |t| t,
    };
    const got = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch null;
    const obj = if (got) |v| if (v == .object) v.object else null else null;
    const o = obj orelse
        return e.sayf("script.run {s}: the plugin answered {s}", .{ done.what, text });
    const exit: i64 = if (o.get("exit")) |x| (if (x == .integer) x.integer else 1) else 1;
    const why: []const u8 = if (o.get("why")) |x| (if (x == .string) x.string else "") else "";
    const files: usize = if (o.get("files")) |x| (if (x == .array) x.array.items.len else 0) else 0;
    const log = switch (try platform.fs.read(e.sim.ctx.?.io, a, done.out)) {
        .ok => |b| b,
        .err => |m| m,
    };
    const title = try std.fmt.allocPrint(a, "{s}", .{std.fs.path.basename(done.out)});
    try text_tab.open(e, title, done.out, text_tab.cut(log));
    if (exit != 0) return e.sayf("script.run {s} failed: {s}", .{ done.what, why });
    try e.sayf("script.run {s}: done, {d} file(s) written", .{ done.what, files });
}
