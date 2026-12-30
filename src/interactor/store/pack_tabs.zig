//! The started packages' marketplace tabs: who has one, the page each shows, and what its module
//! hears of it. The page is the package's `tab.records` until its module sends one (`contribute
//! tab`), then the last one that was accepted: a page that is refused, late or never sent leaves
//! the one before it, and core never waits. `store.tab` confines every body; the app composes only
//! the tab that shows, as a package's records (`From.package`).
//!
//! A package may show its programs (`groups` in its tab.lua): the app makes that page, and a click
//! on one has it made again with that one (`pick`).
//!
//! A module is heard at most four times a second; the newest page waits for its turn. It is told
//! `tab.open` and `tab.close`, and each click or text of its own nodes, as command events.
//!
//! Memory: the rows and the files' pages live until the package list changes, a module's page until
//! its next one. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const keymap = @import("../../entity/keymap/keymap.zig");
const platform = @import("../platform/platform.zig");
const editor = @import("../commands/editor.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const sheets = @import("../packages/packages.zig").sheets;
const check = @import("store_ops.zig").check_mod;

const Editor = editor.Editor;
const Bridge = plugin_host.Bridge;
const PackTab = store.view.PackTab;
const tab = store.tab;

/// Least time between two pages of one module.
pub const BODY_MS = 250;
/// How long after `tab.open` a page that has not come is said to be late.
pub const LATE_MS = 2000;
/// The folder of a package its page's pictures are in, and their size limit, as a README's.
const IMAGES = "images";
const SIDE_MAX = 4096;

const NONE: tab.Body = .{ .text = "", .slots = &.{}, .commands = &.{} };

/// What a module sent of its page: the texts of the last accepted one, the hash of the one looked
/// at last and when.
const Live = struct { arena: std.heap.ArenaAllocator, seen: u64 = 0, at_ms: ?u64 = null };

/// The session's half of the tabs.
pub const PackTabs = struct {
    gpa: Allocator,
    /// The rows, their titles and their files' pages.
    arena: std.heap.ArenaAllocator,
    rows: []PackTab = &.{},
    /// Beside `rows`.
    live: []Live = &.{},
    media: []const store.Fetched = &.{},
    images: []const []const store.Media = &.{},
    epoch: ?u32 = null,
    /// The package list's items the publishers were read from.
    items: ?[*]const store.items.Item = null,
    /// The module told that its tab is open, and since when.
    open: ?u32 = null,
    open_ms: u64 = 0,
    /// What the window shows: the package and its page's hash.
    shown: u64 = 0,
    commands: u64 = 0,

    /// No tab yet.
    pub fn init(gpa: Allocator) PackTabs {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    /// Frees every page.
    pub fn deinit(t: *PackTabs) void {
        for (t.live) |*l| l.arena.deinit();
        t.arena.deinit();
    }

    /// One frame: the tabs of the packages now started, the pages their modules sent, and what
    /// shows. Returns whether the window should wake again soon (a page waits for its turn).
    pub fn frame(t: *PackTabs, e: *Editor, ctx: *const platform.Context, b: *Bridge) !bool {
        assert(t.rows.len == t.live.len);
        if (t.epoch == null or t.epoch.? != b.packs_epoch) try t.rebuild(e, ctx, b);
        if (t.items != e.store.items.ptr) t.publishers(e);
        // Its package was removed or turned off: the first tab shows, and says which is gone.
        if (e.store.view.tab == .pack and e.store.packTab() == null) {
            if (e.dialogs.open == .store) try e.sayf("{s}: its tab is gone", .{e.store.view.pack});
            e.store.view.tab = .plugin;
            e.store.last_tab = .plugin;
            e.flags.ui_stale = true;
        }
        const at = t.shownRow(e);
        var waits = false;
        for (t.rows, 0..) |*r, i| {
            const p = packOf(b, r.package) orelse continue;
            const draws = p.pkg.module.len > 0 and !r.body.programs;
            r.module = if (draws) b.moduleOf(p) else null;
            r.fault = b.faultOf(p);
            // A Rack's page is read when it changes (the Simulation menu shows a slot of it), an
            // installed package's while it shows.
            if (r.module) |id| if (r.shipped or at == i) {
                waits = try t.take(e, b, id, i) or waits;
            };
        }
        if (e.store.page_pick) |which| {
            defer e.gpa.free(which);
            e.store.page_pick = null;
            if (at) |i| if (packOf(b, t.rows[i].package)) |p| {
                try t.pick(e, ctx, i, p.pkg.tab, which);
            };
        }
        const row: ?*PackTab = if (at) |i| &t.rows[i] else null;
        try t.tell(e, row);
        if (row) |r| if (r.module != null and t.open != null) {
            const fresh = t.live[at.?].seen != 0; // a page it drew before is its page
            const late = !fresh and e.now_ms >= t.open_ms + LATE_MS;
            if (late != (r.drawn == .late)) e.flags.ui_stale = true;
            r.drawn = if (late) .late else .waits;
            waits = waits or (!fresh and !late);
        };
        try t.show(e, b, row);
        return waits;
    }

    /// Reads the package list again: titles, files, pictures.
    fn rebuild(t: *PackTabs, e: *Editor, ctx: *const platform.Context, b: *Bridge) !void {
        for (t.live) |*l| l.arena.deinit();
        t.live = &.{};
        t.rows = &.{};
        _ = t.arena.reset(.retain_capacity);
        assert(t.rows.len == 0);
        t.items = null;
        t.shown = 1; // composed again: the old page's texts are gone
        const a = t.arena.allocator();
        var rows: std.ArrayList(PackTab) = .empty;
        var images: std.ArrayList([]const store.Media) = .empty;
        var media: std.ArrayList(store.Fetched) = .empty;
        for ([_]bool{ true, false }) |shipped| for (b.packageList()) |*p| {
            if (p.shipped != shipped or p.pkg.tab.len == 0) continue;
            const key = try tab.keyOf(a, p.name);
            const title = try a.dupe(u8, p.pkg.tab_title);
            if (refusal(rows.items, key, title, shipped)) |why| {
                try e.sayf("{s}: no tab: {s}", .{ p.name, why });
                continue;
            }
            const pics = try pictures(ctx, a, p.dir, &media);
            const read = try page(ctx, a, key, p.pkg.tab, pics, "");
            try rows.append(a, .{
                .package = try a.dupe(u8, p.name),
                .key = key,
                .title = title,
                .shipped = shipped,
                .item = try a.dupe(u8, p.name),
                .body = if (read == .ok) read.ok else NONE,
                .refused = if (read == .err) read.err else "",
            });
            try images.append(a, pics);
            if (read == .err) try e.sayf("{s}: tab.records: {s}", .{ p.name, read.err });
        };
        t.rows = rows.items;
        t.images = images.items;
        t.media = media.items;
        t.live = try a.alloc(Live, rows.items.len);
        for (t.live) |*l| l.* = .{ .arena = .init(t.gpa) };
        t.epoch = b.packs_epoch;
        e.store.tabs = t.rows;
        e.store.tab_media = t.media;
        e.flags.ui_stale = true;
    }

    /// Takes the page module `id` sent, when it is another than the one looked at last and its
    /// turn has come. Whether one waits.
    fn take(t: *PackTabs, e: *Editor, b: *Bridge, id: u32, i: usize) !bool {
        assert(i < t.rows.len);
        const r = &t.rows[i];
        const l = &t.live[i];
        const src = b.plugins.contributions().get(id, .tab, "") orelse return false;
        const hash = std.hash.Wyhash.hash(id, src);
        if (hash == l.seen) return false;
        if (l.at_ms) |was| if (e.now_ms < was + BODY_MS) return true;
        l.seen = hash;
        l.at_ms = e.now_ms;
        e.flags.ui_stale = true;
        var next: std.heap.ArenaAllocator = .init(t.gpa);
        errdefer next.deinit();
        switch (try tab.confine(next.allocator(), r.key, src, t.images[i])) {
            .ok => |body| {
                r.body = body;
                r.refused = "";
            },
            .err => |why| {
                // The page before it stays, and so do its texts.
                r.refused = try t.arena.allocator().dupe(u8, why);
                try e.sayf("{s}: its page was refused: {s}", .{ r.package, why });
                next.deinit();
                return false;
            },
        }
        l.arena.deinit();
        l.arena = next;
        return false;
    }

    /// Has row `i` show the page in `path` with program `which` picked.
    fn pick(
        t: *PackTabs,
        e: *Editor,
        ctx: *const platform.Context,
        i: usize,
        path: []const u8,
        which: []const u8,
    ) !void {
        assert(i < t.rows.len);
        var next: std.heap.ArenaAllocator = .init(t.gpa);
        errdefer next.deinit();
        const read = try page(ctx, next.allocator(), t.rows[i].key, path, t.images[i], which);
        if (read == .err) return next.deinit(); // no such program: the page stays
        t.rows[i].body = read.ok;
        t.live[i].arena.deinit();
        t.live[i].arena = next;
        e.flags.ui_stale = true;
    }

    /// Tells the module whose tab opened or closed.
    fn tell(t: *PackTabs, e: *Editor, row: ?*const PackTab) !void {
        const now = if (row) |r| r.module else null;
        if (now == t.open) return;
        // A module that was turned off with its tab open has nobody to tell.
        if (t.open) |id| for (t.rows) |r| if (r.module == id) try event(e, id, "tab.close");
        if (now) |id| try event(e, id, "tab.open");
        t.open = now;
        t.open_ms = e.now_ms;
    }

    /// Has the window composed again when another page shows, and its commands answered.
    fn show(t: *PackTabs, e: *Editor, b: *Bridge, row: ?*const PackTab) !void {
        var h: std.hash.Wyhash = .init(0);
        if (row) |r| {
            h.update(r.key);
            h.update(r.body.text);
        }
        const now = h.final();
        if (now == t.shown) return;
        t.shown = now;
        e.theme.stale = true; // the page is a set of its own: the tables are composed again
        e.flags.ui_stale = true;
        const list = if (row) |r| r.body.commands else &.{};
        const id = if (row) |r| r.module else null;
        try b.setTabCommands(list, id orelse keymap.commands.APP);
    }

    /// The row of the tab that shows; null while none does.
    fn shownRow(t: *const PackTabs, e: *const Editor) ?usize {
        if (e.dialogs.open != .store) return null;
        const r = e.store.packTab() orelse return null;
        return r - t.rows.ptr;
    }

    /// Reads each package's publisher from the store's listing.
    fn publishers(t: *PackTabs, e: *Editor) void {
        t.items = e.store.items.ptr;
        for (t.rows) |*r| {
            for (e.store.items) |*it| if (std.mem.eql(u8, it.name, r.package)) {
                r.item = it.name;
                r.publisher = it.publisher;
                r.verified = it.shown.verified and it.have == .store and it.private.len == 0;
            };
        }
        e.flags.ui_stale = true;
    }
};

/// Why a package cannot have this tab beside `rows`; null when it can.
fn refusal(rows: []const PackTab, key: []const u8, title: []const u8, shipped: bool) ?[]const u8 {
    if (tab.titleRefusal(title, shipped)) |why| return why;
    for (rows) |r| {
        if (std.ascii.eqlIgnoreCase(r.title, title)) return "another package's tab has this title";
        if (std.mem.eql(u8, r.key, key)) return "another package's tab has this name";
    }
    return null;
}

/// The page in the file `path`, confined, with program `which` picked where it shows some.
fn page(
    ctx: *const platform.Context,
    a: Allocator,
    key: []const u8,
    path: []const u8,
    images: []const store.Media,
    which: []const u8,
) Allocator.Error!tab.Read {
    const text = switch (try sheets.readPicked(ctx, a, .tab, path, which)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    if (text.len > tab.TEXT_MAX) return .{ .err = "the page is over 256 KiB" };
    if (!std.mem.startsWith(u8, text, tab.HEADER ++ "\n")) {
        return .{ .err = "line 1 must be `" ++ tab.HEADER ++ "`" };
    }
    var read = try tab.confine(a, key, text, images);
    const listed = std.mem.startsWith(u8, text, tab.HEADER ++ "\n" ++ tab.PROGRAMS ++ "\n");
    if (read == .ok) read.ok.programs = listed;
    return read;
}

/// The PNG files of `<dir>/images`, as a page names them, their bytes added to `media`. A file that
/// is no PNG, too large, or past the sixteenth is left out.
fn pictures(
    ctx: *const platform.Context,
    a: Allocator,
    dir: []const u8,
    media: *std.ArrayList(store.Fetched),
) Allocator.Error![]const store.Media {
    var out: std.ArrayList(store.Media) = .empty;
    const folder = try std.fs.path.join(a, &.{ dir, IMAGES });
    assert(std.fs.path.isAbsolute(folder) or dir.len > 0);
    if (!platform.fs.isDir(ctx.io, folder)) return &.{};
    for (try platform.fs.children(ctx.io, a, folder)) |name| {
        if (out.items.len == store.IMAGES_MAX) break;
        if (!std.mem.endsWith(u8, name, ".png")) continue;
        const path = try std.fs.path.join(a, &.{ folder, name });
        const max: std.Io.Limit = .limited(store.SHOT_MAX);
        const png = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, max) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const w, const h = check.pngSize(png);
        const sized = w > 0 and h > 0 and w <= SIDE_MAX and h <= SIDE_MAX;
        if (!sized or !std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n")) continue;
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(png, &sha, .{});
        const m: store.Media = .{
            .url = try std.fmt.allocPrint(a, "/" ++ IMAGES ++ "/{s}", .{name}),
            .sha256 = sha,
        };
        try out.append(a, m);
        const key = store.mediaKey(&m);
        try media.append(a, .{ .key = try a.dupe(u8, &key), .bytes = png });
    }
    return out.items;
}

fn packOf(b: *const Bridge, name: []const u8) ?*const Bridge.Package {
    for (b.packageList()) |*p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// Queues the event `name` for module `id`.
fn event(e: *Editor, id: u32, name: []const u8) Allocator.Error!void {
    try e.out.events.ensureUnusedCapacity(e.gpa, 1);
    const n = try e.gpa.dupe(u8, name);
    errdefer e.gpa.free(n);
    e.out.events.appendAssumeCapacity(.{ .owner = id, .name = n, .arg = try e.gpa.dupe(u8, "") });
}

test "hostile case 5: one title and one name, once" {
    const t = std.testing;
    const row: PackTab = .{
        .package = "acme.rf",
        .key = "acme-rf",
        .title = "RF tools",
        .shipped = false,
        .item = "acme.rf",
    };
    try t.expectEqual(null, refusal(&.{row}, "other", "More RF", false));
    try t.expectEqualStrings(
        "another package's tab has this title",
        refusal(&.{row}, "other", "rf TOOLS", false).?,
    );
    try t.expectEqualStrings(
        "another package's tab has this name",
        refusal(&.{row}, "acme-rf", "Others", false).?,
    );
    try t.expect(refusal(&.{}, "x", "Simulators", false) != null);
    try t.expectEqual(null, refusal(&.{}, "simulators", "Simulators", true));
}
