//! The netlist and text-tab commands of the `net` family: `n` / `Shift+N` netlist the tab's top
//! cell or the shown level in the active simulator's dialect (as Simulate picks it,
//! `sim_pick.pick`), write `.schemify/netlist/<cell>.<ext>` through the pump and show it in a
//! read-only text tab; Export CDL, Edit netlist, the find in a text tab, the list of highlighted
//! nets, the changelog, the job logs, About and Help. The highlight, symbol and script commands are
//! `highlight_cmd`, `symbol_cmd` and `script_cmd`'s.
//!
//! A core SPICE dialect (the `spines.DIALECTS` rows) is written here, at once. Any other
//! simulator (VACASK, a `.spgrammar`, a wrapper) is written by SpiceRack, as Simulate's deck
//! step does: the netlist's script goes to `.schemify/netlist/<cell>.<sim>.deck/deck.py`,
//! SpiceRack's plugin runs it (`netlist.emit`, a `door_job` polled each frame) and its
//! `netlist.cir` is saved as `.schemify/netlist/<cell>.<sim>` and shown; a failure shows
//! `deck.log`'s last line. On a text tab the netlist commands act on the schematic tab
//! before it (else after it).
//!
//! A netlist the design gates (a blocking finding) is not written: the status says how many
//! errors and the Checks pane opens. Needs the platform context the app lends
//! (`sim_cmd.attach`) to open the cells a hierarchy reaches. Allocation failure is the only
//! error.
//! ponytail: the Checks pane lists the findings, not a refused netlist's `blocked` lines.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const netlist = @import("../netlist/netlist.zig");
const platform = @import("../platform/platform.zig");
const spines = @import("../spines/spines.zig");
const update = @import("../../entity/update/manifest.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const files = @import("files.zig");
const sim_follow = @import("sim_follow.zig");
const elab_step = @import("elab_step.zig");
const export_cmd = @import("export_cmd.zig");
const net_elab = @import("net_elab.zig");
const sim_pick = @import("sim_pick.zig");
const script_cmd = @import("script_cmd.zig");
const door_job = @import("door_job.zig");
const text_tab = @import("text_tab.zig");
const run_mod = @import("../run/run.zig");
const run_entity = @import("../../entity/run/run.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// Shows a read-only text tab (`text_tab.show`); the plugin bridge names it here.
pub const textTab = text_tab.show;
/// Files the changelog lists at most.
const CHANGELOG_ROWS = 1 << 12;

/// Which cell of the active tab a netlist is made of.
const Of = enum { top, level };
/// What is done with a netlist once it is written.
const Then = door_job.Then;

/// Runs the owned `cmd`. Returns whether anything visible changed.
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
    assert(e.active() != null);
    if (cmd == .netlist or cmd == .netlist_top or cmd == .edit_netlist) toSchematic(e);
    const then: Then = if (e.flags.show_netlist) .show else .nothing;
    switch (cmd) {
        .netlist => try netlistOf(e, .top, null, then),
        .netlist_top => try netlistOf(e, .level, null, then),
        .edit_netlist => try netlistOf(e, .top, null, .edit),
        .export_cdl => return export_cmd.run(e, cmd, arg),
        .script_edit, .script_run => try script_cmd.run(e, cmd, arg),
        .text_find => try text_tab.find(e, arg),
        .list_nets, .list_nets_buses => try listNets(e, cmd == .list_nets_buses),
        .changelog => try changelog(e),
        .list_processes => try listProcesses(e),
        .job_data, .job_errors => try jobLog(e, cmd == .job_errors),
        .about => try about(e),
        .help => try text_tab.show(e, "Help", "help", HELP),
        else => unreachable,
    }
    e.flags.ui_stale = true;
    return true;
}

/// File → Export → CDL netlist: that of the tab's top cell to the file `path`.
pub fn exportCdl(e: *Editor, path: []const u8) Allocator.Error!void {
    toSchematic(e);
    const cdl = ed.dialectIndex("cdl").?;
    const then: Then = if (e.flags.show_netlist) .show else .nothing;
    try netlistTo(e, .top, cdl, .{ .then = then, .path = path });
}

/// On a text tab: the schematic tab before it (else after it) becomes active, so the
/// netlist is of the design the person was looking at.
fn toSchematic(e: *Editor) void {
    const t = &e.session.tabs;
    if (t.textView() == null) return;
    var i: usize = t.active;
    while (i > 0) {
        i -= 1;
        if (t.tabs.items[i].text == null) return t.switchTab(i);
    }
    for (t.tabs.items[t.active..], t.active..) |tab, j| {
        if (tab.text == null) return t.switchTab(j);
    }
}

/// `n` (the tab's top cell) / `Shift+N` (the cell at this level): elaborates, gates on
/// errors, emits in dialect `fixed` (an index of `ed.DIALECTS`; null: the active
/// simulator's, see the file doc), and hands it to `written`.
fn netlistOf(e: *Editor, of: Of, fixed: ?u8, then: Then) Allocator.Error!void {
    try netlistTo(e, of, fixed, .{ .then = then });
}

/// What is done with a netlist, and the file it goes to (null: the project's
/// `.schemify/netlist/<cell>.<ext>`).
const Goes = struct { then: Then, path: ?[]const u8 = null };

fn netlistTo(e: *Editor, of: Of, fixed: ?u8, goes: Goes) Allocator.Error!void {
    assert(fixed == null or fixed.? < spines.DIALECTS.len);
    const levels = net_elab.stack(e);
    if (levels.len == 0) return e.say("netlist: no schematic tab");
    const h = (if (of == .top) levels[0] else levels[levels.len - 1]).doc;
    const path = e.session.docs.pathOf(h) orelse return e.say("netlist: the cell has no file");
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (fixed == null) if (try scriptSim(e, a)) |picked| {
        return netlistScript(e, &arena, h, path, picked, goes.then);
    };
    const row = spines.DIALECTS[fixed orelse e.dialect];
    var made = switch (try net_elab.elaborate(e, a, h, row.dialect)) {
        .err => |m| return e.sayf("netlist: {s}", .{m}),
        .ok => |x| x,
    };
    defer made.deinit(e.sim.ctx.?.gpa);
    if (made.violations.blocking()) return blocked(e, &made);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(e.gpa);
    if (e.opts.flat and netlist.dialect.isSpice(row.dialect)) {
        try netlist.emitFlat(e.gpa, &arena, &made, row.dialect, &text);
    } else {
        var map: netlist.NameMap = .{};
        defer map.deinit(e.gpa);
        try netlist.emit(e.gpa, &arena, &made, row.dialect, &text, &map);
    }
    const stem = std.fs.path.stem(path);
    const out = goes.path orelse try spines.netlistFile(a, e.session.root, stem, row.dialect);
    try written(e, a, row.word, out, text.items, goes.then);
}

/// Netlist `text` of simulator `word` goes to file `path`, then into a text tab or to the program
/// this computer opens it with.
fn written(
    e: *Editor,
    a: Allocator,
    word: []const u8,
    path: []const u8,
    text: []const u8,
    then: Then,
) Allocator.Error!void {
    assert(path.len > 0);
    const shown = files.shownPath(e, path);
    if (then != .edit) {
        try saving.write(e, path, text);
        try e.sayf("netlist ({s}) written: {s} ({d} lines)", .{ word, shown, lineCount(text) });
        if (then == .show) try showNetlist(e, a, path, text);
        return;
    }
    // On the disk before the other program looks for it.
    if (e.sim.ctx) |ctx| if (try platform.fs.writeAtomic(ctx.io, a, path, text)) |why| {
        return e.sayf("netlist ({s}): {s}", .{ word, why });
    };
    const file: std.Uri.Component = .{ .raw = path };
    const url = try std.fmt.allocPrint(e.gpa, "file://{f}", .{std.fmt.alt(file, .formatPath)});
    errdefer e.gpa.free(url);
    try e.out.urls.append(e.gpa, url);
    try e.sayf("{s}: opened in your editor; the next netlist or run writes it anew", .{shown});
}

/// The simulator Simulate would start, when it is no core SPICE dialect (its netlist is
/// SpiceRack's); null: the dialect menu's row is the netlist. A refused pick (a PDK host
/// row missing) leaves the menu's row.
fn scriptSim(e: *Editor, a: Allocator) Allocator.Error!?sim_pick.Ok {
    const ctx = e.sim.ctx orelse return null;
    const word = ed.DIALECTS[e.dialect];
    const picked = switch (try sim_pick.pick(ctx, a, &e.sim.rig, &e.project, word)) {
        .ok => |x| x,
        .err => return null,
    };
    for (spines.DIALECTS) |d| if (std.mem.eql(u8, d.word, picked.desc.name)) return null;
    assert(picked.desc.grammar.len > 0);
    return picked;
}

/// The netlist of `h` in simulator `picked`'s dialect, by SpiceRack: writes the script and
/// starts the plugin job (`netlistDone` takes the answer).
fn netlistScript(
    e: *Editor,
    arena: *std.heap.ArenaAllocator,
    h: doc.open.DocHandle,
    path: []const u8,
    picked: sim_pick.Ok,
    then: Then,
) Allocator.Error!void {
    const a = arena.allocator();
    const ctx = e.sim.ctx.?; // `scriptSim` needs it
    const name = picked.desc.name;
    assert(name.len > 0);
    assert(path.len > 0);
    const source = run_mod.prepare.emitDialect(picked.desc);
    var made = switch (try net_elab.elaborate(e, a, h, source)) {
        .err => |m| return e.sayf("netlist: {s}", .{m}),
        .ok => |x| x,
    };
    defer made.deinit(ctx.gpa);
    if (made.violations.blocking()) return blocked(e, &made);
    var script: netlist.Script = .{};
    defer script.deinit(e.gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(e.gpa);
    const as: netlist.script.Options = .{ .source = source, .target = name };
    try netlist.emitScript(e.gpa, arena, &made, as, &script, &map);
    if (script.gaps.items.len > 0) return e.sayf("netlist ({s}): untranslated: {s}", .{
        name, std.mem.trimEnd(u8, script.gaps.items, "\n"),
    });
    var deck: std.ArrayList(u8) = .empty;
    defer deck.deinit(e.gpa);
    try script.finish(e.gpa, run_entity.limits.NETLIST, picked.desc.grammar, &deck);
    const stem = std.fs.path.stem(path);
    const root = e.session.root;
    const base = try std.fmt.allocPrint(a, "{s}/.schemify/netlist/{s}.{s}", .{ root, stem, name });
    const dir = try std.fmt.allocPrint(a, "{s}.deck", .{base});
    const deck_py = try std.fs.path.join(a, &.{ dir, "deck.py" });
    if (try platform.fs.writeAtomic(ctx.io, a, deck_py, deck.items)) |why| {
        return e.sayf("netlist ({s}): {s}", .{ name, why });
    }
    const why = try door_job.start(e, .{
        .kind = .netlist,
        .cap = run_mod.deck.CAPABILITY,
        .args = try run_mod.deck.request(a, dir, picked.python_path),
        .dir = dir,
        .out = base,
        .what = name,
        .then = then,
    });
    if (why) |m| return e.sayf("netlist ({s}): {s}", .{ name, m });
    try e.sayf("netlist ({s}): SpiceRack is writing it...", .{name});
}

/// The answer of a `netlistScript` job: its `netlist.cir` saved and shown, else why not
/// (the deck's last log line).
pub fn netlistDone(e: *Editor, done: door_job.Answer) Allocator.Error!void {
    assert(done.kind == .netlist);
    const a = e.frame.allocator();
    const text = switch (done.res) {
        .err => |m| return e.sayf("netlist ({s}): {s}", .{ done.what, m }),
        .ok => |t| t,
    };
    const got = (try run_mod.deck.answer(a, text)) orelse
        return e.sayf("netlist ({s}): the plugin answered {s}", .{ done.what, text });
    if (got.exit != 0) return e.sayf("netlist ({s}) failed: {s}", .{ done.what, got.why });
    const cir = try std.fs.path.join(a, &.{ done.dir, run_entity.limits.NETLIST });
    const body = switch (try platform.fs.read(e.sim.ctx.?.io, a, cir)) {
        .ok => |b| b,
        .err => |m| return e.sayf("netlist ({s}): {s}", .{ done.what, m }),
    };
    try written(e, a, done.what, done.out, body, done.then);
}

/// A gated netlist: how many errors, and the Checks pane, which then lists those of every cell.
fn blocked(e: *Editor, made: *const elab.Elab) Allocator.Error!void {
    _ = try elab_step.step(e); // the rows of the cell in front, which these are added to
    try e.elab.checks.addErrors(e.gpa, &made.names, made.violations.rows.items);
    var n: usize = 0;
    for (made.violations.rows.items) |v| n += @intFromBool(v.code.severity() == .err);
    _ = e.docks.open(e.gpa, e.panes, "checks") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownPane, error.EmptyDock => {},
    };
    const f = "netlist blocked: {d} error(s) (see the checks panel)";
    try e.refusef(f, .{n});
}

/// Opens the netlist `text` (cut to a tab's worth) in the tab of file `path`.
fn showNetlist(e: *Editor, a: Allocator, path: []const u8, text: []const u8) Allocator.Error!void {
    assert(path.len > 0);
    var body: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |l| {
        if (lines.peek() == null and l.len == 0) break; // the final newline
        if (n == text_tab.LINES) break;
        if (n > 0) try body.append(a, '\n');
        try body.appendSlice(a, l);
        n += 1;
    }
    body.items.len = text_tab.cut(body.items).len;
    if (body.items.len + 1 < text.len) {
        try body.print(a, "\n… (truncated; the whole netlist is in {s})", .{path});
    }
    const title = try std.fmt.allocPrint(a, "{s} (netlist)", .{std.fs.path.basename(path)});
    try text_tab.open(e, title, path, body.items);
}

fn lineCount(text: []const u8) usize {
    const n = std.mem.count(u8, text, "\n");
    return n + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
}

/// Highlight list: the highlighted nets (every bit of a bus with `buses`) in a text tab.
fn listNets(e: *Editor, buses: bool) Allocator.Error!void {
    const a = e.frame.allocator();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "Highlighted nets\n\n");
    for (e.hl.list()) |k| {
        if (!buses) {
            try body.print(a, "{s}\n", .{k});
            continue;
        }
        for (try expandBus(a, k)) |bit| try body.print(a, "{s}\n", .{bit});
    }
    try text_tab.show(e, "highlighted nets", "nets", body.items);
}

/// Every bit of a bus net key `a[3:0]` (`a[3] … a[0]`); other keys as they are.
fn expandBus(a: Allocator, key: []const u8) Allocator.Error![]const []const u8 {
    const parsed = parseBus(key) orelse return a.dupe([]const u8, &.{key});
    const base, const hi, const lo = parsed;
    var out: std.ArrayList([]const u8) = .empty;
    const step: i64 = if (hi >= lo) -1 else 1;
    for (0..@abs(hi - lo) + 1) |k| {
        const bit = hi + step * @as(i64, @intCast(k));
        try out.append(a, try std.fmt.allocPrint(a, "{s}[{d}]", .{ base, bit }));
    }
    assert(out.items.len == @abs(hi - lo) + 1);
    return out.items;
}

fn parseBus(key: []const u8) ?struct { []const u8, i64, i64 } {
    if (!std.mem.endsWith(u8, key, "]")) return null;
    const open = std.mem.lastIndexOfScalar(u8, key, '[') orelse return null;
    const colon = std.mem.indexOfScalarPos(u8, key, open, ':') orelse return null;
    const hi = std.fmt.parseInt(i64, key[open + 1 .. colon], 10) catch return null;
    const lo = std.fmt.parseInt(i64, key[colon + 1 .. key.len - 1], 10) catch return null;
    if (@abs(hi - lo) >= 1 << 16) return null;
    return .{ key[0..open], hi, lo };
}

/// Simulation → the files of the hierarchy under the shown cell, when each was saved last and
/// whether it has unsaved edits.
fn changelog(e: *Editor) Allocator.Error!void {
    const h, _ = e.active().?;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var body: std.ArrayList(u8) = .empty;
    const name = e.session.docs.name(h);
    try body.print(a, "The files {s} is made of, when each last changed\n\n", .{name});
    const ctx = e.sim.ctx orelse return e.say("no file access in this window");
    const zone: platform.local_time.Zone = .read(ctx.io, a, ctx.environ);
    for (try hierarchyDocs(e, a, h)) |d| {
        const path = e.session.docs.pathOf(d) orelse continue;
        const t = platform.fs.mtimeUnixS(ctx.io, path);
        const when = if (t) |s| try zone.stamp(a, s) else "";
        const dirty = if (e.project.isDirty(d)) "  (unsaved changes)" else "";
        const shown = files.relToRoot(e.session.root, path);
        try body.print(a, "{s:<16}  {s}{s}\n", .{ when, shown, dirty });
    }
    try text_tab.show(e, "files below", "changelog", body.items);
}

/// `h` and the cells it instantiates, breadth first, each once, opening what is not open.
fn hierarchyDocs(
    e: *Editor,
    a: Allocator,
    h: doc.open.DocHandle,
) Allocator.Error![]doc.open.DocHandle {
    var out: std.ArrayList(doc.open.DocHandle) = .empty;
    try out.append(a, h);
    var i: usize = 0;
    while (i < out.items.len and out.items.len < CHANGELOG_ROWS) : (i += 1) {
        const d = e.project.doc(out.items[i]) orelse continue;
        for (d.instances.items(.cell)) |c| {
            const row = e.project.resolve(out.items[i], d.strings.get(c)) catch continue;
            if (e.project.cells.rows.items(.kind)[row] != .shcomp) continue;
            const child = try openedCell(e, a, row) orelse continue;
            for (out.items) |x| {
                if (x.eql(child)) break;
            } else try out.append(a, child);
        }
    }
    assert(out.items[0].eql(h));
    return out.items;
}

fn openedCell(e: *Editor, a: Allocator, row: u32) Allocator.Error!?doc.open.DocHandle {
    if (e.project.openHandle(row)) |x| return x;
    const ctx = e.sim.ctx orelse return null;
    var cells = try net_elab.Cells.init(e, ctx, a);
    if (try cells.openRow(row) != null) return null;
    return e.project.openHandle(row);
}

/// Simulation → list running sub-processes: a tab with them, which `followProcesses` keeps true.
fn listProcesses(e: *Editor) Allocator.Error!void {
    const text = try processes(e);
    if (text.len == 0) return e.say("nothing is running");
    try text_tab.show(e, "Running programs", PROCESSES, text);
}

const PROCESSES = "processes";

/// Brings the tab of the running programs, when there is one, up to what runs now; it stays where
/// it is.
pub fn followProcesses(e: *Editor) Allocator.Error!void {
    const tabs = &e.session.tabs;
    const old = for (tabs.tabs.items) |*t| {
        const v = t.text orelse continue;
        if (std.mem.endsWith(u8, v.path, "/.schemify/text/" ++ PROCESSES)) break v.body;
    } else return;
    const now = try processes(e);
    const text = if (now.len > 0) now else "Nothing is running.\n";
    if (std.mem.eql(u8, old, text)) return;
    const front = tabs.active;
    try text_tab.show(e, "Running programs", PROCESSES, text);
    tabs.active = front;
}

/// The jobs of the run that have not ended, with the simulator's last word, and what else runs; in
/// the frame's arena, "" for nothing.
fn processes(e: *Editor) Allocator.Error![]const u8 {
    const a = e.frame.allocator();
    const s = &e.sim;
    var body: std.ArrayList(u8) = .empty;
    if (s.running) if (s.jobs()) |jobs| {
        const with = s.run.?.runner.cfg.sim.name;
        try body.print(a, "Simulation of {s} with {s}\n\n", .{ sim_follow.short(s.name), with });
        for (jobs.state.items, 0..) |st, j| if (!st.finished()) {
            try body.print(a, "job {d}: {s}\n", .{ j, st.asStr() });
        };
        if (s.progress.items.len > 0) try body.print(a, "\n{s}\n", .{s.progress.items});
    };
    for (s.rv.runs.items) |r| if (r.alive) {
        try body.print(a, "In the background: {s}\n", .{r.label});
    };
    if (s.door.job != null) try body.appendSlice(a, "A plugin's job\n");
    return body.items;
}

/// Simulation → Last output / Last errors: what the selected job's simulator printed. A job that
/// did not come so far says why, and shows the log of the step it failed in.
fn jobLog(e: *Editor, errors: bool) Allocator.Error!void {
    const tables = e.sim.view() orelse return e.say("nothing simulated yet");
    const ctx = e.sim.ctx orelse return e.say("nothing simulated yet");
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const job = e.sim.selected;
    var body: std.ArrayList(u8) = .empty;
    const res = tables.results;
    for (res.error_job.items, res.error_message.items) |j, why| {
        if (j == job) try body.print(a, "job {d}: {s}\n\n", .{ job, why });
    }
    const limits = run_entity.limits;
    for ([_][]const u8{ if (errors) limits.STDERR else limits.STDOUT, limits.DECK_LOG }) |file| {
        const path = try std.fmt.allocPrint(a, "{s}/{d}/{s}", .{ tables.dir, job, file });
        const text = switch (try platform.fs.read(ctx.io, a, path)) {
            .ok => |b| b,
            .err => continue,
        };
        try body.appendSlice(a, text_tab.cut(text));
        break;
    }
    if (std.mem.trim(u8, body.items, " \n").len == 0) {
        const what = if (errors) "errors" else "output";
        try body.print(a, "job {d} printed no {s}\n", .{ job, what });
    }
    const title = if (errors) "job errors" else "job output";
    try text_tab.show(e, title, title, body.items);
}

fn about(e: *Editor) Allocator.Error!void {
    const a = e.frame.allocator();
    const body = try std.fmt.allocPrint(a, ABOUT, .{update.running});
    try text_tab.show(e, "About Schemify", "about", body);
}

const ABOUT =
    \\# Schemify {s}
    \\
    \\A schematic editor for analog design. Designs are plain text files that diff and merge, and
    \\your own coding agent can work on them with you.
    \\
    \\MIT licence. https://github.com/Scouren/Schemify
    \\
;

const HELP =
    \\# First steps
    \\
    \\- `Ins` inserts a part: type what it is (resistor, nmos, ground), Enter, click to place
    \\- `W` draws a wire; `Esc` stops
    \\- `Q` or a double click shows the properties of a part
    \\- `Ctrl+S` saves
    \\- `F1` finds every command and its key
    \\
    \\## Edit
    \\
    \\`M` move, `Ctrl+M` move and stretch the wires, `C` duplicate, `Del` delete, `Shift+R` rotate,
    \\`Shift+F` flip, `U` undo, `Shift+U` redo, `L` line, `R` rectangle, `P` polygon, `T` text,
    \\`Ctrl+P` port, `Alt+L` net label, `Ctrl+F` search
    \\
    \\## Look
    \\
    \\`F` fit, `Z` zoom to a box, the wheel zooms, `E` into a cell, `Ctrl+E` back out, `I` its symbol
    \\
    \\## Simulate
    \\
    \\A bench holds the sources, analyses and specs: Simulation, New bench for this cell. The
    \\Marketplace (third icon on the left) picks the simulator, the layout tools and the PDK.
    \\
    \\## Agent
    \\
    \\`Ctrl+Shift+L` opens it. It is your own Claude Code, Codex, OpenCode or Antigravity: install
    \\one and sign in to it. It stages its changes; you accept them.
    \\
;

test "a bus key expands per bit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    const down = try expandBus(a, "d[2:0]");
    try t.expectEqual(@as(usize, 3), down.len);
    try t.expectEqualStrings("d[2]", down[0]);
    try t.expectEqualStrings("d[0]", down[2]);
    const up = try expandBus(a, "d[0:1]");
    try t.expectEqualStrings("d[0]", up[0]);
    try t.expectEqualStrings("d[1]", up[1]);
    try t.expectEqualStrings("vin", (try expandBus(a, "vin"))[0]);
}
