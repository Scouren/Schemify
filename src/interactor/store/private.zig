//! Private installs: a package file, a git repository the company hosts, or a bundle naming
//! several. The three core buttons and a private item's Update push a `private` request; it is
//! probed on a lent task, its answer passes the organisation's policy and opens the same permission
//! dialog as a store install (once for a whole bundle), and Allow (`private_allow`) writes the
//! pinned specs into `lua/store.lua` and installs them. Also: which git pins have a newer tag
//! (`outdated`).
//!
//! Memory: a probe's job owns its specs until Allow or the next probe. Allocation failure is
//! the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const packages = @import("../packages/packages.zig");
const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const overlay = @import("overlay.zig");
const installs = @import("installs.zig");

const bundle_mod = packages.bundle;
const Session = overlay.Session;
const Editor = editor.Editor;
const PackSpec = config.table.PackSpec;
const Bundled = config.store.Bundled;
const Row = store.view.Row;
const How = store.view.How;

/// A finished probe: what would install, and the bundle's row when it is one.
pub const Asked = struct {
    probes: []const packages.Probe,
    bundle: ?Bundled = null,
    update: bool = false,
};
/// A probe job's result.
pub const Probed = platform.Res(Asked);

/// What a probe task reads.
const Ask = struct {
    how: How,
    at: []const u8,
    rev: ?[]const u8,
    update: bool,
    paths: packages.Paths,
    cwd: []const u8,
};

/// Starts the probe of `from`; `update`: of an installed package or bundle.
pub fn start(
    s: *Session,
    e: *Editor,
    how: How,
    from: []const u8,
    update: bool,
) Allocator.Error!void {
    const paths = s.ready(e) orelse return;
    if (s.asking != null) return tell(e, "Still reading the last one…", false);
    assert(s.job == null); // `ready` refused a busy store
    const at, const rev = bundle_mod.location(from);
    if (at.len == 0) return tell(e, switch (how) {
        .file => "Type the path of a .schemify-plugin file first",
        .git => "Type the repository's address (and a tag) first",
        .bundle => "Type the bundle's file or address first",
    }, true);
    const j = try s.job_(Probed);
    const a = j.arena.allocator();
    // A file's path may hold spaces; only a repository or a bundle takes a revision.
    const whole = std.mem.trim(u8, from, " \t\r\n");
    s.asking = j;
    s.spawn(j, probeTask, .{ j, &s.ctx, Ask{
        .how = how,
        .at = try a.dupe(u8, if (how == .file) whole else at),
        .rev = if (rev) |r| try a.dupe(u8, r) else null,
        .update = update,
        .paths = paths.*,
        .cwd = try a.dupe(u8, e.session.root),
    } });
    try tell(e, "Reading…", false);
}

/// Says `text` where the location was typed and in the status line.
fn tell(e: *Editor, text: []const u8, bad: bool) Allocator.Error!void {
    try e.store.sayFrom(e.gpa, text, bad);
    e.flags.ui_stale = true;
    try e.say(text);
}

/// Takes a finished probe: its refusal, or the permission dialog.
pub fn poll(s: *Session, e: *Editor) Allocator.Error!void {
    const j = s.asking orelse return;
    if (!j.done.load(.acquire)) return;
    s.finish(j);
    s.asking = null;
    assert(j.task == null);
    const asked = switch (j.out) {
        .ok => |x| x,
        .err => |why| {
            try tell(e, why, true);
            return s.drop(j);
        },
    };
    // Closed meanwhile: nothing is asked behind the person's back.
    if (e.dialogs.open != .store) return s.drop(j);
    if (try refusal(s, j.arena.allocator(), &asked)) |why| {
        try tell(e, why, true);
        return s.drop(j);
    }
    try tell(e, "", false); // it asks next, or installs
    if (s.allowed) |old| s.drop(old);
    s.allowed = j;
    try consent(s, e, &asked);
}

/// After Allow: writes the probed specs (and the bundle's row) and installs them.
pub fn install(s: *Session, e: *Editor) Allocator.Error!void {
    const j = s.allowed orelse return;
    s.allowed = null;
    defer s.drop(j);
    const asked = &j.out.ok;
    assert(asked.probes.len > 0);
    const paths = s.ready(e) orelse return;
    const job = try s.job_(packages.Report);
    const a = job.arena.allocator();
    var next = try installs.without(a, &s.file, "");
    const specs = try a.alloc(PackSpec, asked.probes.len);
    for (specs, asked.probes) |*o, *p| o.* = try p.spec.dupe(a);
    if (asked.bundle) |b| {
        dropMembers(&next, b.name);
        try next.bundles.append(a, .{
            .name = try a.dupe(u8, b.name),
            .version = try a.dupe(u8, b.version),
            .from = try a.dupe(u8, b.from),
        });
    }
    for (specs) |spec| {
        next = try installs.without(a, &next, spec.name);
        try next.specs.append(a, spec);
    }
    if (next.specs.items.len > config.table.PACKS_MAX) {
        s.drop(job);
        return e.sayf("more than {d} packages", .{config.table.PACKS_MAX});
    }
    const done = if (asked.update) "Updated" else "Installed";
    job.label = if (asked.bundle) |b|
        try std.fmt.allocPrint(a, "{s} bundle {s} {s}", .{ done, b.name, b.version })
    else
        try std.fmt.allocPrint(a, "{s} {s} {s}", .{ done, specs[0].name, asked.probes[0].version });
    if (!try s.save(e, job, &next)) return;
    s.spawn(job, installs.updateTask, .{ job, &s.ctx, specs, paths });
    try e.sayf("{s}ing…", .{done[0 .. done.len - 2]});
}

/// Drops bundle `name`'s members and its row from `file`.
pub fn dropMembers(file: *config.store.StoreFile, name: []const u8) void {
    var i: usize = 0;
    while (i < file.specs.items.len) {
        const b = file.specs.items[i].bundle;
        if (b != null and eql(b.?, name)) _ = file.specs.orderedRemove(i) else i += 1;
    }
    i = 0;
    while (i < file.bundles.items.len) {
        if (eql(file.bundles.items[i].name, name)) _ = file.bundles.orderedRemove(i) else i += 1;
    }
}

/// Where a private spec came from, as its tile and strip say it; null for a store package.
pub fn fromLine(a: Allocator, p: *const PackSpec) Allocator.Error!?[]const u8 {
    return switch (p.source) {
        .git => |g| try std.fmt.allocPrint(a, "Installed from {s} at {s}, not from the store", .{
            g.url, if (g.rev) |r| r[0..@min(r.len, 12)] else "HEAD",
        }),
        .file => "Installed from a file, not from the store",
        .path => |d| try std.fmt.allocPrint(a, "Used in place from {s}, not from the store", .{d}),
        else => null,
    };
}

/// Starts the check for newer tags of the private git packages (none: nothing runs).
pub fn startOutdated(s: *Session) Allocator.Error!void {
    const paths = if (s.setup.paths) |*p| p else return;
    if (s.tags != null) return;
    const j = try s.job_(Updates);
    const a = j.arena.allocator();
    var mine: std.ArrayList(PackSpec) = .empty;
    for (s.file.specs.items) |*p| if (p.source == .git and p.bundle == null) {
        try mine.append(a, try p.dupe(a));
    };
    if (mine.items.len == 0) return s.drop(j);
    j.out = &.{};
    s.tags = j;
    s.spawn(j, tagsTask, .{ j, &s.ctx, mine.items, paths });
}

/// Newer versions of private git packages: `(name, tag or commit)`.
pub const Updates = []const store.items.Update;

// ---- tasks ----

fn probeTask(j: *overlay.Job(Probed), ctx: *const platform.Context, ask: Ask) void {
    defer j.done.store(true, .release);
    j.out = probe(ctx, j.arena.allocator(), ask) catch .{ .err = "out of memory" };
}

fn probe(ctx: *const platform.Context, a: Allocator, ask: Ask) Allocator.Error!Probed {
    assert(ask.at.len > 0);
    if (ask.how != .bundle) {
        const r = if (ask.how == .git)
            try packages.probeGit(ctx, a, ask.at, ask.rev, &ask.paths)
        else
            try packages.probeFile(ctx, a, try absolute(a, ask.cwd, ask.at), ask.cwd);
        const p = switch (r) {
            .ok => |p| p,
            .err => |why| return .{ .err = why },
        };
        return .{ .ok = .{ .probes = try a.dupe(packages.Probe, &.{p}), .update = ask.update } };
    }
    // The bundle's row holds one word, so a revision is kept as `<place>#<rev>`.
    if (ask.rev) |r| if (std.mem.indexOfAny(u8, r, " \t") != null) {
        return .{ .err = "one revision after the bundle's location" };
    };
    const web = std.mem.indexOf(u8, ask.at, "://") != null or
        std.mem.indexOfScalar(u8, ask.at, '@') != null;
    const at = if (web) ask.at else try absolute(a, ask.cwd, ask.at);
    if (std.mem.indexOfAny(u8, at, " \t#") != null) {
        return .{ .err = "a bundle's location holds no spaces and no #" };
    }
    const from = if (ask.rev) |r| try std.fmt.allocPrint(a, "{s}#{s}", .{ at, r }) else at;
    const got = switch (try bundle_mod.read(ctx, a, from, &ask.paths, ask.cwd)) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    if (got.probes.len == 0) return .{ .err = "the bundle lists no plugin" };
    return .{ .ok = .{
        .probes = got.probes,
        .bundle = .{ .name = got.bundle.name, .version = got.bundle.version, .from = from },
        .update = ask.update,
    } };
}

fn tagsTask(
    j: *overlay.Job(Updates),
    ctx: *const platform.Context,
    specs: []const PackSpec,
    paths: *const packages.Paths,
) void {
    defer j.done.store(true, .release);
    const a = j.arena.allocator();
    // tidy: allow(swallowed-error) out of memory shows no update, as an unreachable server does
    j.out = newer(ctx, a, specs, paths) catch &.{};
}

fn newer(
    ctx: *const platform.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const packages.Paths,
) Allocator.Error!Updates {
    var found: std.ArrayList(packages.Outdated) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    try packages.outdated(ctx, a, specs, paths, &found, &notes);
    const out = try a.alloc(store.items.Update, found.items.len);
    for (out, found.items) |*o, f| o.* = .{ .name = f.name, .to = f.to.tag orelse f.to.commit };
    return out;
}

// ---- consent ----

/// Why what was probed may not install: the organisation's policy, or a name that is taken.
fn refusal(s: *const Session, a: Allocator, asked: *const Asked) Allocator.Error!?[]const u8 {
    assert(asked.probes.len > 0);
    const policy = &s.setup.policy;
    const from = if (asked.bundle) |b| b.from else null;
    if (asked.bundle) |b| if (taken(s, b.name)) |why| {
        return try std.fmt.allocPrint(a, "{s}: {s}", .{ b.name, why });
    };
    for (asked.probes) |*p| {
        const name = p.spec.name;
        const word = p.spec.source.word();
        if (!policy.allowsFrom(word, from)) return try std.fmt.allocPrint(
            a,
            "{s}: your organisation's policy does not allow {s} packages",
            .{ name, if (from != null) "this bundle's" else word },
        );
        for (p.requested()) |g| if (!policy.allowsGrant(g)) return try std.fmt.allocPrint(
            a,
            "{s}: your organisation's policy does not allow the permission {s}; nothing installed",
            .{ name, g },
        );
        if (taken(s, name)) |why| return try std.fmt.allocPrint(a, "{s}: {s}", .{ name, why });
    }
    return null;
}

/// Who already holds package name `name`, so a private one may not take it.
fn taken(s: *const Session, name: []const u8) ?[]const u8 {
    if (packages.builtin.byName(name) != null) return "a built-in has that name";
    for (s.setup.hand) |p| if (eql(p.name, name)) return "your init.lua already names it";
    for (s.file.specs.items) |p| if (eql(p.name, name) and p.source == .index) {
        return "installed from the store: uninstall it first";
    };
    return null;
}

/// Opens the permission dialog, or installs an update that asks for nothing new.
fn consent(s: *Session, e: *Editor, asked: *const Asked) Allocator.Error!void {
    assert(asked.bundle != null or asked.probes.len == 1);
    var scratch: std.heap.ArenaAllocator = .init(s.gpa);
    defer scratch.deinit();
    const rows = try rowsOf(scratch.allocator(), s.file.specs.items, asked);
    const fresh = for (rows) |r| {
        if (r.new) break true;
    } else false;
    if (asked.update and !fresh) {
        if (asked.bundle) |b| return e.sayf("{s} {s} is up to date", .{ b.name, b.version });
        return install(s, e);
    }
    const a = e.dialogs.strings();
    const kept = try a.alloc(Row, rows.len);
    for (kept, rows) |*o, r| {
        o.* = .{ .word = try a.dupe(u8, r.word), .reason = try a.dupe(u8, r.reason), .new = r.new };
    }
    const b = asked.bundle;
    e.store.consent = .{
        .name = try a.dupe(u8, if (b) |x| x.name else asked.probes[0].spec.name),
        .version = try a.dupe(u8, if (b) |x| x.version else asked.probes[0].version),
        .verb = if (b != null)
            (if (asked.update) "Update bundle" else "Install bundle")
        else if (asked.update) "Update" else "Install",
        .rows = kept,
        .grant = &.{},
        .private = true,
    };
    e.showDialog(.grants, "core.grants");
    e.flags.ui_stale = true;
}

/// The dialog's rows. One package: its grants, `new` those an update adds. A bundle: per
/// member a head row (added, updated or its version) and its grants, then the members it
/// dropped; `new` marks every change.
pub fn rowsOf(
    a: Allocator,
    had: []const PackSpec,
    asked: *const Asked,
) Allocator.Error![]const Row {
    assert(asked.probes.len > 0);
    var rows: std.ArrayList(Row) = .empty;
    const b = asked.bundle orelse {
        const p = &asked.probes[0];
        const old = find(had, p.spec.name);
        for (p.reasons) |r| try rows.append(a, .{
            .word = r[0],
            .reason = r[1],
            .new = asked.update and (old == null or !listed(old.?.grant, r[0])),
        });
        return rows.items;
    };
    for (asked.probes) |*p| {
        const found = find(had, p.spec.name);
        const old = if (found) |o| blk: {
            const mine = o.bundle != null and eql(o.bundle.?, b.name);
            break :blk if (mine) o else null;
        } else null;
        const moved = old != null and !sameSource(&old.?.source, &p.spec.source);
        const what = if (old == null)
            try std.fmt.allocPrint(a, "{s}: added", .{p.version})
        else if (moved)
            try std.fmt.allocPrint(a, "updated to {s}", .{p.version})
        else
            p.version;
        try rows.append(a, .{ .word = p.spec.name, .reason = what, .new = old == null or moved });
        for (p.reasons) |r| try rows.append(a, .{
            .word = try std.fmt.allocPrint(a, "{s} / {s}", .{ p.spec.name, r[0] }),
            .reason = r[1],
            .new = old == null or !listed(old.?.grant, r[0]),
        });
    }
    for (had) |h| {
        if (h.bundle == null or !eql(h.bundle.?, b.name)) continue;
        const kept = for (asked.probes) |*p| {
            if (eql(p.spec.name, h.name)) break true;
        } else false;
        if (!kept) try rows.append(
            a,
            .{ .word = h.name, .reason = "removed from the bundle", .new = true },
        );
    }
    return rows.items;
}

/// Whether two private sources hold the same pinned bytes.
fn sameSource(x: *const config.table.Source, y: *const config.table.Source) bool {
    if (std.meta.activeTag(x.*) != std.meta.activeTag(y.*)) return false;
    return switch (x.*) {
        .git => |g| eql(g.url, y.git.url) and eql(g.rev orelse "", y.git.rev orelse ""),
        .file => |f| eql(f.sha256, y.file.sha256),
        .path => |p| eql(p, y.path),
        else => false,
    };
}

fn absolute(a: Allocator, cwd: []const u8, p: []const u8) Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    return std.fs.path.resolve(a, &.{ cwd, p });
}

fn find(list: []const PackSpec, name: []const u8) ?*const PackSpec {
    for (list) |*p| if (eql(p.name, name)) return p;
    return null;
}

fn listed(words: []const []const u8, w: []const u8) bool {
    for (words) |x| if (eql(x, w)) return true;
    return false;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
