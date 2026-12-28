//! The programs the started packages offer (`programs.records`), as this computer has them: the
//! store session reads each package's file once per change of the package list, and where each
//! program is (installed by the store, found on PATH, the person's own path or ssh host) again
//! after every command that may move it. The rows go to the editor (`Store.offers`), which the
//! core's slots, the agent's lists and Install all read, so they cannot disagree.
//!
//! A name belongs to one package: what the app and its Racks own (`programs.OURS`) is refused to
//! every other, and so is a name an earlier package took. A refused file offers nothing; the
//! reason is kept (`Found.refused`).
//!
//! Memory: texts in the arena the caller resets. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const store_ops = @import("store_ops.zig");

const programs = store.programs;
const program = store_ops.program;
const toolpath = platform.toolpath;
const Offer = store.view.Offer;

/// A package the plugin host started, as far as its programs go.
pub const Pack = struct {
    name: []const u8,
    /// Found beside the app, not installed: never known by a name.
    shipped: bool,
    /// Its `programs.records`, absolute ("" none).
    programs: []const u8,
};

/// The offers of `packs`, and `<package>: <why>` per file that is refused.
pub const Found = struct { offers: []Offer, refused: []const []const u8 };

/// Reads every package's file: the shipped ones' first, so no other package takes their names.
pub fn read(
    ctx: *const platform.Context,
    a: Allocator,
    packs: []const Pack,
) Allocator.Error!Found {
    assert(packs.len < 1 << 16);
    var out: std.ArrayList(Offer) = .empty;
    var refused: std.ArrayList([]const u8) = .empty;
    for ([_]bool{ true, false }) |shipped| for (packs) |p| {
        if (p.shipped != shipped or p.programs.len == 0) continue;
        var taken: std.ArrayList([]const u8) = .empty;
        if (!shipped) try taken.appendSlice(a, &programs.OURS);
        for (out.items) |o| try taken.append(a, o.row.id);
        const why: ?[]const u8 = switch (try file(ctx, a, p.programs, taken.items)) {
            .ok => |rows| {
                for (rows) |*r| try out.append(a, .{
                    .package = p.name,
                    .shipped = shipped,
                    .dir = std.fs.path.dirname(p.programs).?,
                    .row = r,
                    .way = r.way(program.OS, program.ARCH),
                });
                continue;
            },
            .err => |why| why,
        };
        try refused.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ p.name, why.? }));
    };
    return .{ .offers = out.items, .refused = refused.items };
}

fn file(
    ctx: *const platform.Context,
    a: Allocator,
    path: []const u8,
    taken: []const []const u8,
) Allocator.Error!programs.Read {
    assert(std.fs.path.isAbsolute(path));
    const max: std.Io.Limit = .limited(programs.TEXT_MAX + 1);
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, max) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try platform.fail(a, "programs.records", e) },
    };
    return programs.read(a, text, taken);
}

/// Where each offered program is now: the store's install, the program on PATH (what the store
/// installed for a package of its own is not there), and the person's row of it.
pub fn locate(
    ctx: *const platform.Context,
    a: Allocator,
    offers: []Offer,
    saved: *const config.tools.Tools,
) Allocator.Error!void {
    assert(offers.len < 1 << 16);
    const root = try toolpath.root(ctx, a);
    const here = if (root) |r| try toolpath.installed(ctx, a, r) else &.{};
    for (offers) |*o| {
        o.installed = "";
        o.found = "";
        o.own = "";
        o.host = "";
        try lockOf(ctx, a, o);
        const name = try program.installName(a, if (o.shipped) "" else o.package, o.row.id);
        for (here) |t| if (std.mem.eql(u8, t.name, name)) {
            o.installed = t.version;
            o.found = try exe(ctx, a, t.bin, o.row) orelse "";
        };
        o.theirs = "";
        if (o.shipped) {
            for ([_][]const []const u8{ &.{o.row.program}, o.row.also }) |list| for (list) |n| {
                if (o.theirs.len == 0) o.theirs = try theirs(ctx, a, n, root orelse "");
            };
            if (o.found.len == 0) o.found = o.theirs;
        }
        o.log = root != null and
            platform.fs.exists(ctx.io, try program.logPath(a, root.?, name));
        for (saved.rows.items) |*r| switch (r.*) {
            .sim => |s| if (std.mem.eql(u8, s.kind.word(), o.row.id)) {
                try person(a, o, s.sim.path, s.host orelse "");
            },
            .named => |n| if (n.sim.grammar == null and std.mem.eql(u8, n.name, o.row.id)) {
                try person(a, o, n.sim.path, n.host);
            },
            else => {},
        };
    }
}

/// Program `name` as PATH has it outside the store's own folder `tools`; "" none.
fn theirs(
    ctx: *const platform.Context,
    a: Allocator,
    name: []const u8,
    tools: []const u8,
) Allocator.Error![]const u8 {
    assert(name.len > 0);
    var rest: std.ArrayList(u8) = .empty;
    var dirs = std.mem.tokenizeScalar(u8, ctx.environ.get("PATH") orelse "", std.fs.path.delimiter);
    while (dirs.next()) |d| {
        const ours = tools.len > 0 and std.mem.startsWith(u8, d, tools);
        if (!ours) try rest.print(a, "{s}{c}", .{ d, std.fs.path.delimiter });
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const hit = platform.process.onPath(ctx.io, &buf, name, rest.items);
    return if (hit.ptr == name.ptr) "" else a.dupe(u8, hit);
}

/// What a build of a package's script may touch on this system (`program_steps.build`).
pub fn box(ctx: *const platform.Context) store.view.Box {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const name = "python3"; // the sandbox's launcher
    const python = platform.process.onPath(ctx.io, &buf, name, ctx.environ.get("PATH"));
    if (!platform.sandbox.available() or python.ptr == name.ptr) return .open;
    return if (platform.sandbox.tcpDenied()) .closed else .files;
}

/// Reads the lock file of a program that has one again: the dialog shows this one's sha256.
fn lockOf(ctx: *const platform.Context, a: Allocator, o: *Offer) Allocator.Error!void {
    o.lock = "";
    o.lock_why = "";
    const way = o.way orelse return;
    if (!way.method.locked()) return;
    const path = try std.fs.path.join(a, &.{ o.dir, way.script });
    switch (try store_ops.program_steps.readLock(ctx, a, way.method, path)) {
        .ok => |l| {
            o.lock = l.sha256;
            o.lock_rows = l.rows.len;
        },
        .err => |why| o.lock_why = why,
    }
    assert(o.lock.len + o.lock_why.len > 0);
}

/// The person's row of `o`: a file here, or a host.
fn person(a: Allocator, o: *Offer, path: []const u8, host: []const u8) Allocator.Error!void {
    assert(path.len + host.len > 0);
    if (host.len == 0) o.own = try a.dupe(u8, path) else o.host = try a.dupe(u8, host);
}

/// The row's program in folder `bin`.
fn exe(
    ctx: *const platform.Context,
    a: Allocator,
    bin: []const u8,
    row: *const programs.Row,
) Allocator.Error!?[]const u8 {
    assert(row.program.len > 0);
    for ([_][]const []const u8{ &.{row.program}, row.also }) |list| for (list) |n| {
        for ([_][]const u8{ "", ".exe" }) |ext| {
            const at = try std.fmt.allocPrint(a, "{s}{c}{s}{s}", .{ bin, std.fs.path.sep, n, ext });
            if (platform.fs.exists(ctx.io, at)) return at;
        }
    };
    return null;
}

/// The offer of program `id`.
pub fn find(offers: []const Offer, id: []const u8) ?*const Offer {
    for (offers) |*o| if (std.mem.eql(u8, o.row.id, id)) return o;
    return null;
}
