//! Installed simulator wrappers: each package of kind `simulator` in the user's lockfile adds one
//! `SimDesc` read from its `simulator.records` without running Python, and its directory goes on
//! the deck step's `PYTHONPATH` (wrappers by name, before SPRack). A wrapper runs Python in the
//! deck step, so one the user has not consented to is refused, as is a file that does not read or
//! validate; a refused wrapper adds no row and its reason is listed.
//!
//! The caller (the cli spine) reads the lockfile and the consent list; a project lockfile never
//! brings a wrapper.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const tools = @import("tools.zig");

const SimDesc = run_entity.simulator.SimDesc;

/// Wrappers taken at most.
pub const WRAPPERS_MAX: usize = 256;
/// The declaration file in a wrapper package.
pub const RECORDS = "simulator.records";

/// One installed `simulator` package of the user's lockfile: its name and absolute dir.
pub const Installed = struct { name: []const u8, dir: []const u8 };

/// What discovery found, in `a`: the rows (by package name), the directories to put first
/// on `PYTHONPATH` (same order), and `"{package}: {why}"` for each refused one.
pub const Found = struct {
    descs: []const SimDesc,
    python_path: []const []const u8,
    refused: []const []const u8,
};

/// Reads every installed wrapper (at most `WRAPPERS_MAX`, sorted by name); `consented` names
/// the packages the user allowed to run Python.
pub fn discover(
    io: Io,
    a: Allocator,
    installed: []const Installed,
    consented: []const []const u8,
) Allocator.Error!Found {
    assert(installed.len <= WRAPPERS_MAX);
    const sorted = try a.dupe(Installed, installed);
    std.sort.block(Installed, sorted, {}, struct {
        fn lt(_: void, x: Installed, y: Installed) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);
    var taken: std.ArrayList([]const u8) = .empty;
    for (tools.builtins) |b| try taken.append(a, b.name);
    var descs: std.ArrayList(SimDesc) = .empty;
    var path: std.ArrayList([]const u8) = .empty;
    var refused: std.ArrayList([]const u8) = .empty;
    for (sorted) |w| {
        assert(w.dir.len > 0);
        if (!contains(consented, w.name)) {
            try refused.append(a, try std.fmt.allocPrint(
                a,
                "{s}: not consented (a simulator wrapper runs Python)",
                .{w.name},
            ));
            continue;
        }
        const file = try std.fmt.allocPrint(a, "{s}/{s}", .{ w.dir, RECORDS });
        const src = Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const why = try platform.fail(a, file, e);
            try refused.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ w.name, why }));
            continue;
        };
        var d = switch (try run_entity.simulator.read(a, src, taken.items)) {
            .ok => |d| d,
            .err => |why| {
                const text = try std.fmt.allocPrint(a, "{s}: {s}/{s}", .{ w.name, w.dir, why });
                try refused.append(a, text);
                continue;
            },
        };
        if (std.mem.endsWith(u8, d.grammar, ".spgrammar"))
            d.grammar = try std.fmt.allocPrint(a, "{s}/{s}", .{ w.dir, d.grammar });
        try taken.append(a, d.name);
        try descs.append(a, d);
        try path.append(a, w.dir);
    }
    assert(descs.items.len == path.items.len);
    assert(descs.items.len + refused.items.len == installed.len);
    return .{ .descs = descs.items, .python_path = path.items, .refused = refused.items };
}

fn contains(xs: []const []const u8, x: []const u8) bool {
    assert(x.len > 0);
    for (xs) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

/// The row named `name`: a built-in first, then a discovered wrapper.
pub fn find(found: *const Found, name: []const u8) ?*const SimDesc {
    assert(name.len > 0);
    if (tools.builtin(name)) |b| return b;
    for (found.descs) |*d| if (std.mem.eql(u8, d.name, name)) return d;
    return null;
}
