//! A started package's marketplace tab, as far as it is core's: the tabs of the installed packages
//! in the strip, the frame a package's page shows in (the whole width under the strip), the strip
//! over it that says whose page it is, and the slots the page left room for. The page itself is
//! the package's records (`store.tab`), composed as a package's; every node here that installs,
//! starts or decides something is a `core.` node, which no package can write.
//!
//! Pure: reads the store's tables, writes records. The only errors are the writer's and the
//! scratch arena's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const config = @import("../../entity/config/config.zig");
const store = @import("../../entity/store/store.zig");
const rec = @import("../editor/contribution.zig").records;
const base = @import("store.zig");
const layout_forms = @import("layout_forms.zig");
const sim_forms = @import("sim_forms.zig");

const view = store.view;
const Store = view.Store;
const PackTab = view.PackTab;
const Offer = view.Offer;
const Error = base.Error;
const label = rec.label;
const panel = rec.panel;

const NOT_OURS = "Not part of Schemify";
const CLOSE = "M4 4 L12 12 M12 4 L4 12";

/// The tabs: the app's own, then the installed packages' in their order, the one that shows
/// checked. One line (`view/gui/strip.zig` scrolls it). On the list of themes, which is no tab, the
/// way back.
pub fn strip(w: *Writer, s: *const Store, a: Allocator) Error!void {
    const row = "core.store.tabs";
    const shown = s.packTab();
    try rec.node(w, row, "tabs", "dialog.store.top");
    try w.writeAll("  order -1\n  style core.store.tabs\n");
    if (s.view.tab == .theme) {
        try w.writeAll("set dialog.store.title label THEMES\n");
        const settings = s.back == .settings;
        const where = if (settings) "view.settings.appearance" else "store.tab.plugin";
        const text = if (settings) "‹ Settings" else "‹ Marketplace";
        return tabNode(w, "core.store.back", text, where, false);
    }
    for (TITLES) |t| {
        // The two a plugin draws go with it, unless one is open: it says why it is empty.
        const drawn = t[0] == .sim or t[0] == .layout;
        if (drawn and s.rackOf(t[0]) == null and t[0] != s.view.tab) continue;
        const id = try rec.fmt(a, "core.store.tab.{s}", .{t[0].word()});
        const command = try rec.fmt(a, "store.tab.{s}", .{t[0].word()});
        try tabNode(w, id, t[1], command, t[0] == s.view.tab);
    }
    var n: usize = 0;
    for (s.tabs) |*t| if (!t.shipped) {
        // Past the eighth a tab opens from its package's page.
        if (n == view.PACK_TABS_MAX) break;
        n += 1;
        const id = try rec.fmt(a, "core.store.tab.pack-{s}", .{t.key});
        const command = try rec.fmt(a, "store.tab.pack-{s}", .{t.key});
        try tabNode(w, id, t.title, command, shown == t);
    };
    assert(n <= s.tabs.len);
}

/// The app's own tabs. Themes are no tab: Settings and the View menu open their list.
const TITLES = [_]struct { view.Tab, []const u8 }{
    .{ .plugin, "Plugins" }, .{ .sim, "Simulators" }, .{ .layout, "Layout" }, .{ .pdk, "PDKs" },
};

fn tabNode(
    w: *Writer,
    id: []const u8,
    text: []const u8,
    command: []const u8,
    on: bool,
) Error!void {
    assert(std.mem.startsWith(u8, id, "core.store."));
    try rec.node(w, id, "tab", "core.store.tabs");
    try rec.attr(w, "label", text);
    try rec.attr(w, "command", command);
    try w.print("  checked {d}\n  style core.store.tab\n", .{@intFromBool(on)});
}

/// A page over the whole width in place of the lists: its nodes go under `store.tab.MOUNT`.
pub fn open(w: *Writer) Error!void {
    for ([_][]const u8{ "main", "edge", "filter", "search", "note" }) |part| {
        try w.print("remove dialog.store.{s}\n", .{part});
    }
    try w.writeAll("set dialog.store.side style store-side-page\n");
    try rec.node(w, "dialog.store.page.x", "button", "dialog.store.head");
    try w.writeAll("  label Close\n  command store.close\n  tooltip \"Close (Escape)\"\n" ++
        "  icon \"" ++ CLOSE ++ "\"\n  style settings-x\n");
    try panel(w, store.tab.MOUNT, "dialog.store.list", "tab-page");
}

/// The frame of package `t`'s page in place of the lists, its strip, and its slots.
pub fn page(w: *Writer, s: *const Store, t: *const PackTab, a: Allocator) Error!void {
    assert(t.key.len > 0);
    try open(w);
    try says(w, t, a);
    if (t.body.text.len == 0) {
        const why = if (t.refused.len > 0) "This page cannot be shown." else "Nothing here yet.";
        try label(w, "dialog.store.page.none", store.tab.MOUNT, why, "tab-muted");
    }
    for (t.body.slots) |slot| switch (slot.kind) {
        .program => try programSlot(w, s, t, slot, a),
        .state => try stateSlot(w, s, t, slot, a),
        .choose => if (std.mem.eql(u8, slot.arg, "layout")) {
            try layout_forms.checks(w, s, slot.node, a);
        } else if (!std.mem.eql(u8, slot.node, store.tab.MENU)) {
            try sim_forms.choose(w, s, slot.node, a);
        },
        .add => if (std.mem.eql(u8, slot.arg, "layout"))
            try layout_forms.add(w, s, slot.node, a)
        else
            try sim_forms.add(w, s, slot.node, a),
    };
    // The last row, under the page: the scroll range ends at it.
    try panel(w, "dialog.store.page.end", store.tab.MOUNT, "store-d-end");
}

/// The core strip: whose page this is, what stopped, and what the person can do about it.
fn says(w: *Writer, t: *const PackTab, a: Allocator) Error!void {
    assert(t.title.len > 0);
    if (t.shipped and t.fault.len + t.refused.len == 0) return; // a page of the app's own
    const row = "core.tab.strip";
    try panel(w, row, "dialog.store.top", "core.tab-strip");
    const who = if (t.shipped)
        "A page of Schemify's own"
    else if (t.publisher.len > 0)
        try rec.fmt(a, "From the plugin {s} by {s}{s}. " ++ NOT_OURS, .{
            t.item, t.publisher, if (t.verified) " (verified publisher)" else "",
        })
    else
        try rec.fmt(a, "From the plugin {s}, publisher not verified. " ++ NOT_OURS, .{t.item});
    try label(w, "core.tab.who", row, who, "core.tab-who");
    try panel(w, "core.tab.spacer", row, "core.tab-spacer");
    if (t.fault.len > 0) {
        try coreButton(w, "core.tab.restart", row, "Restart", "core.tab.restart", false);
    }
    const off = "core.tab.disable";
    if (!t.shipped) try coreButton(w, off, row, "Disable", off, false);
    const more: []const u8 = if (t.fault.len > 0)
        try rec.fmt(a, "It stopped: {s}. This is the page it had.", .{t.fault})
    else if (t.refused.len > 0)
        try rec.fmt(a, "Its new page was refused ({s}). This is the one before.", .{t.refused})
    else if (t.drawn == .late)
        try rec.fmt(a, "Waiting for {s}. This is the page it came with.", .{t.item})
    else
        "";
    if (more.len == 0) return;
    try label(w, "core.tab.more", "dialog.store.top", more, "core.tab-more");
}

/// A button of core's own.
pub fn coreButton(
    w: *Writer,
    id: []const u8,
    parent: []const u8,
    text: []const u8,
    command: []const u8,
    primary: bool,
) Error!void {
    assert(std.mem.startsWith(u8, id, "core."));
    try rec.node(w, id, "button", parent);
    try rec.attr(w, "label", text);
    try w.print("  command {s}\n  style {s}\n", .{
        command, if (primary) "core.slot-primary" else "core.slot-button",
    });
}

// ---- slots ----

/// The offer a slot of `t` names: a program of the same package only.
fn offerOf(s: *const Store, t: *const PackTab, id: []const u8) ?*const Offer {
    for (s.offers) |*o| {
        if (std.mem.eql(u8, o.row.id, id) and std.mem.eql(u8, o.package, t.package)) return o;
    }
    return null;
}

/// A few words: where the program is.
fn stateSlot(
    w: *Writer,
    s: *const Store,
    t: *const PackTab,
    slot: store.tab.Slot,
    a: Allocator,
) Error!void {
    const o = offerOf(s, t, slot.arg) orelse return missing(w, slot, a);
    const id = try rec.fmt(a, "core.program.state.{s}", .{o.row.id});
    // A row keeps the words whole: a stretched label is cut to the width it had.
    const row = try rec.fmt(a, "{s}.row", .{id});
    try panel(w, row, slot.node, "core.slot-row");
    const c = &s.checked;
    const failed = c.result == .fails and c.host.len == 0 and std.mem.eql(u8, c.name, o.row.id);
    if (failed and o.own.len > 0) {
        return label(w, id, row, "Your own, check failed", "core.slot-bad");
    }
    try label(w, id, row, try o.state(a), if (o.usable()) "core.slot-here" else "core.slot-away");
}

/// A slot that names no program of its package.
fn missing(w: *Writer, slot: store.tab.Slot, a: Allocator) Error!void {
    const id = try rec.fmt(a, "core.slot.{s}", .{slot.node});
    const text = try rec.fmt(a, "This package offers no program `{s}`", .{slot.arg});
    try label(w, id, slot.node, text, "core.slot-away");
}

/// One program: where it is, Install or what stands for it, Remove, the person's own path or host.
fn programSlot(
    w: *Writer,
    s: *const Store,
    t: *const PackTab,
    slot: store.tab.Slot,
    a: Allocator,
) Error!void {
    const o = offerOf(s, t, slot.arg) orelse return missing(w, slot, a);
    const id = o.row.id;
    assert(id.len > 0);
    const box = try rec.fmt(a, "core.program.box.{s}", .{id});
    try panel(w, box, slot.node, "core.slot");
    const top = try rec.fmt(a, "core.program.top.{s}", .{id});
    try panel(w, top, box, "core.slot-row");
    const runs = std.mem.eql(u8, s.progress.id, id);
    if (runs) {
        const said = try rec.fmt(a, "core.program.runs.{s}", .{id});
        try label(w, said, top, s.progress.text, "core.slot-text");
        try coreButton(w, "core.program.cancel", top, "Cancel", "core.program.cancel", false);
    } else try slotButtons(w, s, o, top, a);
    const shows = std.mem.eql(u8, s.output.id, id);
    if (runs or o.log) {
        const b = try rec.fmt(a, "core.program.log.{s}", .{id});
        try coreButton(w, b, top, if (shows) "Hide output" else "Show output", b, false);
    }
    if (std.mem.eql(u8, s.output.failed, id) and !runs) {
        const bad = try rec.fmt(a, "core.program.failed.{s}", .{id});
        const why = try rec.fmt(a, "It did not work: {s}", .{s.output.why});
        try label(w, bad, box, why, "core.slot-bad");
        try rec.attr(w, "tooltip", why);
    }
    if (shows) try outputOf(w, s, box);
    try facts(w, o, box, a);
    for (s.sims.rows, 0..) |r, i| {
        if (r.host.len == 0 or !std.mem.eql(u8, r.name, id)) continue;
        const line = try rec.fmt(a, "core.program.host.{d}", .{i});
        try panel(w, line, box, "core.slot-row");
        const path = if (r.path.len > 0) r.path else r.program;
        const text = try rec.fmt(a, "On {s}: {s}", .{ r.host, path });
        try label(w, try rec.fmt(a, "{s}.t", .{line}), line, text, "core.slot-text");
        const edit = try rec.fmt(a, "core.program.host.edit.{d}", .{i});
        try coreButton(w, edit, line, "Change", "sim.form", false);
    }
    if (s.form_for == .known and std.mem.eql(u8, s.field(.kind), id)) {
        try sim_forms.known(w, s, o, box, a);
    }
}

/// The buttons of a program nothing runs for: Install, its page, which copy, Remove, one's own.
fn slotButtons(w: *Writer, s: *const Store, o: *const Offer, top: []const u8, a: Allocator) !void {
    const id = o.row.id;
    assert(id.len > 0);
    assert(!std.mem.eql(u8, s.progress.id, id));
    const off = s.progress.id.len > 0;
    if (try installText(a, o)) |text| {
        const b = try rec.fmt(a, "core.program.install.{s}", .{id});
        try coreButton(w, b, top, text, b, o.found.len + o.own.len == 0);
        if (off) try w.writeAll("  disabled 1\n");
    }
    if (o.page() != null and o.installed.len == 0) {
        const b = try rec.fmt(a, "core.program.page.{s}", .{id});
        try coreButton(w, b, top, "Download page", b, false);
    }
    if (o.installed.len > 0) {
        if (o.theirs.len > 0 and (o.own.len == 0 or o.runsTheirs())) {
            const b = try rec.fmt(a, "core.program.use.{s}", .{id});
            const text = if (o.runsTheirs()) "Use Schemify's" else "Use yours";
            try coreButton(w, b, top, text, b, false);
            try rec.attr(w, "tooltip", "Which of the two runs; both stay as they are");
        }
        const b = try rec.fmt(a, "core.program.remove.{s}", .{id});
        try coreButton(w, b, top, "Remove", b, false);
        if (off) try w.writeAll("  disabled 1\n");
    }
    // ponytail: only the app's Racks; nothing of core starts an outside package's program yet, so a
    // path of the person's own for it would do nothing.
    if (!o.shipped) return;
    // Neither can a program no setting starts (VerA is given as OpenVAF's).
    if (o.row.sim == null and config.table.SimKind.parse(id) == null) return;
    const own = try rec.fmt(a, "core.program.own.{s}", .{id});
    try coreButton(w, own, top, "Use my own…", "sim.form", false);
    try rec.attr(w, "tooltip", "Name its file here, or an ssh host that has it");
}

/// What the install printed, as text in a box that follows its end (`view/gui/scroll.zig`).
fn outputOf(w: *Writer, s: *const Store, box: []const u8) Error!void {
    assert(s.output.id.len > 0);
    try rec.node(w, "core.program.output", "scroll", box);
    try w.writeAll("  style core.slot-output\n");
    try rec.node(w, "core.program.output.text", "prose", "core.program.output");
    try rec.attr(w, "value", if (s.output.text.len > 0) s.output.text else "Nothing printed yet");
    try w.writeAll("  style core.slot-output-text\n");
}

/// What Install says: the version and how it gets here; null when there is nothing to do.
fn installText(a: Allocator, o: *const Offer) Allocator.Error!?[]const u8 {
    if (o.row.bring.len > 0) return null;
    const way = o.way orelse return if (o.row.home.len > 0) "Open the maker's page" else null;
    if (way.method == .page) return "Download page";
    if (std.mem.eql(u8, o.installed, o.row.release)) return null;
    if (way.method == .build) return "Build for this computer";
    const verb = if (o.installed.len > 0) "Update to" else "Install";
    return try rec.fmt(a, "{s} {s}", .{ verb, o.row.release });
}

/// Which one is in use.
fn inUse(a: Allocator, o: *const Offer) Allocator.Error![]const u8 {
    assert(!o.runsTheirs() or o.theirs.len > 0);
    const before = o.theirs.len > 0 and (o.installed.len == 0 or o.own.len > 0);
    if (before and (o.own.len == 0 or o.runsTheirs())) {
        const v = o.theirs_version;
        if (v.len == 0) return rec.fmt(a, "Using {s} (yours)", .{o.theirs});
        return rec.fmt(a, "Using {s}, version {s} (yours)", .{ o.theirs, v });
    }
    if (o.own.len > 0) return rec.fmt(a, "Using your own: {s}", .{o.own});
    if (o.installed.len > 0 and !o.shipped) {
        return rec.fmt(a, "Installed, version {s}: {s}", .{ o.installed, o.found });
    }
    if (o.installed.len > 0) {
        const built = if (o.way) |x| x.method == .build else false;
        const what = if (built) "build, version" else "copy, version";
        return rec.fmt(a, "Using Schemify's {s} {s}", .{ what, o.installed });
    }
    if (o.row.bring.len == 0) return "Not on this computer yet";
    return "It comes from its maker, under your licence: name its file, or a host that has it";
}

/// Where it is, and what an install would fetch.
fn facts(w: *Writer, o: *const Offer, box: []const u8, a: Allocator) Error!void {
    assert(box.len > 0);
    const at = try inUse(a, o);
    const id = o.row.id;
    try label(w, try rec.fmt(a, "core.program.at.{s}", .{id}), box, at, "core.slot-text");
    try rec.attr(w, "tooltip", at); // whole, where the window is too narrow for it
    const way = o.way orelse return;
    if (way.method == .page or std.mem.eql(u8, o.installed, o.row.release)) return;
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{s} {s}: ", .{ o.row.title, o.row.release });
    const site = way.site();
    try text.appendSlice(a, if (site.len > 0) site else "this computer");
    const mb = (way.bytes + 50_000) / 100_000;
    if (way.bytes > 0) try text.print(a, ", {d}.{d} MB", .{ mb / 10, mb % 10 });
    if (way.method == .build) try text.appendSlice(a, ", built on this computer");
    if (way.needs.len > 0) {
        try text.print(a, " (needs {s})", .{try std.mem.join(a, ", ", way.needs)});
    }
    if (o.row.license.len > 0) try text.print(a, " · {s}", .{o.row.license});
    try label(w, try rec.fmt(a, "core.program.from.{s}", .{id}), box, text.items, "core.slot-note");
    try rec.attr(w, "tooltip", text.items);
}
