//! A `doc` project in, facts about its cells out: display names, the row of an open document, and
//! the readable-interface check every instance resolution goes through. Netlist

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const Project = doc.project.Project;

/// Core cells that are net symbols, not parts.
const NET_SYMBOLS = [_][]const u8{ "gnd", "vdd" };

/// A cell's display name (`lib:dir/stem`) and its stem, in the caller's arena.
pub const CellName = struct {
    cell: []const u8,
    stem: []const u8,

    /// The name of a document that is no project cell.
    pub const top: CellName = .{ .cell = "top", .stem = "top" };
};

/// Returns the names of cell `row`: `lib:dir/stem`, without `lib:` for the project's own
/// cells and without `dir/` at a library root.
pub fn display(arena: Allocator, p: *const Project, row: u32) Allocator.Error!CellName {
    const c = p.cells.rows.slice();
    assert(row < c.len);
    const lib = p.libs.rows.items(.name)[c.items(.lib)[row]];
    const dir = p.strings.get(c.items(.dir)[row]);
    const stem = p.strings.get(c.items(.stem)[row]);
    assert(stem.len > 0);
    const path = if (dir.len == 0) stem else try std.fmt.allocPrint(
        arena,
        "{s}/{s}",
        .{ dir, stem },
    );
    const cell = if (lib.len == 0) path else try std.fmt.allocPrint(
        arena,
        "{s}:{s}",
        .{ lib, path },
    );
    assert(std.mem.endsWith(u8, cell, stem));
    return .{ .cell = cell, .stem = stem };
}

/// A resolution checked by `readable`: the cell row, or the `E001` reason (in `arena`).
const Readable = union(enum) { row: u32, reason: []const u8 };

/// Checks a resolution `found` of `cellref` for an instance: the cell must also have a
/// readable interface. `cellref` may be `tech:<class> (<flavor>)` from elaboration.
pub fn readable(
    arena: Allocator,
    p: *const Project,
    found: ?u32,
    cellref: []const u8,
) Allocator.Error!Readable {
    const row = found orelse {
        if (std.mem.startsWith(u8, cellref, "tech:")) {
            const rest = cellref["tech:".len..];
            var class = rest;
            var flavor: []const u8 = "core";
            if (std.mem.indexOf(u8, rest, " (")) |k| {
                class = rest[0..k];
                flavor = std.mem.trimEnd(u8, rest[k + 2 ..], ")");
            }
            const why = try p.explainTech(arena, class, flavor);
            return .{ .reason = try std.fmt.allocPrint(arena, "`{s}`: {s}", .{ cellref, why }) };
        }
        return .{ .reason = try std.fmt.allocPrint(arena, "cannot resolve `{s}`", .{cellref}) };
    };
    assert(cellref.len > 0);
    if (netSymbol(cellref)) return .{
        .reason = try std.fmt.allocPrint(
            arena,
            "`{s}` names a net and is no part: label the net (Insert writes the label)",
            .{cellref},
        ),
    };
    if (p.interface(row) == null) {
        return .{
            .reason = try std.fmt.allocPrint(arena, "`{s}` has no readable interface", .{cellref}),
        };
    }
    assert(row < p.cells.rows.len);
    return .{ .row = row };
}

/// Returns the cell row whose current document is `d` (an open, indexed file).
pub fn rowOf(p: *const Project, d: *const doc.Document) ?u32 {
    const kinds = p.cells.rows.items(.kind);
    for (kinds, 0..) |k, r| {
        if (k != d.kind) continue;
        const i = p.interface(@intCast(r)) orelse continue;
        if (i == d) return @intCast(r);
    }
    return null;
}

/// Whether `cellref` is a core cell that names a net: Insert writes a label for it, and an instance
/// of it in a file would leave the net without the name it shows.
pub fn netSymbol(cellref: []const u8) bool {
    const n = std.mem.cutPrefix(u8, cellref, "core:") orelse return false;
    return for (NET_SYMBOLS) |s| {
        if (std.mem.eql(u8, s, n)) break true;
    } else false;
}

/// Whether an instance of `cellref` is schematic-only: every `core:` cell but
/// `NET_SYMBOLS` (no layout cell; the CDL netlist leaves them out).
pub fn schematicOnly(cellref: []const u8) bool {
    assert(cellref.len > 0);
    if (!std.mem.startsWith(u8, cellref, "core:") or netSymbol(cellref)) return false;
    assert(!std.mem.startsWith(u8, cellref, "tech:"));
    return true;
}
