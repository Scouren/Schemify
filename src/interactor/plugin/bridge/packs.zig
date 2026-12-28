//! The packages the bridge starts itself (`Bridge.enableProcesses`), as the agent sees them:
//! the list (`Bridge.packageList`: name, version, skill, tool rows' id), the wasm module
//! beside a package's child, and starting and stopping the packages' children
//! (`enableProcesses`, `stopProcess`). Allocation failure is the only error; a module that
//! does not load is a note.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const platform = @import("../../platform/platform.zig");
const process = @import("../process/process.zig");
const packages = @import("../../packages/packages.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const bridge = @import("bridge.zig");
const load = @import("load.zig");
const hot = @import("hot.zig");
const Bridge = bridge.Bridge;

/// One started package as the agent's prompt lists it.
pub const Package = struct {
    name: []const u8,
    /// `x.y.z`: CHANGELOG.md's first `## ` heading, else the manifest `version` line; "" none.
    version: []const u8,
    /// skill.md, scrubbed, at most `load.SKILL_MAX` bytes; "" none.
    skill: []const u8,
    /// The package directory: its `skills/<name>/SKILL.md` are read on demand.
    dir: []const u8,
    /// The `python` directory, joined to the package directory; "" none.
    python: []const u8,
    /// The package id its tool rows carry in `dyn()` (`source.package`); null: no tools.
    tools: ?u32,
    /// The wasm module loaded beside it; null none. Only this module reaches its child.
    module: ?u32 = null,
    /// Why its child does not run ("" it runs, or it has none). Its module and its records do.
    fault: []const u8 = "",
    /// The app ships it: known by where it was found, never by its name.
    shipped: bool = false,
    /// What it was started from (its tab, its programs, its module's file), to start it again.
    pkg: load.Pkg,
};

/// Whether a package named `name` is in the list.
pub fn listed(b: *const Bridge, name: []const u8) bool {
    assert(name.len > 0);
    for (b.packs.items) |p| if (std.mem.eql(u8, p.name, name)) return true;
    return false;
}

/// Adds `p` to `packageList` (texts copied), with its tool rows' package id.
pub fn list(b: *Bridge, p: load.Pkg, tools: ?u32) Allocator.Error!void {
    assert(p.name.len > 0);
    assert(p.info.skill.len <= load.SKILL_MAX);
    const a = b.packs_arena.allocator();
    try b.packs.append(b.gpa, .{
        .name = try a.dupe(u8, p.name),
        .version = try a.dupe(u8, p.info.version),
        .skill = try a.dupe(u8, p.info.skill),
        .dir = try a.dupe(u8, p.info.dir),
        .python = try a.dupe(u8, p.info.python),
        .tools = tools,
        .shipped = p.shipped,
        .pkg = try dupe(a, p),
    });
    b.packs_epoch +%= 1;
}

/// `p` with every text in `a`.
fn dupe(a: Allocator, p: load.Pkg) Allocator.Error!load.Pkg {
    var out = p;
    out.name = try a.dupe(u8, p.name);
    out.module = try a.dupe(u8, p.module);
    out.grants = try dupeAll(a, p.grants);
    out.programs = try a.dupe(u8, p.programs);
    out.tab_title = try a.dupe(u8, p.tab_title);
    out.tab = try a.dupe(u8, p.tab);
    out.info = .{
        .version = try a.dupe(u8, p.info.version),
        .skill = try a.dupe(u8, p.info.skill),
        .dir = try a.dupe(u8, p.info.dir),
        .python = try a.dupe(u8, p.info.python),
    };
    const c = p.child orelse return out;
    out.child = .{
        .name = out.name,
        .prefix = try a.dupe(u8, c.prefix),
        .argv = try dupeAll(a, c.argv),
        .dir = try a.dupe(u8, c.dir),
        .pydir = try a.dupe(u8, c.pydir),
        .grants = out.grants,
        .tools = try a.dupe(u8, c.tools),
        .ro = try dupeAll(a, c.ro),
        .consented = c.consented,
    };
    return out;
}

fn dupeAll(a: Allocator, list_: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list_.len);
    for (out, list_) |*o, x| o.* = try a.dupe(u8, x);
    return out;
}

/// Loads the wasm module of a package whose child runs (its container: `pyshim.wasm`
/// attaches to the child through the keep-alive `spawn`). A package that names
/// `pyshim.wasm` and ships none gets the app's own (versioned with the ABI); another
/// module that is not there is skipped; one that does not load is a note.
pub fn container(
    b: *Bridge,
    ctx: *const platform.Context,
    a: Allocator,
    p: load.Pkg,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!void {
    assert(p.name.len > 0);
    if (p.module.len == 0 or hot.idOf(b, p.name) != null) return;
    const wasm = switch (try platform.fs.read(ctx.io, a, p.module)) {
        .ok => |bytes| bytes,
        .err => if (packages.locate_mod.isShim(p.module)) bridge.SHIM else return,
    };
    const id = b.plugins.load(p.name, wasm, p.grants, abi.fuel_default) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return notes.append(a, try std.fmt.allocPrint(a, "{s}: {t}", .{ p.name, e })),
    };
    for (b.packs.items) |*x| if (std.mem.eql(u8, x.name, p.name)) {
        x.module = id;
    };
}

/// The package module `id` was loaded beside; null for a module with no child of its own.
pub fn ofModule(b: *const Bridge, id: u32) ?*const Package {
    for (b.packs.items) |*p| if (p.module == id) return p;
    return null;
}

fn find(b: *Bridge, name: []const u8) ?*Package {
    for (b.packs.items) |*p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// Lists a package whose child cannot run (no Python, no consent), for `why`: a module of its own
/// runs all the same, and so do its tab and the programs it offers. The shim has nothing to do
/// alone.
fn alone(
    b: *Bridge,
    ctx: *const platform.Context,
    a: Allocator,
    p: load.Pkg,
    notes: *std.ArrayList([]const u8),
    why: []const u8,
) Allocator.Error!void {
    assert(why.len > 0);
    const own = p.module.len > 0 and !packages.locate_mod.isShim(p.module);
    if (!own and p.programs.len + p.tab.len == 0) return;
    if (find(b, p.name) == null) try list(b, p, null);
    const x = find(b, p.name).?;
    if (!std.mem.eql(u8, x.fault, why)) {
        x.fault = try b.packs_arena.allocator().dupe(u8, why);
        b.packs_epoch +%= 1;
    }
    if (own and x.module == null) try container(b, ctx, a, p, notes);
}

/// The packages started and not stopped, in start order. Texts owned by the bridge, valid
/// until the next `enableProcesses` or `stopProcess`.
pub fn packageList(b: *const Bridge) []const Package {
    assert(b.packs.items.len <= packages.PACKS_MAX + process.host.PLUGINS_MAX);
    return b.packs.items;
}

/// Starts the packages of the user's specs that the bridge runs itself (built-in and
/// installed): a package with a `child` gets it started (functions answer `<prefix>.f` in
/// expressions, tools join the catalogue) and its module (`pyshim.wasm`) loaded beside it;
/// a package with only a skill and/or Python joins `packageList`. A package left out is a
/// note. How many children run.
pub fn enableProcesses(
    b: *Bridge,
    ctx: *const platform.Context,
    a: Allocator,
    root: []const u8,
    src: load.Sources,
) Allocator.Error!u32 {
    assert(root.len > 0);
    var adds: std.ArrayList(load.Pkg) = .empty;
    try load.processes(ctx, a, src, &adds);
    // Called again by the hot load: a package already running is left alone.
    var fresh: std.ArrayList(load.Pkg) = .empty;
    for (adds.items) |p| {
        const there = if (find(b, p.name)) |x| x.fault.len == 0 else runsProcess(b, p.name);
        if (!there) try fresh.append(a, p);
    }
    const made = b.procs == null;
    const host = b.procs orelse try process.Host.create(b.gpa, ctx.io, root, ctx.environ);
    for (fresh.items) |p| try startOne(b, ctx, a, host, p, src.notes);
    if (made and host.count() == 0) {
        host.destroy();
        return 0;
    }
    b.procs = host;
    b.io.procs = host;
    return @intCast(host.count());
}

/// Starts `p`: its child and tools, its module beside it; or lists it alone.
fn startOne(
    b: *Bridge,
    ctx: *const platform.Context,
    a: Allocator,
    host: *process.Host,
    p: load.Pkg,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const add = p.child orelse {
        try list(b, p, null);
        // An installed package's module is `load.user`'s.
        return if (p.shipped) container(b, ctx, a, p, notes);
    };
    const id = switch (try host.addSlot(add)) {
        .ok => |id| id,
        .err => |why| {
            try notes.append(a, try a.dupe(u8, why));
            return alone(b, ctx, a, p, notes, why);
        },
    };
    if (find(b, p.name)) |x| { // its child did not start before: now it has one
        x.tools = id;
        x.fault = "";
        b.packs_epoch +%= 1;
    } else try list(b, p, id);
    try container(b, ctx, a, p, notes);
    try offer(b, a, id, &p, notes);
}

/// The tool rows of `p`, whose child is in slot `id`.
fn offer(
    b: *Bridge,
    a: Allocator,
    id: u32,
    p: *const load.Pkg,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const add = &p.child.?;
    const who: toolcenter.dynamic.Who = .{ .name = p.name, .shipped = add.consented };
    const added = try b.dynamic.addOf(b.gpa, id, who, add.tools, p.floor.floor());
    if (added != .rejected) return;
    const r = added.rejected;
    const f = "{s}: tools.records:{d}: {s}";
    try notes.append(a, try std.fmt.allocPrint(a, f, .{ p.name, r.line, r.why }));
}

/// The running wasm module of package `p`: the one loaded beside its child, or (no child) the one
/// the module loader loaded under its name; null when it has none or it was unloaded.
pub fn moduleOf(b: *const Bridge, p: *const Package) ?u32 {
    if (p.module) |id| return if (b.plugins.name(id) != null) id else null;
    if (p.shipped or p.pkg.child != null or p.pkg.module.len == 0) return null;
    return hot.idOf(b, p.name);
}

/// Why package `p` does not run as it should ("" it does): its child never started or is gone for
/// good, or its module was unloaded after its faults.
pub fn faultOf(b: *const Bridge, p: *const Package) []const u8 {
    if (p.fault.len > 0) return p.fault;
    const own = p.pkg.module.len > 0 and !packages.locate_mod.isShim(p.pkg.module);
    if (own and moduleOf(b, p) == null) return "its module stopped after repeated faults";
    if (p.tools) |i| if (b.procs) |h| if (h.isDown(i)) return "its process stopped";
    return "";
}

/// Starts package `name` again from what it was started from: its child with fresh restarts, its
/// module with fresh memory. Whether it is listed; what went wrong is in `notes`.
pub fn restart(
    b: *Bridge,
    ctx: *const platform.Context,
    a: Allocator,
    name: []const u8,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!bool {
    const x = find(b, name) orelse return false;
    const p = try dupe(a, x.pkg);
    const alone_id = if (p.child == null) moduleOf(b, x) else null;
    _ = try stopProcess(b, name);
    if (alone_id) |id| try hot.unloadId(b, id);
    if (p.child != null) {
        try startOne(b, ctx, a, b.procs.?, p, notes);
    } else {
        try list(b, p, null);
        try container(b, ctx, a, p, notes);
    }
    return true;
}

/// Has the child that answers for `cap` read the file `path` too: its sandbox is fixed when it
/// starts, so it starts again. What went wrong is in `notes`.
pub fn alsoRead(
    b: *Bridge,
    a: Allocator,
    cap: []const u8,
    path: []const u8,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!void {
    assert(std.fs.path.isAbsolute(path));
    const id = @import("jobs.zig").providerOf(&b.dynamic, cap) orelse return;
    const x = for (b.packs.items) |*p| {
        if (p.tools == id) break p;
    } else return;
    const child = &(x.pkg.child orelse return);
    for (child.ro) |p| if (std.mem.eql(u8, p, path)) return;
    const keep = b.packs_arena.allocator();
    child.ro = try std.mem.concat(keep, []const u8, &.{ child.ro, &.{try keep.dupe(u8, path)} });
    // The child alone: its module goes on as it is, with what it shows.
    const h = b.procs.?;
    if (!h.stop(x.name)) return;
    b.io.dropAsks(id);
    try b.dynamic.remove(b.gpa, id);
    switch (try h.addSlot(child.*)) {
        .ok => |now| {
            x.tools = now;
            try offer(b, a, now, &x.pkg, notes);
        },
        .err => |why| {
            x.tools = null;
            x.fault = try keep.dupe(u8, why);
            b.packs_epoch +%= 1;
        },
    }
}

/// Whether a process plugin named `name` is running.
pub fn runsProcess(b: *const Bridge, name: []const u8) bool {
    const h = b.procs orelse return false;
    const i = processIndex(b, name) orelse return false;
    return h.isLive(i);
}

/// The package id (slot) of the process plugin added as `name`, running or stopped.
pub fn processIndex(b: *const Bridge, name: []const u8) ?u32 {
    const h = b.procs orelse return null;
    for (0..h.count()) |i| if (std.mem.eql(u8, h.nameOf(i), name)) return @intCast(i);
    return null;
}

/// Stops the package `name`: its child, its tool rows, its module; and takes it out of
/// `packageList`. Whether anything of it was there.
pub fn stopProcess(b: *Bridge, name: []const u8) Allocator.Error!bool {
    assert(name.len > 0);
    assert(b.packs.items.len <= packages.PACKS_MAX + process.host.PLUGINS_MAX);
    var module: ?u32 = null;
    const was = listed(b, name);
    for (b.packs.items, 0..) |p, k| if (std.mem.eql(u8, p.name, name)) {
        module = p.module;
        _ = b.packs.orderedRemove(k);
        b.packs_epoch +%= 1;
        break;
    };
    if (module) |wid| try hot.unloadId(b, wid);
    const h = b.procs orelse return was;
    const id = processIndex(b, name) orelse return was;
    if (!h.stop(name)) return was;
    b.io.dropAsks(id); // its answers are nobody's, and a later child in this slot has its own
    try b.dynamic.remove(b.gpa, id);
    return true;
}
