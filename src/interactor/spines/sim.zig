//! The simulator choice: a request, the project's tech map and what the user config says -> the
//! dialect a run netlists for and the simulator it starts.
//!
//! Pure over its inputs: what is installed here and which simulators the user config puts on a host
//! come in as sets (`User`), so the caller probes `PATH` once and this file is testable without a
//! file system. Error in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const Res = @import("../platform/platform.zig").Res;
const Dialect = elab.Dialect;
const Project = doc.project.Project;

/// The simulators Schemify starts, in detection order. The config's `SimKind.SIMULATORS` order
/// differs: map between them by word.
pub const SIMULATORS = [_]Dialect{ .espice, .ngspice, .xyce, .ltspice, .spectre, .hspice };

/// What the choice reads of the user config and this machine.
pub const User = struct {
    /// `schemify.opt.simulator`, as its word.
    simulator: ?[]const u8 = null,
    /// Simulators whose program (the config row's `path`, else the default) is found here.
    installed: std.EnumSet(Dialect) = .empty,
    /// Simulators the user config names a host row for.
    hosted: std.EnumSet(Dialect) = .empty,
};

/// The simulator the project's PDK pins.
pub const Pin = struct { pdk: []const u8, dialect: Dialect };

/// Whether `d` is one of `SIMULATORS`.
pub fn isSimulator(d: Dialect) bool {
    const i = std.mem.indexOfScalar(Dialect, &SIMULATORS, d);
    assert(i == null or i.? < SIMULATORS.len);
    return i != null;
}

/// The simulator the project's tech map pins; null without a map or without its `simulator`.
/// Refused: the word names no simulator.
pub fn pin(a: Allocator, p: *const Project) Allocator.Error!Res(?Pin) {
    assert(p.libs.rows.len > 0);
    const map = p.techMap() orelse return .{ .ok = null };
    const word = map.simulator orelse return .{ .ok = null };
    assert(word.len > 0);
    const parsed: ?Dialect = Dialect.parse(word) catch null;
    if (parsed) |d| if (isSimulator(d)) return .{ .ok = .{ .pdk = map.pdk, .dialect = d } };
    return .{ .err = try std.fmt.allocPrint(
        a,
        "{s} pins simulator `{s}`, which is not a simulator " ++
            "(ngspice espice xyce ltspice spectre hspice)",
        .{ map.pdk, word },
    ) };
}

/// The dialect a request netlists and simulates for: `explicit`, else the PDK's pin, else
/// `schemify.opt.simulator`, else the first of `SIMULATORS` installed, else ngspice (the one the
/// store installs). Refused: the tech map pins a word that names no simulator.
pub fn simDialect(
    a: Allocator,
    explicit: ?Dialect,
    p: *const Project,
    user: User,
) Allocator.Error!Res(Dialect) {
    assert(user.simulator == null or user.simulator.?.len > 0);
    if (explicit) |d| return .{ .ok = d };
    switch (try pin(a, p)) {
        .err => |e| return .{ .err = e },
        .ok => |got| if (got) |x| return .{ .ok = x.dialect },
    }
    const chosen: Dialect = if (user.simulator) |w| blk: {
        for (SIMULATORS) |d| if (std.mem.eql(u8, d.asStr(), w)) break :blk d;
        break :blk .ngspice;
    } else for (SIMULATORS) |d| {
        if (user.installed.contains(d)) break d;
    } else .ngspice;
    assert(isSimulator(chosen)); // the fallbacks are simulators
    return .{ .ok = chosen };
}

/// The simulator a run netlisted for `chosen` starts: `chosen` when it is a simulator, else ngspice
/// unless the PDK pins one (which never falls back). Refused: the pin names a simulator Schemify
/// cannot start, or one not installed here that neither the PDK's host nor a host row of the user
/// config runs.
pub fn runDialect(
    a: Allocator,
    chosen: Dialect,
    p: *const Project,
    user: User,
) Allocator.Error!Res(Dialect) {
    const pinned = switch (try pin(a, p)) {
        .err => |e| return .{ .err = e },
        .ok => |x| x,
    };
    const run: Dialect = if (isSimulator(chosen)) chosen else if (pinned) |x| {
        return .{ .err = try std.fmt.allocPrint(
            a,
            "{s} pins simulator {s}, which Schemify cannot start " ++
                "(ngspice espice xyce ltspice spectre hspice)",
            .{ x.pdk, chosen.asStr() },
        ) };
    } else .ngspice;
    if (pinned) |x| {
        const host = if (p.techMap()) |m| m.host != null else false;
        if (x.dialect == run and !host and !user.installed.contains(run) and
            !user.hosted.contains(run))
        {
            return .{ .err = try std.fmt.allocPrint(
                a,
                "{s} pins simulator {s}, which is not installed (name its program with " ++
                    "schemify.sim)",
                .{ x.pdk, run.asStr() },
            ) };
        }
    }
    assert(isSimulator(run));
    return .{ .ok = run };
}

const testing = std.testing;

/// A project whose tech map is `map` (null: none).
fn project(map: ?[]const u8) !Project {
    const gpa = testing.allocator;
    var diags: std.ArrayList(@import("../../entity/format/format.zig").Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const with_map = "schemify 1 project\n\nlib tech map tech.map\n";
    const manifest: ?[]const u8 = if (map != null) with_map else null;
    var p = try Project.init(gpa, manifest, null, 1, &diags);
    errdefer p.deinit(gpa);
    if (map) |m| {
        var pd: std.ArrayList(doc.index.PathDiag) = .empty;
        defer pd.deinit(gpa);
        const files = [_]doc.index.File{.{ .path = "tech.map", .bytes = m }};
        _ = try p.indexLibrary(gpa, "tech", "tech.map", &files, &pd);
        try testing.expect(p.techMap() != null);
    }
    return p;
}

const MAP = "schemify 1 techmap\n  pdk demo\n  simulator {s}\n{s}\nclass nmos core\n" ++
    "  cell core:nmos4\n";

test "espice leads; the choice falls back by config word, detection, then ngspice" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(.espice, SIMULATORS[0]);
    var none = try project(null);
    defer none.deinit(testing.allocator);
    try testing.expectEqual(.cdl, (try simDialect(a, .cdl, &none, .{})).ok);
    try testing.expectEqual(.ngspice, (try simDialect(a, null, &none, .{})).ok);
    try testing.expectEqual(.xyce, (try simDialect(a, null, &none, .{ .simulator = "xyce" })).ok);
    const vacask = try simDialect(a, null, &none, .{ .simulator = "vacask" });
    try testing.expectEqual(.ngspice, vacask.ok);
    var found: User = .{};
    found.installed.insert(.ltspice);
    found.installed.insert(.xyce);
    try testing.expectEqual(.xyce, (try simDialect(a, null, &none, found)).ok);
    try testing.expectEqual(.ngspice, (try runDialect(a, .cdl, &none, .{})).ok);
    try testing.expectEqual(.spectre, (try runDialect(a, .spectre, &none, .{})).ok);
}

test "a PDK pin wins, refuses what cannot start or is not installed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var xyce = try project(try std.fmt.allocPrint(a, MAP, .{ "xyce", "" }));
    defer xyce.deinit(testing.allocator);
    const pinned = try simDialect(a, null, &xyce, .{ .simulator = "ngspice" });
    try testing.expectEqual(.xyce, pinned.ok);
    try testing.expectEqualStrings(
        "demo pins simulator xyce, which is not installed (name its program with schemify.sim)",
        (try runDialect(a, .xyce, &xyce, .{})).err,
    );
    var hosted: User = .{};
    hosted.hosted.insert(.xyce);
    try testing.expectEqual(.xyce, (try runDialect(a, .xyce, &xyce, hosted)).ok);
    try testing.expectEqualStrings(
        "demo pins simulator cdl, which Schemify cannot start " ++
            "(ngspice espice xyce ltspice spectre hspice)",
        (try runDialect(a, .cdl, &xyce, hosted)).err,
    );
    var host = try project(try std.fmt.allocPrint(a, MAP, .{ "xyce", "  host me@farm" }));
    defer host.deinit(testing.allocator);
    try testing.expectEqual(.xyce, (try runDialect(a, .xyce, &host, .{})).ok);
    var bad = try project(try std.fmt.allocPrint(a, MAP, .{ "vacask", "" }));
    defer bad.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "demo pins simulator `vacask`, which is not a simulator " ++
            "(ngspice espice xyce ltspice spectre hspice)",
        (try simDialect(a, null, &bad, .{})).err,
    );
}
