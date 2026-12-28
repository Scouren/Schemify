//! Which simulator runs: the list the Simulators tab, the Simulation menu and `sim.list` show
//! (`refresh`: one function, so they cannot disagree), which of them Simulate starts now and why,
//! and the choice itself (`pkg.use_sim`). The menu writes the project's simulator, the tab the
//! person's default (`schemify.opt.simulator` in either settings file); a name of nothing takes
//! the choice back. Core draws both, and only the person's click reaches the command.
//!
//! Texts of `refresh` are in the caller's arena. Allocation failure is the only error; a refusal
//! is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const platform = @import("../platform/platform.zig");
const run_mod = @import("../run/run.zig");
const store = @import("../../entity/store/store.zig");
const ed = @import("editor.zig");
const settings_cmd = @import("settings_cmd.zig");
const sim_pick = @import("sim_pick.zig");

const Editor = ed.Editor;
const Choice = store.view.Choice;
const Offer = store.view.Offer;
const Scope = config.settings.Scope;
const KEY = "simulator";

/// The node-id prefixes of the two choosers' rows: the page's and the menu's.
const USER = "core.choose.user.";
const PROJECT = "core.choose.menu.";
/// The menu's row that takes the choice back; the tab's is `core.choose.auto.user`.
const PROJECT_AUTO = "core.choose.auto.menu";

/// The simulators and what runs, from the started packages' programs, the person's own rows and the
/// installed wrapper packages.
pub fn refresh(e: *Editor, ctx: *const platform.Context, a: Allocator) Allocator.Error!void {
    var out: std.ArrayList(Choice) = .empty;
    const table = e.sim.rig.table;
    assert(e.store.offers.len < 1 << 16);
    const cat = try sim_pick.catalogue(a, &e.sim.rig);
    // ponytail: an outside package's program is installed and shown on its own tab; it joins the
    // runs when its run words reach the catalogue.
    for (e.store.offers) |*o| if (o.shipped and o.row.group == .simulator) {
        const runs = run_mod.catalogue.find(cat, o.row.id) != null;
        try out.append(a, .{
            .name = o.row.id,
            .title = o.row.title,
            .state = try o.state(a),
            .usable = runs and o.usable(),
            .needs = if (!runs) "a package that tells Schemify how to run it" else needs(o),
        });
    };
    for (cat.entries) |x| switch (x.origin) {
        .builtin => {},
        .user => {
            const n = table.?.namedSim(x.name).?;
            const here = n.host.len > 0 or sim_pick.found(ctx, n.sim.path);
            try out.append(a, .{
                .name = x.name,
                .title = x.name,
                .state = if (n.host.len > 0)
                    try std.fmt.allocPrint(a, "On {s}", .{n.host})
                else if (here) "Your own" else "File not found",
                .usable = here,
                .needs = if (here) "" else try std.fmt.allocPrint(a, "its file {s}", .{n.sim.path}),
                .own = true,
            });
        },
        .package => try out.append(a, .{
            .name = x.name,
            .title = x.name,
            .state = "From a package",
            .usable = true,
        }),
    };
    e.store.choices = out.items;
    e.store.chosen = try chosen(e, ctx, a);
    e.flags.ui_stale = true;
}

/// What program `o` needs before a run can start it ("" nothing).
fn needs(o: *const Offer) []const u8 {
    if (o.usable()) return "";
    if (o.row.bring.len > 0) return "its file here, or an ssh host that has it";
    const way = o.way orelse return "its file here: there is no build for this system";
    if (way.method == .page) return "an install from its maker's page";
    return "Install on the Simulators tab";
}

fn chosen(
    e: *Editor,
    ctx: *const platform.Context,
    a: Allocator,
) Allocator.Error!store.view.Chosen {
    var c: store.view.Chosen = .{};
    if (e.cfg) |cfg| {
        c.user = try a.dupe(u8, word(cfg.settings[0].get(KEY)));
        c.project = try a.dupe(u8, word(cfg.settings[1].get(KEY)));
    }
    const picked = try sim_pick.pick(ctx, a, &e.sim.rig, &e.project, ed.DIALECTS[e.dialect]);
    switch (picked) {
        .err => |why| c.why = why,
        .ok => |x| {
            c.runs = try a.dupe(u8, x.desc.name);
            c.why = try reason(e, a, &c);
            if (x.remote) |r| {
                c.why = try std.fmt.allocPrint(a, "{s}, on {s}", .{ c.why, r.host });
            }
        },
    }
    assert(c.why.len > 0);
    return c;
}

/// Why `c.runs` runs.
fn reason(e: *const Editor, a: Allocator, c: *const store.view.Chosen) Allocator.Error![]const u8 {
    assert(c.runs.len > 0);
    if (pin(e)) |p| if (std.mem.eql(u8, p[1], c.runs)) {
        return std.fmt.allocPrint(a, "{s} is made for it", .{p[0]});
    };
    const opt = if (e.sim.rig.table) |t| t.opts.chosenSimulator() orelse "" else "";
    if (!std.mem.eql(u8, opt, c.runs)) {
        const plain = opt.len == 0 and e.dialect == 0;
        return if (plain) "nothing else was chosen" else "the netlist dialect in use";
    }
    if (c.project.len > 0) return "this project's choice";
    return if (c.user.len > 0) "your default" else "set in init.lua";
}

/// The kit in use and the simulator it pins.
fn pin(e: *const Editor) ?[2][]const u8 {
    const m = e.project.techMap() orelse return null;
    return .{ m.pdk, m.simulator orelse return null };
}

/// The word of the settings literal `lit` ("" none, or `auto`).
fn word(lit: ?[]const u8) []const u8 {
    const w = std.mem.trim(u8, lit orelse return "", "\"' ");
    return if (std.mem.eql(u8, w, "auto")) "" else w;
}

/// `pkg.use_sim`: the simulator the clicked row names for its scope, else `arg` (or the form's
/// program) as the person's default.
pub fn run(e: *Editor, arg: []const u8, node: []const u8) Allocator.Error!void {
    var scope: Scope = .user;
    var name = std.mem.trim(u8, arg, " \t\r\n\"");
    if (std.mem.cutPrefix(u8, node, PROJECT)) |n| {
        scope = .project;
        name = n;
    } else if (std.mem.cutPrefix(u8, node, USER)) |n| name = n;
    const back = std.mem.startsWith(u8, node, "core.choose.auto.") or std.mem.eql(u8, name, "auto");
    if (std.mem.eql(u8, node, PROJECT_AUTO)) scope = .project;
    if (back) name = "auto";
    if (name.len == 0) name = e.store.field(.kind);
    if (name.len == 0) return e.say("pkg.use_sim: pick a simulator first");
    if (e.cfg == null) return e.say("pkg.use_sim: no config in this session");
    // A project whose own files are not trusted yet keeps them: the choice is the person's then.
    if (scope == .project and !settings_cmd.projectOpen(e)) scope = .user;
    try choose(e, scope, if (back) null else name);
}

fn choose(e: *Editor, scope: Scope, name: ?[]const u8) Allocator.Error!void {
    const cfg = e.cfg.?;
    const a = e.frame.allocator();
    if (name) |n| {
        assert(n.len > 0);
        switch (try run_mod.catalogue.resolve(a, try sim_pick.catalogue(a, &e.sim.rig), n)) {
            .ok => {},
            .err => |why| return e.sayf("pkg.use_sim: {s}", .{why}),
        }
        for (e.store.choices) |c| if (std.mem.eql(u8, c.name, n) and !c.usable) {
            return e.sayf("{s} cannot run yet: it needs {s}", .{ c.title, c.needs });
        };
        if (pin(e)) |p| if (!std.mem.eql(u8, p[1], n)) {
            return e.sayf("{s} pins {s}: the project's PDK decides", .{ p[0], p[1] });
        };
    }
    const layer = cfg.table.layerOf(config.options.find(KEY).?);
    if (layer == .project or (layer == .user and scope == .user)) {
        const whose = if (layer == .user) "init.lua" else "the project's init file";
        return e.sayf("pkg.use_sim: simulator is set in {s}: change it there", .{whose});
    }
    const lit = if (name) |n| try std.fmt.allocPrint(a, "\"{s}\"", .{n}) else null;
    try settings_cmd.write(e, scope, KEY, lit);
    follow(e);
    e.store.tools_epoch +%= 1; // what runs, and why, is looked at again
    const whose = if (scope == .user) "the default simulator" else "this project's simulator";
    if (name) |n| return e.sayf("{s} is {s}", .{ n, whose });
    try e.say(if (scope == .user)
        "Schemify picks the simulator"
    else
        "This project uses your default simulator");
}

/// The netlist dialect of the chosen simulator, when it is one; with nothing chosen, the kit's,
/// else ngspice.
pub fn follow(e: *Editor) void {
    const t = e.sim.rig.table orelse return;
    const kit = if (pin(e)) |p| p[1] else "ngspice";
    if (ed.dialectIndex(t.opts.chosenSimulator() orelse kit)) |i| e.dialect = i;
}
