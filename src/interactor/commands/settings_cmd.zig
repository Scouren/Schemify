//! The Settings overlay's commands: `view.settings[.<section>]` opens it on the user's scope,
//! `settings.*` change what it shows or write one row of the shown scope's `lua/settings.lua`.
//!
//! A control's change goes through the config owner (`Config.setSetting`), whose refusal is the
//! status line; then the whole file text is queued for the platform writer (`Editor.saves.plain`,
//! off the frame) and the option runs live (`Editor.opts`, the layer colours). A user-only option
//! never goes to the project's file. The theme picker previews a theme (`settings.theme.<n>`): Done
//! keeps it (written to the shown scope), Cancel and Escape go back to the theme the overlay opened
//! with (`theme_cmd`). ponytail: the Tools, Prompt and Account heads and the project trust digest
//! are other specs'. A project's file is written only once the project is trusted, or when it had
//! nothing to trust. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const commands = @import("../../entity/commands/cmd.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const node_id = @import("node_id.zig");
const rows = @import("settings_rows.zig");
const theme_cmd = @import("theme_cmd.zig");
const settings_tools = @import("settings_tools.zig");
const trust_cmd = @import("trust_cmd.zig");
const platform = @import("../platform/platform.zig");
const Editor = ed.Editor;
const Cmd = commands.Cmd;
const options = config.options;
const settings = config.settings;

/// What the open overlay shows.
pub const State = struct {
    /// The settings file the controls write.
    scope: settings.Scope = .user,
    /// The search text (in the dialog's arena).
    query: []const u8 = "",
    /// The one section shown (a `GROUPS` entry or `Tools`); null: every section.
    group: ?[]const u8 = null,
    /// The theme the overlay opened with (in the dialog's arena): Cancel goes back to it.
    before: []const u8 = "",
    /// What the Simulation and Layout sections list (`settings_tools.refresh`).
    lists: settings_tools.Lists = .{},
};

/// Lends the loaded config to the editor (the app, once at start) and runs its options.
pub fn attach(e: *Editor, cfg: *config.Config) void {
    assert(e.cfg == null);
    e.cfg = cfg;
    e.opts = .fromOptions(&cfg.table.opts);
    applyColors(e) catch |err| std.log.warn("layer colours: {s}", .{@errorName(err)});
    assert(e.opts.snap > 0);
}

/// `view.settings[.<section>]`: opens the overlay on the user's scope, on `arg`'s section.
pub fn open(e: *Editor, arg: []const u8) Allocator.Error!bool {
    const word = std.mem.trim(u8, arg, " \t\r\n");
    e.g.tool = .idle;
    e.settings = .{ .group = sectionOf(word) };
    e.showDialog(.settings, "dialog.settings");
    e.settings.before = try e.dialogs.strings().dupe(u8, e.theme.id());
    try settings_tools.refresh(e);
    e.dialogs.focus_next = "dialog.settings.search";
    assert(e.dialogs.open == .settings);
    return true;
}

/// The section named `word` (case blind), or null for every section.
fn sectionOf(word: []const u8) ?[]const u8 {
    for (rows.GROUPS) |g| if (std.ascii.eqlIgnoreCase(g, word)) return g;
    if (std.ascii.eqlIgnoreCase("tools", word)) return "Tools";
    if (std.ascii.eqlIgnoreCase(settings_tools.SECTION, word)) return settings_tools.SECTION;
    return null;
}

/// One overlay command (`settings.*`) with its argument and the node that ran it.
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(cmd.name().len > 0);
    if (e.dialogs.open != .settings) return false; // Escape closed it before the command ran
    const s = &e.settings;
    switch (cmd) {
        .settings_scope => {
            const scope: settings.Scope = if (std.mem.eql(u8, arg, "project")) .project else .user;
            if (scope == .project and !projectOpen(e)) {
                try cancel(e);
                trust_cmd.askAgain(e); // the dialog opens in this frame
                return true;
            } else s.scope = scope;
        },
        .settings_search => s.query = try e.dialogs.strings().dupe(u8, arg),
        .settings_group => s.group = groupOf(arg),
        .settings_theme => {
            const id = if (std.fmt.parseInt(usize, arg, 10)) |j| e.theme.nth(j) else |_| null;
            if (id) |want| _ = try theme_cmd.pick(e, want);
        },
        .settings_sim => try settings_tools.sim(e, arg),
        .settings_step => try settings_tools.step(e, arg, node),
        .settings_cancel => try cancel(e),
        .settings_done => try done(e),
        .settings_toggle, .settings_pick, .settings_reset => {
            const r, const word = rows.rowArg(arg);
            try change(e, cmd, r, word, "");
        },
        .settings_set, .settings_color => {
            // A field's Enter: the node names the row; a script passes `<row> <text>`.
            const id = if (node.len > 0) node_id.afterLast(node, '.') else "";
            const split = std.mem.indexOfScalar(u8, arg, ' ');
            const at = if (id.len > 0) id else arg[0 .. split orelse arg.len];
            const text = if (id.len > 0) arg else if (split) |i| arg[i + 1 ..] else "";
            const r, const word = rows.rowArg(at);
            try change(e, cmd, r, word, std.mem.trim(u8, text, " \t\r\n"));
        },
        else => unreachable,
    }
    e.flags.ui_stale = true;
    // Cancel and Done close it; Browse (`settings.step.<check>-browse`) opens the chooser.
    const closes = cmd == .settings_cancel or cmd == .settings_done or cmd == .settings_step;
    assert(e.dialogs.open == .settings or closes);
    return true;
}

/// Closes the overlay, going back to the theme it opened with (Cancel, Escape).
pub fn cancel(e: *Editor) Allocator.Error!void {
    assert(e.dialogs.open == .settings);
    const before = try e.gpa.dupe(u8, e.settings.before);
    defer e.gpa.free(before);
    if (!std.mem.eql(u8, e.theme.id(), before) and !try theme_cmd.pick(e, before)) {
        try e.sayf("theme `{s}` is gone", .{before});
    }
    e.closeDialog();
}

/// Closes the overlay keeping the previewed theme: written to the shown scope's file.
fn done(e: *Editor) Allocator.Error!void {
    assert(e.dialogs.open == .settings);
    if (!std.mem.eql(u8, e.theme.id(), e.settings.before)) {
        var lit: std.ArrayList(u8) = .empty;
        defer lit.deinit(e.gpa);
        try settings.quote(e.gpa, &lit, e.theme.id());
        try write(e, e.settings.scope, "theme", lit.items);
    }
    e.closeDialog();
}

/// `settings.group.<arg>`: section number `arg`, `all`, or a section word.
fn groupOf(arg: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, arg, "all")) return null;
    if (std.fmt.parseInt(usize, arg, 10)) |g| {
        return if (g < rows.GROUPS.len) rows.GROUPS[g] else null;
    } else |_| return sectionOf(arg);
}

/// Whether the project scope may be edited: the person trusted the project (a write then trusts
/// what it wrote, `saveFile`), or it had nothing to trust. What a project not trusted sets was
/// never read, so the overlay would show other values than its files hold.
pub fn projectOpen(e: *const Editor) bool {
    const t = &e.trust;
    const asked = e.sim.ctx != null; // without a platform nobody reads its files
    return t.granted or if (asked) t.nothing else e.project.manifest.init == null;
}

/// Whether overlay argument `arg` (`<row>[-<word>]`, else `<row> <text>`) or the node `node`
/// names a user-only option's row: such a write runs only from the window.
pub fn userOnly(arg: []const u8, node: []const u8) bool {
    const word_end = std.mem.indexOfScalar(u8, arg, ' ') orelse arg.len;
    const at = if (node.len > 0) node_id.afterLast(node, '.') else arg[0..word_end];
    const r = rows.rowArg(at)[0] orelse return false;
    return r < options.OPTIONS.len and options.OPTIONS[rows.ORDER[r]].user_only;
}

/// Applies a control's change to row `r` of the shown scope.
fn change(e: *Editor, cmd: Cmd, r: ?usize, word: ?usize, text: []const u8) Allocator.Error!void {
    assert(cmd.name().len > 0);
    const cfg = e.cfg orelse return e.say("settings: no config in this session");
    const a = e.frame.allocator();
    const scope = e.settings.scope;
    const at = r orelse return e.sayf("{s}: no such row", .{cmd.name()});
    if (at >= options.OPTIONS.len) return e.sayf("{s}: no such row", .{cmd.name()});
    const row = try rows.row(a, cfg, live(e), scope, at);
    if (row.lock) |why| return e.sayf("{s}: {s}", .{ row.spec.key, why });
    const lit: ?[]const u8 = if (cmd == .settings_reset) null else switch (try rows.literal(
        a,
        row,
        cmd,
        word,
        text,
    )) {
        .ok => |l| l,
        .bad => |why| return e.sayf("{s}: {s}", .{ row.spec.key, why }),
    };
    try write(e, scope, row.spec.key, lit);
}

/// Sets (`lit`) or removes (null) `key` in `scope`'s file, queues the file and runs the
/// option. A refusal is the status line.
pub fn write(e: *Editor, scope: settings.Scope, key: []const u8, lit: ?[]const u8) !void {
    assert(key.len > 0);
    const cfg = e.cfg orelse return e.say("settings: no config in this session");
    if (scope == .project and !projectOpen(e)) {
        return e.say("trust this project before changing its settings");
    }
    const a = e.frame.allocator();
    if (try cfg.setSetting(scope, key, lit, a)) |why| return e.say(why);
    const dir = switch (scope) {
        .user => cfg.root,
        .project => e.session.root,
    };
    if (dir) |d| {
        var text: std.ArrayList(u8) = .empty;
        if (e.sim.ctx) |ctx| {
            // The file may hold more than was read of it: comments, a colleague's change.
            const file = try std.fs.path.join(a, &.{ d, settings.FILE });
            const now = switch (try platform.fs.read(ctx.io, a, file)) {
                .ok => |b| b,
                .err => |why| if (platform.fs.exists(ctx.io, file)) return e.say(why) else "",
            };
            text = .fromOwnedSlice(try settings.edit(a, a, now, key, lit));
        } else try cfg.settings[@backingInt(scope)].write(a, &text);
        try saveFile(e, scope, d, settings.FILE, text.items);
    } else try e.say("no config directory: the change lasts for this session");
    try apply(e, key);
}

/// Writes `bytes` to `rel` under scope `scope`'s directory `dir`: at once in a session with a
/// platform, so the next change reads what this one wrote and a project's trust digest follows what
/// the person just changed (`trust_cmd.retrust`); else queued for the platform writer.
pub fn saveFile(
    e: *Editor,
    scope: settings.Scope,
    dir: []const u8,
    rel: []const u8,
    bytes: []const u8,
) Allocator.Error!void {
    assert(rel.len > 0);
    const a = e.frame.allocator();
    const path = try std.fs.path.join(a, &.{ dir, rel });
    const ctx = e.sim.ctx orelse return saving.write(e, path, bytes);
    if (try platform.fs.writeAtomic(ctx.io, a, path, bytes)) |why| return e.say(why);
    if (scope == .project) try trust_cmd.retrust(e) else e.config_written_ms = @max(e.now_ms, 1);
}

/// Every option whose value the config's own Lua changed from `was` reaches the editor.
pub fn follow(e: *Editor, was: *const options.Options) Allocator.Error!void {
    const now = e.cfg.?.table.opts;
    for (options.OPTIONS, 0..) |o, i| if (!now.get(i).eql(was.get(i))) try apply(e, o.key);
}

/// The options as they are now, whoever set them, and as the config alone has them: the menus, the
/// keys and the layer commands change some without it.
pub fn live(e: *const Editor) rows.Live {
    const table = &e.cfg.?.table.opts;
    var o = e.opts.toOptions(table);
    o.theme = e.theme.id();
    o.layer_colors = @splat(null);
    for (e.layer_colors.items) |c| if (c[0] < o.layer_colors.len) {
        o.layer_colors[c[0]] = c[1];
    };
    var own = table.*;
    if (!e.cfg.?.table.assigned(options.find("light").?)) own.light = theme_cmd.isLight(e);
    return .{ .now = o, .own = own };
}

/// Runs option `key` as the config now resolves it: the editor's options and layer colours.
fn apply(e: *Editor, key: []const u8) !void {
    const cfg = e.cfg.?;
    const i = options.find(key) orelse return;
    var o = e.opts.toOptions(&cfg.table.opts);
    o.set(i, cfg.table.opts.get(i));
    e.opts = .fromOptions(&o);
    // The canvas goes with the theme mode, and by itself once `light` is somebody's own choice.
    e.opts.light = o.light;
    const own = std.mem.eql(u8, key, "light");
    if (std.mem.eql(u8, key, "theme_mode") or (own and !cfg.table.assigned(i))) {
        e.opts.light = theme_cmd.isLight(e);
    }
    if (std.mem.eql(u8, key, "layer_colors")) try applyColors(e);
    if (std.mem.eql(u8, key, "theme") and o.theme.len > 0) {
        _ = try theme_cmd.pick(e, o.theme);
        if (e.dialogs.open == .settings) {
            e.settings.before = try e.dialogs.strings().dupe(u8, e.theme.id());
        }
    }
    for (theme_cmd.KEPT) |kept| if (std.mem.eql(u8, key, kept)) try theme_cmd.saveView(e);
    assert(e.opts.snap > 0);
    assert(e.opts.grid > 0);
}

/// The editor's layer colours from the config's `layer_colors` option.
fn applyColors(e: *Editor) Allocator.Error!void {
    const cs = e.cfg.?.table.opts.layer_colors;
    e.layer_colors.clearRetainingCapacity();
    for (cs, 0..) |c, l| if (c) |rgb| try e.layer_colors.append(e.gpa, .{ @intCast(l), rgb });
    assert(e.layer_colors.items.len <= ed.USER_LAYERS);
}
