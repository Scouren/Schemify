//! The first-party plugins, less those that left for the store. They are ordinary packages:
//! the table keeps each one's pin (repo, commit and the module's sha256), its requested grants and
//! fuel, so a `builtin = "<name>"` spec or a first-party `src` without a rev still resolves
//! (`builtinOf`), and the module installed for it under `<pack>/<name>` must hash to the pin. None
//! is on by default (`ON_BY_DEFAULT` is empty). The version-control built-ins are the
//! Version-Control store package now (`movedToStore`).
//!
//! The pins and manifests are under `builtin/<name>/` beside this file; a test checks this
//! table against them.

const std = @import("std");
const assert = std.debug.assert;
const pk = @import("packages.zig");
const PackSpec = pk.PackSpec;

/// A first-party package with a pinned module.
pub const Builtin = struct {
    /// The `builtin = "<name>"` word and the plugin's name.
    name: []const u8,
    /// One line for listings.
    summary: []const u8,
    /// The first-party repository, `host/owner/repo`.
    repo: []const u8,
    /// The pinned commit, 40 hex digits.
    commit: *const [40]u8,
    /// The pinned module's sha256, 64 lowercase hex digits.
    sha256: *const [64]u8,
    /// The grants its manifest requests, in manifest order.
    requested: []const []const u8,
    /// What it wants each of them for, as the permission dialog says it.
    why: []const []const u8 = &.{},
    /// The store's words for what it is about.
    categories: []const []const u8 = &.{},
    /// The manifest's suggested fuel.
    fuel: ?u64 = null,
    /// A first-party package the app ships as a directory under its Python directory
    /// (`share/schemify/python/<shipped>`: `pyshim.wasm` and a warm child, or only a skill and
    /// Python), not as a pinned module; "" for the others. Trusted: its child needs no
    /// `spawn:<program>` consent.
    shipped: []const u8 = "",

    /// The version shown in listings: the first 12 digits of the commit.
    pub fn version(b: *const Builtin) []const u8 {
        assert(b.commit.len == 40);
        assert(b.name.len > 0);
        return b.commit[0..12];
    }
};

/// Built-ins that load without a spec. Empty: nothing is on at first run.
pub const ON_BY_DEFAULT = [_][]const u8{};

/// The version-control built-ins there were, now the one Version-Control store package: a spec
/// naming one is refused with `MOVED_NOTE`, never dropped silently.
const MOVED_NAMES = [_][]const u8{ "git", "hg", "jj", "svn", "p4" };
/// The repository of those built-ins before its rename to Version-Control.
const MOVED_REPO = "github.com/Scouren/Schemify-Git";
/// What a project that used a moved built-in is told.
pub const MOVED_NOTE = "version control is no longer built in: install the Version-Control " ++
    "package from the store (Plugins tab, Version control), then remove this spec";

/// Whether `spec` names a version-control built-in that moved to the store: `builtin = "git"`
/// (or hg, jj, svn, p4), or a `src` of the repository before its rename.
pub fn movedToStore(spec: *const PackSpec) bool {
    assert(spec.name.len > 0);
    switch (spec.source) {
        .builtin => |name| for (MOVED_NAMES) |m| if (std.mem.eql(u8, m, name)) return true,
        .git => |g| {
            var buf: [512]u8 = undefined;
            const repo = repoOf(g.url, &buf) orelse return false;
            return std.ascii.eqlIgnoreCase(MOVED_REPO, repo);
        },
        else => {},
    }
    return false;
}

/// `(repo, built-in)`: repository names before a rename.
const FORMER_REPOS = [_][2][]const u8{
    .{ "github.com/OpenFAT/GmId-Visualizer", "gmid" },
    .{ "github.com/OpenFAT/GmIdW", "gmid" },
    .{ "github.com/Scouren/GmId-Visualizer", "gmid" },
};

/// Every built-in, in key order (gm/Id first), then the Zig line's own.
pub const TABLE = [_]Builtin{
    .{
        .name = "gmid",
        .summary = "gm/Id sizing: widths that re-solve from tables your own simulator made",
        .repo = "github.com/Scouren/GmIdW",
        .commit = "2719c636401c60d47e2488fb3beea4098bd111ca",
        .sha256 = "7ff92922b858423afe7bac2de762eb13fd7c141d57f493cc69457f8584e3ae88",
        .requested = &.{ "read_project", "write_project", "spawn:ngspice", "spawn:espice" },
        .why = &.{
            "Reads your cells and the model files of the kit",
            "Keeps the tables it made in the project",
            "Makes the tables with ngspice",
            "Makes the tables with ESpice, when that is your simulator",
        },
        .categories = &.{"sizing"},
        .shipped = "gmidw_plugin",
    },
    // Secular has no module and no tools: a skill, and rla in the app's Python bundle. `sha256`
    // is unused (all zeros) and `commit` is the submodule's pin.
    .{
        .name = "secular",
        .summary = "Analog layouts as relationships: rla scripts run with python.run",
        .repo = "github.com/Scouren/Secular",
        .commit = "dba1561967dd21d291c623a896d7ca4e50ce6ce2",
        .sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
        .requested = &.{},
        .why = &.{},
        .categories = &.{"layout"},
        .shipped = "secular_plugin",
    },
};

/// A part of the app the store lists with a page but never turns off: the app starts it itself.
pub const Part = struct {
    name: []const u8,
    summary: []const u8,
    shipped: []const u8,
    categories: []const []const u8,
};

comptime {
    for (TABLE) |b| assert(b.why.len == b.requested.len);
}

/// The parts, by name.
pub const PARTS = [_]Part{
    .{
        .name = "checks",
        .summary = "DRC, ERC, LVS and PEX through KLayout, Magic, GPurify or your own tools",
        .shipped = "checks_plugin",
        .categories = &.{ "layout", "verification" },
    },
    .{
        .name = "cktimg",
        .summary = "Draws a netlist as a schematic: placement, routing and symbols",
        .shipped = "cktimg_plugin",
        .categories = &.{"interop"},
    },
    .{
        .name = "interop",
        .summary = "PDK downloads and server kits; designs to and from xschem and Virtuoso",
        .shipped = "interop_plugin",
        .categories = &.{"interop"},
    },
    .{
        .name = "simulators",
        .summary = "ngspice, Xyce, VACASK, Spectre, HSPICE or your own: install one, pick one",
        .shipped = "simulators_plugin",
        .categories = &.{"simulation"},
    },
};

/// The row named `name`.
pub fn byName(name: []const u8) ?*const Builtin {
    assert(TABLE.len > 0);
    for (&TABLE) |*b| if (std.mem.eql(u8, b.name, name)) return b;
    assert(name.len < 1 << 16);
    return null;
}

/// The built-in a spec resolves to: `builtin = "<name>"`, or a `src` naming a first-party
/// repository (or its name before a rename), in any URL form, with no rev. Null for every
/// other spec and for an unknown `builtin` name (which `locate` reports).
pub fn builtinOf(spec: *const PackSpec) ?*const Builtin {
    assert(spec.name.len > 0);
    const found: ?*const Builtin = switch (spec.source) {
        .builtin => |name| byName(name),
        .git => |g| if (g.rev != null) null else byRepo(g.url),
        else => null,
    };
    assert(found == null or found.?.sha256.len == 64);
    return found;
}

fn byRepo(url: []const u8) ?*const Builtin {
    assert(url.len > 0);
    var buf: [512]u8 = undefined;
    const repo = repoOf(url, &buf) orelse return null;
    var former: ?[]const u8 = null;
    for (FORMER_REPOS) |f| {
        if (std.ascii.eqlIgnoreCase(f[0], repo)) {
            former = f[1];
            break;
        }
    }
    for (&TABLE) |*b| {
        if (std.ascii.eqlIgnoreCase(b.repo, repo)) return b;
        if (former) |n| if (std.mem.eql(u8, n, b.name)) return b;
    }
    assert(former == null);
    return null;
}

/// `https://github.com/O/R.git`, `git@github.com:O/R`, `ssh://git@github.com/O/R/` →
/// `github.com/O/R` in `buf`; null when longer than `buf`.
fn repoOf(url: []const u8, buf: []u8) ?[]const u8 {
    assert(buf.len > 0);
    var u = url;
    for ([_][]const u8{ "https://", "http://", "ssh://", "git://" }) |scheme| {
        if (std.mem.startsWith(u8, u, scheme)) u = u[scheme.len..];
    }
    if (std.mem.startsWith(u8, u, "git@")) u = u[4..];
    u = std.mem.trimEnd(u8, u, "/");
    if (std.mem.endsWith(u8, u, ".git")) u = u[0 .. u.len - 4];
    if (u.len > buf.len) return null;
    @memcpy(buf[0..u.len], u);
    if (std.mem.indexOfScalar(u8, buf[0..u.len], ':')) |i| buf[i] = '/';
    assert(buf[0..u.len].len == u.len);
    return buf[0..u.len];
}
