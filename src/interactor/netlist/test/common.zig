//! Shared helpers of the netlist tests: projects from file texts, the hand-written fixtures
//! (tests/fixtures/netlist/fixtures, run from the repo root), elaboration, its blocking violations,
//! and one emitted netlist.
// tidy: allow-file(missing-assertion) test helpers: the tests' expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) fixtures are built once per test

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const elab = @import("../../../entity/elab/elab.zig");
const netlist = @import("../netlist.zig");
const Dialect = netlist.Dialect;

pub const gpa = std.testing.allocator;

/// The 6-char id of `n` (a bijection on 30 bits).
pub fn id(n: u64) [6]u8 {
    const A = "0123456789abcdefghjkmnpqrstvwxyz";
    const v = (n *% 0x9e37_79b1) & ((1 << 30) - 1);
    var out: [6]u8 = undefined;
    for (0..6) |i| out[i] = A[@intCast((v >> @intCast(5 * (5 - i))) & 31)];
    return out;
}

/// Coordinate text of milli-units into `buf`.
pub fn coord(buf: *[16]u8, milli: i64) []const u8 {
    return format.formatCoord(@intCast(milli), buf[0..12]);
}

/// One file of a test project: (name, text).
pub const File = struct { []const u8, []const u8 };

/// A project with every file indexed (library `lib`) and opened, in the given order.
pub const Proj = struct {
    p: doc.project.Project,
    hs: std.ArrayList(doc.open.DocHandle) = .empty,

    pub fn init(files: []const File) !Proj {
        var pr = try empty();
        errdefer pr.deinit();
        try pr.add("", files);
        return pr;
    }

    pub fn empty() !Proj {
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        return .{ .p = try doc.project.Project.init(gpa, null, null, 11, &diags) };
    }

    /// Indexes and opens `files` in library `lib`.
    pub fn add(pr: *Proj, lib: []const u8, files: []const File) !void {
        var listing: std.ArrayList(doc.index.File) = .empty;
        defer listing.deinit(gpa);
        for (files) |f| try listing.append(gpa, .{ .path = f[0], .bytes = f[1] });
        var pd: std.ArrayList(doc.index.PathDiag) = .empty;
        defer pd.deinit(gpa);
        _ = try pr.p.indexLibrary(gpa, lib, "", listing.items, &pd);
        if (pd.items.len != 0) return error.IndexDiags;
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        for (files) |f| {
            const o = try pr.p.open(gpa, lib, f[0], f[1], null, &diags);
            gpa.free(o.diags);
            try pr.hs.append(gpa, o.handle);
        }
    }

    pub fn deinit(pr: *Proj) void {
        pr.p.deinit(gpa);
        pr.hs.deinit(gpa);
    }
};

/// Elaborates handle `k` of `pr` for `d`.
pub fn elaborate(pr: *const Proj, k: usize, d: Dialect) !elab.Elab {
    return elab.elaborateTop(gpa, &pr.p, pr.hs.items[k], .{ .dialect = d }, elab.no_funcs);
}

/// The blocking violations of `e`, `<code> <detail>` each, newline-joined (caller frees).
pub fn blocking(e: *const elab.Elab) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (e.violations.rows.items) |v| {
        if (v.code.severity() != .err) continue;
        try out.print(gpa, "{s} {s}\n", .{ v.code.asStr(), e.names.get(v.detail) });
    }
    return out.toOwnedSlice(gpa);
}

/// One emitted netlist: its text and its name map (index built).
pub const Out = struct {
    text: std.ArrayList(u8) = .empty,
    map: netlist.NameMap = .{},

    pub fn deinit(o: *Out) void {
        o.text.deinit(gpa);
        o.map.deinit(gpa);
    }

    /// `map.instName(path)`, or null; the returned text is valid until the next lookup.
    pub fn instName(o: *Out, buf: *std.ArrayList(u8), path: []const u8) !?[]const u8 {
        buf.clearRetainingCapacity();
        return if (try o.map.instName(gpa, path, buf)) buf.items else null;
    }
    pub fn instPath(o: *Out, buf: *std.ArrayList(u8), name: []const u8) !?[]const u8 {
        buf.clearRetainingCapacity();
        return if (try o.map.instPath(gpa, name, buf)) buf.items else null;
    }
    pub fn netName(o: *Out, buf: *std.ArrayList(u8), path: []const u8) !?[]const u8 {
        buf.clearRetainingCapacity();
        return if (try o.map.netName(gpa, path, buf)) buf.items else null;
    }
    pub fn netPath(o: *Out, buf: *std.ArrayList(u8), name: []const u8) !?[]const u8 {
        buf.clearRetainingCapacity();
        return if (try o.map.netPath(gpa, name, buf)) buf.items else null;
    }
};

/// Emits `e` in `d`, the name map's index built.
pub fn emit(e: *const elab.Elab, d: Dialect) !Out {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var o: Out = .{};
    errdefer o.deinit();
    try netlist.emit(gpa, &arena, e, d, &o.text, &o.map);
    try o.map.buildIndex(gpa);
    return o;
}

/// Elaborates handle `k` of `pr` in `d` and returns the text (caller frees).
pub fn text(pr: *const Proj, k: usize, d: Dialect) ![]u8 {
    var e = try elaborate(pr, k, d);
    defer e.deinit(gpa);
    var o = try emit(&e, d);
    defer o.map.deinit(gpa);
    return o.text.toOwnedSlice(gpa);
}

/// The flat netlist of `e` (caller frees).
pub fn flatText(e: *const elab.Elab, d: Dialect) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    try netlist.emitFlat(gpa, &arena, e, d, &out);
    return out.toOwnedSlice(gpa);
}

/// Reads a file under tests/fixtures/netlist/ (caller frees).
pub fn readFixture(path: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const full = try std.fmt.bufPrint(&buf, "tests/fixtures/netlist/{s}", .{path});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, gpa, .limited(64 << 20));
}

/// The hand-written fixture documents (`fixtures/*.sh{prim,comp,bench}`), sorted by name.
pub const fixture_names = [_][]const u8{
    "amp.shprim", "cap.shprim",       "cdac.shprim",    "chain.shcomp",   "cmp.shcomp",
    "cnt.shprim", "cnt_tb.shbench",   "dbuf.shcomp",    "dig_tb.shbench", "dinv.shprim",
    "inv.shcomp", "mixed_tb.shbench", "nmos.shprim",    "pmos.shprim",    "rcf.shprim",
    "res.shprim", "sar.shprim",       "sar_tb.shbench", "tb.shbench",     "vsrc.shprim",
};

/// The fixture texts, in `fixture_names` order (free with `freeFixtures`).
pub fn fixtures() ![fixture_names.len]File {
    var out: [fixture_names.len]File = undefined;
    for (fixture_names, 0..) |n, i| {
        var buf: [128]u8 = undefined;
        out[i] = .{ n, try readFixture(try std.fmt.bufPrint(&buf, "fixtures/{s}", .{n})) };
    }
    return out;
}

pub fn freeFixtures(fs: []const File) void {
    for (fs) |f| gpa.free(f[1]);
}

/// The index of fixture `name`.
pub fn fixtureIndex(name: []const u8) usize {
    for (fixture_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    unreachable;
}

/// Replaces every `from` with `to` in `s` (caller frees).
pub fn replace(s: []const u8, from: []const u8, to: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, gpa, s, from, to);
}

/// Whether `hay` contains `needle`; prints `hay` when not.
pub fn has(hay: []const u8, needle: []const u8) bool {
    const ok = std.mem.indexOf(u8, hay, needle) != null;
    if (!ok) std.debug.print("missing {s} in:\n{s}\n", .{ needle, hay });
    return ok;
}

/// Occurrences of `needle` in `hay`.
pub fn count(hay: []const u8, needle: []const u8) usize {
    assert(needle.len > 0);
    return std.mem.count(u8, hay, needle);
}
