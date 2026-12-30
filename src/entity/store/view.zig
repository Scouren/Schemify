//! The store overlay's tables: what the open overlay shows, the permission dialog's question, the
//! rows the editor asks the overlay's session for, and what the session lists. Written only by the
//! editor's store arms (`interactor/commands/store_cmd.zig`) and the session
//! (`interactor/store/overlay.zig`); the store presenter reads them.
//!
//! Memory: `View` texts are `gpa`-owned; `Req` strings live in `req_arena` until the
//! session takes them; a `Consent` lives in the dialog arena; `items`, `note`, `page_*`
//! belong to the session. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const items = @import("items.zig");
const programs = @import("programs.zig");
const tab_mod = @import("tab.zig");
const Item = items.Item;

/// See `items.Tab`.
pub const Tab = items.Tab;

/// The banner over a listing opened to look at (`schemify plugin preview`).
pub const PREVIEW_BANNER = "Your listing as the store will show it; nothing installs from here";
/// Why an install from it is refused.
pub const NOT_LIVE = "this is a preview: publish the listing first";
/// The footer with no `store_index`.
pub const NO_INDEX = "No Marketplace address is set (Settings, Application)";
/// The footer while a fetch runs.
pub const CHECKING = "Checking the store index…";

/// A plugin page's sections: `(word, title)`.
pub const PLUGIN_PAGES = [_][2][]const u8{
    .{ "details", "Details" },
    .{ "settings", "Settings" },
    .{ "permissions", "Permissions" },
    .{ "tools", "Agent tools" },
    .{ "changelog", "Changelog" },
};
/// A theme page's sections.
pub const THEME_PAGES = [_][2][]const u8{
    .{ "tokens", "Tokens" },
    .{ "variants", "Variants" },
};
/// The category chips of each tab (after All), in `Tab` order.
pub const CHIPS = [_][]const []const u8{
    &.{
        "sizing",     "simulation", "layout", "verification",
        "interop",    "docs",       "agent",  "version-control",
        items.THEMES,
    },
    &.{ "spice", "verilog-a", "mixed-signal", "licensed" },
    &.{ "open", "predictive", "nda" },
    &.{ "layout", "signoff", "licensed" },
    &.{ "dark", "light", "high-contrast", "vscode" },
    &.{},
};

comptime {
    assert(CHIPS.len == std.enums.values(Tab).len);
}

/// How a simulator's or PDK's page installs or finds a program: the install-mode card Save and
/// Probe read (`store.mode.<dl|local|ssh|root>`).
pub const Way = enum(u2) { download, existing, remote };

/// The tabs a Rack of the app takes over, and the title it must have.
pub const RACKS = [_]struct { tab: Tab, title: []const u8 }{
    .{ .tab = .sim, .title = "Simulators" },
    .{ .tab = .layout, .title = "Layout" },
    .{ .tab = .pdk, .title = "PDKs" },
};

/// Most tabs of installed packages the strip shows; the rest open from their package's page.
pub const PACK_TABS_MAX = 8;

/// A started package's marketplace tab (`interactor/store/pack_tabs.zig`).
pub const PackTab = struct {
    /// The package as the plugin host names it, its name in the tab's ids, and its title.
    package: []const u8,
    key: []const u8,
    title: []const u8,
    shipped: bool,
    /// Its name in the store, its publisher there ("" not listed) and the verified tick.
    item: []const u8,
    publisher: []const u8 = "",
    verified: bool = false,
    /// It has a module of its own that may draw the page, and the module runs.
    module: ?u32 = null,
    /// Why it does not run as it should ("" it does).
    fault: []const u8 = "",
    /// The page last accepted: its module's, else its file's.
    body: tab_mod.Body = .{ .text = "", .slots = &.{}, .commands = &.{} },
    /// Why the page its module sent last was refused ("" it was not).
    refused: []const u8 = "",
    /// `late`: its module has not drawn it two seconds after it was opened.
    drawn: enum { waits, late } = .waits,
};

/// What the open overlay shows.
pub const View = struct {
    tab: Tab = .plugin,
    /// Whose tab it is when `tab` is `pack`: a `PackTab.key`.
    pack: []u8 = &.{},
    way: Way = .download,
    /// The page section shown (a `PLUGIN_PAGES`/`THEME_PAGES` word); empty: the first.
    page: []const u8 = "",
    /// The one category shown (a `CHIPS` word); null: all.
    category: ?[]const u8 = null,
    /// An unsearched list in name order instead of by installs.
    by_name: bool = false,
    query: []u8 = &.{},
    /// The picked package's name; empty: none.
    pick: []u8 = &.{},
};

/// One row of the permission dialog: a grant, the publisher's reason, and whether the
/// installed version was not given it.
pub const Row = struct { word: []const u8, reason: []const u8, new: bool };

/// The permission dialog's question: install `name` at `version`, which requests `rows`;
/// `grant` is what the spec gets once allowed.
pub const Consent = struct {
    name: []const u8,
    version: []const u8,
    /// `Install`, `Update` or `Enable` (a built-in's spec).
    verb: []const u8,
    rows: []const Row,
    grant: []const []const u8,
    /// A package file, a repository or a bundle: the session holds what Allow installs.
    private: bool = false,
    /// A program a package offers (`name` is its id): the sha256 of the file shown (of the lock
    /// file, for a Python environment).
    program: []const u8 = "",
};

/// A program a started package offers, as this computer has it (`interactor/store/offers.zig`).
pub const Offer = struct {
    /// The package as the plugin host names it, whether the app ships it, its directory.
    package: []const u8,
    shipped: bool,
    dir: []const u8,
    row: *const programs.Row,
    /// This platform's line; null: none.
    way: ?*const programs.Way,
    /// The way's lock file, if it has one, as it is now: its sha256 and how many packages it lists;
    /// or why it cannot be used.
    lock: []const u8 = "",
    lock_rows: usize = 0,
    lock_why: []const u8 = "",
    /// The one PATH has that the store did not install ("" none): the person's, never touched. And
    /// the version it says it is ("" not known).
    theirs: []const u8 = "",
    theirs_version: []const u8 = "",
    /// The last install printed something that can be read again.
    log: bool = false,
    /// The version the store installed ("" none).
    installed: []const u8 = "",
    /// The program's file, where the store or PATH has it ("" not here).
    found: []const u8 = "",
    /// The person's own path for it ("" none).
    own: []const u8 = "",
    /// The ssh host the person named for it ("" none).
    host: []const u8 = "",

    /// Whether a run can start it, here or on that host.
    pub fn usable(o: *const Offer) bool {
        return o.own.len + o.installed.len + o.found.len + o.host.len > 0;
    }

    /// The maker's page for this platform, beside a way that installs; null: none.
    pub fn page(o: *const Offer) ?*const programs.Way {
        const w = o.way orelse return null;
        if (w.method == .page) return null;
        for (o.row.ways) |*x| {
            const here = x.os == w.os and (x.arch == w.arch or x.arch == .any);
            if (x.method == .page and here) return x;
        }
        return null;
    }

    /// Whether the person's row runs the one that was on this computer before.
    pub fn runsTheirs(o: *const Offer) bool {
        return o.own.len > 0 and std.mem.eql(u8, o.own, o.theirs);
    }

    /// Where it is, in a few words: the page's, the menu's and the agent's.
    pub fn state(o: *const Offer, a: Allocator) Allocator.Error![]const u8 {
        if (o.own.len > 0) return "Your own";
        if (o.installed.len > 0) return std.fmt.allocPrint(a, "Installed {s}", .{o.installed});
        if (o.found.len > 0) return "Found here";
        if (o.host.len > 0) return std.fmt.allocPrint(a, "On {s}", .{o.host});
        return if (o.row.bring.len > 0) "Bring your own" else "Not installed";
    }
};

/// One simulator a run can be given, as the page, the Simulation menu and `sim.list` say it.
pub const Choice = struct {
    name: []const u8,
    title: []const u8,
    /// See `Offer.state`.
    state: []const u8,
    /// A run can start it now.
    usable: bool,
    /// What it needs first ("" nothing).
    needs: []const u8 = "",
    /// The person's own (`SimRow.origin` grammar), not an offered program.
    own: bool = false,
};

/// Which simulator runs.
pub const Chosen = struct {
    /// What Simulate starts now ("" nothing can), and why that one.
    runs: []const u8 = "",
    why: []const u8 = "",
    /// What the person's default and the project say ("" or `auto`: nothing).
    user: []const u8 = "",
    project: []const u8 = "",
};

/// The layout checks, `(word, title)`, and the form's field that holds each one's arguments.
pub const CHECKS = [4][2][]const u8{
    .{ "drc", "DRC" }, .{ "erc", "ERC" }, .{ "lvs", "LVS" }, .{ "pex", "PEX" },
};
pub const CHECK_FIELDS = [4]Field{ .drc, .erc, .lvs, .pex };

/// Which program runs a layout check, as the Layout page says it.
pub const CheckRow = struct {
    check: []const u8,
    title: []const u8,
    /// The program's name ("" none), and whether the person picked it.
    runs: []const u8 = "",
    picked: bool = false,
    /// The rules it runs with, or what is missing.
    why: []const u8,
    /// A run would start now.
    ready: bool = false,
    /// The programs that can run it.
    picks: []const Pick = &.{},

    pub const Pick = struct { word: []const u8, name: []const u8, usable: bool };
};

/// A layout tool of the person's own (`schemify.tool`): its arguments per check (`CHECKS`' order).
pub const ToolRow = struct {
    name: []const u8,
    path: []const u8,
    host: []const u8,
    found: bool,
    args: [4][]const u8,
};

/// What Check found of a simulator: `name` on `host` gave the divider's voltage, or why not.
pub const Checked = struct {
    name: []const u8 = "",
    host: []const u8 = "",
    text: []const u8 = "",
    /// `missing`: there is no such file, which Save refuses too.
    result: enum { runs, works, fails, missing } = .runs,
};

/// What a build of a package's script may touch here: its own two folders and no network, its own
/// two folders, or (no sandbox on this system) what the person may.
pub const Box = enum { closed, files, open };

/// What an install printed, shown under its program; `id` "": nothing. And the program whose last
/// install failed, with why.
pub const Output = struct {
    id: []const u8 = "",
    text: []const u8 = "",
    /// The person turned its box back from the end (the view says so each frame).
    held: bool = false,
    failed: []const u8 = "",
    why: []const u8 = "",
};

/// The program install that runs; `id` "": none.
pub const Progress = struct {
    id: []const u8 = "",
    /// What it does, as the slot says it (`Downloading, 41 %`).
    text: []const u8 = "",
};

/// One PDK family of the PDKs tab: where its kit comes from, its pinned version (git and url
/// families; empty for ciel) and the versions `pdk.list_remote` listed (newest first).
pub const PdkFamily = struct {
    family: []const u8,
    source: []const u8,
    pinned: []const u8 = "",
    versions: []const []const u8 = &.{},
    /// What the page says of it: its name, maker and licence, a sentence, and `(key, value)` facts.
    title: []const u8 = "",
    maker: []const u8 = "",
    about: []const u8 = "",
    facts: []const [2][]const u8 = &.{},
};

/// A kit that stays on its server (`pdks.remote`).
pub const PdkRemote = struct {
    family: []const u8,
    /// `[user@]host:/path`, the models file under it and its dialect.
    dest: []const u8,
    models: []const u8,
    dialect: []const u8,
    trusted: bool,
    /// The project uses it.
    active: bool,
};

/// The fields of the form that adds one, `(word, name, what it wants)`; the last may be empty.
pub const REMOTE_FIELDS = [5][3][]const u8{
    .{ "family", "Name", "Small letters, digits and _: tsmc28" },
    .{ "dest", "Server", "[user@]host:/path/to/the/kit" },
    .{ "models", "Models", "The corner library, under that path: models/cln28.scs" },
    .{ "dialect", "Written in", "spice, hspice or spectre" },
    .{ "section", "Section", "Of the models file. Empty: it has none" },
};

/// One install of the project's PDK store.
pub const PdkInstall = struct {
    family: []const u8,
    version: []const u8,
    flags: Flags,

    /// Its state: `complete` (its `STATE` reads `ok`), `active` (the manifest uses it:
    /// `pdk.use` made it the project's technology), `locked` (the lockfile pins it).
    pub const Flags = bitpack struct(u8) {
        complete: bool = false,
        active: bool = false,
        locked: bool = false,
        _: u5 = 0,
    };
};

/// What the PDKs tab lists; set by the session from its PDK worker.
const Pdks = struct {
    families: []const PdkFamily = &.{},
    installs: []const PdkInstall = &.{},
    remotes: []const PdkRemote = &.{},
    /// The installs the last `pdk.prune` listed: what its confirm removes.
    unused: usize = 0,
    /// The step the worker is on (`sky130 2025.01: ciel enable`); empty when idle.
    progress: []const u8 = "",
    /// The last command's outcome line, and why the kit's own directory typed last was not taken.
    message: []const u8 = "",
    local_why: []const u8 = "",
    /// The rows were read for this open overlay.
    loaded: bool = false,

    /// The kit the project uses, else the first one the page lists ("" none is read yet).
    pub fn used(p: *const Pdks) []const u8 {
        for (p.installs) |x| if (x.flags.active) return x.family;
        return if (p.families.len > 0) p.families[0].family else "";
    }
};

/// One program of the Simulators tab: a built-in or an installed wrapper, with the user's
/// row over it (`path`, `args`, `env`, `host`; empty: the defaults).
pub const SimRow = struct {
    name: []const u8,
    /// `built-in` or `wrapper`.
    origin: []const u8,
    /// The program the run starts when no row sets a path.
    program: []const u8,
    path: []const u8 = "",
    args: []const u8 = "",
    env: []const u8 = "",
    host: []const u8 = "",
    /// The program (or the row's path) exists on this machine.
    found: bool = false,
    /// Of a simulator of the person's own (`origin` grammar): what it reads, the raw files it
    /// writes and their format.
    grammar: []const u8 = "",
    raw: []const u8 = "",
    format: []const u8 = "",

    /// Whether the person defined it.
    pub fn own(r: *const SimRow) bool {
        return std.mem.eql(u8, r.origin, "grammar");
    }
};

/// What the Simulators tab lists; set by the session.
const Sims = struct {
    rows: []const SimRow = &.{},
    /// Wrappers installed but off, each `name: why`.
    refused: []const []const u8 = &.{},
    loaded: bool = false,
};

/// A program row the form saves (strings in the request arena).
pub const SimSave = struct {
    kind: []const u8,
    path: []const u8,
    args: []const []const u8,
    env: []const [2][]const u8,
    host: []const u8,
    /// A simulator of the person's own: what it reads ("" it is a program Schemify knows), its raw
    /// files and their format.
    grammar: []const u8 = "",
    raw: []const []const u8 = &.{},
    format: []const u8 = "",
    /// A layout tool of the person's own: its arguments per check (`CHECKS`' order; all empty: it
    /// is none).
    checks: [4][]const u8 = @splat(""),
};

/// What the Plugins tab's location field names.
pub const How = enum(u2) { file, git, bundle };

/// What the editor asks the overlay's session to do.
pub const Req = union(enum) {
    /// Run PDK command `name` (`pdk.install`, …) with `args` (line-record values) on a worker;
    /// an empty name only reads the project's installs.
    pdk: struct { name: []const u8, args: []const u8 },
    /// Write the Simulators form's row to the tools file (`lua/tools.lua`).
    sim_save: SimSave,
    /// Run the form's program once with its version flag, here or on its `host`.
    sim_probe: SimSave,
    /// Remove the tools-file row of program `kind` on `host` (empty: here).
    sim_forget: struct { kind: []const u8, host: []const u8 },
    /// Fetch the index again (`outdated`: also ask the installed git packages; `fetch`
    /// false: only list again, as a built-in's toggle needs no index).
    refresh: struct { outdated: bool, fetch: bool = true },
    /// Fetch the picked package's README.
    page: []const u8,
    /// Write the spec and install `version` of `name` with `grant`.
    install: struct {
        name: []const u8,
        version: []const u8,
        grant: []const []const u8,
        verb: []const u8,
    },
    /// Remove the spec and the package's files.
    uninstall: []const u8,
    /// Turn the built-in `name` off: its spec goes and an `off` line takes its place.
    disable: []const u8,
    /// Turn the installed package `name` on again: its `off` line goes.
    enable: []const u8,
    /// Probe a package file, a repository or a bundle at `from`, then ask.
    private: struct { how: How, from: []const u8, update: bool = false },
    /// Install what the last private probe found: the person allowed it.
    private_allow,
    /// Install the offered program `id` (from the very file of `sha256` the dialog showed), or
    /// remove what the store installed of it.
    program: struct { id: []const u8, sha256: []const u8, remove: bool },
    /// End the install that runs; show or hide what the last one of program `id` printed.
    program_cancel,
    program_log: []const u8,
    /// Start package `package` again (its strip's Restart).
    restart: []const u8,
    /// Package `package` answers for capability `cap` (`schemify.provider` in the tools file).
    provide: struct { cap: []const u8, package: []const u8 },
};

/// The program form's fields: the program (or the name of the person's own), then its row's texts.
pub const Field = enum { kind, path, args, env, host, grammar, raw, format, drc, lvs, erc, pex };
const FIELDS = std.enums.values(Field).len;

/// A listed image fetched and sha-checked by the session: its media key (`mediaKey`) and
/// its PNG bytes.
pub const Fetched = struct { key: []const u8, bytes: []const u8 };

/// The overlay's session state.
pub const Store = struct {
    view: View = .{},
    /// The tab the overlay showed last: the Store button opens it there.
    last_tab: Tab = .plugin,
    /// Where the list of themes goes back to: it opens from Settings, the View menu or a command.
    back: enum { store, settings } = .store,
    /// Set by the session: what the overlay lists (sorted by name), the footer line,
    /// what the list is over what this computer has (nothing, the fetched index, or a listing
    /// opened with `--store-preview`), the picked page's README.
    items: []const Item = &.{},
    note: []const u8 = "",
    list: enum { here, index, preview } = .here,
    page_name: []const u8 = "",
    page_md: []const u8 = "",
    /// The picked page's changelog ("": the page lists its releases).
    page_log: []const u8 = "",
    /// The picked page's icon, banner, screenshots and README images, and every listed
    /// item's icon, as fetched (an image that failed is not here).
    page_media: []const Fetched = &.{},
    icons: []const Fetched = &.{},
    /// A worker runs (the frame wakes).
    busy: bool = false,
    pdks: Pdks = .{},
    /// The PDKs tab's pick, `<family>[ <version>]`, or `remote` (empty: none); `gpa`-owned.
    pdk_pick: []u8 = &.{},
    /// The program picked on a package's page that the app draws, until the page shows it.
    page_pick: ?[]u8 = null,
    /// The PDKs tab's existing-kit path (`dialog.store.pdk.local.path`; `gpa`-owned).
    pdk_local: []u8 = &.{},
    /// The texts of `REMOTE_FIELDS` (`gpa`-owned).
    pdk_remote: [REMOTE_FIELDS.len][]u8 = @splat(&.{}),
    sims: Sims = .{},
    /// The programs the started packages offer, and the install that runs (the session's).
    offers: []const Offer = &.{},
    /// Bumped when the tools file was written: the session looks at the person's rows again.
    tools_epoch: u32 = 0,
    progress: Progress = .{},
    output: Output = .{},
    box: Box = .open,
    /// The started packages' tabs: the app's own Racks, then the installed ones in their order.
    tabs: []const PackTab = &.{},
    /// The pictures their pages name.
    tab_media: []const Fetched = &.{},
    /// The program form's `Field` texts (`gpa`-owned; empty `kind`: none picked), and what it is
    /// open for: a program Schemify knows, or one of the person's own, new or being changed.
    form: [FIELDS][]u8 = @splat(&.{}),
    form_for: enum { known, new, own, tool, tool_new } = .known,
    /// What runs each layout check, a line about the project's kit, and the person's own layout
    /// tools (the session's).
    checks: []const CheckRow = &.{},
    checks_kit: []const u8 = "",
    tools: []const ToolRow = &.{},
    /// The simulators a run can be given, which one runs, and the last Check (the session's).
    choices: []const Choice = &.{},
    chosen: Chosen = .{},
    checked: Checked = .{},
    /// The Plugins tab's location field (`gpa`-owned): a file, a repository or a bundle.
    from: []u8 = &.{},
    /// What came of it, under the field (`gpa`-owned; "": nothing yet), and whether that is a
    /// refusal.
    from_said: []u8 = &.{},
    from_bad: bool = false,
    consent: ?Consent = null,
    reqs: std.ArrayList(Req) = .empty,
    req_arena: std.heap.ArenaAllocator,

    /// An overlay with nothing listed yet; request strings from `gpa`.
    pub fn init(gpa: Allocator) Store {
        return .{ .req_arena = .init(gpa) };
    }

    /// Frees the view's texts and the request rows.
    pub fn deinit(s: *Store, gpa: Allocator) void {
        gpa.free(s.view.query);
        gpa.free(s.view.pick);
        gpa.free(s.view.pack);
        gpa.free(s.pdk_pick);
        if (s.page_pick) |x| gpa.free(x);
        gpa.free(s.pdk_local);
        for (s.pdk_remote) |x| gpa.free(x);
        gpa.free(s.from);
        gpa.free(s.from_said);
        for (s.form) |f| gpa.free(f);
        s.reqs.deinit(gpa);
        s.req_arena.deinit();
        s.* = undefined;
    }

    /// Says `text` under the location field: what a private install came to.
    pub fn sayFrom(s: *Store, gpa: Allocator, text: []const u8, bad: bool) Allocator.Error!void {
        const next = try gpa.dupe(u8, text);
        gpa.free(s.from_said);
        s.from_said = next;
        s.from_bad = bad;
        assert(s.from_said.len == text.len);
    }

    /// The text of the form's field `f`.
    pub fn field(s: *const Store, f: Field) []const u8 {
        return s.form[@backingInt(f)];
    }

    /// The picked item, if the list holds it.
    pub fn picked(s: *const Store) ?*const Item {
        if (s.view.pick.len == 0) return null;
        return items.byNameIn(s.items, s.view.pick);
    }

    /// The package's tab that shows: the picked one's, or the Rack's that has the open tab.
    pub fn packTab(s: *const Store) ?*const PackTab {
        if (s.view.tab == .pack) {
            for (s.tabs) |*t| if (std.mem.eql(u8, t.key, s.view.pack)) return t;
            return null;
        }
        return s.rackOf(s.view.tab);
    }

    /// The Rack of the app that draws core tab `tab`; null: the app does.
    pub fn rackOf(s: *const Store, tab: Tab) ?*const PackTab {
        for (RACKS) |r| if (r.tab == tab) for (s.tabs) |*t| {
            if (t.shipped and std.mem.eql(u8, t.title, r.title)) return t;
        };
        return null;
    }

    /// Hands the request rows to the session; their strings live until `takeDone`.
    pub fn take(s: *Store) []const Req {
        assert(s.reqs.items.len < 1 << 10);
        return s.reqs.items;
    }

    /// Drops the taken rows and their strings.
    pub fn takeDone(s: *Store) void {
        assert(s.reqs.items.len < 1 << 10);
        s.reqs.clearRetainingCapacity();
        _ = s.req_arena.reset(.retain_capacity);
        assert(s.reqs.items.len == 0);
    }
};

/// The chip word `w` of `tab` (null: `all`, or a word the tab has no chip for).
pub fn chipOf(tab: Tab, w: []const u8) ?[]const u8 {
    for (CHIPS[@backingInt(tab)]) |c| if (std.mem.eql(u8, c, w)) return c;
    return null;
}
