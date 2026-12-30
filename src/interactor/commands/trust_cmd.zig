//! The project trust dialog: a project whose init file (the manifest's `init`, else its settings
//! file) the user has not trusted opens with its plugins off and asks. Trust downloads the missing
//! packages, records the digest of what is then on disk in `<state>/trusted-projects` and asks for
//! a project reload; Skip leaves the plugins off. Nothing here trusts by itself: only a click on
//! the dialog's own buttons (`core.trust.ok|skip`, the dispatch gate answers no other node) records
//! a digest, and a digest already listed is the user's earlier answer.
//!
//! The file runs only into a throwaway `config.Config` (the preview), to list its
//! `schemify.pack.add` specs; nothing it sets is applied. `State.preview` keeps that config and
//! `projectSpecs` hands its specs to the plugin host once `granted`. The download runs on a worker
//! thread: the dialog says "Downloading..." and answers when frame step 14 (`poll`) sees it land; a
//! dialog closed meanwhile trusts nothing. Frame step 14 asks once per project root. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const config = @import("../../entity/config/config.zig");
const packages = @import("../packages/packages.zig");
const platform = @import("../platform/platform.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const PackSpec = packages.PackSpec;
const Err = Allocator.Error;

/// The trusted digests' file inside the state directory.
pub const TRUSTED_FILE = "trusted-projects";
/// Digests kept; trusting one more drops the oldest.
const TRUSTED_MAX = 1024;

/// A project's init file inspected without applying anything (texts in `State.arena`).
pub const Init = struct {
    /// The init file under the project root.
    rel: []const u8,
    /// What the user trusts: 64 lowercase hex digits.
    digest: [64]u8,
    /// The file's specs (borrowed from `State.preview`).
    specs: []const PackSpec,
    /// Per spec: its module is not installed (a package to download).
    absent: []const bool,
    /// One dialog row per package.
    rows: []const []const u8,
    paths: packages.Paths,
    /// The file's own Lua errors, for the status line.
    errors: []const []const u8,
    /// What `applyProject` runs over the editor's config once the project is trusted.
    src: config.Sources,

    /// Whether a package must be downloaded before the project can run.
    pub fn missing(i: *const Init) bool {
        for (i.absent) |a| if (a) return true;
        return false;
    }
};

/// What the project's trust asks, answered or not.
pub const State = struct {
    /// Trusted digests, oldest first (`gpa`-owned).
    trusted: std.ArrayList([]u8) = .empty,
    /// The state directory (`gpa`-owned); null: nothing persists.
    dir: ?[]u8 = null,
    /// The inspection's texts.
    arena: std.heap.ArenaAllocator.State = .{},
    /// The throwaway config whose specs `init` lists.
    preview: ?config.Config = null,
    /// The question waiting for the user.
    init: ?Init = null,
    /// The project root the question was last settled for (`gpa`-owned).
    asked: ?[]u8 = null,
    /// The project's init file is trusted: its specs may load.
    granted: bool = false,
    /// The project had nothing to trust when it opened (no init, settings or tools file).
    nothing: bool = false,
    /// The package download in flight.
    fetch: ?*Fetch = null,

    /// Whether a download runs (the window keeps waking to poll it).
    pub fn fetching(s: *const State) bool {
        return s.fetch != null;
    }

    /// Frees everything.
    pub fn deinit(s: *State, gpa: Allocator) void {
        if (s.fetch) |f| {
            f.thread.join();
            f.release();
        }
        for (s.trusted.items) |d| gpa.free(d);
        s.trusted.deinit(gpa);
        if (s.dir) |d| gpa.free(d);
        if (s.asked) |r| gpa.free(r);
        if (s.preview) |*p| p.deinit();
        s.arena.promote(gpa).deinit();
        s.* = undefined;
    }

    /// Sets the state directory and the trusted digests read from its file (`bytes`: its
    /// text, null when there is none): 64 hex digits per line, the newest `TRUSTED_MAX`.
    pub fn attach(s: *State, gpa: Allocator, dir: []const u8, bytes: ?[]const u8) Err!void {
        assert(dir.len > 0);
        if (s.dir) |d| gpa.free(d);
        s.dir = try gpa.dupe(u8, dir);
        var it = std.mem.tokenizeAny(u8, bytes orelse "", "\r\n");
        while (it.next()) |l| {
            if (l.len != 64) continue;
            for (l) |c| if (!std.ascii.isHex(c)) break else {} else try s.add(gpa, l);
        }
        assert(s.trusted.items.len <= TRUSTED_MAX);
    }

    fn add(s: *State, gpa: Allocator, digest: []const u8) Allocator.Error!void {
        assert(digest.len == 64);
        for (s.trusted.items, 0..) |d, i| if (std.mem.eql(u8, d, digest)) {
            gpa.free(s.trusted.orderedRemove(i));
            break;
        };
        try s.trusted.append(gpa, try gpa.dupe(u8, digest));
        if (s.trusted.items.len > TRUSTED_MAX) gpa.free(s.trusted.orderedRemove(0));
    }

    /// Whether `digest` is one the user trusted.
    pub fn isTrusted(s: *const State, digest: []const u8) bool {
        for (s.trusted.items) |d| if (std.mem.eql(u8, d, digest)) return true;
        return false;
    }

    /// The specs of the project's init file when the user trusts it, else none.
    pub fn projectSpecs(s: *const State) []const PackSpec {
        if (!s.granted) return &.{}; // asking, or answered Skip: nothing is trusted
        const p = s.preview orelse return &.{};
        return p.table.packs.items;
    }
};

/// A package download on its own thread: `specs`, `paths` and `ctx` are borrowed from the
/// state and the app (kept alive while it runs: `prompt` does nothing and `run` answers
/// nothing meanwhile); its report lives in `arena`.
pub const Fetch = struct {
    arena: std.heap.ArenaAllocator,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    ctx: *const platform.Context,
    specs: []const PackSpec,
    paths: packages.Paths,
    report: ?packages.Report = null,

    fn release(f: *Fetch) void {
        assert(f.done.load(.acquire));
        f.arena.deinit();
        // tidy: allow(global-allocator-in-library) `startFetch` made it there
        std.heap.page_allocator.destroy(f);
    }

    fn work(f: *Fetch) void {
        f.report = packages.sync(f.ctx, f.arena.allocator(), f.specs, &f.paths) catch null;
        f.done.store(true, .release);
    }
};

/// The result of `inspect`.
const Inspected = union(enum) { none, err: []const u8, ok: Init };

/// Where a project's trust unit is: its init file, its settings file, or nothing.
const Unit = union(enum) { none, err: []const u8, file: []const u8, settings: []const u8 };

/// The project's init file: `init` under `root` (it must stay inside), else its settings file,
/// else its tools file.
fn unitOf(
    a: Allocator,
    ctx: *const platform.Context,
    root: []const u8,
    init: ?[]const u8,
) Err!Unit {
    assert(root.len > 0);
    if (init) |rel| {
        var bad = rel.len == 0 or std.fs.path.isAbsolute(rel);
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |c| bad = bad or std.mem.eql(u8, c, "..");
        if (bad) {
            const why = "the project file: `init {s}` must name a file inside the project";
            return .{ .err = try std.fmt.allocPrint(a, why, .{rel}) };
        }
        return .{ .file = try std.fs.path.join(a, &.{ root, rel }) };
    }
    // Settings writes the project's options and its checks' steps to these files.
    for ([_][]const u8{ config.settings.FILE, config.tools.FILE }) |rel| {
        const file = try std.fs.path.join(a, &.{ root, rel });
        if (platform.fs.exists(ctx.io, file)) return .{ .settings = file };
    }
    return .none;
}

/// The project's `lua/` modules as the config's files; each one's hash line goes to `h`.
fn modules(
    ctx: *const platform.Context,
    a: Allocator,
    root: []const u8,
    h: *std.ArrayList(u8),
) Err![]const config.File {
    assert(root.len > 0);
    const lua = try std.fs.path.join(a, &.{ root, "lua" });
    var listed: std.ArrayList([]const u8) = .empty;
    try platform.fs.listFiles(ctx.io, a, lua, &.{}, &listed);
    var files: std.ArrayList(config.File) = .empty;
    for (listed.items) |f| {
        const bytes = switch (try platform.fs.read(ctx.io, a, f)) {
            .ok => |b| b,
            .err => "",
        };
        const under = std.mem.startsWith(u8, f, lua);
        const rel = if (under) std.mem.trimStart(u8, f[lua.len..], "/") else f;
        const path = try std.fmt.allocPrint(a, "lua/{s}", .{rel});
        try files.append(a, .{ .path = path, .bytes = bytes });
        try h.print(a, "lua {s} {s}\n", .{ rel, packages.sha256Hex(bytes) });
    }
    return files.items;
}

/// Runs the unit into a throwaway config to list its packages, finds which are installed
/// under `root` and computes the digest the user trusts; texts in `a`, the config in `s`.
fn inspect(
    s: *State,
    ctx: *const platform.Context,
    a: Allocator,
    root: []const u8,
    manifest_init: ?[]const u8,
) Err!Inspected {
    assert(root.len > 0);
    const unit = try unitOf(a, ctx, root, manifest_init);
    const path = switch (unit) {
        .none => return .none,
        .err => |why| return .{ .err = why },
        .file, .settings => |p| p,
    };
    const source = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |b| b,
        .err => |why| return .{ .err = why },
    };
    var h: std.ArrayList(u8) = .empty;
    try h.print(a, "schemify-project-trust 1\n{s}\n", .{packages.sha256Hex(source)});
    const files = try modules(ctx, a, root, &h);
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.load(ctx.gpa, .clean, &.{}, .{}, a, &reqs);
    errdefer cfg.deinit();
    const is_file = unit == .file;
    const src: config.Sources = .{
        .path = if (is_file) path else null,
        .name = std.fs.path.basename(path),
        .init = if (is_file) source else null,
        .root = root,
        .files = files,
    };
    try cfg.runProject(&src, a, &reqs);
    var errors: std.ArrayList([]const u8) = .empty;
    for (reqs.items) |r| switch (r) {
        .notify => |n| if (n.level == .err) try errors.append(a, n.text),
        else => {},
    };
    const paths = try packages.Paths.project(a, root, "git");
    const specs = cfg.table.packs.items;
    const absent = try a.alloc(bool, specs.len);
    const rows = try a.alloc([]const u8, specs.len);
    for (specs, absent, rows) |*spec, *ab, *row| {
        const hash = try moduleHash(ctx, a, spec, &paths);
        ab.* = hash == null;
        try h.print(a, "pack {s} {s} grant {s} fuel {d} module {s}\n", .{
            spec.name,
            try sourceText(a, spec.source),
            try std.mem.join(a, ",", spec.grant),
            spec.fuel orelse 0,
            if (hash) |x| x[0..] else "absent",
        });
        row.* = try rowText(a, spec, ab.*);
    }
    if (s.preview) |*p| p.deinit();
    s.preview = cfg;
    return .{ .ok = .{
        .rel = if (is_file)
            std.fs.path.basename(path)
        else
            std.mem.trimStart(u8, path[std.mem.trimEnd(u8, root, "/").len..], "/"),
        .digest = packages.sha256Hex(h.items),
        .specs = s.preview.?.table.packs.items,
        .absent = absent,
        .rows = rows,
        .paths = paths,
        .errors = errors.items,
        .src = src,
    } };
}

/// The hash of `spec`'s installed module, null when it is not installed.
fn moduleHash(
    ctx: *const platform.Context,
    a: Allocator,
    spec: *const PackSpec,
    paths: *const packages.Paths,
) Err!?[64]u8 {
    const found = switch (try packages.locate(ctx, a, spec, paths)) {
        .ok => |i| i,
        .err => return null,
    };
    const dir = try packages.locate_mod.packageDir(a, spec, paths);
    const hashed = try packages.locate_mod.lockFile(ctx, a, found.module.file, dir);
    return switch (try platform.fs.read(ctx.io, a, hashed)) {
        .ok => |b| packages.sha256Hex(b),
        .err => null,
    };
}

/// One dialog row: name, source, grants, and whether it downloads.
fn rowText(a: Allocator, spec: *const PackSpec, absent: bool) Err![]const u8 {
    const grants = if (spec.grant.len == 0)
        "no grants"
    else
        try std.fmt.allocPrint(a, "grants {s}", .{try std.mem.join(a, ", ", spec.grant)});
    const src = try sourceText(a, spec.source);
    const state = if (absent) "download" else "installed";
    return std.fmt.allocPrint(a, "{s} ({s}): {s}; {s}", .{ spec.name, src, grants, state });
}

/// A source as one line: `git <url>[@<rev>]`, `url <url> <sha>`, `path <dir>`, `index <v> ...`.
fn sourceText(a: Allocator, src0: packages.Source) Err![]const u8 {
    var src = src0;
    assert(src != .index or src.index.version.len > 0);
    var head: std.ArrayList(u8) = .empty;
    while (src == .index) { // `index` wraps the source it fetches: one level in practice
        try head.print(a, "index {s} ", .{src.index.version});
        src = src.index.fetch.*;
    }
    const tail = switch (src) {
        .git => |g| if (g.rev) |r|
            try std.fmt.allocPrint(a, "git {s}@{s}", .{ g.url, r })
        else
            try std.fmt.allocPrint(a, "git {s}", .{g.url}),
        .url => |u| try std.fmt.allocPrint(a, "url {s} {s}", .{ u.url, u.sha256 }),
        .path => |p| try std.fmt.allocPrint(a, "path {s}", .{p}),
        .builtin => |b| try std.fmt.allocPrint(a, "builtin {s}", .{b}),
        .file => |f| try std.fmt.allocPrint(a, "file {s} {s}", .{ f.path, f.sha256 }),
        .index => unreachable,
    };
    return std.mem.concat(a, u8, &.{ head.items, tail });
}

/// Frame step 14: once per project root, inspects the init file and, when its digest is not
/// trusted, opens the dialog (no other dialog open). Returns whether it opened.
pub fn prompt(e: *Editor) Err!bool {
    const s = &e.trust;
    assert(e.session.root.len > 0);
    const ctx = e.sim.ctx orelse return false;
    if (e.dialogs.modal() or s.fetching()) return false;
    if (s.asked) |r| if (std.mem.eql(u8, r, e.session.root)) return false;
    if (s.asked) |r| e.gpa.free(r);
    s.asked = try e.gpa.dupe(u8, e.session.root);
    s.init = null;
    s.granted = false;
    s.nothing = false;
    if (e.cfg) |cfg| if (cfg.project_ran) try dropProject(e, cfg);
    var arena = s.arena.promote(e.gpa);
    defer s.arena = arena.state; // what `inspect` and `ask` allocated stays owned by `s`
    _ = arena.reset(.retain_capacity);
    switch (try inspect(s, ctx, arena.allocator(), e.session.root, e.project.manifest.init)) {
        .none => {
            s.nothing = true;
            return false;
        },
        .err => |why| {
            try e.say(why);
            return true;
        },
        .ok => |init| {
            for (init.errors) |msg| try e.say(msg);
            if (s.isTrusted(&init.digest)) {
                s.granted = true; // the user's earlier answer, for this exact content
                try applyProject(e, &init.src);
                return false;
            }
            s.init = init;
            try ask(e, "");
            return true;
        },
    }
}

/// The question of the open project is asked again (`prompt`): the person went on without trust and
/// now wants what only a trusted project has.
pub fn askAgain(e: *Editor) void {
    const s = &e.trust;
    if (s.asked) |r| e.gpa.free(r);
    s.asked = null;
}

/// Opens (or refreshes) the dialog with `note`.
fn ask(e: *Editor, note: []const u8) Allocator.Error!void {
    const text = try e.dialogs.strings().dupe(u8, note);
    e.showDialog(.{ .plugins = .{ .note = text } }, "core.trust");
    assert(e.dialogs.open == .plugins);
}

/// `core.trust.ok` and `core.trust.skip` (dispatch already checked the node is the button).
pub fn run(e: *Editor, cmd: Cmd) Allocator.Error!bool {
    assert(cmd == .trust_project or cmd == .skip_project);
    if (e.dialogs.open != .plugins) return false;
    const s = &e.trust;
    const init = s.init orelse return false;
    if (s.fetching()) return true; // Neither button answers while the download runs
    if (cmd == .skip_project) {
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(e.gpa);
        for (init.specs, 0..) |sp, i| {
            try names.print(e.gpa, "{s}{s}", .{ if (i > 0) ", " else "", sp.name });
        }
        s.init = null;
        s.granted = false;
        e.closeDialog();
        if (names.items.len == 0) {
            try e.sayf("project not trusted: {s} is not used", .{init.rel});
        } else {
            const off = "project plugins off ({s}): values keep their cached results";
            try e.sayf(off, .{names.items});
        }
        return true;
    }
    if (init.missing()) try startFetch(e, init) else try trustAndReload(e);
    return true;
}

/// Starts the download of the missing packages on a worker thread.
fn startFetch(e: *Editor, init: Init) Err!void {
    assert(init.missing());
    const ctx = e.sim.ctx orelse return e.say("trust: no way to download in this session");
    // tidy: allow(global-allocator-in-library) the download thread owns its worker
    const pa = std.heap.page_allocator;
    const f = try pa.create(Fetch);
    f.* = .{ .arena = .init(pa), .ctx = ctx, .specs = init.specs, .paths = init.paths };
    f.thread = std.Thread.spawn(.{}, Fetch.work, .{f}) catch |err| {
        f.done.store(true, .release);
        f.release();
        return e.sayf("trust: cannot start the download: {t}", .{err});
    };
    e.trust.fetch = f;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(e.gpa);
    for (init.specs, init.absent) |sp, absent| {
        if (!absent) continue;
        try names.print(e.gpa, "{s}{s}", .{ if (names.items.len > 0) ", " else "", sp.name });
    }
    const note = try std.fmt.allocPrint(e.gpa, "Downloading {s}...", .{names.items});
    defer e.gpa.free(note);
    try e.say(note);
    try ask(e, note);
}

/// Frame step 14: takes a finished download. Success trusts and reloads; a failure keeps the
/// dialog open and says why; a dialog closed meanwhile trusts nothing. Returns whether
/// anything changed.
pub fn poll(e: *Editor) Err!bool {
    const s = &e.trust;
    const f = s.fetch orelse return false;
    if (!f.done.load(.acquire)) return false;
    assert(f.specs.len > 0); // a download has packages
    f.thread.join();
    s.fetch = null;
    defer f.release();
    const rep = f.report orelse {
        try e.say("trust: the download ran out of memory");
        return true;
    };
    if (e.dialogs.open != .plugins or s.init == null) {
        try e.say("trust: the dialog was closed, nothing is trusted");
        return true;
    }
    if (rep.failed == 0) {
        try trustAndReload(e);
        return true;
    }
    var failed: std.ArrayList(u8) = .empty;
    defer failed.deinit(e.gpa);
    for (rep.lines.items) |l| if (std.mem.indexOf(u8, l, ": error: ") != null) {
        try failed.print(e.gpa, "{s}{s}", .{ if (failed.items.len > 0) "; " else "", l });
    };
    const note = try std.fmt.allocPrint(e.gpa, "Download failed: {s}", .{failed.items});
    defer e.gpa.free(note);
    try e.say(note);
    try ask(e, note); // the question stays open
    return true;
}

/// Records the digest of what is now on disk and asks for the project to reload.
fn trustAndReload(e: *Editor) Allocator.Error!void {
    const s = &e.trust;
    const ctx = e.sim.ctx orelse return e.say("trust: no way to read the project in this session");
    // The state's own arena, not reset: `now` replaces `init` (its specs borrow the new
    // preview) when the question stays open.
    var arena = s.arena.promote(e.gpa);
    defer s.arena = arena.state;
    const root = e.session.root;
    const now = switch (try inspect(s, ctx, arena.allocator(), root, e.project.manifest.init)) {
        .ok => |i| i,
        .none => return e.say("trust: the init file is gone"),
        .err => |why| {
            try e.say(why);
            return ask(e, why);
        },
    };
    s.init = now;
    if (now.missing()) {
        try e.say("a package is still not installed");
        return ask(e, "a package is still not installed");
    }
    try s.add(e.gpa, &now.digest);
    try persist(e);
    // The digest the user trusts covers the modules just installed.
    s.init = null;
    s.granted = true;
    try applyProject(e, &now.src);
    e.closeDialog();
    e.saves.project_reload = true;
    assert(s.isTrusted(&now.digest));
}

/// Records the digest of the project's files as they are on disk now, when the person trusts the
/// project or it had nothing to trust: the Settings overlay just wrote one of them for them, so the
/// next start does not ask again. The plugin host's specs (`preview`) stay as they are.
pub fn retrust(e: *Editor) Err!void {
    const s = &e.trust;
    if (!s.granted and !s.nothing) return;
    const ctx = e.sim.ctx orelse return;
    var tmp: State = .{};
    defer tmp.deinit(e.gpa);
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const root = e.session.root;
    switch (try inspect(&tmp, ctx, arena.allocator(), root, e.project.manifest.init)) {
        .ok => |now| {
            try s.add(e.gpa, &now.digest);
            try persist(e);
        },
        .none, .err => {},
    }
}

/// Runs the trusted project over the editor's config: its settings file, its tools file's steps and
/// its init file win over the user's, and the editor's options follow. Its packages are the plugin
/// host's (`projectSpecs`): the config's list keeps the user's own. The file's errors were said by
/// `inspect`.
fn applyProject(e: *Editor, src: *const config.Sources) Allocator.Error!void {
    const cfg = e.cfg orelse return;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const packs = &cfg.table.packs;
    const users = try a.dupe(PackSpec, packs.items);
    var reqs: std.ArrayList(config.Request) = .empty;
    try cfg.runProject(src, a, &reqs);
    assert(packs.capacity >= users.len);
    packs.clearRetainingCapacity();
    packs.appendSliceAssumeCapacity(users);
    var o = e.opts.toOptions(&cfg.table.opts);
    for (0..config.options.OPTIONS.len) |i| switch (cfg.table.layerOf(i)) {
        .project, .project_settings => o.set(i, cfg.table.opts.get(i)),
        else => {},
    };
    e.opts = .fromOptions(&o);
    const chosen = cfg.table.layerOf(config.options.find("simulator").?);
    if (chosen == .project or chosen == .project_settings) @import("sim_choice.zig").follow(e);
    e.flags.ui_stale = true;
}

/// The config was loaded anew: a trusted project's own is laid over it again.
pub fn again(e: *Editor) Err!void {
    const s = &e.trust;
    if (!s.granted) return;
    if (s.asked) |r| e.gpa.free(r);
    s.asked = null;
    _ = try prompt(e); // the answer to this very content is known: nothing is asked
}

/// Takes the settings of the project that was open back out of the config and the editor's options.
fn dropProject(e: *Editor, cfg: *config.Config) Allocator.Error!void {
    const was = cfg.table.opts;
    cfg.startProject();
    cfg.settings[1] = .{};
    try @import("settings_cmd.zig").follow(e, &was);
}

/// Queues `<state>/trusted-projects` (oldest first).
fn persist(e: *Editor) Allocator.Error!void {
    const dir = e.trust.dir orelse {
        return e.say("trusted projects: no state directory, kept for this session");
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(e.gpa);
    for (e.trust.trusted.items) |d| {
        try text.appendSlice(e.gpa, d);
        try text.append(e.gpa, '\n');
    }
    const path = try std.fs.path.join(e.frame.allocator(), &.{ dir, TRUSTED_FILE });
    try saving.write(e, path, text.items);
}
