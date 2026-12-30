//! Installed code packages into the plugin table: the user's `schemify.pack.add` specs, located by
//! `packages.installed` (module file, grants = requested ∩ granted), each module read and
//! `Plugins.load`ed in spec order. A package that cannot load is a note, never a failure of the
//! rest. Project packages load only after the project trust dialog (`core.trust.ok`), which the app
//! does not run yet: they are skipped here. Lazy packages (those waiting for a command or an event)
//! are skipped too. ponytail: no `default-ui` plugin, no lazy loading, no project packages; load
//! them here when their owners land.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const plugin = @import("../plugin.zig");
const platform = @import("../../platform/platform.zig");
const packages = @import("../../packages/packages.zig");
const store_ops = @import("../../store/store_ops.zig");
const process = @import("../process/process.zig");
const engine = @import("../../run/engine.zig");
const config = @import("../../../entity/config/config.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const Bridge = @import("bridge.zig").Bridge;

/// The longest `skill.md` the agent's prompt takes.
pub const SKILL_MAX = 1 << 10;

/// What the agent's prompt shows of a package: its version (`x.y.z`, "" none), its skill
/// ("" none), its directory and its Python directory ("" none). Texts in the caller's
/// arena.
pub const Info = struct {
    version: []const u8 = "",
    skill: []const u8 = "",
    dir: []const u8 = "",
    python: []const u8 = "",
};

/// A package to start: its warm child (null for a package with only a skill and/or Python),
/// the effect floor of the child's tool rows, its module (the wasm container beside the child,
/// "" none), its grants, and its `Info`.
pub const Pkg = struct {
    name: []const u8,
    child: ?process.Add,
    floor: toolcenter.dynamic.Grants = .{},
    module: []const u8 = "",
    grants: []const []const u8 = &.{},
    info: Info = .{},
    /// The app ships it: known by where it was found, never by its name.
    shipped: bool = false,
    /// Its `programs.records`, absolute; "" none.
    programs: []const u8 = "",
    /// Its marketplace tab: the title, and the page's file, absolute; "" none.
    tab_title: []const u8 = "",
    tab: []const u8 = "",
    /// When its child starts, if no use of it comes first.
    start: Start = .use,
    /// The editor's events that start its child too: its spec's and its manifest's.
    events: []const config.Event = &.{},
};

/// When a package's child starts by itself.
pub const Start = enum {
    /// It does not: a call of it does.
    use,
    /// Once the window has shown its first frame.
    shown,
    /// Once the person has left the window alone for a moment.
    idle,
};

/// What `enableProcesses` reads: the user's specs, where installed packages live, the
/// Python directories (a shipped built-in's home, and the PYTHONPATH of the others), and
/// where the notes of the plugins left out go.
pub const Sources = struct {
    specs: []const packages.PackSpec,
    paths: ?*const packages.Paths = null,
    pydirs: []const []const u8 = &.{},
    /// Shipped plugin directories (under a Python directory) that need no spec: the ones the core
    /// reaches by capability (the `draw` tool).
    always: []const []const u8 = &.{},
    /// The netlist engine too (`run/engine.zig`): the app's own child, which is no package.
    engine: bool = false,
    /// More paths every child's sandbox reads (the simulator grammars the user configured).
    ro: []const []const u8 = &.{},
    /// More paths the children granted `read:PDK_ROOT` read (the project's own kit).
    kit: []const []const u8 = &.{},
    /// More paths the shipped checks package alone reads (`~/.ssh`, the step rows' decks).
    checks: []const []const u8 = &.{},
    notes: *std.ArrayList([]const u8),
};

/// The packages of the user's specs that the bridge keeps itself (a warm child, or a skill
/// and/or Python): a shipped built-in (a directory under a Python directory, trusted) or an
/// installed package (its child consented by the `spawn:<program>` grant it was given).
/// Project specs wait for the trust dialog. A package that cannot be found is a note.
pub fn processes(
    ctx: *const platform.Context,
    a: Allocator,
    src: Sources,
    out: *std.ArrayList(Pkg),
) Allocator.Error!void {
    assert(src.specs.len <= packages.PACKS_MAX);
    for (src.specs) |*s| {
        if (s.project) continue;
        const shipped = if (packages.builtinOf(s)) |b| b.shipped else "";
        const got = if (shipped.len > 0)
            try shippedProcess(ctx, a, s.name, shipped, src)
        else if (src.paths) |p|
            try installedProcess(ctx, a, s, p, src)
        else
            null;
        if (got) |res| switch (res) {
            .ok => |p| {
                try out.append(a, p);
                const own = &out.items[out.items.len - 1];
                if (s.eager) own.start = .shown;
                own.events = try std.mem.concat(a, config.Event, &.{ p.events, s.lazy_event });
            },
            .err => |why| {
                const note = try std.fmt.allocPrint(a, "{s}: {s}", .{ s.name, why });
                try src.notes.append(a, note);
            },
        };
    }
    for (src.always) |dir| { // the ones that need no spec, named by their shipped dir
        const suffix = "_plugin";
        const name = if (std.mem.endsWith(u8, dir, suffix)) dir[0 .. dir.len - suffix.len] else dir;
        const taken = for (out.items) |p| {
            if (std.mem.eql(u8, p.name, name)) break true; // a spec already named it
        } else false;
        if (taken) continue;
        const got = try shippedProcess(ctx, a, name, dir, src) orelse continue;
        switch (got) {
            .ok => |p| try out.append(a, p),
            .err => |why| {
                try src.notes.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ name, why }));
            },
        }
    }
    if (src.engine) {
        const ro = try std.mem.concat(a, []const u8, &.{ src.ro, src.kit });
        if (try engine.child(ctx, a, src.pydirs, ro)) |x| {
            var c = x;
            c.lazy = true;
            try out.append(a, .{
                .name = engine.NAME,
                .child = c,
                .grants = c.grants,
                .info = .{ .skill = engine.SKILL, .dir = c.dir },
                .shipped = true,
                .start = .idle, // the first netlist or simulation needs it, and it takes a moment
            });
        } else try src.notes.append(a, "the netlist engine is not installed (`zig build python`)");
    }
    // What the app ships comes first: no installed package takes its prefix or its tools' names,
    // and an installed module's records lie over it.
    std.mem.sort(Pkg, out.items, {}, struct {
        fn lt(_: void, x: Pkg, y: Pkg) bool {
            return x.shipped and !y.shipped;
        }
    }.lt);
}

/// Whether `spec` is a shipped built-in (the bridge starts it, not the wasm loader).
pub fn isProcess(spec: *const packages.PackSpec) bool {
    const b = packages.builtinOf(spec) orelse return false;
    return b.shipped.len > 0;
}

const Found = union(enum) { ok: Pkg, err: []const u8 };

/// A built-in the app ships as `<python dir>/<shipped>`: found under the first Python directory
/// that has it; trusted, so consented, and its tool rows have no floor.
fn shippedProcess(
    ctx: *const platform.Context,
    a: Allocator,
    name: []const u8,
    shipped: []const u8,
    src: Sources,
) Allocator.Error!?Found {
    assert(shipped.len > 0);
    for (src.pydirs) |py| {
        const dir = try std.fs.path.join(a, &.{ py, shipped });
        const manifest = try packages.sheets.manifestPath(ctx, a, dir);
        if (!packages.locate_mod.isFile(ctx, manifest)) continue;
        const m = switch (try packages.locate_mod.locateIn(ctx, a, dir, name)) {
            .ok => |m| m,
            .err => |e| return .{ .err = e },
        };
        if (m.child == null and !m.extras.any()) {
            return .{ .err = "the shipped package has no child, skill or Python" };
        }
        return .{ .ok = try rowOf(ctx, a, name, src, .{
            .dir = dir,
            .pydir = py,
            .module = m.wasm,
            .child = m.child,
            .extras = m.extras,
            .grants = m.requested orelse &.{},
            .trusted = true,
            .floored = false,
        }) };
    }
    return .{ .err = "the built-in is not installed (`zig build python`, share/schemify/python)" };
}

/// An installed package with a child, a skill or Python; null for any other.
fn installedProcess(
    ctx: *const platform.Context,
    a: Allocator,
    spec: *const packages.PackSpec,
    paths: *const packages.Paths,
    src: Sources,
) Allocator.Error!?Found {
    assert(spec.name.len > 0);
    const i = switch (try packages.locate(ctx, a, spec, paths)) {
        .ok => |i| i,
        .err => return null, // `installed` notes what is wrong with the package
    };
    if (i.child == null and !i.extras.any()) return null;
    // Module or none: a skill or Python package is revoked by its commit.
    var one: std.ArrayList(packages.Installed) = .empty;
    try one.append(a, i);
    try dropRevoked(ctx, a, &one, src.notes);
    if (one.items.len == 0) return null;
    const dir = try packages.locate_mod.packageDir(a, spec, paths);
    return .{ .ok = try rowOf(ctx, a, spec.name, src, .{
        .dir = dir,
        .pydir = if (src.pydirs.len > 0) src.pydirs[0] else "",
        .module = i.module.file,
        .child = i.child,
        .extras = i.extras,
        .grants = i.grants,
        .trusted = false,
    }) };
}

/// Where a package lives and what it may do.
const Where = struct {
    dir: []const u8,
    pydir: []const u8,
    /// Its wasm module ("" none).
    module: []const u8,
    child: ?packages.locate_mod.Child,
    extras: packages.locate_mod.Extras,
    grants: []const []const u8,
    /// A shipped built-in: its child runs without a `spawn:<program>` grant.
    trusted: bool,
    /// Its tool rows are at least as strict as its grants force (a shipped built-in: not).
    floored: bool = true,
};

/// The row for `name`: its child's command and environment, the floor its tool rows
/// get from what it is granted (none for a shipped built-in), and its `Info`.
fn rowOf(
    ctx: *const platform.Context,
    a: Allocator,
    name: []const u8,
    src: Sources,
    w: Where,
) Allocator.Error!Pkg {
    assert(name.len > 0);
    var floor: toolcenter.dynamic.Grants = .{};
    for (w.grants) |g| {
        if (std.mem.eql(u8, g, "write_project")) floor.write_project = true;
        if (std.mem.eql(u8, g, "network")) floor.network = true;
        // The child's own program is no effect of its tools; any other program is.
        const own = if (w.child) |c| std.fs.path.basename(c.argv[0]) else "";
        if (std.mem.startsWith(u8, g, "spawn:") and !std.mem.eql(u8, g["spawn:".len..], own)) {
            floor.spawn = true;
        }
        if (std.mem.eql(u8, g, "clipboard")) floor.clipboard = true;
    }
    if (!w.floored) floor = .{};
    const info = try infoOf(ctx, a, name, w, src.notes);
    var out: Pkg = .{
        .name = name,
        .child = null,
        .floor = floor,
        .module = w.module,
        .grants = w.grants,
        .info = info,
        .shipped = w.trusted,
        .programs = w.extras.programs,
        .tab_title = w.extras.tab_title,
        .tab = w.extras.tab,
        .events = w.extras.events,
    };
    const c = w.child orelse return out;
    var ro: std.ArrayList([]const u8) = .empty;
    try ro.appendSlice(a, src.ro);
    for (w.grants) |g| if (std.mem.eql(u8, g, "read:PDK_ROOT")) try ro.appendSlice(a, src.kit);
    // By name and shipped: no grant names `~/.ssh`, and an installed package cannot be it.
    if (w.trusted and std.mem.eql(u8, name, "checks")) try ro.appendSlice(a, src.checks);
    var tools: []const u8 = "";
    if (c.tools.len > 0) switch (try packages.sheets.read(ctx, a, .tools, c.tools)) {
        .ok => |bytes| tools = bytes,
        .err => |why| {
            const note = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, why });
            try src.notes.append(a, note);
        },
    };
    // The package's own Python first, then the app's.
    const both = try std.fmt.allocPrint(a, "{s}:{s}", .{ info.python, w.pydir });
    const pydir =
        if (info.python.len == 0) w.pydir else if (w.pydir.len == 0) info.python else both;
    out.child = .{
        .name = name,
        .prefix = c.prefix,
        .argv = c.argv,
        .dir = w.dir,
        .pydir = pydir,
        .grants = w.grants,
        .tools = tools,
        .ro = ro.items,
        .consented = w.trusted,
        .lazy = true,
    };
    return out;
}

/// `Info` of a package: the first `## x.y.z` of its CHANGELOG.md, else its manifest `version`
/// line; its skill.md read, refused over `SKILL_MAX` (a note); its Python dir.
fn infoOf(
    ctx: *const platform.Context,
    a: Allocator,
    name: []const u8,
    w: Where,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!Info {
    assert(w.dir.len > 0);
    var info: Info = .{ .version = w.extras.version, .dir = w.dir, .python = w.extras.python };
    var wrong: std.ArrayList([]const u8) = .empty;
    try packages.skills.check(ctx, a, w.dir, w.extras.skill.len > 0, &wrong);
    for (wrong.items) |why| {
        try notes.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ name, why }));
    }
    const log = try std.fs.path.join(a, &.{ w.dir, "CHANGELOG.md" });
    switch (try platform.fs.read(ctx.io, a, log)) {
        .ok => |text| if (packages.file.version(text)) |v| {
            info.version = try std.fmt.allocPrint(a, "{f}", .{v});
        },
        .err => {},
    }
    if (w.extras.skill.len == 0) return info;
    switch (try platform.fs.read(ctx.io, a, w.extras.skill)) {
        .ok => |text| if (text.len > SKILL_MAX) {
            try notes.append(a, try std.fmt.allocPrint(a, "{s}: skill.md is {d} bytes, over " ++
                "the 1 KiB the agent's prompt takes: left out", .{ name, text.len }));
        } else {
            info.skill = text;
        },
        .err => |why| try notes.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ name, why })),
    }
    return info;
}

/// Loads the code packages of `list`; how many loaded. One note per package left out.
pub fn installed(
    p: *plugin.Plugins,
    ctx: *const platform.Context,
    a: Allocator,
    list: []const packages.Installed,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!u32 {
    assert(list.len <= packages.PACKS_MAX);
    var n: u32 = 0;
    for (list) |i| {
        // A package with a child or no module is the bridge's own (`processes`).
        if (i.kind != .plugin or i.theme != null or i.child != null) continue;
        if (i.module.file.len == 0) continue;
        if (i.isLazy()) continue; // its first use loads it (`lazy.zig`)
        const wasm = switch (try platform.fs.read(ctx.io, a, i.module.file)) {
            .ok => |bytes| bytes,
            .err => |why| {
                try notes.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ i.name, why }));
                continue;
            },
        };
        const fuel = i.fuel orelse abi.fuel_default;
        const id = p.load(i.name, wasm, i.grants, fuel) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try notes.append(a, try std.fmt.allocPrint(a, "{s}: {t}", .{ i.name, e }));
                continue;
            },
        };
        // A budget above the default marks a long-running plugin: its events run on a worker.
        if (fuel > abi.fuel_default) {
            p.setWorker(id, true) catch |e| {
                try notes.append(a, try std.fmt.allocPrint(a, "{s}: {t}", .{ i.name, e }));
            };
        }
        n += 1;
    }
    return n;
}

/// Drops the packages whose module the last accepted store index revoked.
fn dropRevoked(
    ctx: *const platform.Context,
    a: Allocator,
    found: *std.ArrayList(packages.Installed),
    notes: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const state = (try platform.env.stateDir(ctx, a)) orelse return;
    const list = try store_ops.revoked(ctx, a, state);
    try notes.appendSlice(a, try store_ops.disableRevoked(ctx, a, found, list));
}

/// Locates and loads the user's packages (`specs` of the user's config, project specs
/// skipped) under `paths`.
pub fn user(
    p: *plugin.Plugins,
    ctx: *const platform.Context,
    a: Allocator,
    specs: []const packages.PackSpec,
    paths: *const packages.Paths,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!u32 {
    var found: std.ArrayList(packages.Installed) = .empty;
    var mine: std.ArrayList(packages.PackSpec) = .empty;
    for (specs) |s| if (!s.project and !isProcess(&s)) try mine.append(a, s);
    try packages.installed(ctx, a, mine.items, paths, &found, notes);
    try dropRevoked(ctx, a, &found, notes);
    return installed(p, ctx, a, found.items, notes);
}
