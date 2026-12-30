//! The UI presented from the editor's state: its state contribution parsed and patched in place
//! (`presentUi`, `presentStatus`), the default UI, the theme, the plugins' sets and the core
//! panes composed into the tables (`compose`), and the pictures the prose names.

const std = @import("std");
const assert = std.debug.assert;
const ui = @import("../entity/ui/ui.zig");
const keymap = @import("../entity/keymap/keymap.zig");
const editor = @import("../interactor/commands/editor.zig");
const presenter_editor = @import("../presenter/editor/contribution.zig");
const presenter_store = @import("../presenter/store/store.zig");
const canvas = @import("../entity/canvas/canvas.zig");
const default_ui = @import("default_ui");
const gui = @import("../view/gui/gui.zig");
const theme_rows = @import("../theme_rows.zig");

const view = struct {
    const ui = gui.ui;
};
const Screen = @import("../app.zig").Screen;

/// Live strings `presentUi` lets the values leave behind before it parses everything
/// again and frees them.
const LIVE_MORE = 1 << 12;

/// The core's own panes.
const CORE_PANES =
    \\pane explorer Explorer dock left size 240
    \\pane search Search dock left size 240
    \\pane agent Agent dock right size 420
    \\pane checks Checks dock bottom size 200
    \\pane results Results dock bottom size 420
    \\
;

/// The base contribution: the default UI, its keymap and the core panes.
const BASE = default_ui.ui ++ "\n" ++ default_ui.keymap ++ "\n" ++ CORE_PANES;

/// The core layer: the trust and permission dialogs and the store strip's classes, composed after
/// the theme so none restyles them.
const CORE_LAYER = @embedFile("core_layer.records");

/// The consent buttons of a light chat, laid over the core layer's dark ones. Like those, plain
/// colours: no token of a theme or a plugin reaches what a person says yes with.
const CORE_LIGHT = CORE_LAYER ++ @embedFile("core_light.records");

/// What the tables were composed for beside their records: a light or dark window, a light or dark
/// canvas, and the size of the interface, percent.
pub const Look = bitpack struct(u18) { light: bool = false, sheet: bool = false, zoom: u16 = 100 };

/// The look the options ask for now.
pub fn lookOf(s: *const Screen) Look {
    const e = &s.ed;
    const cmd = editor.theme_cmd;
    return .{ .light = cmd.shown(e), .sheet = cmd.shownSheet(e), .zoom = e.opts.ui_zoom };
}

/// Presents the editor's state contribution: its values patched in place while its tree
/// records and the plugins' are unchanged, else the tables composed again.
pub fn presentUi(s: *Screen) !void {
    assert(s.ed.flags.ui_stale);
    s.presented +%= 1;
    const gpa = s.gpa;
    const in: presenter_editor.Inputs = .{
        .tables = &s.tables,
        .strings = &s.strings,
    };
    try presenter_editor.present(&s.ed, in, &s.pm, s.arena.allocator());
    try presenter_store.contribute(&s.pm.out.writer, storeInputs(s), s.arena.allocator());
    const parts = try s.pm.split();
    assert(parts.tree.len + parts.data.len == s.pm.text().len);
    const same_tree = std.mem.eql(u8, s.tree_text.items, parts.tree);
    const same_sets = try pluginSets(s, s.arena.allocator()) == s.composed_sets;
    if (same_tree and same_sets and std.mem.eql(u8, s.data_text.items, parts.data)) {
        s.ed.flags.ui_stale = false; // nothing shown changed
        return;
    }
    var next: [2]ui.Contribution = .{ .{}, .{} };
    errdefer for (&next) |*c| c.deinit(gpa);
    var rej: [2]std.ArrayList(ui.Reject) = .{ .empty, .empty };
    defer for (&rej) |*r| r.deinit(gpa);
    // While the tree records hold, only the values are parsed (a pointer move changes the
    // status line, beside an Explorer of thousands of rows), until what they left behind
    // is worth a new generation.
    const more = same_tree and s.strings.liveLen() < s.live_base + LIVE_MORE;
    if (more) {
        try ui.records.parseLiveMore(gpa, &s.strings, parts.data, &next[1], &rej[1]);
    } else {
        const texts = [_][]const u8{ parts.tree, parts.data };
        try ui.records.parseLiveParts(gpa, &s.strings, &texts, &next, &rej);
        s.live_base = s.strings.liveLen();
    }
    const n = rej[0].items.len + rej[1].items.len;
    if (n > 0) std.log.warn("state contribution: {d} rejected lines", .{n});
    const patched = same_tree and same_sets and ui.patchLast(&s.tables, &s.state[1], &next[1]);
    for (&s.state, &next, 0..) |*old, *new, i| {
        if (more and i == 0) continue;
        old.deinit(gpa);
        old.* = new.*;
    }
    if (!same_tree) {
        s.tree_text.clearRetainingCapacity();
        try s.tree_text.appendSlice(gpa, parts.tree);
    }
    s.data_text.clearRetainingCapacity();
    try s.data_text.appendSlice(gpa, parts.data);
    if (!patched) try compose(s);
    assert(view.ui.windowOf(&s.tables) != null);
    s.ed.flags.ui_stale = false;
}

/// Presents the status line alone: the pointer moved (`flags.status_stale`). A UI whose
/// status line is another plugin's, or too many lines since the last whole parse, presents
/// everything instead.
pub fn presentStatus(s: *Screen) !void {
    s.ed.flags.ui_stale = true;
    if (s.strings.liveLen() >= s.live_base + LIVE_MORE) return;
    const id = s.strings.find("status.msg") orelse return;
    const text = try presenter_editor.guest.statusLine(s.arena.allocator(), &s.ed);
    const value = try s.strings.internLive(s.gpa, text);
    if (!ui.patchOne(&s.tables, &s.state[1], id, .label, value)) return;
    s.data_text.clearRetainingCapacity(); // `state[1]` is no longer what it was parsed to
    s.ed.flags.ui_stale = false;
}

/// What the store presenter reads: the overlay's tables, its dialog, the open cell.
fn storeInputs(s: *const Screen) presenter_store.Inputs {
    const e = &s.ed;
    const shown: presenter_store.Shown = switch (e.dialogs.open) {
        .store => .store,
        .grants => .grants,
        else => .none,
    };
    var in: presenter_store.Inputs = .{
        .s = &e.store,
        .shown = shown,
        .theme = e.theme.id(),
        .dyn = e.tools_dyn,
    };
    const h, _ = e.active() orelse return in;
    in.cell = std.fs.path.stem(e.session.docs.pathOf(h) orelse "");
    return in;
}

/// A hash of what the loaded plugins contribute to the window. Of the text: a plugin sends the same
/// records again after every edit.
fn pluginSets(s: *Screen, ta: std.mem.Allocator) !u64 {
    const b = s.host orelse return 0;
    var h: std.hash.Wyhash = .init(0);
    inline for (.{ try b.uiSets(ta), try b.stateSets(ta) }) |sets| for (sets) |p| {
        for ([_][]const u8{ p.name, "\n", p.body, "\x00" }) |text| h.update(text);
    };
    return h.final();
}

/// Reads the picked theme's file, once a pick; one that cannot be read is the status line, and
/// Modern shows.
fn readTheme(s: *Screen) !void {
    const t = &s.ed.theme;
    if (s.ctx) |ctx| if (try s.themes.read(ctx, s.gpa, t.id())) |why| {
        try s.ed.sayf("theme {s}: {s}", .{ t.id(), why });
    };
    const theme = s.themes.find(t.id());
    const own = theme.from == .package;
    t.lit = if (own) theme_rows.lit(theme.text, "chrome") else null;
    t.lit_sheet = if (own) theme_rows.lit(theme.text, "canvas") else null;
}

/// The sets over the base in `ta`: the app's own theme, each loaded plugin's ui and keymap, then
/// their state projections, then a theme package's records and the core layer. So a plugin's look
/// stands over the app's, and a theme the person picked over both. What the app ships says so here
/// (`From`), by where it was loaded; all else is a package's.
fn setsOf(s: *Screen, ta: std.mem.Allocator) ![]const ui.Set {
    var sets: std.ArrayList(ui.Set) = .empty;
    const theme = s.themes.find(s.ed.theme.id());
    // A package's lies over Modern: it gives other colours, or restyles what it will.
    try sets.append(ta, .{
        .name = "theme",
        .body = if (theme.from == .app) theme.text else default_ui.modern,
        .from = .app,
    });
    if (s.host) |h| {
        for (try h.uiSets(ta)) |p| try sets.append(ta, .{ .name = p.name, .body = p.body });
        for (try h.stateSets(ta)) |p| try sets.append(ta, .{ .name = p.name, .body = p.body });
    }
    // The marketplace tab that shows: a package's records like any other's, a Rack's too.
    if (s.ed.dialogs.open == .store) if (s.ed.store.packTab()) |t| try sets.append(ta, .{
        .name = try std.fmt.allocPrint(ta, "{s}.tab", .{t.package}),
        .body = t.body.text,
        .from = .package,
    });
    if (theme.from == .package) try sets.append(ta, .{
        .name = try std.fmt.allocPrint(ta, "theme {s}", .{theme.id}),
        .body = try std.mem.concat(ta, u8, &.{ theme_rows.sheetOf(theme.text), theme.text }),
        .from = .package,
    });
    if (s.ed.cfg) |cfg| { // the person's own keys, after everyone's
        var keys: std.ArrayList(u8) = .empty;
        try cfg.table.records(ta, &keys);
        try sets.append(ta, .{ .name = "init.lua", .body = keys.items });
        s.keymaps_epoch = cfg.table.keymaps_epoch;
    }
    // The default UI alone, xschem's look, has a light chat in any window.
    const lit = std.mem.eql(u8, theme.id, "xschem") or editor.theme_cmd.shown(&s.ed);
    const core = if (lit) CORE_LIGHT else CORE_LAYER;
    try sets.append(ta, .{ .name = "core.layer", .body = core, .from = .app });
    assert(sets.items.len >= 2);
    return sets.items;
}

/// Composes the default UI, the modern theme, the core panes and the state contribution,
/// and hands the editor the keymap and panes.
pub fn compose(s: *Screen) !void {
    const gpa = s.gpa;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();
    try readTheme(s);
    const sets = try setsOf(s, ta);
    const rej = try ta.alloc(std.ArrayList(ui.Reject), sets.len + 1);
    @memset(rej, .empty);
    defer for (rej) |*r| r.deinit(gpa);
    const tail = [_]ui.Plugin{
        .{ .name = s.state_names[0], .contribution = &s.state[0], .from = .app },
        .{ .name = s.state_names[1], .contribution = &s.state[1], .from = .app },
    };
    const look = lookOf(s);
    var next = try ui.composeSets(gpa, &s.strings, .{
        .base = BASE,
        .sets = sets,
        .tail = &tail,
        .light = look.light,
    }, rej);
    next.styles.scale(look.zoom);
    s.chrome.fresh = true;
    s.chrome.moveTo(&s.tables, &next);
    s.tables.deinit(gpa);
    s.tables = next;
    s.composed_look = look;
    s.composed_sets = try pluginSets(s, ta);
    s.pal = theme_rows.palette(&s.tables, &s.strings, look.sheet);
    s.ed.visual.tint_colors = .{
        s.pal.color[canvas.layer.DIFF_ADD],
        s.pal.color[canvas.layer.DIFF_MOD],
    };
    // A diff on show is drawn again in the new colours.
    if (s.ed.visual.drawn) |*key| key.* = editor.visual_cmd.State.STALE;
    s.ed.canvas_palette = s.pal;
    const k = &s.tables.keymap;
    const rows = try s.arena.allocator().alloc(keymap.Keymap.Row, k.chord.items.len);
    for (rows, k.chord.items, k.when.items, k.command.items) |*r, c, w, cmd| {
        r.* = .{ .chord = c, .when = w, .command = cmd };
    }
    try s.ed.keymap.set(gpa, rows);
    s.panes.clearRetainingCapacity();
    try s.panes.ensureTotalCapacity(gpa, s.tables.panes.rows.len);
    const p = s.tables.panes.rows.slice();
    for (p.items(.id), p.items(.title), p.items(.dock)) |id, title, dock| {
        s.panes.appendAssumeCapacity(.{
            .id = s.strings.get(id),
            .title = s.strings.get(title),
            .dock = switch (dock) {
                .left => .left,
                .right => .right,
                .bottom => .bottom,
            },
        });
    }
    s.ed.ui_strings = &s.strings;
    s.ed.ui_tables = &s.tables;
    s.ed.panes = s.panes.items;
    s.icons.size(look.zoom);
    s.icons.fill(&s.tables, &s.strings);
    try fillPictures(s);
    try sayRefused(s);
    assert(view.ui.windowOf(&s.tables) != null);
}

/// A package whose records the composer dropped, and why.
pub const Refused = struct { owner: ui.Sym, kind: ui.HealthKind };

/// Says on the status line and in the log which packages had records dropped, with the first
/// name of each: once for a package and a reason, until it composes without.
fn sayRefused(s: *Screen) !void {
    const h = s.tables.health.rows.slice();
    var now: std.ArrayList(Refused) = .empty;
    errdefer now.deinit(s.gpa);
    for (h.items(.kind), h.items(.target), h.items(.by)) |kind, target, by| {
        if (kind != .core_refused and kind != .command_refused) continue;
        const r: Refused = .{ .owner = s.tables.owners.items[by], .kind = kind };
        if (holds(now.items, r)) continue;
        try now.append(s.gpa, r);
        if (holds(s.refused.items, r)) continue;
        const who = s.strings.get(r.owner);
        var buf: [512]u8 = undefined;
        const dropped: ui.Refusal = .{ .kind = kind, .target = target };
        const why = dropped.text(&s.strings, &buf);
        std.log.warn("{s}: {s}", .{ who, why });
        try s.ed.refusef("{s}: {s}", .{ who, why });
    }
    assert(now.items.len <= 2 * s.tables.owners.items.len); // two reasons
    s.refused.deinit(s.gpa);
    s.refused = now;
}

fn holds(list: []const Refused, r: Refused) bool {
    for (list) |x| if (std.meta.eql(x, r)) return true;
    return false;
}

/// The pictures the composed prose names (`gui.pictures`): the store media the overlay
/// fetched, and docs images read from the project (`store_ops.media_mod.picture`).
fn fillPictures(s: *Screen) !void {
    const store_mod = @import("../entity/store/store.zig");
    const picture = @import("../interactor/store/store_ops.zig").media_mod.picture;
    const st = &s.ed.store;
    for ([_][]const store_mod.Fetched{ st.page_media, st.icons, st.tab_media }) |list| {
        for (list) |m| try s.pictures.put(s.gpa, m.key, m.bytes);
    }
    const ctx = s.ctx orelse return;
    var keys: [16][]const u8 = undefined;
    for (s.pictures.wanted(&s.tables, &s.strings, &keys)) |k| {
        if (std.mem.startsWith(u8, k, store_mod.MEDIA_KEY)) continue; // not fetched yet
        const bytes = try picture(ctx, s.arena.allocator(), s.ed.session.root, k);
        try s.pictures.put(s.gpa, k, bytes);
    }
}
