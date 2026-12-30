//! Theme, theme mode and UI zoom: `view.theme.<id>` and `view.ui_zoom_*`, and the view state that
//! keeps them across restarts, `<state>/view`: one `<key> <value>` line per kept option in Lua's
//! spelling. A value from the file fills only an option the init files and the project's settings
//! file left alone: the user's Lua stays the source of truth and the editor never rewrites it.
//!
//! The themes are the bundled ones (`modern`, `xschem`) then one per installed theme package
//! (`State.installed`, the app's rows); the app composes the UI with the active theme's records
//! (`State.stale` asks it to) and scales the window by `Editor.opts.ui_zoom`. The editor does
//! no I/O: the view file leaves as `Editor.saves.plain`. Allocation failure is the only error.
//!
//! The window is light or dark by `theme_mode` (`isLight`; the app asks the system for `system`),
//! and the canvas with it, until the person turns the canvas alone over (`light`, Shift+O).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const commands = @import("../../entity/commands/cmd.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const dialogs = @import("dialogs.zig");
const settings_cmd = @import("settings_cmd.zig");
const Editor = ed.Editor;
const Cmd = commands.Cmd;
const options = config.options;

/// The view-state file inside the state directory.
pub const VIEW_FILE = "view";
/// The options the view state keeps.
pub const KEPT = [_][]const u8{ "theme", "theme_mode", "light", "ui_zoom", "show_changes" };
/// The bundled themes: the default first (`modern`, "Modern"), then `xschem` (the default
/// UI alone, "xschem Classic").
pub const BUNDLED = [_][]const u8{ "modern", "xschem" };
/// `theme_mode`'s values: light, and what the system asks for.
const LIGHT: u2 = 1;
pub const SYSTEM: u2 = 2;
/// One UI zoom step, percent.
pub const ZOOM_STEP: i32 = 10;
/// The former id of the default theme (a view state written before `modern` was default).
const LEGACY_DEFAULT = "default";

/// The theme and zoom state of one editor.
// tidy: allow-fn(bool-heavy-struct) one per editor, never a table row
pub const State = struct {
    /// The active theme's id (`id()`).
    buf: [options.THEME_LEN_MAX]u8 = initial(),
    len: u8 = BUNDLED[0].len,
    /// The installed theme packages' ids after the bundled ones (borrowed from the app).
    installed: []const []const u8 = &.{},
    /// The theme changed: the app composes the UI again (it clears this).
    stale: bool = false,
    /// The system asks for light windows (the app's, `app/appearance.zig`).
    system_light: bool = false,
    /// Whether the active theme's own colours make a light window and a light canvas (the app's, as
    /// it reads the theme); null: it has none, and both go by the options.
    lit: ?bool = null,
    lit_sheet: ?bool = null,
    /// The installed themes may be others now: the app reads their list again (it clears this).
    reload: bool = false,
    /// The state directory holding the view file (`gpa`-owned); null: nowhere to keep it.
    dir: ?[]u8 = null,

    fn initial() [options.THEME_LEN_MAX]u8 {
        var b: [options.THEME_LEN_MAX]u8 = @splat(0);
        @memcpy(b[0..BUNDLED[0].len], BUNDLED[0]);
        return b;
    }

    /// The active theme's id.
    pub fn id(s: *const State) []const u8 {
        assert(s.len > 0);
        return s.buf[0..s.len];
    }

    /// Frees the directory.
    pub fn deinit(s: *State, gpa: Allocator) void {
        if (s.dir) |d| gpa.free(d);
        s.* = undefined;
    }

    /// The `i`-th theme id of the picker: the bundled, then the installed ones.
    pub fn nth(s: *const State, i: usize) ?[]const u8 {
        if (i < BUNDLED.len) return BUNDLED[i];
        const k = i - BUNDLED.len;
        return if (k < s.installed.len) s.installed[k] else null;
    }

    /// How many themes the picker lists.
    pub fn count(s: *const State) usize {
        return BUNDLED.len + s.installed.len;
    }

    /// Whether a theme has id `want`.
    pub fn has(s: *const State, want: []const u8) bool {
        for (0..s.count()) |i| if (std.mem.eql(u8, s.nth(i).?, want)) return true;
        return false;
    }

    fn set(s: *State, want: []const u8) void {
        assert(want.len > 0);
        assert(want.len <= options.THEME_LEN_MAX);
        @memcpy(s.buf[0..want.len], want);
        s.len = @intCast(want.len);
        s.stale = true;
    }
};

/// Whether the window is light: its menus, panes and dialogs, and the canvas unless the person
/// turned it over.
pub fn isLight(e: *const Editor) bool {
    return switch (e.opts.theme_mode) {
        LIGHT => true,
        SYSTEM => e.theme.system_light,
        else => false,
    };
}

/// Whether the window is light on the screen: a theme with colours of its own says so itself.
pub fn shown(e: *const Editor) bool {
    return e.theme.lit orelse isLight(e);
}

/// Whether the canvas is light on the screen, as `shown`.
pub fn shownSheet(e: *const Editor) bool {
    return e.theme.lit_sheet orelse e.opts.light;
}

/// The system asks for light windows, or for dark ones: with `theme_mode` following it the window
/// and its canvas do.
pub fn systemIs(e: *Editor, light: bool) Allocator.Error!void {
    if (e.theme.system_light == light) return;
    e.theme.system_light = light;
    if (e.opts.theme_mode != SYSTEM) return;
    e.opts.light = light;
    e.flags.ui_stale = true;
    try saveView(e);
}

/// The name a theme picker shows for theme `id`: the bundled themes' titles, else the id.
pub fn title(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "modern")) return "Modern";
    if (std.mem.eql(u8, id, "xschem")) return "xschem Classic";
    return id;
}

/// Lends the editor the state directory (a copy) and the installed theme ids (borrowed), then
/// reads the view file's `text` over the options the config left alone.
pub fn attach(
    e: *Editor,
    dir: ?[]const u8,
    installed: []const []const u8,
    view_text: ?[]const u8,
) Allocator.Error!void {
    const t = &e.theme;
    assert(t.dir == null);
    if (dir) |d| t.dir = try e.gpa.dupe(u8, d);
    t.installed = installed;
    if (e.cfg) |c| if (c.table.opts.theme.len > 0) setChecked(t, c.table.opts.theme);
    if (view_text) |bytes| applyView(e, bytes);
}

/// `view.theme.<id>` (without an id the list of them), `view.ui_zoom_in|out|reset` (the family
/// `theme`). Returns whether
/// anything visible changed.
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
    assert(arg.len < 1 << 16);
    switch (cmd) {
        .theme => {
            const want = std.mem.trim(u8, arg, " \t\r\n");
            if (want.len == 0) {
                try dialogs.openChooser(e, .theme);
                return true;
            }
            // Picking the active theme again goes back to the default one.
            const id = if (std.mem.eql(u8, want, e.theme.id())) BUNDLED[0] else want;
            if (!try pick(e, id)) return true;
        },
        .ui_zoom_in, .ui_zoom_out, .ui_zoom_reset => {
            const now: i32 = e.opts.ui_zoom;
            const next = switch (cmd) {
                .ui_zoom_in => now + ZOOM_STEP,
                .ui_zoom_out => now - ZOOM_STEP,
                else => 100,
            };
            const lo, const hi = zoomRange();
            e.opts.ui_zoom = @intCast(std.math.clamp(next, lo, hi));
            try e.sayf("Interface size: {d}%", .{e.opts.ui_zoom});
        },
        else => unreachable,
    }
    try saveView(e);
    e.flags.ui_stale = true;
    return true;
}

/// The chooser's rows: the themes that have each word of `filter`, the window's marked.
pub fn rows(e: *Editor, filter: []const u8, out: *std.ArrayList(dialogs.Row)) Allocator.Error!void {
    for (0..e.theme.count()) |i| {
        const id = e.theme.nth(i).?;
        const label = title(id);
        const about = if (std.mem.eql(u8, id, e.theme.id())) "In use" else "";
        const m = dialogs.Match.of(filter, label, id, "") orelse continue;
        try out.append(e.dialogs.strings(), .{
            .label = label,
            .about = about,
            .match = m,
            .pick = .{ .theme = @intCast(i) },
        });
    }
}

/// Makes theme `id` the active one (the app composes the UI with it next frame). A theme no
/// row has is the status line; returns whether it was taken.
pub fn pick(e: *Editor, id: []const u8) Allocator.Error!bool {
    const t = &e.theme;
    const want = if (std.mem.eql(u8, id, LEGACY_DEFAULT)) BUNDLED[0] else id;
    if (want.len == 0 or want.len > options.THEME_LEN_MAX or !t.has(want)) {
        try e.sayf("theme `{s}`: not installed (View, Theme… lists {d})", .{ want, t.count() });
        return false;
    }
    if (!std.mem.eql(u8, want, t.id())) t.set(want);
    try e.sayf("Theme: {s}", .{title(want)});
    return true;
}

/// `store.preview`: applies the picked installed theme `id` and keeps it in the user's settings
/// file, as the settings overlay's Done does.
pub fn keep(e: *Editor, id: ?[]const u8) Allocator.Error!void {
    const want = id orelse return e.say("install the theme to preview it on your design");
    if (!e.theme.has(want)) {
        e.theme.reload = true; // installed just now
        return e.sayf("theme `{s}` is being read: try it again", .{want});
    }
    if (!try pick(e, want)) return;
    var lit: std.ArrayList(u8) = .empty;
    defer lit.deinit(e.gpa);
    try config.settings.quote(e.gpa, &lit, want);
    try settings_cmd.write(e, .user, "theme", lit.items);
}

/// `ui_zoom`'s range in percent, from its option row.
fn zoomRange() struct { i32, i32 } {
    const spec = options.OPTIONS[options.find("ui_zoom").?];
    const n = spec.kind.number;
    assert(n.min <= 100);
    assert(100 <= n.max);
    return .{ @intCast(n.min), @intCast(n.max) };
}

/// Queues the view state (`KEPT`) for the writer; nothing
/// without a state directory.
pub fn saveView(e: *Editor) Allocator.Error!void {
    const dir = e.theme.dir orelse return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(e.gpa);
    try viewText(e, &text);
    const path = try std.fs.path.join(e.frame.allocator(), &.{ dir, VIEW_FILE });
    try saving.write(e, path, text.items);
}

/// The view file's text: one `<key> <value>` line per kept option.
pub fn viewText(e: *const Editor, out: *std.ArrayList(u8)) Allocator.Error!void {
    var o: options.Options = if (e.cfg) |c| c.table.opts else .{};
    o = e.opts.toOptions(&o);
    o.theme = e.theme.id();
    for (KEPT) |key| {
        const row = options.find(key).?;
        try out.print(e.gpa, "{s} ", .{key});
        try options.textOf(e.gpa, out, o.get(row), options.OPTIONS[row].kind);
        try out.append(e.gpa, '\n');
    }
    assert(std.mem.count(u8, out.items, "\n") >= KEPT.len);
}

/// Lays the view file's `bytes` over each kept option the config's Lua and the project's settings
/// file did not assign. A line that names no kept option or holds a value outside its domain is
/// skipped (a hand-edited or older file).
fn applyView(e: *Editor, bytes: []const u8) void {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    var lines: usize = 0;
    while (it.next()) |line| {
        lines += 1;
        if (lines > KEPT.len * 4) break;
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const key, const value = .{ line[0..sp], std.mem.trim(u8, line[sp + 1 ..], " \r\t") };
        for (KEPT) |k| if (std.mem.eql(u8, k, key)) applyOne(e, key, value);
    }
}

fn applyOne(e: *Editor, key: []const u8, value: []const u8) void {
    const row = options.find(key).?;
    if (e.cfg) |c| {
        const project = c.table.opts_src[config.settings.Layer.project_settings.bit()];
        var own = @as(u64, 1) << @intCast(row);
        // The canvas goes with a theme mode the config sets, whatever was last picked.
        if (std.mem.eql(u8, key, "light")) {
            own |= @as(u64, 1) << @intCast(options.find("theme_mode").?);
        }
        if ((c.table.opts_set | project) & own != 0) return;
    }
    const kind = options.OPTIONS[row].kind;
    const v = options.valueOf(value, kind, .release) orelse return;
    if (std.mem.eql(u8, key, "theme")) {
        setChecked(&e.theme, v.name);
    } else if (std.mem.eql(u8, key, "theme_mode")) {
        e.opts.theme_mode = @intCast(v.int);
        e.opts.light = isLight(e);
    } else if (std.mem.eql(u8, key, "light")) {
        e.opts.light = v.bool;
    } else if (std.mem.eql(u8, key, "show_changes")) {
        e.opts.show_changes = v.bool;
    } else e.opts.ui_zoom = @intCast(v.int);
}

/// Takes `id` as the active theme when a row has it (a start-up value never complains).
fn setChecked(t: *State, id: []const u8) void {
    const want = if (std.mem.eql(u8, id, LEGACY_DEFAULT)) BUNDLED[0] else id;
    if (want.len > 0 and want.len <= options.THEME_LEN_MAX and t.has(want)) {
        if (!std.mem.eql(u8, want, t.id())) t.set(want);
    }
}
