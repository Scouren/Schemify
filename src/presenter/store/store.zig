//! The store overlay's records (marketplace mockups 4–7): the open view and the session's items in
//! → records under the default UI's `dialog.store` frame (the tabs' values, the counts, the
//! category chips, the sections of tiles) and the core permission dialog's rows. The picked
//! package's page is `page.zig`. Module root of `presenter/store`.
//!
//! Tiles and pages use ordinary ids and `store-*` classes, so a theme restyles them; a tile's
//! colour is a generated `store.c.*` style. The install strip (`core.store.*`) and the
//! permission dialog (`core.grants.*`) are core nodes, written only here and in `page.zig`.
//! Pure: reads the editor and writes records; the only errors are the writer's and the
//! scratch arena's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const store = @import("../../entity/store/store.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const rec = @import("../editor/contribution.zig").records;

pub const page = @import("page.zig");
const pdk_page = @import("pdk_page.zig");
const pack_tab = @import("pack_tab.zig");
const sim_forms = @import("sim_forms.zig");

const cmd = store.view;
const Store = cmd.Store;
const Tab = cmd.Tab;
const Item = store.items.Item;
const Have = store.items.Have;

/// A presenter error: the writer's or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;

/// The verified publisher's tick and the installs arrow (16-unit icon box).
pub const VERIFIED = "M8 1.8 L9.7 3.2 L11.9 2.9 L12.5 5 L14.4 6.2 L13.6 8.2 L14.2 10.3 L12.2 11.2 L11.3 13.2 L9.1 12.8 L7.4 14.2 L5.9 12.6 L3.8 12.6 L3.5 10.4 L1.8 9 L2.9 7.1 L2.4 4.9 L4.5 4.3 L5.7 2.4 Z M5.2 8.2 L7.2 10.2 L10.9 6.2";
pub const DOWNLOAD = "M8 2.5 L8 10 M4.8 7 L8 10.2 L11.2 7 M3 13 L13 13";
/// Categories that make an available plugin a recommendation for an open cell.
const FOR_A_CELL = [_][]const u8{ "sizing", "layout", "simulation", "verification" };
/// Tile icon colours (mockup `.lg` backgrounds), one per name by hash.
const ICON_COLORS = [_]u32{ 0x2b6cb0, 0x7a3b8f, 0x2f7a4a, 0xa0522d, 0xb7791f, 0x4a5568, 0x2c7a7b };

/// Which of the store's dialogs is open.
pub const Shown = enum { none, store, grants };

/// What the presenter reads: the overlay's tables, which dialog shows, the open cell's name, the
/// package tool rows (who provides what).
pub const Inputs = struct {
    s: *const Store,
    shown: Shown,
    cell: ?[]const u8 = null,
    /// The id of the theme the window has.
    theme: []const u8 = "",
    dyn: ?*const toolcenter.Dynamic = null,
};

/// Appends the overlay's (or the permission dialog's) records when one is open.
pub fn contribute(w: *Writer, in: Inputs, scratch: Allocator) Error!void {
    const start = w.end;
    try sim_forms.menu(w, in.s, scratch);
    switch (in.shown) {
        .store => try frame(w, in, scratch),
        .grants => if (in.s.consent) |c| try grants(w, c),
        .none => {},
    }
    if (w.end == start) return;
    assert(w.end > start and w.buffer[w.end - 1] == '\n');
}

/// The permission dialog: its title, Allow's verb and one row per grant (`NEW` marks a grant
/// the installed version lacks; `run_python` and `run_tools` say what they run).
pub fn grants(w: *Writer, c: cmd.Consent) Error!void {
    assert(c.name.len > 0);
    try w.print("set core.grants.title label \"{s} ", .{c.verb});
    try rec.escape(w, c.name);
    if (c.version.len > 0) try w.writeByte(' ');
    try rec.escape(w, c.version);
    const program = c.program.len > 0;
    try w.writeAll(if (program)
        ": what happens\"\n"
    else if (c.rows.len == 0) "\"\n" else ": it asks for\"\n");
    var verb: [16]u8 = undefined;
    const low = std.ascii.lowerString(&verb, c.verb[0..@min(c.verb.len, verb.len)]);
    try w.print("set core.grants.ok label \"Allow & {s}\"\n", .{low});
    if (c.rows.len == 0) try w.writeAll("node core.grants.row.none label\n  parent core.grants.list\n" ++
        "  label \"It asks for no permission\"\n  style core.row\n");
    for (c.rows, 0..) |r, i| {
        try w.print("node core.grants.row.{d} label\n  parent core.grants.list\n  label \"", .{i});
        if (r.new) try w.writeAll("NEW  ");
        try rec.escape(w, r.word);
        try w.writeAll(": ");
        try reason(w, i, r);
    }
    if (program) try w.writeAll("set core.grants.badge label \"Schemify asks this. What it " ++
        "downloads is checked by its sha256 before it is used.\"\n");
}

/// The reason of row `i` after its word: nothing of what is asked is cut away, a long one goes on
/// in rows of its own.
fn reason(w: *Writer, i: usize, r: cmd.Row) Error!void {
    assert(r.word.len > 0);
    const more = "\"\n  style core.row\nnode core.grants.row.{d}.{d} label\n" ++
        "  parent core.grants.list\n  label \"      ";
    const note = consentNote(r.word);
    var rest = r.reason;
    var room = GRANT_CHARS -| (r.word.len + 2 + @as(usize, if (r.new) 5 else 0));
    for (0..GRANT_LINES) |k| {
        const line = lineOf(rest, room);
        try rec.escape(w, line);
        rest = std.mem.trimStart(u8, rest[line.len..], " ");
        const last = rest.len == 0 or k == GRANT_LINES - 1;
        if (last and rest.len > 0) try w.writeAll("…");
        if (last and line.len + note.len <= room) break;
        try w.print(more, .{ i, k });
        if (last) break;
        room = GRANT_CHARS - 6;
    }
    try w.writeAll(note);
    try w.writeAll("\"\n  style core.row\n");
}

/// The characters a row of the permission dialog holds, and the rows one reason may take.
const GRANT_CHARS = 62;
const GRANT_LINES = 12;

/// The start of `text` that fits `room` characters, cut at a space where there is one.
fn lineOf(text: []const u8, room: usize) []const u8 {
    if (text.len <= room) return text;
    const at = @max(room, 8);
    if (std.mem.lastIndexOfScalar(u8, text[0..@min(at + 1, text.len)], ' ')) |i| {
        if (i > 0) return text[0..i];
    }
    var n = @min(at, text.len);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1; // whole characters
    return text[0..n];
}

/// What a wrapper's grant runs on this machine.
fn consentNote(word: []const u8) []const u8 {
    if (std.mem.eql(u8, word, "run_python")) return " (runs Python on this computer)";
    if (std.mem.eql(u8, word, "run_tools")) return " (runs the programs its records name)";
    return "";
}

/// The Simulators or Layout tab while the package whose page it is does not run.
const NO_RACK = "A part of Schemify draws this page, and it is not running here";

// ---- the frame ----

fn frame(w: *Writer, in: Inputs, a: Allocator) Error!void {
    const s = in.s;
    const v = &s.view;
    try pack_tab.strip(w, s, a);
    var installed: usize = 0;
    var updates: usize = 0;
    for (s.items) |*it| {
        installed += @intFromBool(it.here() and it.on(.plugin));
        updates += @intFromBool(it.update != null);
    }
    try w.print("set dialog.store.n.installed label \"Installed {d}\"\n", .{installed});
    try w.print("set dialog.store.n.updates label \"Updates {d}\"\n", .{updates});
    if (s.packTab()) |t| return pack_tab.page(w, s, t, a);
    if (v.tab == .pdk) {
        try pack_tab.open(w);
        try pdk_page.draw(w, s, a);
        return panel(w, "dialog.store.page.end", store.tab.MOUNT, "store-d-end");
    }
    try w.writeAll("set dialog.store.search value ");
    try rec.quote(w, v.query);
    try w.writeAll("\nset dialog.store.note value ");
    try rec.quote(w, s.note);
    try w.print("\nset dialog.store.sort label \"Sort: {s}\"\n", .{if (v.by_name) "name" else "installs"});
    try categories(w, s);
    switch (v.tab) {
        .plugin, .theme => {
            if (s.list == .preview) try label(w, "dialog.store.preview", "dialog.store.list", cmd.PREVIEW_BANNER, "store-banner");
            try packageList(w, in, a);
            if (v.tab == .plugin) try privateForm(w, s, a);
        },
        .pack => {}, // its package is gone: the session shows the first tab
        .pdk => unreachable, // above
        .sim, .layout => {
            try label(w, "dialog.store.sim.off", "dialog.store.list", NO_RACK, "store-hint");
            _ = try indexListed(w, s, a, .tool);
        },
    }
    if (s.picked()) |it| {
        try w.writeAll("set dialog.store.doc.title label ");
        try rec.quote(w, try cat(a, if (v.tab == .theme) "Theme: " else "Package: ", try page.title(a, it)));
        try w.writeByte('\n');
        try page.packagePage(w, in, it, a);
    } else try label(w, "dialog.store.d.none", "dialog.store.detail", "Pick a package to see its page", "store-hint");
}

/// The Plugins or Themes sections: Installed, then Recommended for the open cell and
/// Available (plugins), or Available (themes).
fn packageList(w: *Writer, in: Inputs, a: Allocator) Error!void {
    const s = in.s;
    const v = &s.view;
    const list = s.items;
    const ranked = try store.items.rank(a, list, v.tab, v.category, v.query);
    // ponytail: installs sort only an unsearched list; a search keeps its ranking.
    if (v.query.len == 0) std.mem.sort(u32, ranked, Order{ .list = list, .by_name = v.by_name }, Order.lt);
    const cell = in.cell;
    var groups: [3]std.ArrayList(u32) = .{ .empty, .empty, .empty };
    for (ranked) |i| {
        const it = list[i];
        const pick = v.tab == .plugin and cell != null and anyOf(it.categories, &FOR_A_CELL);
        try groups[if (it.here()) 0 else if (pick) 1 else 2].append(a, i);
    }
    const for_cell = try std.fmt.allocPrint(a, "Recommended for {s}", .{cell orelse ""});
    const titles = [_][]const u8{ "Installed", for_cell, "Available" };
    for (groups, titles, 0..) |g, title, k| {
        if (g.items.len == 0) continue;
        try section(w, a, k, title, g.items.len);
        for (g.items) |i| try packageTile(w, s, a, i, &list[i]);
    }
    if (ranked.len == 0) {
        const none = if (list.len == 0) "Nothing to list yet" else "No package matches";
        try label(w, "dialog.store.empty", "dialog.store.list", none, "store-hint");
    }
}

/// The Plugins tab's "From your organisation": the location field and the three core buttons, after
/// the tiles so they keep their places.
fn privateForm(w: *Writer, s: *const Store, a: Allocator) Error!void {
    const f = "dialog.store.own";
    try section(w, a, 3, "From your organisation", 0);
    try panel(w, f, "dialog.store.list", "store-card");
    // What it takes, then what came of it, over the field: under the buttons it would be out of
    // sight at the list's end.
    const about = "A package's file, a git repository and its tag, or a bundle of packages";
    try rec.node(w, "dialog.store.from.said", "prose", f);
    try rec.attr(w, "value", if (s.from_said.len > 0) s.from_said else about);
    try rec.attr(w, "style", if (s.from_bad) "core.slot-bad" else "core.slot-note");
    try rec.node(w, "dialog.store.from", "text_input", f);
    try rec.attr(w, "value", s.from);
    try rec.attr(w, "input", "store.from");
    try rec.attr(w, "command", "store.from");
    try rec.attr(w, "style", "store-form-field");
    try rec.attr(w, "label", "/path/file.schemify-plugin or https://…");
    try rec.attr(w, "tooltip", "A .schemify-plugin file, a git repository (and a tag), or a " ++
        "bundle. Your own git credentials are used; Schemify stores no passwords");
    for ([_][2][]const u8{
        .{ "core.store.file", "Install from file…" },
        .{ "core.store.git", "Install from git" },
        .{ "core.store.bundle", "Install bundle" },
    }) |b| {
        try rec.node(w, b[0], "button", f);
        try rec.attr(w, "label", b[1]);
        try w.print("  command {s}\n  style core.store.button\n", .{b[0]});
    }
    try w.writeAll("set core.store.file tooltip " ++
        "\"With nothing in the field: pick it in your folders\"\n");
}

const Order = struct {
    list: []const Item,
    by_name: bool,

    fn lt(o: Order, x: u32, y: u32) bool {
        const ix = o.list[x];
        const iy = o.list[y];
        if (!o.by_name and ix.shown.installs != iy.shown.installs) return ix.shown.installs > iy.shown.installs;
        return std.mem.order(u8, ix.name, iy.name) == .lt;
    }
};

/// The index's entries of `kind` (the program tabs) as tiles in their own section. Returns
/// whether it listed any.
fn indexListed(w: *Writer, s: *const Store, a: Allocator, kind: store.Kind) Error!bool {
    const list = s.items;
    var n: usize = 0;
    for (list) |it| n += @intFromBool(it.kind == kind and tabOf(it) == s.view.tab);
    if (n == 0) return false;
    try section(w, a, 9, "In the store index", n);
    for (list, 0..) |*it, i| if (it.kind == kind and tabOf(it.*) == s.view.tab) {
        try packageTile(w, s, a, @intCast(i), it);
    };
    return true;
}

/// The tab an item lists under: a `tool` entry whose newest release asks `run_tools` is a
/// layout wrapper, any other a simulator wrapper.
fn tabOf(it: Item) Tab {
    if (it.kind != .tool) return Tab.ofKind(it.kind);
    const en = it.entry orelse return .sim;
    for (en.releases[0].grants) |g| if (std.mem.eql(u8, g.word, "run_tools")) return .layout;
    return .sim;
}

/// Package `it`'s tile (list row `i`).
fn packageTile(w: *Writer, s: *const Store, a: Allocator, i: u32, it: *const Item) Error!void {
    const theme = it.kind == .theme;
    const action: struct { []const u8, bool } = if (it.update != null)
        .{ "Update", true }
    else switch (it.have) {
        .builtin => |on| if (on) .{ "Installed", false } else .{ "Off", false },
        .store, .hand => .{ if (it.power == .on) "Installed" else "Off", false },
        .no => if (it.kind == .pdk) .{ "Listed", false } else .{ "Install", true },
    };
    const tag: []const u8 = if (it.have == .builtin and !theme) "Built-in" else "";
    const id = try std.fmt.allocPrint(a, "dialog.store.item.{d}", .{i});
    const parts = try std.fmt.allocPrint(a, "dialog.store.it.{d}", .{i});
    const on = std.mem.eql(u8, s.view.pick, it.name);
    try rec.panel(w, id, "dialog.store.list", if (on) "store-tile-on" else "store-tile");
    try w.print("  command store.pick.{d}\n  checked {d}\n", .{ i, @intFromBool(on) });
    const icon = try std.fmt.allocPrint(a, "store.c.dialog-store-it-{d}", .{i});
    const face = try faceOf(a, it);
    try colorStyle(w, icon, "store-icon", face.bg, theme);
    try iconNode(w, s, a, .{ try cat(a, parts, ".icon"), id }, face.letters, icon, it.shown.icon);
    const col = try cat(a, parts, ".col");
    try panel(w, col, id, "store-tile-col");
    const l1 = try cat(a, parts, ".l1");
    try panel(w, l1, col, "store-line");
    try label(w, try cat(a, parts, ".name"), l1, try page.title(a, it), "store-name");
    try panel(w, try cat(a, parts, ".l1.sp"), l1, "spacer");
    if (it.shown.installs > 0 and !theme) {
        try label(w, try cat(a, parts, ".m.1"), l1, try installs(a, it.shown.installs), "store-dl");
        try rec.attr(w, "icon", DOWNLOAD);
    }
    try label(w, try cat(a, parts, ".desc"), col, it.summary, "store-desc");
    const l3 = try cat(a, parts, ".l3");
    try panel(w, l3, col, "store-line");
    if (trusted(it)) {
        try rec.node(w, try cat(a, parts, ".v"), "button", l3);
        try w.print("  label \"verified publisher\"\n  icon \"{s}\"\n  style store-d-vicon\n", .{VERIFIED});
    }
    try label(w, try cat(a, parts, ".m.0"), l3, it.publisher, "store-meta");
    try panel(w, try cat(a, parts, ".l3.sp"), l3, "spacer");
    if (tag.len > 0) try label(w, try cat(a, parts, ".tag"), l3, tag, "store-tag");
    if (action[1]) {
        const get = try cat(a, "core.store.get.", it.name); // what the page's own button does
        try rec.node(w, get, "button", l3);
        try w.print("  label {s}\n  command {s}\n  style store-act\n", .{ action[0], get });
        if (s.list == .preview) try w.writeAll("  disabled 1\n");
    } else try label(w, try cat(a, parts, ".act"), l3, action[0], "store-act-ghost");
    try panel(w, try cat(a, parts, ".rule"), "dialog.store.list", "store-rule");
}

/// The box an item without a picture has: a theme's canvas colour, else its letters on a colour of
/// its name.
pub const Face = struct { bg: u32, letters: []const u8 };

pub fn faceOf(a: Allocator, it: *const Item) Allocator.Error!Face {
    for (it.shown.tokens) |tk| if (it.kind == .theme and std.mem.eql(u8, tk.name, "canvas.bg")) {
        return .{ .bg = tk.rgb, .letters = "" };
    };
    const letters = try a.dupe(u8, &initials(try page.title(a, it)));
    return .{ .bg = iconColor(it.name), .letters = std.mem.trimEnd(u8, letters, " ") };
}

/// Whether the item's publisher carries the verified tick.
pub fn trusted(it: *const Item) bool {
    return it.shown.verified or std.mem.eql(u8, it.publisher, store.items.FIRST_PARTY);
}

/// Section `k` of the list: its upper-case title and its count at the right (0: it counts none).
pub fn section(w: *Writer, a: Allocator, k: usize, title: []const u8, n: usize) Error!void {
    assert(title.len > 0);
    const row = try std.fmt.allocPrint(a, "dialog.store.secrow.{d}", .{k});
    // A `tree` row is the view's section head: a click folds the rows up to the next one.
    try rec.node(w, row, "tree", "dialog.store.list");
    try rec.attr(w, "style", "store-section-row");
    for ([_][2][]const u8{ .{ "1", "M4 6 L8 10 L12 6" }, .{ "0", "M6 4 L10 8 L6 12" } }) |c| {
        try label(w, try std.fmt.allocPrint(a, "{s}.c{s}", .{ row, c[0] }), row, "", "store-twist");
        try w.print("  checked {s}\n  icon \"{s}\"\n", .{ c[0], c[1] });
    }
    const up = try std.ascii.allocUpperString(a, title);
    try label(w, try std.fmt.allocPrint(a, "dialog.store.sec.{d}", .{k}), row, up, "store-section");
    try panel(w, try cat(a, row, ".sp"), row, "spacer");
    const count = try std.fmt.allocPrint(a, "{d}", .{n});
    const badge = try std.fmt.allocPrint(a, "dialog.store.secn.{d}", .{k});
    if (n > 0) try label(w, badge, row, count, "store-badge");
    try panel(w, try cat(a, row, ".pad"), row, "store-secpad"); // room for the scroll bar
}

/// The category filter: a dropdown of the tab's words some package of it has, after All.
fn categories(w: *Writer, s: *const Store) Error!void {
    const words = cmd.CHIPS[@backingInt(s.view.tab)];
    const on = s.view.category;
    assert(words.len > 0);
    const id = "dialog.store.cats.menu";
    try rec.node(w, id, "dropdown", "dialog.store.cats");
    try w.print("  label \"Category: {s}\"\n", .{chipLabel(on orelse "all")});
    try rec.attr(w, "tooltip", "Show one category");
    try rec.attr(w, "style", "store-sort");
    for (0..words.len + 1) |k| {
        const word = if (k == 0) "all" else words[k - 1];
        const some = for (s.items) |*it| {
            if (it.on(s.view.tab) and it.in(word)) break true;
        } else k == 0;
        if (!some) continue;
        const checked = if (k == 0) on == null else (on != null and std.mem.eql(u8, on.?, word));
        try w.print("node dialog.store.cat.{s} item\n  parent " ++ id ++ "\n  label ", .{word});
        try rec.quote(w, chipLabel(word));
        try w.print("\n  command store.category.{s}\n  checked {d}\n", .{
            word, @intFromBool(checked),
        });
    }
}

/// A chip's text: the category word as the mockups write it.
fn chipLabel(word: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "all", "All" },               .{ "high-contrast", "High contrast" },
        .{ "vscode", "From VS Code" },   .{ "spice", "SPICE" },
        .{ "verilog-a", "Verilog-A" },   .{ "mixed-signal", "Mixed-signal" },
        .{ "licensed", "Licensed" },     .{ "open", "Open" },
        .{ "predictive", "Predictive" }, .{ "nda", "NDA" },
        .{ "signoff", "Sign-off" },      .{ "version-control", "Version control" },
        .{ "sizing", "Sizing" },         .{ "interop", "Import and export" },
        .{ "verification", "Checks" },   .{ "layout", "Layout" },
        .{ "simulation", "Simulation" }, .{ "docs", "Docs" },
        .{ "agent", "Agent" },           .{ "dark", "Dark" },
        .{ "light", "Light" },           .{ store.items.THEMES, "Themes" },
    };
    for (names) |n| if (std.mem.eql(u8, n[0], word)) return n[1];
    return word;
}

// ---- shared writers ----

/// A `panel` node `id` under `parent`, class `style`.
pub const panel = rec.panel;

/// A `label` node `id` under `parent` reading `text`, class `style` (empty: none).
pub const label = rec.label;

/// A generated style `name`: class `base`'s size and the colour `rgb` (`outline`: a hairline
/// border for a plain square).
pub fn colorStyle(w: *Writer, name: []const u8, base: []const u8, rgb: u32, outline: bool) Error!void {
    assert(rgb <= 0xffffff);
    const big = std.mem.eql(u8, base, "store-icon-big");
    const icon = std.mem.eql(u8, base, "store-icon");
    const px: u32 = if (big) 112 else if (icon) 42 else 12;
    const r: u32 = if (big) 8 else if (icon) 4 else 2;
    const font: u32 = if (big) 30 else if (icon) 14 else 1;
    try w.print("style {s}\n  bg {x:0>6}\n  fg ffffff\n  width {d}\n  height {d}\n  radius {d}\n" ++
        "  font {d}\n  face bold\n  align center\n  border {d}\n  border-color 3a3e46\n", .{
        name, rgb, px, px, r, font, @intFromBool(outline),
    });
}

/// Item icon `ids` (node, parent) in box style `style`: the fetched icon picture as a
/// one-image prose node (`view/gui/prose.zig` draws it fitted to the box), else `letters`.
pub fn iconNode(
    w: *Writer,
    s: *const Store,
    a: Allocator,
    ids: [2][]const u8,
    letters: []const u8,
    style: []const u8,
    icon: ?store.Media,
) Error!void {
    const m = icon orelse return label(w, ids[0], ids[1], letters, style);
    const key = store.mediaKey(&m);
    if (!fetched(s, &key)) return label(w, ids[0], ids[1], letters, style);
    try rec.node(w, ids[0], "prose", ids[1]);
    try rec.attr(w, "value", try std.fmt.allocPrint(a, "![{s}]({s})", .{ letters, &key }));
    try rec.attr(w, "style", style);
}

/// Whether the session fetched the listed image of media key `key`.
pub fn fetched(s: *const Store, key: []const u8) bool {
    assert(std.mem.startsWith(u8, key, store.MEDIA_KEY));
    for ([_][]const store.Fetched{ s.page_media, s.icons }) |list| {
        for (list) |f| if (std.mem.eql(u8, f.key, key)) return true;
    }
    return false;
}

/// `x ++ y` in `a`.
pub fn cat(a: Allocator, x: []const u8, y: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ x, y });
}

fn anyOf(words: []const []const u8, set: []const []const u8) bool {
    for (words) |x| for (set) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

// ---- labels ----

/// A count as the overlay's bucket: `880`, `4.1k`, `41k`, `1.2M` (rounded down).
pub fn installs(a: Allocator, n: u32) Allocator.Error![]const u8 {
    const s = if (n < 1_000)
        try std.fmt.allocPrint(a, "{d}", .{n})
    else if (n < 10_000)
        try std.fmt.allocPrint(a, "{d}.{d}k", .{ n / 1_000, (n % 1_000) / 100 })
    else if (n < 1_000_000)
        try std.fmt.allocPrint(a, "{d}k", .{n / 1_000})
    else
        try std.fmt.allocPrint(a, "{d}.{d}M", .{ n / 1_000_000, (n % 1_000_000) / 100_000 });
    assert(s.len > 0 and s.len <= 6);
    return s;
}

/// Two letters for an icon: the first letters of the name's first two words (upper case),
/// else its first two letters.
pub fn initials(name: []const u8) [2]u8 {
    var words = std.mem.tokenizeAny(u8, name, "-_. ");
    const first = words.next() orelse return .{ ' ', ' ' };
    if (words.next()) |second| return .{ std.ascii.toUpper(first[0]), std.ascii.toUpper(second[0]) };
    // ponytail: ASCII; a one-letter or non-ASCII first word pads with a space.
    return .{ name[0], if (name.len > 1 and name[1] < 0x80) name[1] else ' ' };
}

/// The icon colour of `name`: one of `ICON_COLORS` by an FNV-1a hash, stable across runs.
pub fn iconColor(name: []const u8) u32 {
    var h: u32 = 0x811c9dc5;
    for (name) |b| h = (h ^ b) *% 0x01000193;
    const c = ICON_COLORS[h % ICON_COLORS.len];
    assert(c <= 0xffffff);
    return c;
}

test {
    // A test binary that links `config` references its Lua exports (see entity/tool).
    std.testing.refAllDecls(@import("../../entity/config/config.zig").Config);
    _ = page;
    _ = @import("test_store.zig");
}
