//! The plugins that ship with the app. Each is a repository of its own, at the commit build.zig.zon
//! pins, and an ordinary package beside the app (`share/schemify/python/<shipped>`): `builtin =
//! "<name>"` in a plugin file has it loaded, and so has a `src` of its repository without a rev
//! (`builtinOf`). A new config gets a file for each (`interactor/chat/setup.zig`), which turns it
//! off or takes it out as any other's does. Nothing is downloaded or locked for one: it changes
//! with the app. The version-control built-ins are the Version-Control store package now
//! (`movedToStore`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pk = @import("packages.zig");
const PackSpec = pk.PackSpec;

/// A plugin that ships with the app.
pub const Builtin = struct {
    /// The `builtin = "<name>"` word and the plugin's name.
    name: []const u8,
    /// One line for listings.
    summary: []const u8,
    /// Its repository, `host/owner/repo`.
    repo: []const u8,
    /// Its directory under the app's Python directory. It is trusted: its child needs no
    /// `spawn:<program>` consent.
    shipped: []const u8,
    /// What it asks for, as its manifest has it, and why, as the permission dialog says it.
    asks: []const [2][]const u8 = &.{},
    /// The store's words for what it is about.
    categories: []const []const u8 = &.{},

    /// The capabilities it asks for, in `a`.
    pub fn words(b: *const Builtin, a: Allocator) Allocator.Error![]const []const u8 {
        const out = try a.alloc([]const u8, b.asks.len);
        for (out, b.asks) |*o, x| o.* = x[0];
        return out;
    }

    /// What spec `s` of it grants: its `grant`, and all it asks for without one, since it is the
    /// app's own.
    pub fn granted(
        b: *const Builtin,
        a: Allocator,
        s: *const PackSpec,
    ) Allocator.Error![]const []const u8 {
        return if (s.grant.len > 0) s.grant else b.words(a);
    }
};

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

/// Every built-in, in key order.
pub const TABLE = [_]Builtin{
    .{
        .name = "checks",
        .summary = "DRC, ERC, LVS and PEX through KLayout, Magic, GPurify or your own tools",
        .repo = "github.com/Scouren/Checks",
        .shipped = "checks_plugin",
        .asks = &.{
            .{ "spawn:python3", "Runs its own Python, which starts the checks" },
            .{ "spawn:klayout", "Runs KLayout's DRC, ERC and LVS" },
            .{ "spawn:magic", "Runs Magic's DRC and extraction" },
            .{ "spawn:netgen", "Compares Magic's netlist with yours" },
            .{ "spawn:gpurify", "Runs GPurify's checks" },
            .{ "spawn:ssh", "Runs a licensed tool on the server you name" },
            .{ "read_project", "Reads the layout and the cell's netlist" },
            .{ "write_project", "Keeps the reports under .schemify" },
            .{ "read:PDK_ROOT", "Finds the kit's own rule decks" },
            .{ "read:DISPLAY", "Lets KLayout open its window" },
            .{ "read:SSH_AUTH_SOCK", "Lets ssh use your agent" },
            .{ "network", "Reaches that server" },
        },
        .categories = &.{ "layout", "verification" },
    },
    .{
        .name = "cktimg",
        .summary = "Draws a netlist as a schematic: placement, routing and symbols",
        .repo = "github.com/Scouren/cktImg",
        .shipped = "cktimg_plugin",
        .asks = &.{
            .{ "spawn:python3", "Runs its own Python, which draws" },
            .{ "read_project", "Reads the netlist it is given" },
            .{ "write_project", "Writes the drawing under .schemify" },
        },
        .categories = &.{"interop"},
    },
    .{
        .name = "gmid",
        .summary = "gm/Id sizing: widths that re-solve from tables your own simulator made",
        .repo = "github.com/Scouren/GmIdW",
        .shipped = "gmidw_plugin",
        .asks = &.{
            .{ "spawn:python3", "Runs its own Python, which looks the sizes up" },
            .{ "read_project", "Reads your cells and the model files of the kit" },
            .{ "write_project", "Keeps the tables it made in the project" },
            .{ "spawn:ngspice", "Makes the tables with ngspice" },
            .{ "read:PDK_ROOT", "Finds the kit's models" },
            .{ "read:SPRACK_NGSPICE", "Uses the ngspice you named" },
            .{ "read:SPRACK_XYCE", "Uses the Xyce you named" },
            .{ "read:SPRACK_VACASK", "Uses the VACASK you named" },
        },
        .categories = &.{"sizing"},
    },
    .{
        .name = "interop",
        .summary = "PDK downloads and server kits; designs to and from xschem and Virtuoso",
        .repo = "github.com/Scouren/Interoperate",
        .shipped = "interop_plugin",
        .asks = &.{
            .{ "spawn:schemify-interop", "Runs the program that does every import and export" },
            .{ "read_project", "Reads the cells and benches it exports" },
            .{ "write_project", "Writes the cells, benches and reports of an import or export" },
            .{ "network", "Downloads PDKs, and reaches a Virtuoso or PDK host you name" },
            .{ "read:XSCHEM_LIBRARY", "Reads xschem's symbol libraries" },
            .{ "read:PDK_ROOT", "Reads a PDK's xschem symbols and models" },
            .{ "read:HOME", "Finds ciel, its cache and your ssh configuration" },
            .{ "read:XDG_DATA_HOME", "Finds ciel's own Python environment" },
            .{ "read:XDG_CACHE_HOME", "Finds ciel's cache" },
            .{ "read:SSL_CERT_FILE", "Checks downloads against your system's certificates" },
            .{ "read:SSL_CERT_DIR", "Checks downloads against your system's certificates" },
            .{ "read:HTTPS_PROXY", "Downloads through your proxy" },
            .{ "read:SSH_AUTH_SOCK", "Lets ssh use your agent" },
            .{ "read:VIRTUOSO", "Names the virtuoso program on the Virtuoso host" },
            .{ "read:SFY_CADENCE_ENV", "Names the environment script of that host" },
            .{ "read:CDS_LIC_FILE", "Names the Cadence licence of that host" },
        },
        .categories = &.{"interop"},
    },
    .{
        .name = "secular",
        .summary = "Analog layouts as relationships: rla scripts run with python.run",
        .repo = "github.com/Scouren/Secular",
        .shipped = "secular_plugin",
        .categories = &.{"layout"},
    },
    .{
        .name = "simulators",
        .summary = "ngspice, Xyce, VACASK, Spectre, HSPICE or your own: install one, pick one",
        .repo = "github.com/Scouren/Simulators",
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
    assert(found == null or found.?.shipped.len > 0);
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
