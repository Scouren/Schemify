//! The store overlay's session: it takes the editor's store requests (`Store.reqs`), runs each
//! fetch and install on a lent task (`io.concurrent`) and polls them every frame, so a frame never
//! waits on the network or the disk. Results come back as the editor's store rows (`items`, `note`,
//! `page_md`) and the status line.
//!
//! The listing is the verified index (`store_ops.fetch` against `Setup.keys`), over
//! what this computer has. Installing writes the spec into
//! `lua/store.lua` (never init.lua) and runs `packages.update` on it; a failed
//! install puts the store file back. Uninstall drops the spec and runs `packages.clean`.
//!
//! Memory: each job owns an arena; a finished refresh's arena becomes the index's, a page's
//! the README's, so the rows the editor reads live until the next one of their kind lands.
//! The index is not swapped while the permission dialog is open (its rows borrow it).
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const store_ops = @import("store_ops.zig");
const packages = @import("../packages/packages.zig");
const pdk = @import("../pdk/pdk.zig");
const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const tabs = @import("tabs.zig");
const enable = @import("enable.zig");
const output = @import("output.zig");
const whose = @import("whose.zig");
const installs = @import("installs.zig");
const listing = @import("listing.zig");
const page_jobs = @import("page_jobs.zig");
pub const private = @import("private.zig");
const shipped = @import("shipped.zig");
const sims = @import("sims.zig");
const offers = @import("offers.zig");
const pack_tabs = @import("pack_tabs.zig");

const Editor = editor.Editor;
const cmd = editor.store_cmd;
const PackSpec = config.table.PackSpec;
const StoreFile = config.store.StoreFile;

/// What the session starts from: the user's config directory, `store_index`, the trusted
/// keys, the state directory, the package paths and init.lua's own specs. Texts borrowed.
pub const Setup = struct {
    /// The user config root (`lua/store.lua` lives under it); empty: none (`--clean`).
    root: []const u8 = "",
    /// `store_index`; empty: none configured.
    url: []const u8 = "",
    keys: []const store.Key = store.KEYS,
    /// The state directory (the rollback mark); empty: none.
    state: []const u8 = "",
    paths: ?packages.Paths = null,
    /// init.lua's specs (a spec there wins over the store's).
    hand: []const PackSpec = &.{},
    /// Built-ins and themes init.lua turns off.
    off: []const []const u8 = &.{},
    /// Where the shipped built-ins live (their logos, READMEs and changelogs).
    pydirs: []const []const u8 = &.{},
    /// The organisation's policy: what may install, and where downloads come from.
    policy: config.policy.Policy = .{},
    /// The clock, seconds since 1970 (tests); null: the system's.
    now: ?i64 = null,
    /// The config loaded at start (the PDKs tab's kit paths, the Simulators tab's rows).
    table: ?*const config.table.Table = null,
    /// The plugin host's long jobs, lent by the app (the PDK store's ciel steps).
    jobs: ?pdk.Jobs = null,
    /// The plugin host's tool rows, lent by the app: whose choice of provider Use changes.
    dyn: ?*toolcenter.Dynamic = null,
    /// The plugin host, lent by the app: the started packages, whose programs are offered.
    host: ?*plugin_host.Bridge = null,
};

/// The setup from the loaded user config (`cfg`; null: none): its root, `store_index`, the
/// state and data directories, and init.lua's own specs (the store file's are read again
/// by the session). Texts in `a`.
pub fn load(ctx: *const platform.Context, a: Allocator, cfg: ?*const config.Config) Allocator.Error!Setup {
    var s: Setup = .{};
    s.state = (try platform.env.stateDir(ctx, a)) orelse "";
    const c = cfg orelse return s;
    s.url = c.table.opts.store_index;
    s.table = &c.table;
    s.policy = c.table.policy;
    // The store file's off lines are appended after init.lua's, as its specs are below.
    const offs = c.table.builtins_off.items;
    var m = offs.len;
    var j = c.store.off.items.len;
    while (j > 0 and m > 0) : (j -= 1) {
        if (offs[m - 1].ptr == c.store.off.items[j - 1].ptr) m -= 1;
    }
    s.off = offs[0..m];
    // The store's specs are appended after init.lua's (`Config.addStore`): drop that tail.
    const packs = c.table.packs.items;
    var n = packs.len;
    var k = c.store.specs.items.len;
    while (k > 0 and n > 0) : (k -= 1) {
        if (packs[n - 1].name.ptr == c.store.specs.items[k - 1].name.ptr) n -= 1;
    }
    s.hand = packs[0..n];
    const root = c.root orelse return s;
    s.root = root;
    const env = platform.env.dirEnv(ctx);
    const data = switch (config.dirs.stdpath(a, .data, platform.env.os, env) catch return s) {
        .ok => |d| d,
        .err => return s,
    };
    s.paths = switch (try packages.Paths.user(a, root, data, "git")) {
        .ok => |p| p,
        .err => null,
    };
    assert(s.hand.len <= packs.len);
    return s;
}

/// A lent task's result and the flag it raises when done.
pub fn Job(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        done: std.atomic.Value(bool) = .init(false),
        out: T = undefined,
        task: ?std.Io.Future(void) = null,
        /// What the status says when it is done (installs).
        label: []const u8 = "",
        revert: StoreFile = .{},
        /// A program install or removal: no spec, no reopen; PATH is refreshed when done.
        program: bool = false,
    };
}

/// Before why the index could not be read.
const NOT_READ = "The Marketplace's index was not read: ";

/// What curl said without its own name and number: `curl: (6) Could not resolve host: x`.
fn plain(why: []const u8) []const u8 {
    var out = why;
    while (std.mem.cutPrefix(u8, out, "curl: ")) |rest| out = rest;
    if (out.len < why.len and out.len > 0 and out[0] == '(') {
        if (std.mem.cut(u8, out, ") ")) |parts| out = parts[1];
    }
    return if (out.len > 0) out else why;
}

test plain {
    const eq = std.testing.expectEqualStrings;
    try eq("Could not resolve host: x", plain("curl: curl: (6) Could not resolve host: x"));
    try eq("cannot run curl: x", plain("cannot run curl: x"));
    try eq("(signed by another key)", plain("(signed by another key)"));
}

const Fetched = platform.Res(store.Index);
const Paged = page_jobs.Paged;
const Icons = page_jobs.Icons;
const Ran = packages.Report;

/// The overlay's session.
pub const Session = struct {
    gpa: Allocator,
    ctx: platform.Context,
    setup: Setup,
    /// The verified index (its arena) and the listing being previewed (`look`).
    index: ?*Job(Fetched) = null,
    preview: ?store.Index = null,
    preview_arena: std.heap.ArenaAllocator,
    /// The items the editor lists (rebuilt whole) and the store file as on disk.
    items_arena: std.heap.ArenaAllocator,
    file: StoreFile = .{},
    file_arena: std.heap.ArenaAllocator,
    refresh: ?*Job(Fetched) = null,
    /// A refresh asked while one ran: fetch once more when it lands.
    again: bool = false,
    page: ?*Job(Paged) = null,
    shown_page: ?*Job(Paged) = null,
    /// The listed items' icons being fetched, the ones shown, and the catalogue they are of.
    icons: ?*Job(Icons) = null,
    shown_icons: ?*Job(Icons) = null,
    icons_of: ?*const store.Index = null,
    job: ?*Job(Ran) = null,
    /// The built-ins' pages and icons, read at the start.
    pages: []const shipped.Page = &.{},
    page_icons: []const store.Fetched = &.{},
    pages_arena: std.heap.ArenaAllocator,
    /// A private probe running, the probe the permission dialog asks about, the check for
    /// newer tags of private git packages and its last answer.
    asking: ?*Job(private.Probed) = null,
    allowed: ?*Job(private.Probed) = null,
    tags: ?*Job(private.Updates) = null,
    shown_tags: ?*Job(private.Updates) = null,
    note: std.ArrayList(u8) = .empty,
    /// The PDKs and Simulators tabs (`tabs.zig`).
    tabs: tabs.Tabs,
    /// The programs the packages offer: the host's package list they were read from, whether
    /// where they are is to be looked at again, and the install that runs.
    offers: []store.view.Offer = &.{},
    offers_arena: std.heap.ArenaAllocator,
    /// The texts of where they are, reset whenever that is looked at.
    where_arena: std.heap.ArenaAllocator,
    packs: pack_tabs.PackTabs,
    offers_epoch: ?u32 = null,
    tools_epoch: u32 = 0,
    offers_stale: bool = true,
    /// What the choice of a simulator was looked at with, and its texts.
    choice_of: ?[3]u64 = null,
    choice_arena: std.heap.ArenaAllocator,
    running: ?Running = null,
    output: output.Output,
    whose: whose.Whose,

    /// The program install in `job`: where its download is, and what it says.
    pub const Running = struct {
        id: []const u8,
        stage: std.atomic.Value(store_ops.program.Stage) = .init(.download),
        archive: []const u8,
        bytes: u64,
        since_ms: u64 = 0,
        /// The person pressed Cancel.
        cancel: std.atomic.Value(bool) = .init(false),
    };

    /// A session over `setup` (texts borrowed for its life) that reads the store file now.
    pub fn create(gpa: Allocator, ctx: *const platform.Context, setup: Setup) Allocator.Error!*Session {
        const s = try gpa.create(Session);
        s.* = .{
            .gpa = gpa,
            .ctx = ctx.*,
            .setup = setup,
            .preview_arena = .init(gpa),
            .items_arena = .init(gpa),
            .file_arena = .init(gpa),
            .tabs = .init(gpa),
            .offers_arena = .init(gpa),
            .where_arena = .init(gpa),
            .choice_arena = .init(gpa),
            .output = .init(gpa),
            .whose = .init(gpa),
            .packs = .init(gpa),
            .pages_arena = .init(gpa),
        };
        const pa = s.pages_arena.allocator();
        s.pages = try shipped.read(ctx, pa, setup.pydirs);
        s.page_icons = try shipped.icons(pa, s.pages);
        try s.readFile();
        assert(s.refresh == null);
        return s;
    }

    /// Waits for every task and frees every row.
    pub fn destroy(s: *Session) void {
        const gpa = s.gpa;
        assert(s.running == null or s.job != null);
        if (s.running) |*r| r.cancel.store(true, .monotonic); // closing the app ends a build
        inline for (.{ "index", "refresh", "page", "shown_page", "job", "icons", "shown_icons", "asking", "allowed", "tags", "shown_tags" }) |f| {
            if (@field(s, f)) |j| s.drop(j);
        }
        s.preview_arena.deinit();
        s.items_arena.deinit();
        s.file_arena.deinit();
        s.tabs.deinit();
        s.offers_arena.deinit();
        s.where_arena.deinit();
        s.choice_arena.deinit();
        s.output.deinit();
        s.whose.deinit();
        s.packs.deinit();
        s.pages_arena.deinit();
        s.note.deinit(gpa);
        gpa.destroy(s);
    }

    /// One frame: takes the editor's requests, polls the tasks, sets the editor's rows.
    /// Returns whether a task still runs (the window should wake).
    pub fn frame(s: *Session, e: *Editor) Allocator.Error!bool {
        for (e.store.take()) |r| switch (r) {
            .refresh => |x| {
                if (x.outdated) try private.startOutdated(s);
                if (x.fetch) try s.startRefresh(e) else try listing.rebuild(s, e);
            },
            .private => |x| try private.start(s, e, x.how, x.from, x.update),
            .private_allow => try private.install(s, e),
            .page => |name| try page_jobs.startPage(s, e, name),
            .install => |x| try installs.startInstall(s, e, x.name, x.version, x.grant, x.verb),
            .uninstall => |name| try installs.startUninstall(s, e, name),
            .disable => |name| try enable.disable(s, e, name),
            .enable => |name| try enable.on(s, e, name),
            .restart => |name| try s.restart(e, name),
            .provide => |x| try s.provide(e, x.cap, x.package),
            .program => |x| try installs.startOffer(s, e, x.id, x.sha256, x.remove),
            .program_cancel => if (s.running) |*x| x.cancel.store(true, .monotonic),
            .program_log => |id| try output.toggle(s, e, id),
            .pdk, .sim_save, .sim_forget, .sim_probe => {}, // the tabs take these
        };
        try s.refreshOffers(e);
        try s.refreshChoice(e);
        const asks = try s.whose.frame(e, &s.ctx);
        try s.tabs.frame(e, s.tabsIn(e));
        e.store.takeDone();
        try s.poll(e);
        e.store.busy = s.refresh != null or s.page != null or s.job != null or s.icons != null or
            s.asking != null or s.tags != null or s.tabs.busy() or asks;
        const host = s.setup.host orelse return e.store.busy;
        const waits = try s.packs.frame(e, &s.ctx, host);
        return e.store.busy or waits;
    }

    /// What the PDKs and Simulators tabs read of this session.
    fn tabsIn(s: *const Session, e: *const Editor) tabs.In {
        return .{
            .ctx = &s.ctx,
            .user_root = s.setup.root,
            .project = e.session.root,
            .state = s.setup.state,
            .table = s.setup.table,
            .hand = s.setup.hand,
            .file = s.file.specs.items,
            .paths = if (s.setup.paths) |*p| p else null,
            .jobs = s.setup.jobs,
            .host = s.setup.host,
        };
    }

    // ---- requests ----

    fn startRefresh(s: *Session, e: *Editor) Allocator.Error!void {
        // The address as Settings has it now; a listing being previewed has none.
        const url = if (s.preview != null) "" else if (e.cfg) |c|
            c.table.opts.store_index
        else
            s.setup.url;
        if (url.len == 0 or s.setup.keys.len == 0) {
            // No index, or no key that could verify one: what this computer has.
            const none = if (s.preview != null) "" else cmd.NO_INDEX;
            try s.setNote(if (url.len == 0) none else "");
            return listing.rebuild(s, e);
        }
        try s.setNote(cmd.CHECKING);
        if (s.refresh != null) {
            s.again = true;
            return listing.rebuild(s, e);
        }
        const j = try s.job_(Fetched);
        const now = s.setup.now orelse @as(i64, @intCast(platform.env.unixMs(s.ctx.io) / 1000));
        const state: ?[]const u8 = if (s.setup.state.len > 0) s.setup.state else null;
        s.refresh = j;
        const own = try j.arena.allocator().dupe(u8, url); // Settings may change it meanwhile
        s.spawn(j, fetchTask, .{ j, &s.ctx, own, s.setup.keys, state, now });
        try listing.rebuild(s, e);
    }

    /// Reads the offered programs again when a package started or stopped, and where each is when
    /// a command may have moved it (`offers_stale`) or the overlay opened.
    fn refreshOffers(s: *Session, e: *Editor) Allocator.Error!void {
        const host = s.setup.host orelse return;
        assert(s.offers.len == e.store.offers.len);
        const fresh = s.offers_epoch == null or s.offers_epoch.? != host.packs_epoch;
        if (!fresh and !s.offers_stale and s.tools_epoch == e.store.tools_epoch) return;
        s.tools_epoch = e.store.tools_epoch;
        if (fresh) {
            _ = s.offers_arena.reset(.retain_capacity);
            const a = s.offers_arena.allocator();
            const list = host.packageList();
            const packs = try a.alloc(offers.Pack, list.len);
            for (packs, list) |*p, x| p.* = .{
                .name = try a.dupe(u8, x.name),
                .shipped = x.shipped,
                .programs = try a.dupe(u8, x.pkg.programs),
            };
            const got = try offers.read(&s.ctx, a, packs);
            for (got.refused) |why| try e.say(why);
            s.offers = got.offers;
            e.store.offers = got.offers;
            s.offers_epoch = host.packs_epoch;
        }
        _ = s.where_arena.reset(.retain_capacity);
        const a = s.where_arena.allocator();
        const saved: config.tools.Tools = if (s.setup.root.len > 0)
            try sims.read(&s.ctx, a, s.setup.root)
        else
            .{};
        try offers.locate(&s.ctx, a, s.offers, &saved);
        try s.whose.fill(a, s.offers);
        e.store.box = offers.box(&s.ctx);
        s.offers_stale = false;
        s.choice_of = null;
        e.flags.ui_stale = true;
    }

    /// Looks again which programs there are and which one runs, when a program, the config, the
    /// netlist dialect or the project's kit changed.
    fn refreshChoice(s: *Session, e: *Editor) Allocator.Error!void {
        const pin = if (e.project.techMap()) |m| m.simulator orelse "" else "";
        const epoch = if (s.setup.table) |t| t.epoch else 0;
        var kit: std.hash.Wyhash = .init(0);
        kit.update(pin);
        kit.update(e.session.root);
        for (e.project.manifest.sets) |x| {
            kit.update(x.name);
            kit.update(x.value);
        }
        const now: [3]u64 = .{ epoch, e.dialect, kit.final() };
        if (s.choice_of) |was| if (std.mem.eql(u64, &was, &now)) return;
        s.choice_of = now;
        _ = s.choice_arena.reset(.retain_capacity);
        const a = s.choice_arena.allocator();
        try editor.sim_choice.refresh(e, &s.ctx, a);
        try editor.layout_choice.refresh(e, a);
    }

    /// Starts package `name` again, its module and its child.
    fn restart(s: *Session, e: *Editor, name: []const u8) Allocator.Error!void {
        const host = s.setup.host orelse return;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        var notes: std.ArrayList([]const u8) = .empty;
        if (!try host.restart(&s.ctx, arena.allocator(), name, &notes)) return;
        if (notes.items.len > 0) return e.say(notes.items[0]);
        try e.sayf("{s}: started again", .{name});
    }

    /// Writes the choice and makes it at once: the next call of `cap` goes to `package`.
    fn provide(s: *Session, e: *Editor, cap: []const u8, package: []const u8) Allocator.Error!void {
        const dyn = s.setup.dyn orelse return e.say("no plugin provides it");
        if (s.setup.root.len == 0) return e.say("the store needs a user config directory");
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const answers = for (try dyn.providers(a, cap)) |id| {
            if (std.mem.eql(u8, dyn.whoOf(id).name, package)) break true;
        } else false;
        if (!answers) return e.sayf("{s} does not provide {s}", .{ package, cap });
        const row: config.tools.Row = .{ .provider = .{ .cap = cap, .package = package } };
        if (try sims.save(&s.ctx, a, s.setup.root, e.cfg, row)) |why| return e.say(why);
        _ = dyn.choose(cap, package);
        e.flags.ui_stale = true;
        try e.sayf("{s} now answers for {s}", .{ package, cap });
    }

    // ---- polling ----

    fn poll(s: *Session, e: *Editor) Allocator.Error!void {
        // The permission dialog's rows borrow the index: a new one waits until it closes.
        if (s.refresh) |j| if (j.done.load(.acquire) and e.dialogs.open != .grants) {
            s.finish(j);
            s.refresh = null;
            switch (j.out) {
                .ok => |x| {
                    if (s.index) |old| s.drop(old);
                    s.index = j;
                    const day = x.expires();
                    try s.setNote("");
                    try s.note.print(s.gpa, "Index serial {d}, valid through {s}", .{ x.serial, &day });
                },
                .err => |why| {
                    try s.setNote("");
                    try s.note.print(s.gpa, NOT_READ ++ "{s}", .{plain(why)});
                    s.drop(j);
                },
            }
            try listing.rebuild(s, e);
            if (s.again) {
                s.again = false;
                try s.startRefresh(e);
            }
        };
        try page_jobs.poll(s, e);
        try private.poll(s, e);
        if (s.tags) |j| if (j.done.load(.acquire)) {
            s.finish(j);
            s.tags = null;
            if (s.shown_tags) |old| s.drop(old);
            s.shown_tags = j;
            try listing.rebuild(s, e);
        };
        try output.frame(s, e);
        if (s.job) |j| if (j.done.load(.acquire)) {
            s.finish(j);
            s.job = null;
            defer s.drop(j);
            try installs.finishJob(s, e, j);
        };
    }

    // ---- the listing ----

    /// Lists the unsigned index `file` instead of the store's, and nothing installs from it: an
    /// author's own listing (`schemify plugin preview`). What is wrong with it, or null.
    pub fn look(s: *Session, e: *Editor, file: []const u8) Allocator.Error!?[]const u8 {
        const a = s.preview_arena.allocator();
        assert(s.preview == null);
        const text = switch (try platform.fs.read(s.ctx.io, a, file)) {
            .ok => |b| b,
            .err => |why| return why,
        };
        var bad: store.Error = undefined;
        s.preview = store.readPreview(a, text, &bad) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return try std.fmt.allocPrint(a, "{s}: {f}", .{ file, bad }),
        };
        s.setup.url = "";
        try listing.rebuild(s, e);
        try cmd.open(e, false);
        const first = s.preview.?.entries;
        if (first.len > 0) _ = try cmd.run(e, .store_pick, first[0].name, "");
        return null;
    }

    /// What the overlay lists from: the preview being looked at, else the verified index.
    pub fn catalogue(s: *const Session) ?*const store.Index {
        if (s.preview) |*p| return p;
        return s.liveIndex();
    }

    pub fn liveIndex(s: *const Session) ?*const store.Index {
        const j = s.index orelse return null;
        return &j.out.ok;
    }

    /// Reads `lua/store.lua` again (a bad line is skipped, as the config reads it).
    pub fn readFile(s: *Session) Allocator.Error!void {
        _ = s.file_arena.reset(.retain_capacity);
        s.file = .{};
        if (s.setup.root.len == 0) return;
        const a = s.file_arena.allocator();
        const path = try std.fs.path.join(a, &.{ s.setup.root, config.store.FILE });
        const text = switch (try platform.fs.read(s.ctx.io, a, path)) {
            .ok => |b| b,
            .err => return,
        };
        var warnings: std.ArrayList([]const u8) = .empty;
        s.file = try config.store.parse(a, text, &warnings);
    }

    // ---- jobs ----

    /// The package paths, or why the store cannot install here (said, null).
    pub fn ready(s: *Session, e: *Editor) ?*const packages.Paths {
        if (s.job != null) {
            e.say("the store is busy with another install") catch {};
            return null;
        }
        if (s.setup.root.len == 0 or s.setup.paths == null) {
            e.say("the store needs a user config directory") catch {};
            return null;
        }
        return &s.setup.paths.?;
    }

    /// Writes `next` as the store file, keeping the current one to put back; false (said)
    /// when the write failed.
    pub fn save(s: *Session, e: *Editor, j: *Job(Ran), next: *const StoreFile) Allocator.Error!bool {
        j.revert = try installs.without(j.arena.allocator(), &s.file, "");
        if (try store_ops.saveSpecs(&s.ctx, j.arena.allocator(), s.setup.root, next)) |why| {
            try e.sayf("{s}: {s}", .{ config.store.FILE, why });
            s.drop(j);
            return false;
        }
        s.job = j;
        return true;
    }

    pub fn job_(s: *Session, comptime T: type) Allocator.Error!*Job(T) {
        const j = try s.gpa.create(Job(T));
        j.* = .{ .arena = .init(s.gpa) };
        return j;
    }

    /// Starts `func(args)` on a lent task; without concurrency it runs here, now.
    pub fn spawn(s: *Session, j: anytype, comptime func: anytype, args: anytype) void {
        j.task = s.ctx.io.concurrent(func, args) catch blk: {
            @call(.auto, func, args);
            break :blk null;
        };
        assert(j.task != null or j.done.load(.acquire));
    }

    /// Joins a done job's task.
    pub fn finish(s: *Session, j: anytype) void {
        assert(j.done.load(.acquire));
        if (j.task) |*t| t.await(s.ctx.io);
        j.task = null;
    }

    /// Waits for `j`'s task (if any) and frees it.
    pub fn drop(s: *Session, j: anytype) void {
        if (j.task) |*t| t.await(s.ctx.io);
        j.arena.deinit();
        s.gpa.destroy(j);
    }

    fn setNote(s: *Session, text: []const u8) Allocator.Error!void {
        s.note.clearRetainingCapacity();
        try s.note.appendSlice(s.gpa, text);
    }
};

// ---- tasks (run on a lent thread; each writes only its job) ----

fn fetchTask(j: *Job(Fetched), ctx: *const platform.Context, url: []const u8, keys: []const store.Key, state: ?[]const u8, now: i64) void {
    defer j.done.store(true, .release);
    j.out = store_ops.fetch(ctx, j.arena.allocator(), url, keys, state, now) catch .{ .err = "out of memory" };
}
