//! The store overlay's commands: `view.store[.<tab>[:<pick>]]` and `pdk.panel` open it, the
//! `store.*` commands change what it shows, and the core strip (`core.store.*`) and the permission
//! dialog (`core.grants.*`) ask for an install.
//!
//! The editor does no I/O: a fetch, a README, an install or an uninstall leaves as a `Req`
//! row in `Store.reqs`, which the overlay's session (`interactor/store/overlay.zig`) runs off
//! the frame and answers by setting `items`, `note`, `page_md` and the status line. The core
//! buttons answer only a click on their own node (`Cmd::needs_user` already refused every
//! other caller), so no plugin, Lua call or command stream installs anything.
//!
//! Memory: `View` texts and `Req` strings are `gpa`-owned (`req_arena` for the rows, reset
//! by the session when it takes them); a `Consent` lives in the dialog arena (closed with the
//! dialog); `items`, `note` and `page_*` belong to the session. Allocation failure
//! is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const store = @import("../../entity/store/store.zig");
const packages = @import("../packages/packages.zig");
const ed = @import("editor.zig");
const theme_cmd = @import("theme_cmd.zig");
const settings_cmd = @import("settings_cmd.zig");
const caller = @import("caller.zig");
const program_cmd = @import("program_cmd.zig");
const browse = @import("browse.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const items = store.items;
const view = store.view;

pub const Tab = view.Tab;
pub const Store = view.Store;
pub const Req = view.Req;
pub const Row = view.Row;
pub const Consent = view.Consent;
pub const View = view.View;
pub const PLUGIN_PAGES = view.PLUGIN_PAGES;
pub const THEME_PAGES = view.THEME_PAGES;
pub const CHIPS = view.CHIPS;
pub const NOT_LIVE = view.NOT_LIVE;
pub const LIVE_BANNER = view.LIVE_BANNER;
pub const NO_INDEX = view.NO_INDEX;
pub const CHECKING = view.CHECKING;
const chipOf = view.chipOf;

/// One store command (family `store`, `pdk.panel`, and `pkg.check`); `node` is the clicked
/// node's id. Returns whether anything visible changed.
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(cmd.name().len > 0);
    const s = &e.store;
    switch (cmd) {
        .pdk_panel => return run(e, .store, "pdk", node),
        .store => return viewStore(e, arg),
        .pkg_check => {
            if (e.dialogs.open != .store) return false;
            try push(e, .{ .refresh = .{ .outdated = true } });
            s.note = CHECKING;
            return changed(e);
        },
        else => {},
    }
    // The strip and the permission dialog exist only while the overlay shows them.
    if (e.dialogs.open != .store and e.dialogs.open != .grants) return false;
    const core = std.mem.startsWith(u8, cmd.name(), "core.");
    const own = if (cmd.takesSuffix())
        caller.ownNode(cmd, arg, node)
    else
        std.mem.eql(u8, node, cmd.name());
    if (core and !own) {
        try e.sayf("{s}: answers only its own button", .{cmd.name()});
        return false;
    }
    if (e.dialogs.open == .grants) {
        const c = s.consent orelse return false;
        switch (cmd) {
            .grants_allow => if (c.private)
                try e.store.reqs.append(e.gpa, .private_allow)
            else if (c.program.len > 0)
                try program_cmd.allowed(e, c)
            else
                try install(e, c.name, c.version, c.grant, c.verb),
            .grants_cancel => try e.say("nothing installed"),
            else => return false,
        }
        s.consent = null;
        try open(e, true);
        return true;
    }
    if (e.dialogs.open != .store) return false;
    try viewCmd(e, cmd, arg);
    return changed(e);
}

/// Opens the overlay: a fresh view on the last tab, or (`keep`) the view as it was. When
/// an index is configured, the session fetches it.
pub fn open(e: *Editor, keep: bool) Allocator.Error!void {
    const s = &e.store;
    if (!keep) {
        try setText(e.gpa, &s.view.query, "");
        try setText(e.gpa, &s.view.pick, "");
        const old = s.view;
        s.view = .{ .tab = s.last_tab, .pack = old.pack, .query = old.query, .pick = old.pick };
        // Its package is gone, or the overlay never showed one: the first tab.
        if (s.last_tab == .pack and s.packTab() == null) s.view.tab = .plugin;
    }
    e.showDialog(.store, "dialog.store");
    try push(e, .{ .refresh = .{ .outdated = false } });
    assert(e.dialogs.open == .store);
}

// ---- private ----

fn viewStore(e: *Editor, arg: []const u8) Allocator.Error!bool {
    // `view.store.<tab>[:<pick>]`: View → PDKs opens it on `pdk`; open already, it switches.
    e.store.back = if (e.dialogs.open == .settings) .settings else .store;
    if (e.dialogs.open == .settings) try settings_cmd.cancel(e); // a previewed theme is not kept
    if (e.dialogs.open != .store) try open(e, false);
    const colon = std.mem.indexOfScalar(u8, arg, ':') orelse arg.len;
    const tab = Tab.of(arg[0..colon]);
    const v = &e.store.view;
    if (tab) |t| if (t != v.tab and t != .pack) setTab(e, t);
    if (tab != null and colon < arg.len) try viewCmd(e, .store_pick, arg[colon + 1 ..]);
    return changed(e);
}

fn viewCmd(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!void {
    const s = &e.store;
    const v = &s.view;
    assert(e.dialogs.open == .store);
    switch (cmd) {
        .store_tab => if (std.mem.cutPrefix(u8, arg, "pack-")) |key| {
            for (s.tabs) |t| if (std.mem.eql(u8, t.key, key)) {
                setTab(e, .pack);
                return setText(e.gpa, &v.pack, key);
            };
        } else setTab(e, Tab.of(arg) orelse .plugin),
        .store_page => v.page = staticWord(&(PLUGIN_PAGES ++ THEME_PAGES), arg),
        .store_search => try setText(e.gpa, &v.query, arg),
        .store_sort => v.by_name = std.mem.eql(u8, arg, "name"),
        .store_category => v.category = chipOf(v.tab, arg),
        .store_pick => try pick(e, arg),
        .store_close => e.closeDialog(),
        .store_preview => try theme_cmd.keep(e, if (s.picked()) |it| it.theme else null),
        .store_install, .store_update, .store_rollback => try askInstall(e, cmd, arg),
        .store_get => {
            try pick(e, arg); // the row's button: its page, and what Install asks
            const it = s.picked() orelse return;
            try askInstall(e, if (it.update != null) .store_update else .store_install, "");
        },
        .store_uninstall => try uninstall(e),
        .store_disable => try disableBuiltin(e),
        .store_enable => try enableBuiltin(e),
        .program_install => _ = try program_cmd.install(e, arg),
        .program_remove => _ = try program_cmd.remove(e, arg),
        .program_page => try program_cmd.page(e, arg),
        .program_use => try program_cmd.use(e, arg),
        .program_cancel => try push(e, .program_cancel),
        .program_log => try push(e, .{ .program_log = arg }),
        .tab_restart => if (s.packTab()) |t| try push(e, .{ .restart = t.package }),
        .tab_disable => if (s.packTab()) |t| if (!t.shipped) try push(e, .{ .disable = t.item }),
        .store_provide => if (s.picked()) |it| {
            const cap = try e.frame.allocator().dupe(u8, arg);
            std.mem.replaceScalar(u8, cap, '-', '.'); // the button's: `layout-check`
            try push(e, .{ .provide = .{ .cap = cap, .package = it.name } });
        },
        .store_from => {
            try setText(e.gpa, &s.from, arg);
            try s.sayFrom(e.gpa, "", false); // of what was there before
        },
        .store_file => if (s.from_bad or std.mem.trim(u8, s.from, " ").len == 0) {
            try browse.open(e, .package);
        } else try push(e, .{ .private = .{ .how = .file, .from = s.from } }),
        .store_git => try push(e, .{ .private = .{ .how = .git, .from = s.from } }),
        .store_bundle => try push(e, .{ .private = .{ .how = .bundle, .from = s.from } }),
        .store_bundle_update => if (s.picked()) |it| if (it.bundle) {
            try push(e, .{ .private = .{ .how = .bundle, .from = it.from, .update = true } });
        },
        else => {},
    }
}

/// Shows the page of the package `arg`: its row of the list, or its name.
fn pick(e: *Editor, arg: []const u8) Allocator.Error!void {
    const s = &e.store;
    const at = std.fmt.parseInt(usize, arg, 10) catch null;
    const name = if (at) |i| if (i < s.items.len) s.items[i].name else "" else arg;
    try setText(e.gpa, &s.view.pick, name);
    s.view.page = "";
    const it = s.picked() orelse return;
    const listed_page = if (it.entry) |en| en.readme != null else false;
    if (listed_page or it.have == .builtin) try push(e, .{ .page = it.name });
}

/// The package file at `path`, picked in the folders `core.store.file` showed: named in its field
/// and read, as if it had been typed there.
pub fn fromFile(e: *Editor, path: []const u8) Allocator.Error!void {
    try open(e, true);
    try viewCmd(e, .store_from, path);
    try viewCmd(e, .store_file, "");
}

fn setTab(e: *Editor, t: Tab) void {
    const v = &e.store.view;
    v.tab = t;
    v.category = null;
    v.page = "";
    e.gpa.free(v.pick);
    v.pick = &.{};
    if (t != .theme) e.store.last_tab = t; // no tab: the marketplace opens where it was
    assert(e.store.view.pick.len == 0);
}

/// Install, Update or Rollback: a theme installs at once; anything else asks in the core permission
/// dialog for every grant on install, and for the new ones on an update or rollback (grant growth).
/// A non-empty `arg` names the release to install (the agent's `store.install` with `version`); the
/// Install button's is empty: the newest.
fn askInstall(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!void {
    const s = &e.store;
    const it = s.picked() orelse return;
    const name = it.name;
    if (it.private.len > 0) return updatePrivate(e, cmd, it);
    // A built-in ships with the app: installing it is enabling it, with no index at all.
    if (it.have == .builtin and !it.have.builtin and it.kind != .theme) return enableBuiltin(e);
    if (it.have == .builtin) return e.sayf("{s}: built-in; the index cannot install over it", .{name});
    if (s.list == .preview) return e.sayf("{s}: " ++ NOT_LIVE, .{name});
    const entry = it.entry orelse return e.sayf("{s}: not in the store index", .{name});
    if (it.have == .hand) return e.sayf("{s}: your init.lua spec manages it", .{name});
    const rel = if (cmd == .store_rollback and it.have == .store)
        entry.before(it.have.store)
    else if (arg.len > 0)
        entry.release(arg) orelse return e.sayf("{s}: no release {s}", .{ name, arg })
    else
        &entry.releases[0];
    const release = rel orelse return e.sayf("{s}: no older release to roll back to", .{name});
    if (entry.kind == .pdk) {
        return e.sayf("{s}: a {s} installs in a later version", .{ name, entry.kind.name() });
    }
    if (e.cfg) |cfg| if (try refused(e, &cfg.table.policy, entry, release)) return;
    const a = e.dialogs.strings();
    var grant: std.ArrayList([]const u8) = .empty;
    try grant.appendSlice(a, it.granted);
    var grown: usize = 0;
    for (release.grants) |g| if (!listed(it.granted, g.word)) {
        try grant.append(a, g.word);
        grown += 1;
    };
    const verb: []const u8 = if (it.have == .no) "Install" else "Update";
    const version = try std.fmt.allocPrint(a, "{f}", .{release.version});
    const update = std.mem.eql(u8, verb, "Update");
    if (entry.kind == .theme or (update and grown == 0)) {
        return install(e, name, version, grant.items, verb);
    }
    const extra: usize = @intFromBool(release.source != null);
    const rows = try a.alloc(Row, release.grants.len + extra);
    for (rows[0..release.grants.len], release.grants) |*r, g| {
        r.* = .{ .word = g.word, .reason = g.reason, .new = update and !listed(it.granted, g.word) };
    }
    // Not a grant of the installed program: what the install itself does here.
    if (release.source) |x| rows[release.grants.len] = .{
        .word = "build",
        .reason = try std.fmt.allocPrint(a, "Builds it on this computer, tuned for its CPU; can " ++
            "take a while (needs {s})", .{
            if (x.needs.len > 0) try std.mem.join(a, ", ", x.needs) else "nothing more",
        }),
        .new = false,
    };
    s.consent = try ownConsent(a, .{
        .name = name,
        .version = version,
        .verb = verb,
        .rows = rows,
        .grant = grant.items,
    });
    e.showDialog(.grants, "core.grants");
    assert(s.consent.?.rows.len >= release.grants.len);
}

/// A private package's Update: its repository probed again at the newer tag. A file has
/// none, and neither rolls back: the pin is the person's.
fn updatePrivate(e: *Editor, cmd: Cmd, it: *const items.Item) Allocator.Error!void {
    const to = if (cmd == .store_rollback or it.from.len == 0) null else it.update;
    const tag = to orelse return e.sayf("{s}: install another version to change it", .{it.name});
    var buf: [1024]u8 = undefined;
    const from = std.fmt.bufPrint(&buf, "{s} {s}", .{ it.from, tag }) catch
        return e.sayf("{s}: its location is too long", .{it.name});
    try push(e, .{ .private = .{ .how = .git, .from = from, .update = true } });
}

/// Whether the organisation's policy refuses `release` of `entry` (said): nothing is asked.
fn refused(
    e: *Editor,
    policy: anytype,
    entry: *const store.Entry,
    release: *const store.Release,
) Allocator.Error!bool {
    const a = e.dialogs.strings();
    const words = try a.alloc([]const u8, release.grants.len);
    for (words, release.grants) |*o, g| o.* = g.word;
    const why = if (!policy.allowsSource("index"))
        "your organisation's policy does not allow index packages"
    else
        (try policy.allowsPackage(a, entry.publisher, entry.kind.name(), words)) orelse return false;
    try e.sayf("{s}: {s}; nothing installed", .{ entry.name, why });
    return true;
}

fn install(e: *Editor, name: []const u8, version: []const u8, grant: []const []const u8, verb: []const u8) !void {
    const a = reqArena(e);
    const g = try a.alloc([]const u8, grant.len);
    for (g, grant) |*o, w| o.* = try a.dupe(u8, w);
    try e.store.reqs.append(e.gpa, .{ .install = .{
        .name = try a.dupe(u8, name),
        .version = try a.dupe(u8, version),
        .grant = g,
        .verb = try a.dupe(u8, verb),
    } });
    assert(e.store.reqs.items.len > 0);
}

fn uninstall(e: *Editor) Allocator.Error!void {
    const it = e.store.picked() orelse return;
    if (it.have != .store) return e.sayf("{s}: not installed by the store", .{it.name});
    try push(e, .{ .uninstall = it.name });
}

/// Disable: the picked built-in is on; its spec goes and an `off` line takes its place. An
/// installed package keeps its spec, for Enable.
fn disableBuiltin(e: *Editor) Allocator.Error!void {
    const it = e.store.picked() orelse return;
    if (it.canDisable() and it.power == .on) return push(e, .{ .disable = it.name });
    if (it.have != .builtin or !it.have.builtin or it.kind == .theme or it.always) {
        return e.sayf("{s}: not a built-in that can be turned off", .{it.name});
    }
    try push(e, .{ .disable = it.name });
}

/// Enable: the picked first-party built-in is off. It gets a `builtin` spec holding the grants it
/// requests, which the permission dialog asks for first.
// ponytail: a spec of init.lua that names it wins over this one. Enabling asks again; `rebuild`
// lists the init.lua spec.
fn enableBuiltin(e: *Editor) Allocator.Error!void {
    const it = e.store.picked() orelse return;
    if (it.canDisable() and it.power == .off) return push(e, .{ .enable = it.name });
    if (it.have != .builtin or it.have.builtin or it.kind == .theme) {
        return e.sayf("{s}: not a built-in that is off", .{it.name});
    }
    const b = packages.builtin.byName(it.name) orelse
        return e.sayf("{s}: not a first-party built-in", .{it.name});
    const a = e.dialogs.strings();
    const rows = try a.alloc(Row, b.requested.len);
    for (rows, b.requested, b.why) |*r, g, why| r.* = .{ .word = g, .reason = why, .new = false };
    e.store.consent = try ownConsent(a, .{
        .name = it.name,
        .version = it.builtin_version,
        .verb = "Enable",
        .rows = rows,
        .grant = b.requested,
    });
    e.showDialog(.grants, "core.grants");
    assert(e.store.consent.?.rows.len == b.requested.len);
}

/// `c` with every string in the dialog arena `a`: the listing and the index it was made from
/// are rebuilt while the dialog is open, and what the person allows must be what it showed.
fn ownConsent(a: Allocator, c: Consent) Allocator.Error!Consent {
    const rows = try a.alloc(Row, c.rows.len);
    for (rows, c.rows) |*o, r| {
        o.* = .{ .word = try a.dupe(u8, r.word), .reason = try a.dupe(u8, r.reason), .new = r.new };
    }
    const grant = try a.alloc([]const u8, c.grant.len);
    for (grant, c.grant) |*o, w| o.* = try a.dupe(u8, w);
    return .{
        .name = try a.dupe(u8, c.name),
        .version = try a.dupe(u8, c.version),
        .verb = c.verb, // a literal
        .rows = rows,
        .grant = grant,
    };
}

/// Appends `r`, its strings copied into the request arena.
fn push(e: *Editor, r: Req) Allocator.Error!void {
    const a = reqArena(e);
    const copy: Req = switch (r) {
        .refresh => r,
        .page => |n| .{ .page = try a.dupe(u8, n) },
        .uninstall => |n| .{ .uninstall = try a.dupe(u8, n) },
        .disable => |n| .{ .disable = try a.dupe(u8, n) },
        .enable => |n| .{ .enable = try a.dupe(u8, n) },
        .private => |x| .{ .private = .{
            .how = x.how,
            .from = try a.dupe(u8, x.from),
            .update = x.update,
        } },
        .private_allow, .program_cancel => r,
        .program_log => |n| .{ .program_log = try a.dupe(u8, n) },
        .restart => |n| .{ .restart = try a.dupe(u8, n) },
        .provide => |p| .{ .provide = .{
            .cap = try a.dupe(u8, p.cap),
            .package = try a.dupe(u8, p.package),
        } },
        // Their callers copy their own rows.
        .install, .program, .pdk, .sim_save, .sim_forget, .sim_probe => unreachable,
    };
    try e.store.reqs.append(e.gpa, copy);
    assert(e.store.reqs.items.len > 0);
}

fn reqArena(e: *Editor) Allocator {
    return e.store.req_arena.allocator();
}

fn changed(e: *Editor) bool {
    e.flags.ui_stale = true;
    return true;
}

fn setText(gpa: Allocator, dst: *[]u8, src: []const u8) Allocator.Error!void {
    const next = try gpa.dupe(u8, src);
    gpa.free(dst.*);
    dst.* = next;
    assert(dst.len == src.len);
}

/// The static copy of `w` from `pages` (empty: none matches, the first page).
fn staticWord(pages: []const [2][]const u8, w: []const u8) []const u8 {
    for (pages) |p| if (std.mem.eql(u8, p[0], w)) return p[0];
    return "";
}

fn listed(words: []const []const u8, w: []const u8) bool {
    for (words) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}
