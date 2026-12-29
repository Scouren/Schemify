//! The Settings overlay's Simulation and Layout sections (plan W11): the simulator Simulate
//! runs, listed from the simulators usable here only (`sim_pick.usable`), and per layout
//! check the program, its rule deck and, for a remote one (Calibre on a CAD server), the ssh
//! host and the setup script the host sources first. The values are the config's own rows:
//! `schemify.opt.simulator` in the shown scope's settings file, `schemify.step(check, {...})`
//! in its tools file (the user's `lua/tools.lua`, the project's), the project's over the
//! user's (`Config.setStep`).
//!
//! `refresh` looks the programs up (I/O: `PATH` and the person's rows) when the overlay opens
//! or its scope changes; the presenter reads `Lists`. Allocation failure is the only error; a
//! refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const layout = @import("../layout/layout.zig");
const run_mod = @import("../run/run.zig");
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const dialogs = @import("dialogs.zig");
const rows = @import("settings_rows.zig");
const settings_cmd = @import("settings_cmd.zig");
const sim_pick = @import("sim_pick.zig");
const st = @import("layout_bridge_state.zig");
const Editor = ed.Editor;
const Role = config.programs.Role;
const Step = config.programs.Step;
const Scope = config.settings.Scope;
const setup = layout.setup;

/// The section's name in the overlay (`view.settings.layout`).
pub const SECTION = "Layout";

/// One program a check's tool row offers.
pub const Prog = struct {
    /// Its step word (`schemify.step`'s `tool`).
    word: []const u8,
    name: []const u8,
    installed: bool,
};

/// What the two sections list; texts in the dialog's arena.
pub const Lists = struct {
    /// The simulators usable here, by name.
    sims: []const []const u8 = &.{},
    /// None is: the section offers ngspice's Install.
    sims_missing: bool = false,
    /// Per check (`Role.CHECKS` order): the programs that can run it.
    progs: [4][]const Prog = @splat(&.{}),
    /// Per check, the program it runs with no step row (`setup.autoWord`); empty: none.
    auto: [4][]const u8 = @splat(""),
    /// Browse: the check whose deck the chooser picks, and the scope it writes to.
    deck_for: ?struct { role: Role, scope: Scope } = null,
};

// tidy: allow-fn(allocation-in-loop) a few rows per check, in the dialog's arena
/// Looks up the usable simulators and each check's programs (the overlay is open).
pub fn refresh(e: *Editor) Allocator.Error!void {
    assert(e.dialogs.open == .settings);
    const s = e.dialogs.strings();
    var l: Lists = .{ .deck_for = e.settings.lists.deck_for };
    const t = st.table(e);
    if (e.sim.ctx) |ctx| {
        const here = try sim_pick.usable(ctx, s, t);
        const named = if (t) |x| x.named_sims.items else &.{};
        const defined = try run_mod.catalogue.definedOf(s, named);
        const cat = try run_mod.catalogue.build(s, defined, e.sim.rig.wrappers, here);
        var names: std.ArrayList([]const u8) = .empty;
        for (cat.entries) |entry| if (entry.installed) try names.append(s, entry.name);
        l.sims = names.items;
        l.sims_missing = names.items.len == 0;
    } else l.sims_missing = true;
    const at = try st.where(e, s);
    for (Role.CHECKS, &l.progs, &l.auto) |role, *progs, *auto| {
        const known = try setup.offers(s, t, role);
        const list = try s.alloc(Prog, known.len);
        for (list, known) |*p, o| p.* = .{
            .word = o.word,
            .name = o.name,
            .installed = if (at) |w| try setup.installed(s, w, o.word) else false,
        };
        progs.* = list;
        if (at) |w| auto.* = try setup.autoWord(s, w, role) orelse "";
    }
    e.settings.lists = l;
}

/// `settings.sim.<name>`: Simulate runs `name` (`auto`: the dialect and the kit decide),
/// written to the shown scope's settings file.
pub fn sim(e: *Editor, arg: []const u8) Allocator.Error!void {
    const name = std.mem.trim(u8, arg, " \t\r\n");
    const cfg = e.cfg orelse return e.say("settings: no config in this session");
    var listed = std.mem.eql(u8, name, "auto");
    for (e.settings.lists.sims) |n| listed = listed or std.mem.eql(u8, n, name);
    if (!listed) return e.sayf("settings.sim: `{s}` is not installed here", .{name});
    const a = e.frame.allocator();
    const r = simulatorRow();
    const row = try rows.row(a, cfg, e.settings.scope, r);
    if (row.lock) |why| return e.sayf("simulator: {s}", .{why});
    var lit: std.ArrayList(u8) = .empty;
    try config.settings.quote(a, &lit, name);
    try settings_cmd.write(e, e.settings.scope, "simulator", lit.items);
    @import("sim_choice.zig").follow(e);
}

/// The settings row of `schemify.opt.simulator`.
pub fn simulatorRow() usize {
    const i = config.options.find("simulator").?;
    return std.mem.indexOfScalar(u8, &rows.ORDER, @intCast(i)).?;
}

/// A step field the overlay sets.
const Field = enum { tool, deck, host, setup, reset, browse };

/// `settings.step.<check>-<field>[-<value>]`: the spec from the clicked or typed node (its
/// last id part), else the argument's first word; the value from the spec, else the typed
/// text (the argument, or the rest of the script's argument).
pub fn step(e: *Editor, arg: []const u8, node: []const u8) Allocator.Error!void {
    const split = std.mem.indexOfScalar(u8, arg, ' ');
    const from_node = node.len > 0 and std.mem.startsWith(u8, node, "dialog.settings.step.");
    const spec = if (from_node) node_id.afterLast(node, '.') else arg[0 .. split orelse arg.len];
    const typed = if (from_node) arg else if (split) |i| arg[i + 1 ..] else "";
    assert(spec.len <= arg.len or from_node);
    var parts = std.mem.splitScalar(u8, spec, '-');
    const usage = "settings.step: <drc|erc|lvs|pex>-<tool|deck|host|setup|reset|browse>[-<value>]";
    const role = Role.parse(parts.next().?) orelse return e.say(usage);
    if (role.checkIndex() == null) return e.say(usage);
    const field = std.meta.stringToEnum(Field, parts.next() orelse "") orelse return e.say(usage);
    const rest = parts.rest();
    const value = std.mem.trim(u8, if (rest.len > 0) rest else typed, " \t\r\n");
    switch (field) {
        .reset => {
            _ = try put(e, role, null);
            return;
        },
        .browse => {
            e.settings.lists.deck_for = .{ .role = role, .scope = e.settings.scope };
            var buf: [8]u8 = undefined;
            const name = std.ascii.upperString(&buf, role.word());
            return dialogs.openChooserFor(e, .deck, name);
        },
        else => {},
    }
    var s = current(e, role);
    switch (field) {
        .tool => {
            if (value.len == 0) return e.say(usage);
            // Another program's deck, host and setup do not carry over.
            if (!std.mem.eql(u8, value, s.tool)) s = .{};
            s.tool = value;
        },
        .deck => s.deck = value,
        .host => s.host = value,
        .setup => s.setup = value,
        .reset, .browse => unreachable,
    }
    _ = try put(e, role, s);
}

/// What check `role` runs now: its step, else the program it falls back to.
pub fn current(e: *const Editor, role: Role) Step {
    const i = role.checkIndex().?;
    if (st.table(e)) |t| if (t.steps[i]) |s| return s;
    return .{ .tool = e.settings.lists.auto[i] };
}

/// Check `role` runs with program `word` from here on, the person's own choice; "":
/// `setup.autoWord` picks again.
pub fn choose(e: *Editor, role: Role, word: []const u8) Allocator.Error!void {
    e.settings.scope = .user;
    const cur = current(e, role);
    // Another program's deck, host and setup do not carry over.
    const next: Step = if (std.mem.eql(u8, cur.tool, word)) cur else .{ .tool = word };
    if (!try put(e, role, if (word.len == 0) null else next)) return;
    var buf: [8]u8 = undefined;
    const name = std.ascii.upperString(&buf, role.word());
    if (word.len == 0) return e.sayf("{s}: Schemify picks its program", .{name});
    try e.sayf("{s} runs with {s}", .{ name, word });
}

/// Browse's chooser is closed, with a pick or without: the overlay opens again on the Layout
/// section, in the scope Browse was clicked in.
pub fn back(e: *Editor) Allocator.Error!void {
    const want = e.settings.lists.deck_for orelse return e.closeDialog();
    _ = try settings_cmd.open(e, SECTION);
    e.settings.scope = want.scope;
    try refresh(e);
}

/// The chooser's pick for Browse: the deck is written to the scope Browse was clicked in.
pub fn deckPicked(e: *Editor, file: []const u8) Allocator.Error!void {
    const want = e.settings.lists.deck_for orelse return;
    const path = try e.frame.allocator().dupe(u8, file); // the dialog's arena is reset next
    try back(e);
    var s = current(e, want.role);
    s.deck = path;
    _ = try put(e, want.role, s);
}

/// Sets (`s`) or drops (null) check `role`'s step in the shown scope and queues its tools
/// file; false: refused, and said why.
fn put(e: *Editor, role: Role, s: ?Step) Allocator.Error!bool {
    const cfg = e.cfg orelse return no(e, "settings: no config in this session");
    assert(role.checkIndex() != null);
    const scope = e.settings.scope;
    if (scope == .project and !settings_cmd.projectOpen(e)) {
        return no(e, "trust this project before changing its settings");
    }
    if (s) |x| if (x.tool.len == 0) {
        try e.sayf("{s}: pick its program first", .{role.word()});
        return false;
    };
    const a = e.frame.allocator();
    if (try cfg.setStep(scope, role, s, a)) |why| {
        try e.sayf("{s}: {s}", .{ role.word(), why });
        return false;
    }
    const dir = switch (scope) {
        .user => cfg.root,
        .project => e.session.root,
    };
    const d = dir orelse return no(e, "no config directory: the change lasts for this session");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(e.gpa);
    try (if (scope == .user) &cfg.tools else &cfg.project_tools).write(e.gpa, &text);
    try settings_cmd.saveFile(e, scope, d, config.tools.FILE, text.items);
    e.flags.ui_stale = true;
    return true;
}

fn no(e: *Editor, why: []const u8) Allocator.Error!bool {
    try e.say(why);
    return false;
}
