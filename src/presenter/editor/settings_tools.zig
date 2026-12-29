//! The Settings overlay's simulator picker (in the Simulation section) and its Layout section
//! as ui records (plan W11): the simulators usable here as buttons, or ngspice's Install when
//! none is; per layout check its program buttons (KLayout, Magic or Netgen, Calibre, and any
//! other installed program), its deck field with Browse, and for Calibre the ssh host and the
//! setup script. Each row says what runs and which layer set it (default, yours, the
//! project's); a row the shown scope cannot change is disabled and says why. Values are the
//! loaded config's, the lists `interactor/commands/settings_tools.zig`'s. Only ordinary ids
//! and `settings-*` styles. Pure: tables in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const config = @import("../../entity/config/config.zig");
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const settings = @import("settings.zig");
const words = @import("settings_words.zig");
const Editor = editor.Editor;
const tools = editor.settings_tools;
const rows = editor.settings_rows;
const Role = config.programs.Role;
const Layer = config.settings.Layer;

const LIST = "dialog.settings.list";
/// What `auto` is called, as on the Marketplace's Simulators page.
const AUTOMATIC = "Automatic";

/// A presenter's error: the writer's or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;

/// Who set a value, as the rows say it.
fn source(l: Layer) []const u8 {
    return switch (l) {
        .default => "the default",
        .user_settings => "your settings",
        .user => "your init.lua",
        .project_settings => "this project's settings",
        .project => "the project's init file",
    };
}

/// Whether the lowercased search `query` is in one of `texts`.
pub fn matches(a: Allocator, query: []const u8, texts: []const []const u8) Allocator.Error!bool {
    for (texts) |x| {
        const low = try std.ascii.allocLowerString(a, x);
        if (std.mem.indexOf(u8, low, query) != null) return true;
    }
    return false;
}

const SIM = words.of("simulator");
const LAYOUT_DOC = "Which program runs each layout check, its rule deck, and for Calibre the " ++
    "ssh host and the script the host reads first. The project's choice wins over yours.";
/// What the simulator picker answers a search with: its texts, and the simulators there are.
pub const SIM_WORDS = [_][]const u8{
    SIM.title, SIM.text, "simulation ngspice xyce vacask spectre hspice ltspice espice",
};
/// What the Layout section answers a search with: its texts, and the programs there are.
pub const LAYOUT_WORDS = [_][]const u8{
    LAYOUT_DOC, "layout: drc lvs erc pex setup script klayout magic netgen gpurify",
};
/// The settings of the Layout section.
pub const CHECKS = Role.CHECKS.len;

// tidy: allow-fn(allocation-in-loop) one button per simulator, in the frame arena
/// The simulator row under `dialog.settings.list`: its head, where its value comes from, the
/// buttons, and Install when no simulator is installed.
pub fn simulator(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    cfg: *const config.Config,
) Error!void {
    assert(e.dialogs.open == .settings);
    const r = tools.simulatorRow();
    const row = try rows.row(a, cfg, editor.settings_cmd.live(e), e.settings.scope, r);
    const id = "dialog.settings.simpick";
    const col = try settings.rowOpen(w, a, id, row.modified);
    try head(w, id, .{
        .cat = "Simulation:",
        .title = SIM.title,
        .tip = "schemify.opt.simulator",
        .modified = row.modified,
        .why = row.lock orelse row.note,
    });
    if (row.modified and row.lock == null) {
        try button(w, .{
            .parent = id ++ ".head",
            .node = "dialog.settings.simpick.reset",
            .label = "Reset",
            .cmd = try std.fmt.allocPrint(a, "settings.reset.{d}", .{r}),
            .style = "settings-reset",
        });
        try rec.attr(w, "tooltip", "Remove it from this scope's settings file");
    }
    const now = cfg.table.opts.simulator;
    const auto = config.options.SIMULATOR_AUTO;
    const called = if (std.mem.eql(u8, auto, now)) AUTOMATIC else now;
    const from = try std.fmt.allocPrint(a, "{s}, set by {s}.", .{
        called, source(cfg.table.layerOf(config.options.find("simulator").?)),
    });
    try hint(w, "dialog.settings.simpick.from", col, from);
    try prose(w, "dialog.settings.simpick.doc", col, SIM.text);
    const line = id ++ ".line";
    const lists = &e.settings.lists;
    const locked = row.lock != null;
    try settings.dropdown(w, line, col, called, locked);
    for (lists.sims, 0..) |name, j| {
        const node = try std.fmt.allocPrint(a, "dialog.settings.sim.{d}", .{j});
        const cmd = try std.fmt.allocPrint(a, "settings.sim.{s}", .{name});
        const b: Button = .{ .parent = line, .node = node, .label = name, .cmd = cmd };
        try choice(w, b.lockedIf(locked), std.mem.eql(u8, name, now));
    }
    try choice(w, .{
        .parent = line,
        .node = "dialog.settings.sim.auto",
        .label = AUTOMATIC,
        .cmd = "settings.sim.auto",
        .locked = locked,
    }, std.mem.eql(u8, auto, now));
    if (lists.sims_missing) {
        const none = id ++ ".none";
        try rec.panel(w, none, col, "settings-line");
        try hint(w, none ++ ".label", none, "ngspice (not installed)");
        try button(w, .{
            .parent = none,
            .node = none ++ ".install",
            .label = "Install",
            .cmd = "view.store.sim:ngspice",
        });
        try rec.attr(w, "tooltip", "The Marketplace's Simulators page, on ngspice");
    }
}

/// The Layout section under `dialog.settings.list`: a doc line, then one row per check.
pub fn layout(w: *Writer, a: Allocator, e: *const Editor, cfg: *const config.Config) Error!void {
    assert(e.dialogs.open == .settings);
    try rec.node(w, "dialog.settings.section.layout", "label", LIST);
    try rec.attr(w, "label", tools.SECTION);
    try rec.attr(w, "style", "settings-section");
    try note(w, "dialog.settings.layout.doc", LIST, LAYOUT_DOC);
    for (Role.CHECKS, 0..) |role, k| try check(w, a, e, cfg, role, k);
}

// tidy: allow-fn(allocation-in-loop) one button per program, in the frame arena
/// Check `role`'s row (`k`: its `Role.CHECKS` position).
fn check(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    cfg: *const config.Config,
    role: Role,
    k: usize,
) Error!void {
    assert(role.checkIndex().? == k);
    const word = role.word();
    const scope = e.settings.scope;
    const modified = held(if (scope == .user) &cfg.tools else &cfg.project_tools, role);
    const src = cfg.table.steps_src[k];
    const user_src = if (cfg.project_ran) cfg.user_layer.steps_src[k] else src;
    const project = src == .project or src == .project_settings;
    const lock: ?[]const u8 = if (scope == .project and src == .project)
        "set in the project's init file"
    else if (scope == .user and user_src == .user) "set in init.lua" else null;
    const also: ?[]const u8 = if (scope == .user and project) "the project sets it" else null;
    const id = try std.fmt.allocPrint(a, "dialog.settings.check.{s}", .{word});
    const col = try settings.rowOpen(w, a, id, modified);
    const title = try std.ascii.allocUpperString(a, word);
    const spelled = "schemify.step(\"{s}\", {{ tool, deck, host, setup }})";
    const tip = try std.fmt.allocPrint(a, spelled, .{word});
    const why = lock orelse also;
    try head(w, id, .{
        .cat = "Layout:",
        .title = title,
        .tip = tip,
        .modified = modified,
        .why = why,
    });
    if (modified and lock == null) {
        const node = try std.fmt.allocPrint(a, "dialog.settings.step.{s}-reset", .{word});
        const cmd = try std.fmt.allocPrint(a, "settings.step.{s}-reset", .{word});
        const at = try std.fmt.allocPrint(a, "{s}.head", .{id});
        const reset: Button = .{ .parent = at, .node = node, .label = "Reset", .cmd = cmd };
        try button(w, reset.with("settings-reset"));
        try rec.attr(w, "tooltip", "Remove it from this scope's tools file");
    }
    const cur = tools.current(e, role);
    const progs = e.settings.lists.progs[k];
    const from = try runs(a, cfg, cur, progs, k);
    try hint(w, try std.fmt.allocPrint(a, "{s}.from", .{id}), col, from);
    const locked = lock != null;
    try programs(w, a, .{ .id = id, .col = col, .check = word, .locked = locked }, cur.tool, progs);
    const f: Field = .{ .id = id, .col = col, .check = word, .locked = locked };
    try field(w, a, f, "deck", "Deck", cur.deck);
    try button(w, .{
        .parent = try std.fmt.allocPrint(a, "{s}.deck", .{id}),
        .node = try std.fmt.allocPrint(a, "dialog.settings.step.{s}-browse", .{word}),
        .label = "Browse…",
        .cmd = try std.fmt.allocPrint(a, "settings.step.{s}-browse", .{word}),
        .locked = locked,
    });
    try rec.attr(w, "tooltip", "Pick a deck from the project's and the kit's files");
    if (std.mem.eql(u8, cur.tool, "calibre") or cur.host.len > 0) {
        try field(w, a, f, "host", "Host", cur.host);
        try field(w, a, f, "setup", "Setup script", cur.setup);
    }
}

/// Whether tools file `file` holds check `role`'s step.
fn held(file: *const config.tools.Tools, role: Role) bool {
    for (file.rows.items) |r| if (r == .step and r.step.role == role) return true;
    return false;
}

/// What check `k` runs now (`cur`, its program's name from `progs`) and who set it.
fn runs(
    a: Allocator,
    cfg: *const config.Config,
    cur: config.programs.Step,
    progs: []const tools.Prog,
    k: usize,
) Allocator.Error![]const u8 {
    assert(k < 4);
    const src = cfg.table.steps_src[k];
    var name: []const u8 = cur.tool;
    for (progs) |p| if (std.mem.eql(u8, p.word, cur.tool)) {
        name = p.name;
    };
    return if (cur.tool.len == 0)
        "No program that runs it is installed: the Marketplace's Layout page has them."
    else if (cfg.table.steps[k] == null)
        try std.fmt.allocPrint(a, "Runs on {s}, the first one installed.", .{name})
    else if (cur.host.len > 0)
        try std.fmt.allocPrint(a, "Runs on {s} on {s}, set by {s}.", .{
            name, cur.host, source(src),
        })
    else
        try std.fmt.allocPrint(a, "Runs on {s}, set by {s}.", .{ name, source(src) });
}

/// A row's head: its section and title (`tip` its config spelling), Modified, the lock or note.
const Head = struct {
    cat: []const u8,
    title: []const u8,
    tip: []const u8,
    modified: bool,
    why: ?[]const u8,
};

/// Writes head `h` of the row `id` (`settings.rowOpen`), under its column.
fn head(w: *Writer, id: []const u8, h: Head) Writer.Error!void {
    assert(std.mem.startsWith(u8, id, "dialog.settings."));
    try w.print("node {s}.head panel\n", .{id});
    try w.print("  parent {s}.col\n", .{id});
    try rec.attr(w, "style", "settings-row-head");
    try w.print("node {s}.cat label\n  parent {s}.head\n", .{ id, id });
    try rec.attr(w, "label", h.cat);
    try rec.attr(w, "style", "settings-cat");
    try w.print("node {s}.key label\n", .{id});
    try w.print("  parent {s}.head\n", .{id});
    try rec.attr(w, "label", h.title);
    try rec.attr(w, "tooltip", h.tip);
    try rec.attr(w, "style", "settings-key");
    if (h.modified) {
        try w.print("node {s}.mark label\n  parent {s}.head\n", .{ id, id });
        try rec.attr(w, "label", "Modified");
        try rec.attr(w, "style", "settings-mark");
    }
    if (h.why) |text| {
        try w.print("node {s}.lock label\n  parent {s}.head\n", .{ id, id });
        try rec.attr(w, "label", text);
        try rec.attr(w, "style", "settings-lock");
    }
}

// tidy: allow-fn(allocation-in-loop) one item per program, in the frame arena
/// A check row's program dropdown: `tool` shown, each installed or known program an item.
fn programs(
    w: *Writer,
    a: Allocator,
    f: Field,
    tool: []const u8,
    progs: []const tools.Prog,
) Error!void {
    assert(f.check.len > 0);
    const line = try std.fmt.allocPrint(a, "{s}.tools", .{f.id});
    var shown: []const u8 = "(none)";
    for (progs) |p| if (std.mem.eql(u8, p.word, tool)) {
        shown = p.name;
    };
    try settings.dropdown(w, line, f.col, shown, f.locked);
    for (progs) |p| {
        const spec = .{ f.check, p.word };
        try choice(w, .{
            .parent = line,
            .node = try std.fmt.allocPrint(a, "dialog.settings.step.{s}-tool-{s}", spec),
            .label = if (p.installed)
                p.name
            else
                try std.fmt.allocPrint(a, "{s} (not installed)", .{p.name}),
            .cmd = try std.fmt.allocPrint(a, "settings.step.{s}-tool-{s}", spec),
            .locked = f.locked,
        }, std.mem.eql(u8, p.word, tool));
    }
}

/// Where a check row's text fields go: the row `id`, the check's word, whether locked.
const Field = struct { id: []const u8, col: []const u8, check: []const u8, locked: bool };

/// A labelled text field `dialog.settings.step.<check>-<key>` on its own line.
fn field(
    w: *Writer,
    a: Allocator,
    f: Field,
    key: []const u8,
    label: []const u8,
    value: []const u8,
) Error!void {
    const line = try std.fmt.allocPrint(a, "{s}.{s}", .{ f.id, key });
    try rec.panel(w, line, f.col, "settings-line");
    try w.print("node {s}.label label\n  parent {s}\n", .{ line, line });
    try rec.attr(w, "label", label);
    try rec.attr(w, "style", "settings-layer");
    try w.print("node dialog.settings.step.{s}-{s} text_input\n", .{ f.check, key });
    try rec.attr(w, "parent", line);
    try rec.attr(w, "value", value);
    try rec.attr(w, "command", "settings.step");
    try rec.attr(w, "style", "settings-text");
    if (f.locked) try w.writeAll("  disabled 1\n");
}

/// A button node `node` under `parent` running `cmd`.
const Button = struct {
    parent: []const u8,
    node: []const u8,
    label: []const u8,
    cmd: []const u8,
    style: []const u8 = "settings-choice",
    locked: bool = false,

    fn lockedIf(b: Button, locked: bool) Button {
        var out = b;
        out.locked = locked;
        return out;
    }

    fn with(b: Button, style: []const u8) Button {
        var out = b;
        out.style = style;
        return out;
    }
};

/// An item of a row's dropdown, checked when `on`.
fn choice(w: *Writer, b: Button, on: bool) Writer.Error!void {
    assert(b.cmd.len > 0);
    try rec.node(w, b.node, "item", b.parent);
    try rec.attr(w, "label", b.label);
    try rec.attr(w, "command", b.cmd);
    if (b.locked) try w.writeAll("  disabled 1\n");
    try w.print("  checked {d}\n", .{@intFromBool(on)});
}

fn button(w: *Writer, b: Button) Writer.Error!void {
    assert(b.cmd.len > 0);
    try rec.node(w, b.node, "button", b.parent);
    try rec.attr(w, "label", b.label);
    try rec.attr(w, "command", b.cmd);
    try rec.attr(w, "style", b.style);
    if (b.locked) try w.writeAll("  disabled 1\n");
}

fn hint(w: *Writer, node: []const u8, parent: []const u8, text: []const u8) Writer.Error!void {
    try rec.node(w, node, "label", parent);
    try rec.attr(w, "label", text);
    try rec.attr(w, "style", "settings-hint");
}

fn prose(w: *Writer, node: []const u8, parent: []const u8, text: []const u8) Writer.Error!void {
    try rec.node(w, node, "prose", parent);
    try rec.attr(w, "value", text);
    try rec.attr(w, "style", "settings-doc");
}

/// A paragraph straight under the list, in line with the rows' text.
fn note(w: *Writer, node: []const u8, parent: []const u8, text: []const u8) Writer.Error!void {
    try rec.node(w, node, "prose", parent);
    try rec.attr(w, "value", text);
    try rec.attr(w, "style", "settings-note");
}
