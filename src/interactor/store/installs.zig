//! The store overlay's installs: an Install, Update or Uninstall request → the store file rewritten
//! and `packages.update` or `packages.clean` run on a lent task, or, for a program, its download
//! and unpack. A failed package install puts the store file back. Free functions over the session.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const store_ops = @import("store_ops.zig");
const packages = @import("../packages/packages.zig");
const plugin_files = @import("plugin_files.zig");
const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const overlay = @import("overlay.zig");
const enable = @import("enable.zig");
const listing = @import("listing.zig");
const private = @import("private.zig");
const offers = @import("offers.zig");
const output = @import("output.zig");

const program = store_ops.program;
const Session = overlay.Session;
const Job = overlay.Job;
const Editor = editor.Editor;
const PackSpec = config.table.PackSpec;
const StoreFile = config.store.StoreFile;
const Ran = packages.Report;

/// An Install or Update of `name`'s release `version` with `grant`: policy check, the store
/// file rewritten, then `packages.update` on a lent task (a program or an Enable goes its own way).
pub fn startInstall(
    s: *Session,
    e: *Editor,
    name: []const u8,
    version: []const u8,
    grant: []const []const u8,
    verb: []const u8,
) Allocator.Error!void {
    if (std.mem.eql(u8, verb, "Enable")) return enable.enable(s, e, name, grant);
    const paths = s.ready(e) orelse return;
    const index = s.catalogue() orelse return e.sayf("{s}: not in the store index", .{name});
    const entry = index.entry(name) orelse return e.sayf("{s}: not in the store index", .{name});
    const release = entry.release(version) orelse
        return e.sayf("{s}: no release {s}", .{ name, version });
    if (try refused(s, e, entry, release)) return;
    if (isProgram(entry)) return startProgram(s, e, entry, release);
    const j = try s.job_(Ran);
    const a = j.arena.allocator();
    const g = try a.alloc([]const u8, grant.len);
    for (g, grant) |*o, w| o.* = try a.dupe(u8, w);
    var spec = try store_ops.spec(a, entry, release, g);
    try s.setup.policy.rewriteSpec(a, &spec);
    var next = try without(a, &s.file, name);
    try next.specs.append(a, spec);
    const done = if (std.mem.eql(u8, verb, "Install")) "Installed" else "Updated";
    j.label = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ done, name, version });
    if (!try s.save(e, j, &next)) return;
    const specs = try a.dupe(PackSpec, &.{try spec.dupe(a)}); // the worker's own texts
    s.spawn(j, updateTask, .{ j, &s.ctx, specs, paths });
    try e.sayf("{s}ing {s} {s}…", .{ done[0 .. done.len - 2], name, version });
}

/// Uninstalls `name`: a program is removed on a lent task, a package's spec is dropped from the
/// store file and `packages.clean` runs on the rest.
pub fn startUninstall(s: *Session, e: *Editor, name: []const u8) Allocator.Error!void {
    if (s.catalogue()) |x| if (x.entry(name)) |en| if (isProgram(en)) {
        if (s.job != null) return e.say("the store is busy with another install");
        const j = try s.job_(Ran);
        j.label = try std.fmt.allocPrint(j.arena.allocator(), "Removed {s}", .{name});
        j.program = true;
        s.job = j;
        s.spawn(j, removeTask, .{ j, &s.ctx, try j.arena.allocator().dupe(u8, name) });
        return e.sayf("Removing {s}…", .{name});
    };
    const paths = s.ready(e) orelse return;
    const j = try s.job_(Ran);
    const a = j.arena.allocator();
    var next = try without(a, &s.file, name);
    const bundled = for (s.file.bundles.items) |b| {
        if (std.mem.eql(u8, b.name, name)) break true;
    } else false;
    if (bundled) private.dropMembers(&next, name);
    const what = if (bundled) "bundle " else "";
    j.label = try std.fmt.allocPrint(a, "Uninstalled {s}{s}", .{ what, name });
    if (!try s.save(e, j, &next)) return;
    var rest: std.ArrayList(PackSpec) = .empty;
    for (s.setup.hand) |p| {
        if (!p.project and !std.mem.eql(u8, p.name, name)) try rest.append(a, try p.dupe(a));
    }
    try rest.appendSlice(a, next.specs.items);
    s.spawn(j, cleanTask, .{ j, &s.ctx, rest.items, paths });
    try e.sayf("Uninstalling {s}…", .{name});
}

/// Says how a finished install job ended (restoring the store file on a failed package), then
/// reads the store file and rebuilds the listing.
pub fn finishJob(s: *Session, e: *Editor, j: *Job(Ran)) Allocator.Error!void {
    assert(j.done.load(.acquire));
    const r = &j.out;
    if (r.failed > 0) {
        if (s.setup.root.len > 0 and !j.program) {
            _ = try plugin_files.save(&s.ctx, j.arena.allocator(), s.setup.root, &j.revert);
        }
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(s.gpa);
        try msg.appendSlice(s.gpa, "store: ");
        var first = true;
        for (r.lines.items) |l| if (std.mem.indexOf(u8, l, ": error: ") != null) {
            if (!first) try msg.appendSlice(s.gpa, "; ");
            try msg.appendSlice(s.gpa, l);
            first = false;
        };
        try e.say(msg.items);
    } else if (j.program) {
        // `<name>: installed <version>, built for this computer`, or that it is ready-made.
        const said = if (r.lines.items.len > 0)
            std.mem.indexOf(u8, r.lines.items[0], ", ")
        else
            null;
        try e.sayf("{s}{s}", .{ j.label, if (said) |i| r.lines.items[0][i..] else "" });
    } else {
        // ponytail: the editor loads no packages yet; they load when the project reopens.
        try e.sayf("{s}; reopen the project to load it", .{j.label});
    }
    if (j.program) {
        if (s.running) |*x| try output.ended(s, e, x.id, if (r.failed > 0) reason(r) else null);
        try platform.toolpath.apply(&s.ctx, s.items_arena.allocator());
        e.store.progress = .{}; // its texts are the job's
        s.running = null;
        s.offers_stale = true;
        e.store.sims.loaded = false;
    }
    try s.readFile();
    try listing.rebuild(s, e);
}

/// Why a program's install failed: its line after `<name>: error: `.
fn reason(r: *const Ran) []const u8 {
    assert(r.failed > 0);
    for (r.lines.items) |l| if (std.mem.indexOf(u8, l, ": error: ")) |i| {
        return l[i + ": error: ".len ..];
    };
    return "it failed";
}

/// `packages.update` of `specs` on a lent task.
pub fn updateTask(
    j: *Job(Ran),
    ctx: *const platform.Context,
    specs: []const PackSpec,
    paths: *const packages.Paths,
) void {
    defer j.done.store(true, .release);
    j.out = packages.update(ctx, j.arena.allocator(), specs, paths) catch outOfMemory(j);
}

/// An entry that installs a program: kind `tool` with a build on its newest release.
pub fn isProgram(en: *const store.Entry) bool {
    return en.kind == .tool and en.releases[0].isProgram();
}

/// `file` without `name`'s spec or off line (all of it for an empty name), every text copied
/// into `a`: a job keeps it past the next read of the file, which drops the file's own.
pub fn without(a: Allocator, file: *const StoreFile, name: []const u8) Allocator.Error!StoreFile {
    var out: StoreFile = .{};
    for (file.specs.items) |p| {
        if (!std.mem.eql(u8, p.name, name)) try out.specs.append(a, try p.dupe(a));
    }
    for (file.off.items) |o| {
        if (!std.mem.eql(u8, o, name)) try out.off.append(a, try a.dupe(u8, o));
    }
    for (file.bundles.items) |b| try out.bundles.append(a, .{
        .name = try a.dupe(u8, b.name),
        .version = try a.dupe(u8, b.version),
        .from = try a.dupe(u8, b.from),
    });
    assert(out.specs.items.len <= file.specs.items.len);
    return out;
}

// ---- private ----

/// Whether the organisation's policy refuses `release` (said): the last check, whatever
/// asked for the install.
fn refused(
    s: *Session,
    e: *Editor,
    entry: *const store.Entry,
    release: *const store.Release,
) Allocator.Error!bool {
    var words: [store.GRANTS_MAX][]const u8 = undefined;
    for (words[0..release.grants.len], release.grants) |*o, g| o.* = g.word;
    const p = &s.setup.policy;
    const a = e.dialogs.strings();
    const why = if (!p.allowsSource("index"))
        "your organisation's policy does not allow index packages"
    else
        (try p.allowsPackage(
            a,
            entry.publisher,
            entry.kind.name(),
            words[0..release.grants.len],
        )) orelse return false;
    try e.sayf("{s}: {s}; nothing installed", .{ entry.name, why });
    return true;
}

/// Downloads and unpacks `release`'s build for this platform on a lent task.
fn startProgram(
    s: *Session,
    e: *Editor,
    entry: *const store.Entry,
    release: *const store.Release,
) Allocator.Error!void {
    assert(entry.name.len > 0);
    if (s.job != null) return e.say("the store is busy with another install");
    const found = program.best(release);
    if (found == null and release.source == null) return e.sayf(
        "{s}: no build for {s} {s} yet",
        .{ entry.name, program.OS, program.ARCH },
    );
    const j = try s.job_(Ran);
    const a = j.arena.allocator();
    const version = try std.fmt.allocPrint(a, "{f}", .{release.version});
    j.label = try std.fmt.allocPrint(a, "Installed {s} {s}", .{ entry.name, version });
    j.program = true;
    const one: program.Install = .{
        .name = try a.dupe(u8, entry.name),
        .version = version,
        .url = if (found) |b| try a.dupe(u8, try s.setup.policy.rewrite(a, b.url)) else "",
        .sha256 = if (found) |b| try a.dupe(u8, &std.fmt.bytesToHex(b.sha256, .lower)) else "",
        .source = if (release.source) |x| .{
            .url = try a.dupe(u8, try s.setup.policy.rewrite(a, x.url)),
            .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(x.sha256, .lower)),
            .needs = try dupeAll(a, x.needs),
        } else null,
    };
    s.job = j;
    s.spawn(j, programTask, .{ j, &s.ctx, one });
    const verb = if (release.source != null) "Building" else "Installing";
    try e.sayf("{s} {s} {s}…", .{ verb, entry.name, version });
}

/// Installs (or removes) the program `id` a package offers. `sha256` is the file the person saw in
/// the dialog: a package that changed meanwhile installs nothing.
pub fn startOffer(
    s: *Session,
    e: *Editor,
    id: []const u8,
    sha256: []const u8,
    gone: bool,
) Allocator.Error!void {
    if (s.job != null) return e.say("the store is busy with another install");
    const o = offers.find(s.offers, id) orelse return e.sayf("{s}: nobody offers it", .{id});
    assert(s.running == null); // no job, so none of these
    const owner = if (o.shipped) "" else o.package;
    const j = try s.job_(Ran);
    const a = j.arena.allocator();
    j.program = true;
    const name = try a.dupe(u8, try program.installName(a, owner, id));
    if (gone) {
        j.label = try std.fmt.allocPrint(a, "Removed {s}", .{o.row.title});
        s.job = j;
        s.spawn(j, removeTask, .{ j, &s.ctx, name });
        return e.sayf("Removing {s}…", .{o.row.title});
    }
    const way = o.way;
    const same = if (way) |w|
        std.mem.eql(u8, if (w.method.locked()) o.lock else w.sha256, sha256) and sha256.len == 64
    else
        false;
    if (!same or try offerRefused(s, e, o)) {
        s.drop(j);
        if (!same) try e.sayf("{s}: the package changed; press Install again", .{o.row.title});
        return;
    }
    const w = way.?;
    var one = try program.ofRow(a, o.row, w, try a.dupe(u8, o.dir), owner);
    // The worker outlives this frame's rows: its texts are its own, its addresses the mirror's.
    one.name = name;
    one.version = try a.dupe(u8, one.version);
    one.sha256 = try a.dupe(u8, one.sha256);
    if (one.url.len > 0) one.url = try a.dupe(u8, try s.setup.policy.rewrite(a, one.url));
    if (one.source) |*x| {
        x.url = try a.dupe(u8, try s.setup.policy.rewrite(a, x.url));
        x.sha256 = try a.dupe(u8, x.sha256);
        x.needs = try dupeAll(a, x.needs);
    }
    one.row.?.bin = try a.dupe(u8, one.row.?.bin);
    one.row.?.lock_sha256 = try a.dupe(u8, sha256);
    one.row.?.index = try a.dupe(u8, try s.setup.policy.rewrite(a, one.row.?.index));
    one.row.?.names = try dupeAll(a, one.row.?.names);
    one.row.?.with = try dupeAll(a, one.row.?.with);
    const tools = (try platform.toolpath.root(&s.ctx, a)) orelse "";
    s.running = .{
        .id = try a.dupe(u8, id),
        .archive = try program.archivePath(a, tools, name, one.version),
        .bytes = w.bytes,
    };
    one.stage = &s.running.?.stage;
    one.cancel = &s.running.?.cancel;
    try output.show(s, e, id);
    j.label = try std.fmt.allocPrint(a, "Installed {s} {s}", .{ o.row.title, one.version });
    s.job = j;
    s.spawn(j, programTask, .{ j, &s.ctx, one });
    try e.sayf("Installing {s} {s}…", .{ o.row.title, one.version });
}

/// Whether the organisation's policy refuses the program (said): it is a `tool` from a site of its
/// own, which the person's computer then runs.
fn offerRefused(s: *Session, e: *Editor, o: *const store.view.Offer) Allocator.Error!bool {
    assert(o.row.program.len > 0);
    const p = &s.setup.policy;
    const a = e.dialogs.strings();
    const word = try std.fmt.allocPrint(a, "spawn:{s}", .{o.row.program});
    const who = if (o.shipped) store.items.FIRST_PARTY else o.package;
    const why = if (!p.allowsSource("url"))
        "your organisation's policy does not allow downloads from other sites"
    else
        (try p.allowsPackage(a, who, "tool", &.{word})) orelse return false;
    try e.sayf("{s}: {s}; nothing installed", .{ o.row.title, why });
    return true;
}

fn programTask(j: *Job(Ran), ctx: *const platform.Context, one: program.Install) void {
    defer j.done.store(true, .release);
    j.out = program.install(ctx, j.arena.allocator(), one) catch outOfMemory(j);
}

/// `packages.clean` of everything `specs` no longer names, on a lent task.
fn cleanTask(
    j: *Job(Ran),
    ctx: *const platform.Context,
    specs: []const PackSpec,
    paths: *const packages.Paths,
) void {
    defer j.done.store(true, .release);
    j.out = packages.clean(ctx, j.arena.allocator(), specs, paths) catch outOfMemory(j);
}

fn removeTask(j: *Job(Ran), ctx: *const platform.Context, name: []const u8) void {
    defer j.done.store(true, .release);
    j.out = program.remove(ctx, j.arena.allocator(), name) catch outOfMemory(j);
}

fn outOfMemory(j: *Job(Ran)) Ran {
    var rep: Ran = .{};
    // tidy: allow(swallowed-error) this is the out-of-memory report; a failed note changes nothing
    rep.lines.append(j.arena.allocator(), "install: error: out of memory") catch {};
    rep.failed = 1;
    return rep;
}

fn dupeAll(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*o, x| o.* = try a.dupe(u8, x);
    return out;
}
