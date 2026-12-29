//! The store's package page under `dialog.store.detail` (marketplace mockups 4 and 7): the head
//! (big icon, name and version, the publisher line, the summary, the core install strip), the page
//! tabs, the picked section (Details, Settings, Permissions, Agent tools, Changelog; a theme's
//! Preview, Tokens, Variants) and the side column (pricing, categories, permissions with the new
//! ones marked, agent tools, more info). Pure; texts in the scratch arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const store = @import("../../entity/store/store.zig");
const signed = @import("../../entity/signed/signed.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const rec = @import("../editor/contribution.zig").records;
const v = @import("store.zig");

const cmd = store.view;
const Store = cmd.Store;
const Item = store.items.Item;
const Error = v.Error;
const label = v.label;
const panel = v.panel;

/// The side column's id.
const SIDE = "dialog.store.d.side";
/// The section column's id.
const MAIN = "dialog.store.d.main";

/// Package `it`'s page: the head, the core strip, the page tabs, the section and the side.
pub fn packagePage(
    w: *Writer,
    in: v.Inputs,
    it: *const Item,
    a: Allocator,
) Error!void {
    assert(it.name.len > 0);
    const start = w.end;
    const s = in.s;
    try head(w, s, it, a);
    try strip(w, in, it, a);
    if (in.dyn) |d| try provides(w, d, it, a);
    const theme = it.kind == .theme;
    const pages: []const [2][]const u8 = if (theme) &cmd.THEME_PAGES else &cmd.PLUGIN_PAGES;
    const shown = try pageTabs(w, pages, s.view.page);
    try panel(w, "dialog.store.d.body", "dialog.store.detail", "store-d-body");
    try panel(w, MAIN, "dialog.store.d.body", "store-d-main");
    try panel(w, SIDE, "dialog.store.d.body", "store-d-side");
    try sectionOf(w, s, it, shown, a);
    if (theme) try themeSide(w, it, a) else try pluginSide(w, it, a);
    // The last row, under the taller of the two columns: the scroll range ends at it.
    try panel(w, "dialog.store.d.end", "dialog.store.detail", "store-d-end");
    assert(w.end > start);
}

/// What a tile and a page call item `it`: a bundled theme's name, a theme package's name in
/// words, else the package name.
pub fn title(a: Allocator, it: *const Item) Allocator.Error![]const u8 {
    if (it.have == .builtin and it.theme != null) {
        if (store.items.bundledTitle(it.theme.?)) |name| return name;
    }
    if (it.kind != .theme) return it.name;
    // `solarized-dark` → `Solarized Dark`, as the mockups title a theme.
    const out = try a.dupe(u8, it.name);
    var up = true;
    for (out) |*c| {
        if (c.* == '-') c.* = ' ' else if (up) c.* = std.ascii.toUpper(c.*);
        up = c.* == ' ';
    }
    return out;
}

/// The page tabs under the head, `on` (else the first) checked; returns the word shown.
fn pageTabs(w: *Writer, pages: []const [2][]const u8, on: []const u8) Error![]const u8 {
    assert(pages.len > 0);
    var shown = pages[0][0];
    for (pages) |p| if (std.mem.eql(u8, p[0], on)) {
        shown = p[0];
    };
    // A strip: with more tabs than room it scrolls (`view/gui/strip.zig`).
    try rec.node(w, "dialog.store.d.tabs", "tabs", "dialog.store.detail");
    try rec.attr(w, "style", "store-ptabs");
    for (pages) |p| {
        try w.print("node dialog.store.page.{s} button\n  parent dialog.store.d.tabs\n", .{p[0]});
        try rec.attr(w, "label", p[1]);
        try w.print("  command store.page.{s}\n  checked {d}\n  style store-ptab\n", .{
            p[0], @intFromBool(std.mem.eql(u8, p[0], shown)),
        });
    }
    try panel(w, "dialog.store.d.rule", "dialog.store.detail", "store-ptabrule");
    return shown;
}

/// The head: the big icon, name and version, the publisher line, the summary.
fn head(w: *Writer, s: *const Store, it: *const Item, a: Allocator) Error!void {
    const theme = it.kind == .theme;
    try panel(w, "dialog.store.d.head", "dialog.store.detail", "store-d-head");
    const icon = "store.c.dialog-store-d-icon";
    const face = try v.faceOf(a, it);
    try v.colorStyle(w, icon, "store-icon-big", face.bg, theme);
    const box = [2][]const u8{ "dialog.store.d.icon", "dialog.store.d.head" };
    try v.iconNode(w, s, a, box, face.letters, icon, it.shown.icon);
    try panel(w, "dialog.store.d.titles", "dialog.store.d.head", "store-d-titles");
    try panel(w, "dialog.store.d.title", "dialog.store.d.titles", "store-line");
    try label(w, "dialog.store.d.name", "dialog.store.d.title", try title(a, it), "store-d-name");
    const ver = try versionLine(a, it);
    if (ver.len > 0) try label(w, "dialog.store.d.ver", "dialog.store.d.title", ver, "store-d-ver");
    try panel(w, "dialog.store.d.meta", "dialog.store.d.titles", "store-d-metarow");
    try publisherLine(w, it, a);
    // Prose, which breaks a line where a narrow window ends.
    try rec.node(w, "dialog.store.d.summary", "prose", "dialog.store.d.titles");
    try rec.attr(w, "value", try store.inert(a, it.summary));
    try rec.attr(w, "style", "store-d-summary");
}

/// The version beside the name: the installed one (→ the update), else the index's latest.
fn versionLine(a: Allocator, it: *const Item) Allocator.Error![]const u8 {
    return switch (it.have) {
        .store => |x| if (it.update) |u| try std.fmt.allocPrint(a, "{s} → {s}", .{ x, u }) else x,
        .builtin => if (it.builtin_version.len > 0)
            try std.fmt.allocPrint(a, "{s}, built-in", .{it.builtin_version})
        else if (it.latest != null and it.latest.?.len > 0)
            try std.fmt.allocPrint(a, "built-in (index lists {s})", .{it.latest.?})
        else
            "built-in",
        else => it.latest orelse "",
    };
}

/// The publisher line: the name, ✓ verified, installs, the licence.
fn publisherLine(w: *Writer, it: *const Item, a: Allocator) Error!void {
    const row = "dialog.store.d.meta";
    try label(w, "dialog.store.d.pub", row, it.publisher, "store-d-meta");
    if (v.trusted(it)) {
        try w.writeAll("node dialog.store.d.vicon button\n  parent dialog.store.d.meta\n" ++
            "  label \"verified publisher\"\n  icon \"" ++ v.VERIFIED ++ "\"\n  style store-d-vicon\n");
        try label(w, "dialog.store.d.verified", row, "verified", "store-d-verified");
    }
    if (it.shown.installs > 0) {
        try panel(w, "dialog.store.d.sep.0", row, "store-d-sep");
        try label(w, "dialog.store.d.dl", row, try v.installs(a, it.shown.installs), "store-d-meta");
        try rec.attr(w, "icon", v.DOWNLOAD);
    }
    const spdx = if (std.mem.startsWith(u8, it.license, "LicenseRef-")) it.license[11..] else it.license;
    const lic = if (spdx.len == 0 and it.have == .builtin) "Built into Schemify" else spdx;
    if (lic.len == 0) return;
    try panel(w, "dialog.store.d.sep.1", row, "store-d-sep");
    try label(w, "dialog.store.d.lic", row, lic, "store-d-lic");
}

/// The core install strip: one button per action the package's state allows. In the preview
/// catalogue every button but the local ones is greyed.
fn strip(w: *Writer, in: v.Inputs, it: *const Item, a: Allocator) Error!void {
    const s = in.s;
    try panel(w, "core.store.strip", "dialog.store.d.titles", "core.strip");
    if (it.private.len > 0) return privateStrip(w, s, it, a);
    const entry = it.entry;
    switch (it.have) {
        .no => if (entry != null and it.kind != .pdk) try core(w, s, "core.store.install", "Install"),
        .store => |ver| {
            if (it.update) |u| try core(w, s, "core.store.update", try v.cat(a, "Update to ", u));
            if (entry) |en| if (en.before(ver)) |r| {
                const t = try std.fmt.allocPrint(a, "Roll back to {f}", .{r.version});
                try core(w, s, "core.store.rollback", t);
            };
            try core(w, s, "core.store.uninstall", "Uninstall");
            if (it.canDisable()) try onOff(w, s, it);
        },
        .builtin => |on| if (it.kind == .theme) {
            try useTheme(w, in.theme, it);
        } else if (!it.always) {
            const turn = if (on) "core.store.disable" else "core.store.enable";
            try core(w, s, turn, if (on) "Disable" else "Enable");
        },
        .hand => if (it.canDisable()) try onOff(w, s, it),
    }
    const note: []const u8 = switch (it.have) {
        .hand => "Installed by your init.lua",
        .builtin => |on| if (it.always)
            "Part of Schemify"
        else if (it.kind == .theme)
            (if (on) "Bundled with Schemify" else "Turned off by your init.lua")
        else if (on)
            "Built-in"
        else
            "Built-in, turned off",
        .no, .store => "",
    };
    if (note.len == 0) return;
    try w.writeAll("node core.store.note label\n  parent core.store.strip\n  label ");
    try rec.quote(w, note);
    try w.writeAll("\n  style core.store.note\n");
}

/// The button that gives the window the theme of `it`; `now` is the id of the one it has.
fn useTheme(w: *Writer, now: []const u8, it: *const Item) Error!void {
    assert(it.kind == .theme);
    if (!it.have.installed()) return;
    const on = std.mem.eql(u8, now, it.theme orelse return);
    try w.writeAll("node dialog.store.d.use button\n  parent core.store.strip\n");
    try rec.attr(w, "label", if (on) "In use" else "Use this theme");
    try w.print("  command store.preview\n  disabled {d}\n", .{@intFromBool(on)});
    try w.writeAll("  style core.store.primary\n");
}

/// What a capability of the core does, as a page says it: "Runs layout checks".
fn capDoes(cap: []const u8) []const u8 {
    const does = [_][2][]const u8{
        .{ "layout.check", "runs the layout checks" },
        .{ "layout.view", "opens the layout viewer" },
        .{ "layout.compare", "compares layouts" },
        .{ "pdk.fetch", "downloads PDKs" },
        .{ "pdk.models", "converts PDK models" },
        .{ "pdk.scan", "reads a remote PDK" },
        .{ "pdk.remote_models", "copies a remote PDK's models" },
        .{ "pdk.import_kit", "imports PDK symbols" },
        .{ "pdk.export_xschem", "exports to xschem" },
        .{ "pdk.export_virtuoso", "exports to Virtuoso" },
        .{ "netlist.emit", "writes the netlists" },
        .{ "netlist.translate", "translates netlists" },
        .{ "netlist.to_script", "turns netlists into scripts" },
        .{ "netlist.read", "reads netlists" },
        .{ "sim.catalogue", "lists the simulators" },
        .{ "sim.run", "runs scripted simulations" },
        .{ "draw", "draws schematics from netlists" },
        .{ "script.run", "runs the project's scripts" },
    };
    assert(cap.len > 0);
    for (does) |d| if (eql(d[0], cap)) return d[1];
    return cap;
}

/// A core line per capability that this package and another both provide: who answers, and the
/// button that makes it this one.
fn provides(w: *Writer, d: *const toolcenter.Dynamic, it: *const Item, a: Allocator) Error!void {
    assert(it.name.len > 0);
    for (toolcenter.row.CAPABILITIES) |cap| {
        const does = capDoes(cap);
        const all = try d.providers(a, cap);
        if (all.len < 2) continue;
        const mine = for (all) |id| {
            if (eql(d.whoOf(id).name, it.name)) break id;
        } else continue;
        const used = d.provider(cap).?.source.package;
        const row = try v.cat(a, "core.store.provides.", cap);
        try panel(w, row, "dialog.store.d.titles", "core.strip");
        const text = if (used == mine)
            try std.fmt.allocPrint(a, "This plugin {s}; {d} plugins can", .{ does, all.len })
        else
            try std.mem.concat(a, u8, &.{ d.whoOf(used).name, " ", does, "; this one can too" });
        // The button first: it stays in sight when the text is cut.
        if (used != mine) {
            // A command's suffix holds no dot: `layout-check`.
            const id = try std.fmt.allocPrint(a, "core.store.provide.{s}", .{cap});
            std.mem.replaceScalar(u8, id["core.store.provide.".len..], '.', '-');
            try rec.node(w, id, "button", row);
            try rec.attr(w, "label", "Use this plugin");
            try w.print("  command {s}\n  style core.store.button\n", .{id});
        }
        try label(w, try v.cat(a, row, ".who"), row, text, "core.store.note");
    }
}

/// Disable of an installed plugin, or Enable of one turned off.
fn onOff(w: *Writer, s: *const Store, it: *const Item) Error!void {
    assert(it.canDisable());
    switch (it.power) {
        .on => try core(w, s, "core.store.disable", "Disable"),
        .off => try core(w, s, "core.store.enable", "Enable"),
    }
}

/// The strip of a package from a file or git, or of a bundle: where it came from (a
/// bundle's members too), its update and its removal.
fn privateStrip(w: *Writer, s: *const Store, it: *const Item, a: Allocator) Error!void {
    if (it.bundle) {
        try core(w, s, "core.store.bundle_update", "Update bundle");
    } else if (it.update) |u| try core(w, s, "core.store.update", try v.cat(a, "Update to ", u));
    try core(w, s, "core.store.uninstall", if (it.bundle) "Uninstall bundle" else "Uninstall");
    if (it.canDisable()) try onOff(w, s, it);
    var lines = std.mem.splitScalar(u8, it.private, '\n');
    var i: usize = 0;
    while (lines.next()) |l| : (i += 1) {
        const id = try std.fmt.allocPrint(a, "core.store.note.{d}", .{i});
        try label(w, id, "core.store.strip", l, "core.store.note");
    }
}

/// One core button of the strip, running its own command; greyed in the preview catalogue
/// unless it acts on this machine only.
fn core(w: *Writer, s: *const cmd.Store, id: []const u8, text: []const u8) Error!void {
    assert(std.mem.startsWith(u8, id, "core.store."));
    const quiet = std.mem.eql(u8, id, "core.store.rollback") or
        std.mem.eql(u8, id, "core.store.uninstall") or std.mem.eql(u8, id, "core.store.disable");
    try w.print("node {s} button\n  parent core.store.strip\n  label ", .{id});
    try rec.quote(w, text);
    try w.print("\n  command {s}\n  style {s}\n", .{ id, if (quiet) "core.store.button" else "core.store.primary" });
    // A private package's buttons read its own location, never the index.
    const own = if (s.picked()) |it| it.private.len > 0 else false;
    const local = quiet or own or std.mem.eql(u8, id, "core.store.enable");
    if (s.list == .preview and !local) try w.writeAll("  disabled 1\n  tooltip \"" ++ cmd.NOT_LIVE ++ "\"\n");
}

/// The picked section `page` in the main column.
fn sectionOf(w: *Writer, s: *const Store, it: *const Item, page: []const u8, a: Allocator) Error!void {
    const entry = it.entry;
    const rel: ?*const store.Release = if (entry) |en| &en.releases[0] else null;
    if (eql(page, "tokens")) {
        for (it.shown.tokens, 0..) |tk, k| try swatchRow(w, a, try std.fmt.allocPrint(a, "dialog.store.d.tok.{d}", .{k}), MAIN, tk);
        if (it.shown.tokens.len > 0) return;
    }
    var md: std.Io.Writer.Allocating = .init(a);
    const m = &md.writer;
    if (eql(page, "tokens")) {
        try m.writeAll("*It lists no colours.*");
    } else if (eql(page, "variants")) {
        for (it.shown.variants) |x| try m.print("- {s}\n", .{x});
        if (it.shown.variants.len == 0) try m.writeAll("*No variants.*");
    } else if (eql(page, "settings")) {
        try m.writeAll(if (it.have.installed()) "*It has no settings.*" else "*Settings appear after install.*");
    } else if (eql(page, "permissions")) {
        const rows = try pageGrants(a, it);
        for (rows) |g| try m.print("`{s}` {s}{s}\n\n", .{ g.word, g.reason, if (g.new) "  **new**" else "" });
        if (rows.len == 0) try m.writeAll("*It asks for nothing.*");
    } else if (eql(page, "tools")) {
        const tools = if (rel) |r| r.tools else &.{};
        for (tools) |t| try m.print("- `{s}`  {s}\n", .{ t.name, t.description });
        if (tools.len == 0) try m.writeAll("*It adds no agent tools.*");
    } else if (eql(page, "changelog")) {
        if (eql(s.page_name, it.name) and s.page_log.len > 0) {
            try m.writeAll(s.page_log);
        } else try changelog(m, entry);
    } else {
        const has = eql(s.page_name, it.name);
        const readme = entry != null and entry.?.readme != null;
        try shownImage(m, s, "banner", it.shown.banner);
        try m.writeAll(if (has and s.page_md.len > 0) s.page_md else if (readme and !has)
            "*Loading the README…*"
        else
            "*No README.*");
        for (it.shown.screenshots) |x| {
            try m.writeAll("\n\n");
            try shownImage(m, s, x.caption, x.media);
            if (x.caption.len > 0) try m.print("*{s}*\n", .{x.caption});
        }
    }
    try rec.node(w, "dialog.store.d.readme", "prose", MAIN);
    try rec.attr(w, "value", md.written());
    try rec.attr(w, "style", "store-d-readme");
}

/// A listed image line (`![alt](media key)`) for `media` once the session fetched it.
fn shownImage(m: *Writer, s: *const Store, alt: []const u8, media: ?store.Media) Writer.Error!void {
    const x = media orelse return;
    const key = store.mediaKey(&x);
    if (!v.fetched(s, &key)) return;
    try m.print("![{s}]({s})\n\n", .{ alt, &key });
}

/// Entry `e`'s releases newest first, with their day and grants.
fn changelog(m: *Writer, entry: ?*const store.Entry) Writer.Error!void {
    const en = entry orelse return m.writeAll("*Not in the store index.*");
    for (en.releases) |r| {
        try m.print("### {f}", .{r.version});
        if (r.asset) |x| try m.print(" — {s}", .{&signed.ymd(x.day)});
        try m.writeAll("\n\nAsks for ");
        for (r.grants, 0..) |g, i| try m.print("{s}`{s}`", .{ if (i > 0) ", " else "", g.word });
        if (r.grants.len == 0) try m.writeAll("nothing");
        try m.writeAll(".\n\n");
    }
}

const Grant = struct { word: []const u8, reason: []const u8, new: bool };

/// The grants a page lists: the installed spec's, plus what the newest release asks that it
/// lacks (marked new); not installed, the newest release's.
fn pageGrants(a: Allocator, it: *const Item) Allocator.Error![]const Grant {
    var out: std.ArrayList(Grant) = .empty;
    const rel = it.grants();
    for (it.granted) |g| {
        const reason = for (rel) |r| {
            if (eql(r.word, g)) break r.reason;
        } else "";
        try out.append(a, .{ .word = g, .reason = reason, .new = false });
    }
    const spec = it.have == .store;
    for (rel) |g| {
        const known = for (out.items) |o| {
            if (eql(o.word, g.word)) break true;
        } else false;
        if (!known) try out.append(a, .{ .word = g.word, .reason = g.reason, .new = spec });
    }
    assert(out.items.len <= store.GRANTS_MAX * 2);
    return out.items;
}

/// A plugin's side column.
fn pluginSide(w: *Writer, it: *const Item, a: Allocator) Error!void {
    if (it.categories.len > 0) {
        try side(w, "cat", "Categories");
        try chips(w, a, "dialog.store.f.cat", it.categories, "store-chip-s");
    }
    try side(w, "perm", "Permissions");
    const grants = try pageGrants(a, it);
    if (grants.len == 0) try label(w, "dialog.store.f.perm.none", SIDE, "none", "store-v");
    const words = try a.alloc([]const u8, grants.len);
    for (words, grants) |*x, g| x.* = if (g.new) try v.cat(a, g.word, " new") else g.word;
    try chips(w, a, "dialog.store.f.perm", words, "store-grant");
    const en = it.entry orelse return;
    const r = &en.releases[0];
    if (r.tools.len > 0) {
        try side(w, "tools", "Agent tools");
        const names = try a.alloc([]const u8, r.tools.len);
        for (names, r.tools) |*x, t| x.* = t.name;
        try chips(w, a, "dialog.store.f.tools", names, "store-chip-s");
    }
    try side(w, "info", "More info");
    if (r.asset) |x| {
        const what = if (it.kind == .theme) "records" else "wasm";
        try kv(w, a, "dialog.store.f.info.size", "Size", try std.fmt.allocPrint(a, "{d} KB {s}", .{ (x.bytes + 1023) / 1024, what }));
    }
    const key, const pin = switch (r.fetch) {
        .url => |u| .{ "sha256", try a.dupe(u8, &std.fmt.bytesToHex(u.sha256, .lower)) },
        .git => |g| .{ "commit", g.commit },
    };
    const short = if (pin.len > 8) try std.fmt.allocPrint(a, "{s}…{s}", .{ pin[0..4], pin[pin.len - 4 ..] }) else pin;
    try kv(w, a, "dialog.store.f.info.pin", key, short);
    if (r.asset) |x| try kv(w, a, "dialog.store.f.info.day", "Updated", &signed.ymd(x.day));
}

/// A theme's side column: its includes, variants and tokens (nothing when it has none).
fn themeSide(w: *Writer, it: *const Item, a: Allocator) Error!void {
    if (it.shown.includes.len > 0) {
        try side(w, "inc", "Includes");
        try chips(w, a, "dialog.store.f.inc", it.shown.includes, "store-chip-s");
    }
    if (it.shown.variants.len > 0) {
        try side(w, "var", "Variants");
        try chips(w, a, "dialog.store.f.var", it.shown.variants, "store-chip-s");
    }
    if (it.shown.tokens.len == 0) return;
    try side(w, "tok", "Tokens");
    for (it.shown.tokens, 0..) |tk, k| try swatchRow(w, a, try std.fmt.allocPrint(a, "dialog.store.f.tok.{d}", .{k}), SIDE, tk);
}

/// A side-column section title.
fn side(w: *Writer, id: []const u8, text: []const u8) Error!void {
    assert(id.len > 0 and text.len > 0);
    try w.print("node dialog.store.f.{s} label\n  parent " ++ SIDE ++ "\n", .{id});
    try rec.attr(w, "label", text);
    try rec.attr(w, "style", "store-f-title");
    try w.print("node dialog.store.r.{s} panel\n  parent " ++ SIDE ++ "\n  style store-f-rule\n", .{id});
}

/// `words` as chips `<id>.<k>` in rows that fit the side column.
fn chips(w: *Writer, a: Allocator, id: []const u8, words: []const []const u8, style: []const u8) Error!void {
    // ponytail: widths estimated at 7 px a character; measure when a chip wraps wrong.
    const ROW_PX = 250;
    var row: usize = 0;
    var used: usize = ROW_PX;
    for (words, 0..) |word, k| {
        const px = 7 * word.len + 19;
        if (used + px > ROW_PX) {
            row += 1;
            used = 0;
            try panel(w, try std.fmt.allocPrint(a, "{s}-row{d}", .{ id, row }), SIDE, "store-chiprow");
        }
        used += px;
        const parent = try std.fmt.allocPrint(a, "{s}-row{d}", .{ id, row });
        try label(w, try std.fmt.allocPrint(a, "{s}.{d}", .{ id, k }), parent, word, style);
    }
    assert(row <= words.len);
}

/// A key/value row of the side column.
fn kv(w: *Writer, a: Allocator, id: []const u8, key: []const u8, value: []const u8) Error!void {
    assert(id.len > 0 and key.len > 0);
    try panel(w, id, SIDE, "store-kv");
    try label(w, try v.cat(a, id, ".k"), id, key, "store-k");
    try label(w, try v.cat(a, id, ".v"), id, value, "store-v");
}

/// A token row: its name, a swatch of its colour, its hex.
fn swatchRow(w: *Writer, a: Allocator, id: []const u8, parent: []const u8, tk: store.Token) Error!void {
    assert(tk.rgb <= 0xffffff);
    try panel(w, id, parent, "store-kv");
    try label(w, try v.cat(a, id, ".k"), id, tk.name, "store-k-mono");
    const style = try std.mem.replaceOwned(u8, a, try v.cat(a, "store.c.", id), "dialog.", "dialog-");
    const dashed = try std.mem.replaceOwned(u8, a, style["store.c.".len..], ".", "-");
    const name = try v.cat(a, "store.c.", dashed);
    try v.colorStyle(w, name, "store-swatch", tk.rgb, false);
    try label(w, try v.cat(a, id, ".sw"), id, "", name);
    try label(w, try v.cat(a, id, ".v"), id, try std.fmt.allocPrint(a, "#{x:0>6}", .{tk.rgb}), "store-v-mono");
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
