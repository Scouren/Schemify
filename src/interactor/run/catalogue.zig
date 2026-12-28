//! The simulators a run can use, in one list: Schemify's rows (`tools.builtins`: ngspice xyce
//! ltspice hspice spectre vacask), the simulators the user defined
//! (`schemify.sim("mini", { grammar =... })`, handed in as `Defined`) and the consented wrapper
//! packages (`wrappers.Found`). `find`/`resolve` are the one place that turns a simulator word
//! (`schemify.opt.simulator`, the Simulators tab, `sim.active`) into its run description; `build`
//! takes plain data, so this file needs no config.
//!
//! Only usable simulators are listed: a built-in stays when `here` says its program runs here or
//! the user's rows link it (`hereOf`); a user grammar and a consented wrapper count as linked. The
//! store passes `null` and lists them all, with Install. With nothing usable the list is ngspice
//! alone, marked not installed, so a picker offers its Install.
//!
//! ponytail: the list is Schemify's rows plus the user's. SPRack's own `dialects()` list
//! (`sim.catalogue`, a plugin job) would add a simulator the day it has a verified run row
//! (jobs.py `_TOOLS`); reading it needs an async job at start, so until then a dialect SPRack
//! writes but Schemify has no row for is not runnable and is not listed.
//! Texts are in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const tools = @import("tools.zig");
const wrappers = @import("wrappers.zig");

const SimDesc = run_entity.simulator.SimDesc;

/// Where an entry comes from.
pub const Origin = enum { builtin, user, package };

/// One simulator: its word and its run description; `installed` false only for the
/// not-installed ngspice an empty list falls back to.
pub const Entry = struct {
    name: []const u8,
    desc: *const SimDesc,
    origin: Origin,
    installed: bool = true,
};

/// Which `tools.builtins` (by index) are usable: found here, or linked by a user row.
pub const Here = std.StaticBitSet(tools.builtins.len);

/// A user's row for a built-in (by its name): a program path, or a host it runs on.
pub const Link = struct { name: []const u8, path: []const u8 = "", hosted: bool = false };

/// The built-ins usable here: the program is on `PATH` (the store's installs are on it,
/// `platform.toolpath.apply`), or a row of `links` gives it a path or a host.
pub fn hereOf(ctx: *const platform.Context, links: []const Link) Here {
    var h: Here = .empty;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (&tools.builtins, 0..) |*d, i| {
        const at = platform.process.onPath(ctx.io, &buf, d.program, ctx.environ.get("PATH"));
        if (std.mem.indexOfScalar(u8, at, '/') != null) h.set(i);
        for (links) |l| if (std.mem.eql(u8, l.name, d.name) and (l.path.len > 0 or l.hosted)) {
            h.set(i);
        };
    }
    assert(h.count() <= tools.builtins.len);
    return h;
}

/// A simulator the user defined: `grammar` is its `.spgrammar` path or a built-in simulator whose
/// netlists it reads, `path` its program.
pub const Defined = struct {
    name: []const u8,
    grammar: []const u8,
    path: []const u8,
    args: []const []const u8,
    raw: []const []const u8,
    /// `spice3` or `hspice-ascii`.
    raw_format: []const u8 = "spice3",
    /// `none`, `hdl` or `osdi`.
    veriloga: []const u8 = "none",
};

/// The `Defined` of config rows `named` (`config.table.NamedSim`: any rows with `name`,
/// `sim.{grammar, path, args}`, `raw`, `raw_format`, `veriloga`); a row without a grammar
/// only tunes a catalogue simulator's command and is skipped.
pub fn definedOf(a: Allocator, named: anytype) Allocator.Error![]const Defined {
    var out: std.ArrayList(Defined) = .empty;
    for (named) |n| {
        const g = n.sim.grammar orelse continue;
        try out.append(a, .{
            .name = n.name,
            .grammar = g,
            .path = n.sim.path,
            .args = n.sim.args,
            .raw = n.raw,
            .raw_format = n.raw_format,
            .veriloga = n.veriloga,
        });
    }
    return out.items;
}

/// The `.spgrammar` paths of `defined`, which the deck plugin's sandbox must read (in `a`).
pub fn grammarPaths(a: Allocator, defined: []const Defined) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (defined) |d| if (tools.builtin(d.grammar) == null) try out.append(a, d.grammar);
    assert(out.items.len <= defined.len);
    return out.items;
}

/// Largest grammar file read: the longest of the engine's own is 60 KiB.
pub const GRAMMAR_MAX = 1 << 20;

/// Why the file `path` cannot be a grammar the engine is handed, or null: it would read a device or
/// a pipe without end, and a file of any size whole.
pub fn grammarRefusal(io: std.Io, a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    if (tools.builtin(path) != null) return null;
    if (!std.fs.path.isAbsolute(path)) {
        return try std.fmt.allocPrint(a, "{s}: name the grammar file by its full path", .{path});
    }
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |e|
        return try platform.fail(a, path, e);
    if (st.kind != .file) return try std.fmt.allocPrint(a, "{s}: not a file", .{path});
    if (st.size <= GRAMMAR_MAX) return null;
    return try std.fmt.allocPrint(a, "{s}: over 1 MiB, which is no grammar", .{path});
}

/// The list, and the packages that were refused (`"<package>: <why>"`).
pub const Catalogue = struct { entries: []const Entry, refused: []const []const u8 };

/// Most simulators listed.
pub const ENTRIES_MAX = 512;

/// Builtins first (those in `here`; all when null), then `defined` and the packages of
/// `found` in order; a user name that repeats an earlier one is dropped (listed in
/// `refused`). Nothing listed: ngspice, not installed.
pub fn build(
    a: Allocator,
    defined: []const Defined,
    found: wrappers.Found,
    here: ?Here,
) Allocator.Error!Catalogue {
    assert(defined.len + found.descs.len + tools.builtins.len <= ENTRIES_MAX);
    var out: std.ArrayList(Entry) = .empty;
    var refused: std.ArrayList([]const u8) = .empty;
    try refused.appendSlice(a, found.refused);
    for (&tools.builtins, 0..) |*d, i| if (here == null or here.?.isSet(i)) {
        try out.append(a, .{ .name = d.name, .desc = d, .origin = .builtin });
    };
    for (defined) |u| {
        if (find(.{ .entries = out.items, .refused = &.{} }, u.name) != null) {
            const why = "{s}: a simulator of that name exists already";
            try refused.append(a, try std.fmt.allocPrint(a, why, .{u.name}));
            continue;
        }
        const d = try a.create(SimDesc);
        d.* = descOf(u) catch |e| {
            const why = "{s}: {s}";
            try refused.append(a, try std.fmt.allocPrint(a, why, .{ u.name, @errorName(e) }));
            continue;
        };
        try out.append(a, .{ .name = u.name, .desc = d, .origin = .user });
    }
    for (found.descs) |*d| try out.append(a, .{ .name = d.name, .desc = d, .origin = .package });
    if (out.items.len == 0) {
        const d = tools.builtin("ngspice").?;
        try out.append(a, .{ .name = d.name, .desc = d, .origin = .builtin, .installed = false });
    }
    assert(out.items.len > 0);
    return .{ .entries = out.items, .refused = refused.items };
}

/// The entry named `name`.
pub fn find(c: Catalogue, name: []const u8) ?*const Entry {
    assert(name.len > 0);
    for (c.entries) |*e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

/// Every simulator word, in list order.
pub fn names(a: Allocator, c: Catalogue) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, c.entries.len);
    for (out, c.entries) |*o, e| o.* = e.name;
    return out;
}

/// What `resolve` gives: the entry, or the refusal text.
pub const Resolved = union(enum) { ok: *const Entry, err: []const u8 };

/// The simulator `name`: its entry; else the refusal of an unconsented package of that
/// name; else `unknown simulator` with the words that exist.
pub fn resolve(a: Allocator, c: Catalogue, name: []const u8) Allocator.Error!Resolved {
    assert(name.len > 0);
    if (find(c, name)) |e| return .{ .ok = e };
    for (c.refused) |r| {
        const colon = std.mem.indexOfScalar(u8, r, ':') orelse continue;
        if (std.mem.eql(u8, r[0..colon], name)) return .{ .err = r };
    }
    const list = try std.mem.join(a, ", ", try names(a, c));
    return .{ .err = try std.fmt.allocPrint(a, "unknown simulator `{s}` ({s})", .{ name, list }) };
}

const DefinedError = error{ BadRawFormat, BadVerilogA };

/// The run description of a user's simulator.
pub fn descOf(u: Defined) DefinedError!SimDesc {
    assert(u.name.len > 0);
    const fmt: run_entity.simulator.RawFormat = if (std.mem.eql(u8, u.raw_format, "spice3"))
        .spice3
    else if (std.mem.eql(u8, u.raw_format, "hspice-ascii")) .hspice_ascii else return error.BadRawFormat;
    const va = std.meta.stringToEnum(run_entity.simulator.VerilogA, u.veriloga) orelse
        return error.BadVerilogA;
    // It reads a built-in's netlists: the rest of that row holds for it too.
    var d: SimDesc = if (tools.builtin(u.grammar)) |b| b.* else .{
        .name = "",
        .grammar = "",
        .program = "",
        .args = &.{},
        .raw = &.{},
    };
    d.name = u.name;
    d.grammar = u.grammar;
    d.program = if (u.path.len > 0) u.path else u.name;
    d.args = u.args;
    d.raw = u.raw;
    d.raw_format = fmt;
    d.veriloga = va;
    return d;
}

test "builtins, a user simulator and a package resolve; an unknown name says what exists" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mini: Defined = .{
        .name = "mini",
        .grammar = "/k/mini.spgrammar",
        .path = "mini",
        .args = &.{"{netlist}"},
        .raw = &.{"out.raw"},
    };
    const clash: Defined = .{
        .name = "ngspice",
        .grammar = "/k/x.spgrammar",
        .path = "",
        .args = &.{},
        .raw = &.{"o"},
    };
    const refused = [_][]const u8{"ext: not consented (a simulator wrapper runs Python)"};
    const found: wrappers.Found = .{ .descs = &.{}, .python_path = &.{}, .refused = &refused };
    const c = try build(a, &.{ mini, clash }, found, null);
    try std.testing.expectEqual(Origin.builtin, (try resolve(a, c, "vacask")).ok.origin);
    const m = (try resolve(a, c, "mini")).ok;
    try std.testing.expectEqual(Origin.user, m.origin);
    try std.testing.expectEqualStrings("/k/mini.spgrammar", m.desc.grammar);
    try std.testing.expectEqualStrings("ngspice", c.entries[0].name);
    try std.testing.expect(std.mem.startsWith(u8, c.refused[1], "ngspice: a simulator of that name"));
    try std.testing.expectEqualStrings(refused[0], (try resolve(a, c, "ext")).err);
    const bad = (try resolve(a, c, "nope")).err;
    try std.testing.expect(std.mem.startsWith(u8, bad, "unknown simulator `nope` (ngspice, xyce"));
}

test "only usable built-ins are listed; nothing usable lists ngspice, not installed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none: wrappers.Found = .{ .descs = &.{}, .python_path = &.{}, .refused = &.{} };
    var here: Here = .empty;
    here.set(1); // xyce
    const c = try build(a, &.{}, none, here);
    try std.testing.expectEqual(@as(usize, 1), c.entries.len);
    try std.testing.expectEqualStrings("xyce", c.entries[0].name);
    try std.testing.expect(c.entries[0].installed);
    const empty = try build(a, &.{}, none, .empty);
    try std.testing.expectEqual(@as(usize, 1), empty.entries.len);
    try std.testing.expectEqualStrings("ngspice", empty.entries[0].name);
    try std.testing.expect(!empty.entries[0].installed);
    var env = try std.testing.environ.createMap(a);
    try env.put("PATH", "/nonexistent");
    const ctx: platform.Context = .{ .io = std.testing.io, .gpa = std.testing.allocator, .environ = &env };
    const linked = hereOf(&ctx, &.{ .{ .name = "spectre", .path = "/opt/spectre" }, .{ .name = "hspice", .hosted = true }, .{ .name = "ngspice" } });
    try std.testing.expectEqual(@as(usize, 2), linked.count());
    try std.testing.expectEqual(@as(usize, 6), (try build(a, &.{}, none, null)).entries.len);
}
