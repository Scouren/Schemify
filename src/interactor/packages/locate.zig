//! Installed packages → what the plugin host loads: the module file in each spec's package
//! directory and its grants, requested ∩ granted. A built-in spec's module is the package installed
//! under `<pack>/<name>`, and it must hash to the built-in's pin.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const config = @import("../../entity/config/config.zig");
const pk = @import("packages.zig");
const platform = pk.platform;
const builtin = pk.builtin;
const PackSpec = pk.PackSpec;
const Res = pk.Res;

/// The request that takes every `read:<NAME>` grant the user gives.
const READ_ANY = "read:*";

/// Where an installed package's module is: always a file here; "" for a package with no module
/// (only a skill and/or Python).
pub const Module = union(enum) { file: []const u8 };

/// The warm child a package's module may spawn (manifest line `child
/// python3 plugin.py`): the command (a program, then arguments; words naming files of the
/// package are made absolute at start), the prefix of its functions and tools, and its
/// `tools.records` file ("" = none).
pub const Child = struct {
    argv: []const []const u8,
    prefix: []const u8,
    tools: []const u8,
};

/// What a package gives besides its module: its `skill.md`, `python` directory and
/// `programs.records` (relative in a `Record`, absolute once located; "" = none) and its
/// manifest `version` line ("" = none).
pub const Extras = struct {
    skill: []const u8 = "",
    python: []const u8 = "",
    version: []const u8 = "",
    /// The programs it offers (`store.programs`).
    programs: []const u8 = "",
    /// Its marketplace tab: the title and the page's file (`store.tab`).
    tab_title: []const u8 = "",
    tab: []const u8 = "",

    /// Whether the package is worth starting without a module and a child.
    pub fn any(x: Extras) bool {
        return x.skill.len + x.python.len + x.programs.len + x.tab.len > 0;
    }
};

/// An installed package, ready for the plugin host. Texts in the caller's arena.
pub const Installed = struct {
    name: []const u8,
    /// The module, or a theme package's records file.
    module: Module,
    /// The built-in whose pin the module matched, if the spec named one.
    builtin: ?*const builtin.Builtin = null,
    /// A records-only theme package's id.
    theme: ?[]const u8 = null,
    /// `plugin` (code or theme), or a wrapper whose `module` is its records file.
    kind: pk.Kind = .plugin,
    /// Its warm child (the host starts it beside the module), if the manifest names one.
    child: ?Child = null,
    extras: Extras = .{},
    /// Requested ∩ granted, in request order, each once.
    grants: []const []const u8,
    /// Requested (not `read:*`) but not granted.
    denied: []const []const u8,
    /// Granted but covered by no request.
    unused: []const []const u8,
    /// The spec's fuel, else the manifest's; null is the host default.
    fuel: ?u64,
    lazy_command: []const []const u8,
    lazy_event: []const config.Event,
    /// The commit its checkout is at; empty when it is no checkout.
    commit: []const u8 = "",

    /// Whether the plugin waits for a command or an event before it loads.
    pub fn isLazy(i: *const Installed) bool {
        assert(i.name.len > 0);
        assert(i.grants.len + i.denied.len < 1 << 16);
        return i.lazy_command.len != 0 or i.lazy_event.len != 0;
    }

    /// ` denied: a,b unused: c` for a status line; empty when every grant matches.
    pub fn grantNotes(i: *const Installed, a: Allocator) Allocator.Error![]const u8 {
        assert(i.name.len > 0);
        var out: std.ArrayList(u8) = .empty;
        if (i.denied.len != 0) try out.print(a, " denied: {s}", .{try join(a, i.denied, ",")});
        if (i.unused.len != 0) try out.print(a, " unused: {s}", .{try join(a, i.unused, ",")});
        assert(out.items.len == 0 or out.items[0] == ' ');
        return out.items;
    }
};

/// A manifest's `plugin <name> [path <file>]` record.
pub const Record = struct {
    name: []const u8,
    /// The module, relative; "" for a package with no module.
    path: []const u8,
    requested: []const []const u8,
    fuel: ?u64,
    /// `child`, `prefix` and `tools` as the record states them (tools relative).
    child: ?Child = null,
    extras: Extras = .{},
};

/// A module found in a package directory; `requested` is null without a manifest.
pub const Found = struct {
    /// The module, or a wrapper's records file; "" for a package with no module.
    wasm: []const u8,
    kind: pk.Kind = .plugin,
    theme: ?[]const u8 = null,
    requested: ?[]const []const u8 = null,
    fuel: ?u64 = null,
    /// Its warm child: `tools` is absolute.
    child: ?Child = null,
    /// Paths absolute.
    extras: Extras = .{},
};

/// A wrapper package's declaration file and the one grant it requests (its consent).
const WRAPPER_FILES = [_]struct { file: []const u8, kind: pk.Kind, requested: []const []const u8 }{
    .{ .file = "simulator.records", .kind = .simulator, .requested = &.{pk.RUN_PYTHON} },
    .{ .file = "layout.records", .kind = .layout, .requested = &.{pk.RUN_TOOLS} },
};

/// `items` joined by `sep`.
pub fn join(a: Allocator, items: []const []const u8, sep: []const u8) Allocator.Error![]const u8 {
    assert(sep.len > 0);
    return std.mem.join(a, sep, items);
}

fn contains(items: []const []const u8, s: []const u8) bool {
    assert(s.len > 0);
    assert(items.len < 1 << 16);
    for (items) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn covers(req: []const u8, g: []const u8) bool {
    assert(req.len > 0);
    assert(g.len > 0);
    return std.mem.eql(u8, req, g) or
        (std.mem.eql(u8, req, READ_ANY) and std.mem.startsWith(u8, g, "read:"));
}

/// The directory a spec's package lives in: a `path` source's own, else
/// `<pack>/<name>` (a built-in's name for a built-in spec).
pub fn packageDir(
    a: Allocator,
    spec: *const PackSpec,
    paths: *const pk.Paths,
) Allocator.Error![]const u8 {
    if (spec.source == .path) return spec.source.path;
    const name = if (builtin.builtinOf(spec)) |b| b.name else spec.name;
    assert(name.len > 0);
    const dir = try std.fs.path.join(a, &.{ paths.pack, name });
    assert(std.mem.startsWith(u8, dir, paths.pack));
    return dir;
}

/// The file whose sha256 the lock holds for the package in `dir`: its module, or its manifest
/// when it has none (a skill or Python only).
pub fn lockFile(
    ctx: *const pk.Context,
    a: Allocator,
    module: []const u8,
    dir: []const u8,
) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    const many = module.len > 0 and platform.fs.isDir(ctx.io, module); // a folder of themes
    const shipped = module.len > 0 and !many and (!isShim(module) or isFile(ctx, module));
    return if (shipped) module else pk.sheets.manifestPath(ctx, a, dir);
}

/// Finds the installed module of `spec` and computes its grants.
pub fn locate(
    ctx: *const pk.Context,
    a: Allocator,
    spec: *const PackSpec,
    paths: *const pk.Paths,
) Allocator.Error!Res(Installed) {
    assert(paths.pack.len > 0);
    assert(spec.name.len > 0);
    if (builtin.movedToStore(spec)) return .{ .err = builtin.MOVED_NOTE };
    const b = builtin.builtinOf(spec);
    if (b == null and spec.source == .builtin) {
        var names: [builtin.TABLE.len][]const u8 = undefined;
        for (builtin.TABLE, &names) |row, *n| n.* = row.name;
        return .{ .err = try std.fmt.allocPrint(a, "no built-in package `{s}` (built-ins: {s})", .{
            spec.source.builtin, try join(a, &names, ", "),
        }) };
    }
    // A shipped built-in lives in the app's own Python bundle (the bridge starts it from
    // there): nothing under `<pack>` to find or pin, and nothing to fetch.
    if (b) |row| if (row.shipped.len > 0) return .{ .ok = try grantsOf(a, spec, row.requested, .{
        .name = spec.name,
        .module = .{ .file = "" },
        .builtin = row,
        .grants = &.{},
        .denied = &.{},
        .unused = &.{},
        .fuel = spec.fuel orelse row.fuel,
        .lazy_command = spec.lazy_command,
        .lazy_event = spec.lazy_event,
    }) };
    const dir = try packageDir(a, spec, paths);
    const m = switch (try locateIn(ctx, a, dir, if (b) |x| x.name else spec.name)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    const missing = m.wasm.len > 0 and m.theme == null and !isFile(ctx, m.wasm) and
        !isShim(m.wasm); // a theme's was found just now, and may be a folder of them
    if (missing) return .{ .err = try std.fmt.allocPrint(
        a,
        "not installed (no {s}); run `schemify pack sync`",
        .{m.wasm},
    ) };
    if (b) |row| if (m.wasm.len > 0) {
        if (try pinRefusal(ctx, a, m.wasm, row)) |e| return .{ .err = e };
    };
    // A child's program is native code: the person consents to it with the `spawn:<program>`
    // grant its manifest requests (Host.add refuses it otherwise).
    const requested = if (b) |row| row.requested else m.requested orelse spec.grant;
    const fuel = if (b) |row| row.fuel else m.fuel;
    return .{ .ok = try grantsOf(a, spec, requested, .{
        .name = spec.name,
        .module = .{ .file = m.wasm },
        .builtin = b,
        .theme = m.theme,
        .child = m.child,
        .extras = m.extras,
        .kind = m.kind,
        .grants = &.{},
        .denied = &.{},
        .unused = &.{},
        .commit = try headOf(ctx, a, dir),
        .fuel = spec.fuel orelse fuel,
        .lazy_command = spec.lazy_command,
        .lazy_event = spec.lazy_event,
    }) };
}

/// A built-in's module that is not its pin: the refusal; null when it matches.
pub fn pinRefusal(
    ctx: *const pk.Context,
    a: Allocator,
    wasm: []const u8,
    b: *const builtin.Builtin,
) Allocator.Error!?[]const u8 {
    assert(wasm.len > 0);
    assert(b.sha256.len == 64);
    assert(wasm.len > 0);
    const bytes = switch (try platform.fs.read(ctx.io, a, wasm)) {
        .ok => |x| x,
        .err => |e| return e,
    };
    const got = pk.sha256Hex(bytes);
    if (std.mem.eql(u8, &got, b.sha256)) return null;
    return try std.fmt.allocPrint(a, "{s}: sha256 {s} is not the pinned {s}", .{
        wasm, got[0..12], b.sha256[0..12],
    });
}

/// `out` with its grant columns: requested ∩ granted, denied, unused.
fn grantsOf(
    a: Allocator,
    spec: *const PackSpec,
    requested: []const []const u8,
    out: Installed,
) Allocator.Error!Installed {
    assert(spec.name.len > 0);
    assert(out.grants.len == 0);
    var grants: std.ArrayList([]const u8) = .empty;
    var denied: std.ArrayList([]const u8) = .empty;
    var unused: std.ArrayList([]const u8) = .empty;
    for (requested) |req| {
        for (spec.grant) |g| {
            if (covers(req, g) and !contains(grants.items, g)) try grants.append(a, g);
        }
        if (!std.mem.eql(u8, req, READ_ANY) and !contains(spec.grant, req)) {
            try denied.append(a, req);
        }
    }
    for (spec.grant) |g| {
        var hit = false;
        for (requested) |r| hit = hit or covers(r, g);
        if (!hit) try unused.append(a, g);
    }
    assert(grants.items.len <= spec.grant.len);
    for (grants.items) |g| {
        assert(contains(spec.grant, g));
        assert(!contains(denied.items, g));
    }
    var r = out;
    r.grants = grants.items;
    r.denied = denied.items;
    r.unused = unused.items;
    return r;
}

/// `locate` for every spec: the installed packages and one note per package that cannot
/// load (`<name>: <e>`) or is not granted everything (`<name>: not granted: a, b`).
pub fn installed(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const pk.Paths,
    ok: *std.ArrayList(Installed),
    notes: *std.ArrayList([]const u8),
) Allocator.Error!void {
    assert(specs.len <= pk.PACKS_MAX);
    assert(specs.len <= pk.PACKS_MAX);
    const before = ok.items.len;
    for (specs) |*spec| switch (try locate(ctx, a, spec, paths)) {
        .ok => |i| {
            if (i.denied.len != 0) try notes.append(a, try std.fmt.allocPrint(
                a,
                "{s}: not granted: {s}",
                .{ i.name, try join(a, i.denied, ", ") },
            ));
            try ok.append(a, i);
        },
        .err => |e| try notes.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ spec.name, e })),
    };
    assert(ok.items.len - before <= specs.len);
}

/// The package in `dir` as its manifest states it: name (a theme's is its id), theme id,
/// module or records file, requested grants.
pub const Manifest = struct {
    name: []const u8,
    theme: ?[]const u8,
    /// The module; "" for a package with none (a skill or Python only).
    module: []const u8,
    requested: []const []const u8,
    /// It is more than its module (a child, a skill, Python or no module): only its whole
    /// folder works, so it releases as a git commit and never as one file.
    folder: bool = false,
    /// Its `skill` file, the header of its on-demand skills ("" none).
    header: []const u8 = "",
    /// Its `programs.records` ("" none).
    programs: []const u8 = "",
    /// The rows of its child's tools ("" none).
    tools: []const u8 = "",
    /// Its tab's title and page ("" none).
    tab_title: []const u8 = "",
    tab: []const u8 = "",

    /// Whether the package ships a module file: it names one, and it is not the shared shim
    /// (`SHIM`) a folder package leaves to the app.
    pub fn shipsModule(m: *const Manifest, ctx: *const pk.Context) bool {
        if (m.theme != null) return isFile(ctx, m.module); // or a folder of them
        return m.module.len > 0 and !(m.folder and isShim(m.module) and !isFile(ctx, m.module));
    }
};

/// Reads the manifest of the package in `dir` (`sheets.manifestPath`).
pub fn manifest(
    ctx: *const pk.Context,
    a: Allocator,
    dir: []const u8,
) Allocator.Error!Res(Manifest) {
    assert(dir.len > 0);
    const path = try pk.sheets.manifestPath(ctx, a, dir);
    const bytes = switch (try pk.sheets.read(ctx, a, .plugin, path)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    if (try themeIn(ctx, a, dir, bytes)) |t| switch (t) {
        .ok => |f| return .{ .ok = .{
            .name = f.theme.?,
            .theme = f.theme,
            .module = f.wasm,
            .requested = &.{},
        } },
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }) },
    };
    const rec = switch (try pluginRecord(a, bytes)) {
        .ok => |r| r,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }) },
    };
    const f = switch (try locateIn(ctx, a, dir, rec.name)) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    assert(f.wasm.len == 0 or std.mem.startsWith(u8, f.wasm, dir));
    return .{
        .ok = .{
            .folder = f.child != null or f.wasm.len == 0 or f.extras.any(),
            .header = f.extras.skill,
            .programs = f.extras.programs,
            .tools = if (f.child) |c| c.tools else "",
            .tab_title = f.extras.tab_title,
            .tab = f.extras.tab,
            .name = rec.name,
            .theme = null,
            .module = f.wasm,
            .requested = f.requested orelse &.{},
        },
    };
}

/// The module of the package in `dir`: the manifest's theme or plugin record, else
/// `<dir>/<name>.wasm` with no requests.
pub fn locateIn(
    ctx: *const pk.Context,
    a: Allocator,
    dir: []const u8,
    name: []const u8,
) Allocator.Error!Res(Found) {
    assert(dir.len > 0);
    assert(name.len > 0);
    for (WRAPPER_FILES) |w| {
        const records = try std.fs.path.join(a, &.{ dir, w.file });
        if (isFile(ctx, records)) {
            return .{ .ok = .{ .wasm = records, .kind = w.kind, .requested = w.requested } };
        }
    }
    const path = try pk.sheets.manifestPath(ctx, a, dir);
    const bytes = switch (try pk.sheets.read(ctx, a, .plugin, path)) {
        .ok => |b| b,
        .err => |e| {
            if (isFile(ctx, path)) return .{ .err = e }; // there, and wrong
            const wasm = try std.fmt.allocPrint(a, "{s}/{s}.wasm", .{ dir, name });
            return .{ .ok = .{ .wasm = wasm } };
        },
    };
    if (try themeIn(ctx, a, dir, bytes)) |t| switch (t) {
        .ok => |f| return .{ .ok = f },
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }) },
    };
    const rec = switch (try pluginRecord(a, bytes)) {
        .ok => |r| r,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }) },
    };
    const wasm = if (rec.path.len > 0) try std.fs.path.join(a, &.{ dir, rec.path }) else "";
    assert(wasm.len == 0 or std.mem.startsWith(u8, wasm, dir));
    var child = rec.child;
    if (child) |*x| if (x.tools.len > 0) {
        x.tools = try std.fs.path.join(a, &.{ dir, x.tools });
    };
    var extras = rec.extras;
    for ([_]*[]const u8{ &extras.skill, &extras.python, &extras.programs, &extras.tab }) |p| {
        if (p.len > 0) p.* = try std.fs.path.join(a, &.{ dir, p.* });
    }
    return .{ .ok = .{
        .wasm = wasm,
        .requested = rec.requested,
        .fuel = rec.fuel,
        .child = child,
        .extras = extras,
    } };
}

/// A manifest's first `plugin <name> [path <rel>]` record (`rel` never absolute, no `..`), its
/// `grant` values in order, its first `fuel` (a bad value is ignored), its `child`, `prefix`
/// and `tools`, and its extras. A record without a module needs a `skill` or `python`; a
/// `child` needs a module and a `prefix`.
pub fn pluginRecord(a: Allocator, bytes: []const u8) Allocator.Error!Res(Record) {
    assert(bytes.len < 1 << 32);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const m = doc.library.parseManifest(a, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try pk.lock.debugFirst(a, diags.items) },
    };
    if (m.rest.plugins.len == 0) return .{ .err = "no `plugin` record" };
    const rec = m.rest.plugins[0];
    const f = rec.fields;
    const with_path = f.len == 3 and std.mem.eql(u8, f[1], "path") and f[2].len > 0 and
        relative(f[2]);
    if (f.len != 1 and !with_path) {
        return .{ .err = "the plugin record must be `plugin <name> [path <file>.wasm]`" };
    }
    var requested: std.ArrayList([]const u8) = .empty;
    var fuel: ?u64 = null;
    var fuel_seen = false;
    var child: Child = .{ .argv = &.{}, .prefix = "", .tools = "" };
    var extras: Extras = .{};
    for (rec.attrs) |at| {
        const v = if (at.values.len > 0) at.values[0] else "";
        if (std.mem.eql(u8, at.key, "grant") and v.len > 0) {
            try requested.append(a, v);
        } else if (std.mem.eql(u8, at.key, "fuel") and !fuel_seen) {
            fuel_seen = true;
            // A value outside the config's range is ignored, as an unreadable one is.
            const n = std.fmt.parseUnsigned(u64, v, 10) catch 0;
            fuel = if (n >= config.pack.FUEL_MIN and n <= config.pack.FUEL_MAX) n else null;
        } else if (std.mem.eql(u8, at.key, "child")) {
            child.argv = at.values;
        } else if (std.mem.eql(u8, at.key, "prefix")) {
            child.prefix = v;
        } else if (std.mem.eql(u8, at.key, "tools")) {
            child.tools = v;
        } else if (extra(&extras, at.key, at.values)) |why| return .{ .err = why };
    }
    const files = [_][]const u8{ child.tools, extras.skill, extras.python, extras.programs };
    for (files ++ [_][]const u8{extras.tab}) |p| {
        if (!relative(p)) {
            return .{ .err = "a file the manifest names is not inside the package" };
        }
    }
    var out: Record = .{
        .name = f[0],
        .path = if (with_path) f[2] else "",
        .requested = requested.items,
        .fuel = fuel,
        .extras = extras,
    };
    if (child.argv.len > 0) {
        if (!with_path) return .{ .err = "a `child` needs the module that spawns it " ++
            "(`path pyshim.wasm`)" };
        if (child.prefix.len == 0) return .{ .err = "a `child` needs a `prefix`" };
        out.child = child;
    }
    if (!with_path and !extras.any()) {
        return .{ .err = "without `path <module>` it needs a `skill`, `python`, `programs` or " ++
            "`tab`" };
    }
    return .{ .ok = out };
}

/// One attribute line into `x` (one it does not know is left alone); why not, or null.
fn extra(x: *Extras, key: []const u8, values: []const []const u8) ?[]const u8 {
    assert(key.len > 0);
    const v = if (values.len > 0) values[0] else "";
    const slots = [_]struct { []const u8, *[]const u8 }{
        .{ "skill", &x.skill },
        .{ "python", &x.python },
        .{ "programs", &x.programs },
        .{ "version", &x.version },
    };
    for (slots) |s| if (std.mem.eql(u8, key, s[0])) {
        s[1].* = v;
    };
    if (!std.mem.eql(u8, key, "tab") or x.tab.len > 0) return null;
    if (values.len != 2 or values[1].len == 0) return "the tab line is `tab \"<title>\" <file>`";
    x.tab_title = values[0];
    x.tab = values[1];
    return null;
}

/// "" or a path inside the package (not absolute, no `..`).
fn relative(p: []const u8) bool {
    return std.mem.indexOf(u8, p, "..") == null and !std.fs.path.isAbsolute(p);
}

/// The manifest's `theme <id> <dark|light> path <rel>` line, read by hand (the format
/// reader refuses `theme` in a project file); null without one. A theme requests nothing.
fn themeIn(
    ctx: *const pk.Context,
    a: Allocator,
    dir: []const u8,
    bytes: []const u8,
) Allocator.Error!?Res(Found) {
    assert(dir.len > 0);
    if (!std.unicode.utf8ValidateSlice(bytes)) return null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const line = while (lines.next()) |l| {
        var w = std.mem.tokenizeAny(u8, l, " \t\r\x0b\x0c");
        if (std.mem.eql(u8, w.next() orelse "", "theme")) break l;
    } else return null;
    var w: [6][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
    while (it.next()) |x| : (n += 1) {
        if (n == w.len) break;
        w[n] = x;
    }
    const shaped = n == 5 and std.mem.eql(u8, w[3], "path") and
        (std.mem.eql(u8, w[2], "dark") or std.mem.eql(u8, w[2], "light"));
    if (!shaped) return .{
        .err = "the theme record must be `theme <id> <dark|light> path <file>`",
    };
    return try themeRow(ctx, a, dir, w[1], w[4]);
}

fn themeRow(
    ctx: *const pk.Context,
    a: Allocator,
    dir: []const u8,
    id: []const u8,
    rel: []const u8,
) Allocator.Error!Res(Found) {
    assert(dir.len > 0);
    assert(rel.len > 0);
    assert(dir.len > 0);
    var id_ok = id.len > 0;
    for (id) |c| {
        const word = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "._-", c) != null;
        id_ok = id_ok and word;
    }
    if (!id_ok or std.mem.indexOf(u8, rel, "..") != null or std.fs.path.isAbsolute(rel)) {
        return .{
            .err = try std.fmt.allocPrint(
                a,
                "theme `{s}`: a word id and a file inside the package",
                .{id},
            ),
        };
    }
    const cwd = std.Io.Dir.cwd();
    const joined = try std.fs.path.join(a, &.{ dir, rel });
    const file = cwd.realPathFileAlloc(ctx.io, joined, a) catch
        return .{
            .err = try std.fmt.allocPrint(
                a,
                "theme `{s}`: {s} does not exist in the package",
                .{ id, rel },
            ),
        };
    const base = cwd.realPathFileAlloc(ctx.io, dir, a) catch
        return .{
            .err = try std.fmt.allocPrint(
                a,
                "theme `{s}`: {s} does not exist in the package",
                .{ id, rel },
            ),
        };
    const inside = std.mem.startsWith(u8, file, base) and
        (file.len == base.len or file[base.len] == '/');
    if (!inside) return .{
        .err = try std.fmt.allocPrint(
            a,
            "theme `{s}`: {s} leads outside the package",
            .{ id, rel },
        ),
    };
    assert(std.fs.path.isAbsolute(file));
    return .{ .ok = .{ .wasm = file, .theme = id, .requested = &.{} } };
}

/// The module every Python plugin names. A package need not ship it: the app has its own, versioned
/// with the ABI (`Bridge`'s `pyshim_wasm`).
pub const SHIM = "pyshim.wasm";

/// Whether `module` names the shared shim, which the app supplies when the package has none.
pub fn isShim(module: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(module), SHIM);
}

/// The commit the checkout in `dir` is at (`HEAD`, or the branch it names, loose or packed), 40
/// hex digits; "" when `dir` is no checkout or that does not read.
pub fn headOf(ctx: *const pk.Context, a: Allocator, dir: []const u8) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    const cwd = std.Io.Dir.cwd();
    const git = try std.fs.path.join(a, &.{ dir, ".git" });
    const head = cwd.readFileAlloc(
        ctx.io,
        try std.fs.path.join(a, &.{ git, "HEAD" }),
        a,
        .limited(4096),
    ) catch return "";
    const word = std.mem.trim(u8, head, " \t\r\n");
    if (isCommit(word)) return word;
    if (!std.mem.startsWith(u8, word, "ref: ")) return "";
    const ref = word["ref: ".len..];
    const loose = try std.fs.path.join(a, &.{ git, ref });
    if (cwd.readFileAlloc(ctx.io, loose, a, .limited(4096))) |text| {
        const at = std.mem.trim(u8, text, " \t\r\n");
        if (isCommit(at)) return at;
    } else |_| {}
    const packed_path = try std.fs.path.join(a, &.{ git, "packed-refs" });
    const text = cwd.readFileAlloc(ctx.io, packed_path, a, .limited(16 << 20)) catch return "";
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |l| {
        if (l.len < 42 or l[40] != ' ' or !std.mem.eql(u8, l[41..], ref)) continue;
        if (isCommit(l[0..40])) return l[0..40];
    }
    return "";
}

fn isCommit(s: []const u8) bool {
    if (s.len != 40) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// Whether `path` is a regular file (following links).
pub fn isFile(ctx: *const pk.Context, path: []const u8) bool {
    assert(path.len < std.fs.max_path_bytes);
    assert(path.len > 0);
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return false;
    return st.kind == .file;
}
