//! Where a block's files lie at the recompute paths: its exported GDS and its LVS netlist under
//! `<root>/.schemify/tools/`, and the marker database of its nets. The checks run in the plugin
//! that provides `layout.check`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per run or report, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const report_gds = @import("report_gds.zig");
const lyrdb = @import("lyrdb.zig");

/// The block's exported GDS, project-relative.
pub fn gdsRel(a: Allocator, block: []const u8, stem: []const u8) Allocator.Error![]const u8 {
    assert(block.len > 0);
    assert(stem.len > 0);
    return std.fmt.allocPrint(a, ".schemify/tools/layout/{s}/{s}.gds", .{ block, stem });
}

/// Where the cell's netlist for LVS goes (the caller writes it first), project-relative.
pub fn lvsSchematicRel(
    a: Allocator,
    block: []const u8,
    stem: []const u8,
) Allocator.Error![]const u8 {
    assert(block.len > 0);
    assert(stem.len > 0);
    return std.fmt.allocPrint(
        a,
        ".schemify/tools/lvs/{s}/work/{s}.schematic.spice",
        .{ block, stem },
    );
}

/// Writes the marker database of `nets`' labels in GDS `gc` = {bytes, top cell} to `path`: a
/// 0.5 µm box per top-structure label whose text is a net's name (ASCII case insensitive),
/// nets in order. Bytes that are not a GDS stream mark nothing. Returns the markers written.
/// O(B + L + K) for B bytes, L labels and K nets.
pub fn mark(
    io: Io,
    a: Allocator,
    gc: [2][]const u8,
    nets: []const []const u8,
    path: []const u8,
) Allocator.Error!platform.Res(usize) {
    const bytes, const cell = gc;
    assert(cell.len > 0);
    var labels: std.ArrayList(report_gds.Label) = .empty;
    if (try report_gds.read(a, bytes, &labels) != null) labels.clearRetainingCapacity();
    var at: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;
    for (labels.items, 0..) |l, i| {
        const e = try at.getOrPutValue(a, try std.ascii.allocLowerString(a, l.text), .empty);
        try e.value_ptr.append(a, @intCast(i));
    }
    var markers: std.ArrayList(lyrdb.Marker) = .empty;
    for (nets) |net| {
        const hits = at.get(try std.ascii.allocLowerString(a, net)) orelse continue;
        const cat = try std.fmt.allocPrint(a, "net {s}", .{net});
        for (hits.items) |i| {
            const l = labels.items[i];
            try markers.append(
                a,
                .{ .category = cat, .area_nm = .{ l.x - 250, l.y - 250, l.x + 250, l.y + 250 } },
            );
        }
    }
    assert(markers.items.len <= labels.items.len * nets.len);
    var db: std.ArrayList(u8) = .empty;
    try lyrdb.write(a, cell, markers.items, &db);
    if (try writeFile(io, a, path, db.items)) |why| return .{ .err = why };
    return .{ .ok = markers.items.len };
}

// ---- private ----

/// Writes `bytes` to `path`, creating its directories: null, or `{path}: {why}`.
fn writeFile(
    io: Io,
    a: Allocator,
    path: []const u8,
    bytes: []const u8,
) Allocator.Error!?[]const u8 {
    assert(path.len > 0);
    assert(std.fs.path.isAbsolute(path));
    const dir = std.fs.path.dirname(path).?; // a file under the project
    Io.Dir.cwd().createDirPath(io, dir) catch |e| return try platform.fail(a, path, e);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes }) catch |e|
        return try platform.fail(a, path, e);
    return null;
}
