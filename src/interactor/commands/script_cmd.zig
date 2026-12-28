//! The script commands of the `net` family (SPRack scripts in the window):
//! `script.edit [<path>]` opens a project `.py` in the edit-file text area, whose OK writes
//! the file through the pump (`saves.plain`); `script.run [<path>]` runs one through
//! the netlist engine (capability `script.run`, a `door_job` polled each frame) and shows its
//! `<stem>.log` in a text tab. A testbench names no simulator: it reads `SCHEMIFY_SIMULATOR`,
//! the one picked when it runs.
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
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// The capability `script.run` asks.
pub const CAPABILITY = "script.run";
/// Seconds a script may run before the engine stops it.
const TIMEOUT_S = 600;

/// Runs `script.edit` or `script.run` on `arg` (see the file doc).
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!void {
    assert(cmd == .script_edit or cmd == .script_run);
    const a = e.frame.allocator();
    const path = (try target(e, a, cmd.name(), std.mem.trim(u8, arg, " \t\r\n"))) orelse return;
    assert(std.mem.endsWith(u8, path, ".py"));
    if (cmd == .script_edit) return edit(e, a, path);
    const dir = std.fs.path.dirname(path).?; // absolute: it has one
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(a, "{\"path\":");
    try json.writeStr(path, a, &args);
    if (try picked(e, a)) |name| {
        try args.appendSlice(a, ",\"simulator\":");
        try json.writeStr(name, a, &args);
    }
    try args.print(a, ",\"timeout_s\":{d}}}", .{TIMEOUT_S});
    const name = std.fs.path.basename(path);
    const log = try std.fmt.allocPrint(a, "{s}/{s}.log", .{ dir, std.fs.path.stem(path) });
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

/// Opens `path` in the edit-file dialog (an empty one when the file is new).
fn edit(e: *Editor, a: Allocator, path: []const u8) Allocator.Error!void {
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
    try saving.write(e, path, text);
    e.closeDialog();
    const name = try a.dupe(u8, std.fs.path.basename(path));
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
