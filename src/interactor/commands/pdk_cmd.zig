//! The `pdk.*` editor commands and the program form's (simulator form spec): the family `pdk`
//! leaves as a `Req.pdk` row (the store session runs `pdk.parse` and `ops.run` on a worker, never
//! on the frame); the tools family edits the form's fields, picks a row into it and asks for a row
//! to be saved or forgotten. A click names what it acts on in its node id
//! (`dialog.store.pdk.<action>.<family> [.<version>]`, `core.program.f.<field>`,
//! `core.program.own.<program>`); a command sent with an argument (agent, script) carries it in the
//! line-record value form.
//!
//! The editor does no I/O: nothing here touches a file or a program. Memory: request strings
//! live in the store's request arena until the session takes them. Allocation failure is the
//! only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const commands = @import("../../entity/commands/cmd.zig");
const run_mod = @import("../run/run.zig");
const store = @import("../../entity/store/store.zig");
const ed = @import("editor.zig");
const sim_use_cmd = @import("sim_use_cmd.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const view = store.view;

/// The node-id prefix of the PDKs tab's buttons and fields.
const PDK = "dialog.store.pdk.";
/// The same of the program form's, which core draws in a package's tab (`presenter/store/forms`).
const SLOT = "core.program.";

/// One `pdk.*` command: its argument, else the one its node id names, goes to the worker.
pub fn runPdk(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(cmd.name().len > 0);
    const a = e.store.req_arena.allocator();
    const args = if (arg.len > 0) arg else try fromNode(a, e, node);
    try e.store.reqs.append(e.gpa, .{ .pdk = .{
        .name = try a.dupe(u8, cmd.name()),
        .args = try a.dupe(u8, args),
    } });
    e.flags.ui_stale = true;
    assert(e.store.reqs.items.len > 0);
    return true;
}

/// The arguments a PDKs page button's node id names: `<action>.<family>[.<version>]`,
/// `export.<family>.<version>.<what>`, `far-add` the form's fields, `prune` none.
fn fromNode(a: Allocator, e: *const Editor, node: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, node, PDK)) return "";
    const rest = node[PDK.len..];
    if (std.mem.eql(u8, rest, "far-add")) {
        var out: std.ArrayList(u8) = .empty;
        for (e.store.pdk_remote) |x| if (x.len > 0) {
            if (out.items.len > 0) try out.append(a, ' ');
            try abi.text.pushValue(&out, a, x);
        };
        return out.items;
    }
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return "";
    const tail = try a.dupe(u8, rest[dot + 1 ..]);
    // A version may hold dots, a family and an export's word none.
    if (std.mem.indexOfScalar(u8, tail, '.')) |i| tail[i] = ' ';
    if (std.mem.eql(u8, rest[0..dot], "export")) {
        if (std.mem.lastIndexOfScalar(u8, tail, '.')) |i| tail[i] = ' ';
    }
    return tail;
}

/// The `tools` family: the Simulators form, and the PDK version pick.
pub fn runTools(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(cmd.name().len > 0);
    switch (cmd) {
        .pdk_local_field => try localField(e, arg, node),
        .pdk_local_add => try localAdd(e, arg),
        .sim_form => try form(e, arg, node),
        .sim_save => try save(e),
        .sim_forget => try forget(e),
        .sim_probe => try probe(e),
        .sim_use, .sim_install => return sim_use_cmd.run(e, cmd, arg, node),
        else => unreachable, // `family` routes only the tools commands here
    }
    e.flags.ui_stale = true;
    return true;
}

/// A field of the PDKs page typed (the existing kit's directory, a server kit's fields), else a
/// pick of a kit or a version.
fn localField(e: *Editor, arg: []const u8, node: []const u8) Allocator.Error!void {
    const word = std.mem.cutPrefix(u8, node, PDK ++ "far-field.");
    const slot = if (word) |x| for (view.REMOTE_FIELDS, &e.store.pdk_remote) |f, *slot| {
        if (std.mem.eql(u8, f[0], x)) break slot;
    } else return else if (std.mem.eql(u8, node, PDK ++ "local.path"))
        &e.store.pdk_local
    else
        return pick(e, node);
    const text = try e.gpa.dupe(u8, std.mem.trim(u8, arg, " \t\r\n"));
    e.gpa.free(slot.*);
    slot.* = text;
}

/// The PDKs tab's Add: the picked family's kit kept at the typed directory (a `schemify.pdk_root`
/// row of the tools file) and installed as the `local` kit. A script gives `<family> <directory>`
/// in `arg`.
fn localAdd(e: *Editor, arg: []const u8) Allocator.Error!void {
    const typed = std.mem.trim(u8, arg, " \t\r\n");
    const at = std.mem.indexOfAny(u8, typed, " \t") orelse typed.len;
    const pick_at = std.mem.indexOfScalar(u8, e.store.pdk_pick, ' ') orelse e.store.pdk_pick.len;
    const shown = if (pick_at > 0) e.store.pdk_pick[0..pick_at] else e.store.pdks.used();
    const family = if (typed.len > 0) typed[0..at] else shown;
    const path = if (typed.len > 0) std.mem.trim(u8, typed[at..], " \t") else e.store.pdk_local;
    if (family.len == 0 or path.len == 0) {
        return e.say("pick a family and type the kit's directory");
    }
    const a = e.store.req_arena.allocator();
    try e.store.reqs.append(e.gpa, .{ .pdk = .{
        .name = try a.dupe(u8, "pdk.local.add"),
        .args = try std.fmt.allocPrint(a, "{s} {s}", .{ family, path }),
    } });
    assert(e.store.reqs.items.len > 0);
}

/// `dialog.store.pdk.pick.<family>[.<version>]`: the kit the page shows, the version Install
/// fetches.
fn pick(e: *Editor, node: []const u8) Allocator.Error!void {
    const prefix = PDK ++ "pick.";
    if (!std.mem.startsWith(u8, node, prefix)) return;
    const rest = node[prefix.len..];
    const text = try e.gpa.dupe(u8, rest);
    if (std.mem.indexOfScalar(u8, rest, '.')) |at| text[at] = ' ';
    e.gpa.free(e.store.pdk_pick);
    e.store.pdk_pick = text;
}

/// A field edit (`core.program.f.<field>`), or what opens the form and fills it:
/// `own.<program>`, `host.edit.<row>`, `new`, `mine.<row>`, `reads.<simulator>`, `format.<word>`.
fn form(e: *Editor, text: []const u8, node: []const u8) Allocator.Error!void {
    const at = std.mem.cutPrefix(u8, node, SLOT) orelse return;
    assert(at.len < node.len);
    const said = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.cutPrefix(u8, at, "f.")) |word| {
        const f = std.meta.stringToEnum(view.Field, word) orelse return;
        // The name is typed once, for one that is new.
        const fresh = e.store.form_for == .new or e.store.form_for == .tool_new;
        if (f != .kind or fresh) try setField(e, f, said);
        e.store.checked = .{};
        return;
    }
    if (std.mem.eql(u8, at, "new")) return new(e);
    if (std.mem.eql(u8, at, "tool.new")) {
        const open = e.store.form_for == .tool_new;
        try closeForm(e);
        if (!open) e.store.form_for = .tool_new;
        return;
    }
    if (std.mem.cutPrefix(u8, at, "tool.mine.")) |n| return tool(e, n);
    if (std.mem.cutPrefix(u8, at, "reads.")) |word| return reads(e, word);
    if (std.mem.cutPrefix(u8, at, "format.")) |word| return setField(e, .format, word);
    if (std.mem.cutPrefix(u8, at, "own.")) |id| return own(e, id);
    const mine = std.mem.cutPrefix(u8, at, "mine.");
    const n = mine orelse std.mem.cutPrefix(u8, at, "host.edit.") orelse return;
    const i = std.fmt.parseInt(usize, n, 10) catch return;
    const rows = e.store.sims.rows;
    if (i >= rows.len) return;
    const open = e.store.form_for != .new and std.mem.eql(u8, e.store.field(.kind), rows[i].name);
    if (open and std.mem.eql(u8, e.store.field(.host), rows[i].host)) return closeForm(e);
    try fill(e, rows[i]);
    if (mine != null) e.store.form_for = .own;
}

/// `Change` of the person's layout tool in row `n`; pressed again, the form closes.
fn tool(e: *Editor, n: []const u8) Allocator.Error!void {
    const i = std.fmt.parseInt(usize, n, 10) catch return;
    if (i >= e.store.tools.len) return;
    const t = e.store.tools[i];
    const open = e.store.form_for == .tool and std.mem.eql(u8, e.store.field(.kind), t.name);
    try closeForm(e);
    if (open) return;
    e.store.form_for = .tool;
    for ([_]view.Field{ .kind, .path, .host }, [_][]const u8{ t.name, t.path, t.host }) |f, x| {
        try setField(e, f, x);
    }
    for (view.CHECK_FIELDS, t.args) |f, x| try setField(e, f, x);
}

/// `Use my own…` of program `id`: its row on this computer into the form; pressed again, the form
/// closes.
fn own(e: *Editor, id: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, e.store.field(.kind), id)) return closeForm(e);
    for (e.store.sims.rows) |r| {
        if (r.host.len == 0 and std.mem.eql(u8, r.name, id)) return fill(e, r);
    }
    for (e.store.offers) |o| if (std.mem.eql(u8, o.row.id, id)) {
        return fill(e, .{ .name = id, .origin = "", .program = o.row.program, .path = o.own });
    };
}

/// `Add a simulator`: an empty form that reads ngspice's netlists; pressed again, it closes.
fn new(e: *Editor) Allocator.Error!void {
    if (e.store.form_for == .new) return closeForm(e);
    try closeForm(e);
    e.store.form_for = .new;
    try reads(e, "ngspice");
}

/// The simulator of the person's own reads `word`'s netlists, and starts as `word` does; `file`: a
/// grammar file's.
fn reads(e: *Editor, word: []const u8) Allocator.Error!void {
    e.store.checked = .{};
    const d = run_mod.tools.builtin(word) orelse return setField(e, .grammar, "");
    const a = e.frame.allocator();
    try setField(e, .grammar, d.name);
    try setField(e, .args, try std.mem.join(a, " ", d.args));
    try setField(e, .raw, try std.mem.join(a, " ", d.raw));
    try setField(e, .format, if (d.raw_format == .hspice_ascii) "hspice-ascii" else "spice3");
}

/// Closes the program form.
pub fn closeForm(e: *Editor) Allocator.Error!void {
    try fill(e, .{ .name = "", .origin = "", .program = "" });
    assert(e.store.form_for == .known);
}

/// Row `r` into the form's fields.
fn fill(e: *Editor, r: view.SimRow) Allocator.Error!void {
    e.store.form_for = .known;
    e.store.checked = .{};
    try setField(e, .kind, r.name);
    try setField(e, .path, r.path);
    try setField(e, .args, r.args);
    try setField(e, .env, r.env);
    try setField(e, .host, r.host);
    try setField(e, .grammar, r.grammar);
    try setField(e, .raw, r.raw);
    try setField(e, .format, r.format);
    for (view.CHECK_FIELDS) |f| try setField(e, f, "");
}

fn setField(e: *Editor, f: view.Field, text: []const u8) Allocator.Error!void {
    const next = try e.gpa.dupe(u8, text);
    const slot = &e.store.form[@backingInt(f)];
    e.gpa.free(slot.*);
    slot.* = next;
    assert(slot.len == text.len);
}

/// The form's row as the session saves and checks it; null: said why not.
fn formRow(e: *Editor, comptime cmd: []const u8) Allocator.Error!?view.SimSave {
    const s = &e.store;
    comptime assert(std.mem.startsWith(u8, cmd, "sim."));
    if (s.field(.kind).len == 0) {
        try e.say(cmd ++ ": name it, or pick a program, first");
        return null;
    }
    const a = s.req_arena.allocator();
    var env: std.ArrayList([2][]const u8) = .empty;
    for (try words(a, s.field(.env))) |w| {
        const eq = std.mem.indexOfScalar(u8, w, '=') orelse {
            try e.sayf(cmd ++ ": env is NAME=value words, not `{s}`", .{w});
            return null;
        };
        try env.append(a, .{ w[0..eq], w[eq + 1 ..] });
    }
    if (s.form_for == .tool or s.form_for == .tool_new) {
        var row: view.SimSave = .{
            .kind = try a.dupe(u8, s.field(.kind)),
            .path = try a.dupe(u8, s.field(.path)),
            .args = &.{},
            .env = &.{},
            .host = try a.dupe(u8, s.field(.host)),
        };
        var n: usize = 0;
        for (view.CHECK_FIELDS, &row.checks) |f, *x| {
            x.* = try a.dupe(u8, s.field(f));
            n += x.len;
        }
        if (n > 0) return row;
        try e.say(cmd ++ ": give the arguments of at least one check");
        return null;
    }
    const mine = s.form_for != .known;
    if (mine and s.field(.grammar).len == 0) {
        try e.say(cmd ++ ": say what it reads: a simulator's netlists, or your grammar file");
        return null;
    }
    return .{
        .kind = try a.dupe(u8, s.field(.kind)),
        .path = try a.dupe(u8, s.field(.path)),
        .args = try words(a, s.field(.args)),
        .env = env.items,
        .host = try a.dupe(u8, s.field(.host)),
        .grammar = if (mine) try a.dupe(u8, s.field(.grammar)) else "",
        .raw = if (mine) try words(a, s.field(.raw)) else &.{},
        .format = if (mine) try a.dupe(u8, s.field(.format)) else "",
    };
}

fn words(a: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t");
    while (it.next()) |w| try out.append(a, try a.dupe(u8, w));
    return out.items;
}

/// Save: the form's row to the session (`sim.save`).
fn save(e: *Editor) Allocator.Error!void {
    const row = try formRow(e, "sim.save") orelse return;
    if (e.store.form_for == .new) for (e.store.choices) |c| if (std.mem.eql(u8, c.name, row.kind)) {
        return e.sayf("{s} is taken: give yours another name", .{row.kind});
    };
    if (e.store.form_for == .tool_new) for (e.store.tools) |t| {
        if (!std.mem.eql(u8, t.name, row.kind)) continue;
        return e.sayf("{s} is taken: give yours another name", .{row.kind});
    };
    try e.store.reqs.append(e.gpa, .{ .sim_save = row });
}

/// Check: the form's simulator on a small circuit, any other program once with its version flag
/// (`sim.probe`), here or on its host.
fn probe(e: *Editor) Allocator.Error!void {
    const row = try formRow(e, "sim.probe") orelse return;
    try e.store.reqs.append(e.gpa, .{ .sim_probe = row });
}

/// Forget: the tools-file row of the form's program on its host (`sim.forget`).
fn forget(e: *Editor) Allocator.Error!void {
    if (e.store.field(.kind).len == 0) return e.say("sim.forget: pick a program in the list first");
    const a = e.store.req_arena.allocator();
    try e.store.reqs.append(e.gpa, .{ .sim_forget = .{
        .kind = try a.dupe(u8, e.store.field(.kind)),
        .host = try a.dupe(u8, e.store.field(.host)),
    } });
}
