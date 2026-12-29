//! The marketplace's PDKs page: the kit this project uses with what simulates and checks it, the
//! open kits on the left, the picked one on the right (its facts, versions, installs and exports),
//! and the person's own: a kit already on this computer, or one that stays on a server. Buttons
//! name what they act on in their node id (`pdk_cmd.zig` reads it).
//!
//! Pure: reads the store's tables, writes records. The only errors are the writer's and the
//! scratch arena's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const store = @import("../../entity/store/store.zig");
const rec = @import("../editor/contribution.zig").records;
const base = @import("store.zig");

const view = store.view;
const Store = view.Store;
const Error = base.Error;
const label = rec.label;
const panel = rec.panel;

/// The prefix of the page's nodes, and the page itself.
const PDK = "dialog.store.pdk.";
const PAGE = store.tab.MOUNT;
const SIDE = PDK ++ "side";
const COL = PDK ++ "col";
/// The version id characters a chip shows (a ciel build id is 40 hex digits), and chips on a row.
const SHORT = 12;
const CHIPS_PER_ROW = 6;
/// Versions shown per family: a family lists a few dozen.
const VERSIONS_SHOWN = 96;

pub fn draw(w: *Writer, s: *const Store, a: Allocator) Error!void {
    const p = &s.pdks;
    assert(p.families.len <= 64);
    try label(w, PDK ++ "title", PAGE, "PDKs", "tab-h1");
    const about = "Where a project's devices, models and rules come from.";
    try label(w, PDK ++ "about", PAGE, about, "tab-muted");
    try inUse(w, s, a);
    const line: []const u8 = if (p.progress.len > 0)
        try rec.fmt(a, "Working: {s}", .{p.progress})
    else if (!p.loaded or p.families.len == 0)
        "Reading the project's PDKs…"
    else
        p.message;
    if (line.len > 0) try label(w, PDK ++ "status", PAGE, line, "tab-text");
    try panel(w, PDK ++ "split", PAGE, "tab-split");
    try panel(w, SIDE, PDK ++ "split", "tab-side");
    try panel(w, COL, PDK ++ "split", "tab-col");
    try label(w, PDK ++ "open.h", SIDE, "OPEN KITS", "tab-group");
    const shown = familyOf(s);
    for (p.families) |f| try tile(w, a, .{
        .id = f.family,
        .name = f.title,
        .state = stateOf(p.installs, f.family),
        .on = std.mem.eql(u8, shown, f.family),
    });
    try label(w, PDK ++ "own.h", SIDE, "YOUR OWN", "tab-group");
    try tile(w, a, .{
        .id = REMOTE,
        .name = "Kits on a server",
        .state = if (p.remotes.len > 0) try rec.fmt(a, "{d}", .{p.remotes.len}) else "",
        .on = std.mem.eql(u8, shown, REMOTE),
    });
    if (std.mem.eql(u8, shown, REMOTE)) return remote(w, s, a);
    for (p.families) |*f| if (std.mem.eql(u8, shown, f.family)) try family(w, s, f, a);
}

/// The word a pick of the server kits' page is.
const REMOTE = "remote";

/// What the page shows: the picked family, else the one in use, else the first.
fn familyOf(s: *const Store) []const u8 {
    const at = std.mem.indexOfScalar(u8, s.pdk_pick, ' ') orelse s.pdk_pick.len;
    if (at > 0) return s.pdk_pick[0..at];
    return s.pdks.used();
}

/// The kit the project uses, and what runs with it: the Simulators' and the Layout page's words.
fn inUse(w: *Writer, s: *const Store, a: Allocator) Error!void {
    const box = PDK ++ "now";
    try panel(w, box, PAGE, "tab-card");
    var name: []const u8 = "This project uses no kit: its devices are the generic ones";
    for (s.pdks.installs) |x| if (x.flags.active) {
        name = try rec.fmt(a, "This project uses {s} {s}", .{
            titleOf(s, x.family), short(x.version),
        });
    };
    for (s.pdks.remotes) |r| if (r.active) {
        name = try rec.fmt(a, "This project uses {s}, on {s}", .{ r.family, r.dest });
    };
    try label(w, PDK ++ "now.n", box, name, "tab-name");
    var runs: std.ArrayList(u8) = .empty;
    if (s.chosen.runs.len > 0) {
        try runs.print(a, "Simulates with {s}: {s}", .{ s.chosen.runs, s.chosen.why });
    } else try runs.appendSlice(a, "Nothing simulates it yet: see Simulators");
    try label(w, PDK ++ "now.s", box, runs.items, "tab-muted");
    var checks: std.ArrayList(u8) = .empty;
    for (s.checks) |c| {
        const how = if (c.ready) c.runs else "nothing yet";
        try checks.print(a, "{s}{s}: {s}", .{
            if (checks.items.len > 0) " · " else "",
            c.title,
            how,
        });
    }
    if (checks.items.len > 0) try label(w, PDK ++ "now.c", box, checks.items, "tab-muted");
}

fn titleOf(s: *const Store, id: []const u8) []const u8 {
    for (s.pdks.families) |f| if (std.mem.eql(u8, f.family, id)) return f.title;
    return id;
}

fn stateOf(all: []const view.PdkInstall, id: []const u8) []const u8 {
    var have = false;
    for (all) |x| if (std.mem.eql(u8, x.family, id)) {
        if (x.flags.active) return "In use";
        have = have or x.flags.complete;
    };
    return if (have) "Installed" else "Not installed";
}

const Tile = struct { id: []const u8, name: []const u8, state: []const u8, on: bool };

fn tile(w: *Writer, a: Allocator, x: Tile) Error!void {
    const id = try rec.fmt(a, PDK ++ "pick.{s}", .{x.id});
    try panel(w, id, SIDE, if (x.on) "tab-item-on" else "tab-item");
    try w.writeAll("  command pdk.local.field\n");
    const text = try rec.fmt(a, "{s}.t", .{id});
    try panel(w, text, id, "tab-tile-text");
    try label(w, try rec.fmt(a, "{s}.n", .{id}), text, x.name, "tab-item-name");
    const here = std.mem.eql(u8, x.state, "In use") or std.mem.eql(u8, x.state, "Installed");
    const style = if (here) "core.slot-here" else "tab-muted";
    if (x.state.len > 0) try label(w, try rec.fmt(a, "{s}.s", .{id}), id, x.state, style);
}

/// The page of one open kit.
fn family(w: *Writer, s: *const Store, f: *const view.PdkFamily, a: Allocator) Error!void {
    assert(f.family.len > 0);
    try label(w, PDK ++ "f.n", COL, f.title, "tab-h1");
    try label(w, PDK ++ "f.m", COL, f.maker, "tab-muted");
    try prose(w, PDK ++ "f.a", COL, f.about, "tab-prose");
    const busy = s.pdks.progress.len > 0;
    try installs(w, s, f.family, busy, a);
    const box = PDK ++ "get";
    try panel(w, box, COL, "tab-card");
    const row = PDK ++ "get.row";
    try panel(w, row, box, "tab-row");
    const at = std.mem.indexOfScalar(u8, s.pdk_pick, ' ') orelse s.pdk_pick.len;
    const typed = s.pdk_pick[@min(at + 1, s.pdk_pick.len)..];
    const version = if (typed.len > 0)
        typed
    else if (f.pinned.len > 0) f.pinned else if (f.versions.len > 0) f.versions[0] else "";
    const have = for (s.pdks.installs) |x| {
        const same = std.mem.eql(u8, x.family, f.family) and std.mem.eql(u8, x.version, version);
        if (same and x.flags.complete) break true;
    } else false;
    if (have) try label(w, PDK ++ "get.have", row, "You have the one picked", "tab-text");
    if (version.len > 0 and !have) {
        const id = try rec.fmt(a, PDK ++ "install.{s}.{s}", .{ f.family, version });
        const text = try rec.fmt(a, "Install {s}", .{short(version)});
        try button(w, id, row, text, "pdk.install", busy);
    }
    if (f.pinned.len == 0) {
        const id = try rec.fmt(a, PDK ++ "list.{s}", .{f.family});
        const text = if (f.versions.len > 0) "Look for newer versions" else "Find its versions";
        try button(w, id, row, text, "pdk.list_remote", busy);
    }
    const from = if (f.pinned.len > 0)
        "One version, checked against the hash Schemify pins"
    else if (f.versions.len == 0)
        "Its versions are listed by ciel, the open kits' own installer"
    else
        try rec.fmt(a, "{d} versions, the newest first. Pick one:", .{f.versions.len});
    try label(w, PDK ++ "get.from", box, from, "tab-muted");
    try chips(w, box, f, version, a);
    try onDisk(w, s, f, busy, a);
    for (f.facts, 0..) |x, i| {
        const line = try rec.fmt(a, PDK ++ "f.fact.{d}", .{i});
        try panel(w, line, COL, "tab-row");
        try label(w, try rec.fmt(a, "{s}.k", .{line}), line, x[0], "tab-key");
        try label(w, try rec.fmt(a, "{s}.v", .{line}), line, x[1], "tab-text");
    }
}

fn chips(
    w: *Writer,
    box: []const u8,
    f: *const view.PdkFamily,
    version: []const u8,
    a: Allocator,
) Error!void {
    if (f.pinned.len > 0) return;
    const all = f.versions[0..@min(f.versions.len, VERSIONS_SHOWN)];
    for (all, 0..) |v, i| {
        const row = try rec.fmt(a, PDK ++ "chips.{d}", .{i / CHIPS_PER_ROW});
        if (i % CHIPS_PER_ROW == 0) try panel(w, row, box, "tab-row");
        try rec.node(w, try rec.fmt(a, PDK ++ "pick.{s}.{s}", .{ f.family, v }), "button", row);
        try rec.attr(w, "label", short(v));
        const on = std.mem.eql(u8, v, version);
        try w.print("  command pdk.local.field\n  style {s}\n", .{
            if (on) "core.slot-chip-on" else "core.slot-chip",
        });
    }
}

/// The versions of the kit in this project: Use, Export and Remove of each.
fn installs(w: *Writer, s: *const Store, id: []const u8, busy: bool, a: Allocator) Error!void {
    var idle: usize = 0;
    for (s.pdks.installs) |x| {
        idle += @intFromBool(!x.flags.active and !x.flags.locked);
        if (!std.mem.eql(u8, x.family, id)) continue;
        const key = try rec.fmt(a, "{s}.{s}", .{ x.family, x.version });
        const box = try rec.fmt(a, PDK ++ "row.{s}", .{key});
        try panel(w, box, COL, "tab-card");
        const row = try rec.fmt(a, "{s}.top", .{box});
        try panel(w, row, box, "tab-row");
        try label(w, try rec.fmt(a, "{s}.n", .{box}), row, short(x.version), "tab-name");
        const f = x.flags;
        const state: []const u8 = if (!f.complete)
            "Its install did not finish: install it again"
        else if (f.active) "In use here" else if (f.locked) "Pinned by the lock file" else "";
        try label(w, try rec.fmt(a, "{s}.s", .{box}), row, state, "tab-muted");
        try panel(w, try rec.fmt(a, "{s}.sp", .{box}), row, "spacer");
        if (f.complete and !f.active) {
            const use = try rec.fmt(a, PDK ++ "use.{s}", .{key});
            try button(w, use, row, "Use in this project", "pdk.use", busy);
        }
        if (!f.active) {
            const gone = try rec.fmt(a, PDK ++ "remove.{s}", .{key});
            try button(w, gone, row, "Remove", "pdk.remove", busy);
        }
        if (!f.complete) continue;
        try label(w, try rec.fmt(a, "{s}.out", .{box}), box, "Write it out for", "tab-muted");
        for (EXPORTS, 0..) |x2, i| { // two rows, in a narrow window too
            const out = try rec.fmt(a, "{s}.out.{d}", .{ box, i / 3 });
            if (i % 3 == 0) try panel(w, out, box, "tab-row");
            const node = try rec.fmt(a, PDK ++ "export.{s}.{s}", .{ key, x2[0] });
            try rec.node(w, node, "button", out);
            try rec.attr(w, "label", x2[1]);
            try rec.attr(w, "tooltip", x2[2]);
            try w.print("  command pdk.export\n  disabled {d}\n  style core.slot-chip\n", .{
                @intFromBool(busy),
            });
        }
    }
    if (idle == 0 or s.pdks.installs.len < 2) return;
    const row = PDK ++ "prune.row";
    try panel(w, row, COL, "tab-row");
    try button(w, PDK ++ "prune", row, "Find kits nothing uses…", "pdk.prune", busy);
    if (s.pdks.unused == 0) return;
    const text = try rec.fmt(a, "Remove {d}", .{s.pdks.unused});
    try button(w, PDK ++ "prune.confirm", row, text, "pdk.prune.confirm", busy);
}

/// What an install can be written out as: the command's word, its name, what is written.
const EXPORTS = [_][3][]const u8{
    .{ "xschem", "xschem", "Its cells as xschem symbols" },
    .{ "virtuoso", "Virtuoso", "Its cells as a Virtuoso library" },
    .{ "hspice", "HSPICE", "Its models in HSPICE's dialect" },
    .{ "spectre", "Spectre", "Its models in Spectre's dialect" },
    .{ "vacask", "VACASK", "Its models in VACASK's dialect" },
    .{ "xyce", "Xyce", "Its models in Xyce's dialect" },
};

/// The same kit, already on this computer.
fn onDisk(w: *Writer, s: *const Store, f: *const view.PdkFamily, busy: bool, a: Allocator) !void {
    const box = PDK ++ "disk";
    try panel(w, box, COL, "tab-card");
    const head = try rec.fmt(a, "Or use the {s} you have", .{f.title});
    try label(w, box ++ ".n", box, head, "tab-name");
    const row = box ++ ".row";
    try panel(w, row, box, "tab-row");
    try field(w, .{ PDK ++ "local.path", row, s.pdk_local, "The kit's directory (PDK_ROOT)" });
    const off = busy or s.pdk_local.len == 0;
    try button(w, PDK ++ "local.add", row, "Use this directory", "pdk.local.add", off);
    const why = s.pdks.local_why;
    if (why.len > 0) return prose(w, box ++ ".why", box, why, "core.slot-bad");
    const kept = "Kept in your own config, never in the project";
    try label(w, box ++ ".s", box, kept, "tab-muted");
}

/// The kits that stay on their server: the project's, and the form that adds one.
fn remote(w: *Writer, s: *const Store, a: Allocator) Error!void {
    try label(w, PDK ++ "f.n", COL, "Kits on a server", "tab-h1");
    try prose(w, PDK ++ "f.a", COL, "A foundry's kit under NDA stays where it is: Schemify " ++
        "reads the names and the parameters of its devices over ssh and nothing else, and runs " ++
        "each simulation on that server.", "tab-prose");
    const busy = s.pdks.progress.len > 0;
    for (s.pdks.remotes) |r| {
        const box = try rec.fmt(a, PDK ++ "far.{s}", .{r.family});
        try panel(w, box, COL, "tab-card");
        const row = try rec.fmt(a, "{s}.top", .{box});
        try panel(w, row, box, "tab-row");
        try label(w, try rec.fmt(a, "{s}.n", .{box}), row, r.family, "tab-name");
        const state = if (r.active) "In use here" else if (r.trusted) "" else "Not trusted yet";
        try label(w, try rec.fmt(a, "{s}.s", .{box}), row, state, "tab-muted");
        try panel(w, try rec.fmt(a, "{s}.sp", .{box}), row, "spacer");
        const verb: [3][]const u8 = if (!r.trusted)
            .{ "trust", "Trust this server", "pdk.remote.trust" }
        else
            .{ "refresh", if (r.active) "Read it again" else "Use it here", "pdk.remote.refresh" };
        const go = try rec.fmt(a, PDK ++ "{s}.{s}", .{ verb[0], r.family });
        try button(w, go, row, verb[1], verb[2], busy);
        const gone = try rec.fmt(a, PDK ++ "forget.{s}", .{r.family});
        try button(w, gone, row, "Forget", "pdk.remote.forget", busy);
        const text = try rec.fmt(a, "{s} · {s}, {s}", .{ r.dest, r.models, r.dialect });
        try label(w, try rec.fmt(a, "{s}.t", .{box}), box, text, "tab-muted");
    }
    const box = PDK ++ "add";
    try panel(w, box, COL, "tab-card");
    try label(w, box ++ ".n", box, "Add one", "tab-name");
    var filled: usize = 0;
    for (view.REMOTE_FIELDS, s.pdk_remote, 0..) |f, text, i| {
        const row = try rec.fmt(a, box ++ ".{s}", .{f[0]});
        try panel(w, row, box, "tab-row");
        try label(w, try rec.fmt(a, "{s}.l", .{row}), row, f[1], "tab-key");
        try field(w, .{ try rec.fmt(a, PDK ++ "far-field.{s}", .{f[0]}), row, text, f[2] });
        filled += @intFromBool(text.len > 0 and i < view.REMOTE_FIELDS.len - 1);
    }
    const last = box ++ ".row";
    try panel(w, last, box, "tab-row");
    const off = busy or filled < view.REMOTE_FIELDS.len - 1;
    try button(w, PDK ++ "far-add", last, "Add this kit", "pdk.remote.add", off);
    const shared = "Written to pdks.remote, which the project shares; the trust is yours alone";
    try label(w, box ++ ".s", last, shared, "tab-muted");
}

/// `(id, parent, value, what it wants)`.
fn field(w: *Writer, x: [4][]const u8) Error!void {
    try rec.node(w, x[0], "text_input", x[1]);
    try rec.attr(w, "input", "pdk.local.field");
    try rec.attr(w, "value", x[2]);
    try rec.attr(w, "label", x[3]);
    try rec.attr(w, "style", "core.slot-field");
}

fn prose(w: *Writer, id: []const u8, up: []const u8, text: []const u8, style: []const u8) !void {
    try rec.node(w, id, "prose", up);
    try rec.attr(w, "value", text);
    try rec.attr(w, "style", style);
}

fn button(
    w: *Writer,
    id: []const u8,
    up: []const u8,
    text: []const u8,
    command: []const u8,
    off: bool,
) Error!void {
    try rec.node(w, id, "button", up);
    try rec.attr(w, "label", text);
    try w.print("  command {s}\n  disabled {d}\n  style tab-button\n", .{
        command, @intFromBool(off),
    });
}

/// A version id as a chip shows it: a long build id cut to `SHORT` characters.
fn short(v: []const u8) []const u8 {
    return v[0..@min(v.len, SHORT)];
}
