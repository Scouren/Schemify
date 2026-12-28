//! The cell panel's "Sync pins from ports": the ports an impl body declares, what syncing the pins
//! to them changes (shown before it is applied) and the ops that do it in one transaction. Pure: a
//! document in, ops (in the caller's arena) out. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const scene = @import("../../entity/scene/scene.zig");
const cell = @import("cell_ops.zig");
const Document = doc.Document;
const Op = doc.Op;
const Target = doc.Target;
const RecordBuf = doc.RecordBuf;
const PinDir = doc.PinDir;
const Err = Allocator.Error;

/// One declared port (`elab.implPorts`' own type is not exported).
pub const Port = struct { name: []const u8, dir: PinDir };
/// Most ports a body may declare: the `pins` table capacity.
pub const PORTS_MAX = 1 << 12;

/// A pin whose direction differs from its port's.
const Redir = struct { name: []const u8, from: PinDir, to: PinDir };

/// What syncing the pins to a port list changes (shown before it is applied).
pub const Plan = struct {
    add: []const Port = &.{},
    remove: []const []const u8 = &.{},
    redir: []const Redir = &.{},
    reorder: bool = false,

    /// Whether the pins already match the ports.
    pub fn isEmpty(p: Plan) bool {
        return p.add.len == 0 and p.remove.len == 0 and p.redir.len == 0 and !p.reorder;
    }
};

/// The plan and the ops that apply it.
const Sync = struct { plan: Plan, ops: []Op };

/// The ports of an impl body, or why not.
pub const Ports = union(enum) { ok: []const Port, err: []const u8 };

/// The ports impl `row`'s body declares (`elab.implPorts`), or why not.
pub fn implPorts(a: Allocator, d: *const Document, row: u32) Err!Ports {
    const rec = try cell.record(a, d, .impls, row) orelse return .{ .err = "no such impl" };
    const name = rec.fields[0];
    const lang = if (rec.fields.len > 1) rec.fields[1] else "";
    if (std.mem.eql(u8, lang, "schematic")) {
        return .{ .err = "a schematic impl's ports are its schematic's" };
    }
    if (try cell.bodyRow(a, d, name) == null) {
        const why = try std.fmt.allocPrint(a, "impl {s} has no body to read ports from", .{name});
        return .{ .err = why };
    }
    const found = try elab.implPorts(a, lang, try cell.bodyText(a, d, name));
    const ps = switch (found) {
        .ok => |p| p,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "impl {s} body line {d}: {s}", .{
            name, e.line, e.why,
        }) },
    };
    assert(ps.len <= PORTS_MAX);
    const out = try a.alloc(Port, ps.len);
    for (out, ps) |*o, x| o.* = .{ .name = x.name, .dir = x.dir };
    return .{ .ok = out };
}

fn has(ports: []const Port, name: []const u8) bool {
    for (ports) |p| if (std.mem.eql(u8, p.name, name)) return true;
    return false;
}

/// What syncing `d`'s pins to `ports` (unique names, port order) changes, and the ops that do
/// it in one transaction: delete pins with no port, set dirs, add a pin per new port, reorder
/// to port order. New pins stack below the lowest pin on the 10-unit grid, inputs in the
/// leftmost pin column, the rest in the rightmost.
// ponytail: new pins go below every pin, not outside the drawn body's bbox; "Symbol from
// ports" redraws cleanly.
pub fn syncOps(a: Allocator, d: *const Document, ports: []const Port) Err!Sync {
    assert(ports.len <= PORTS_MAX);
    const pins = d.pins.slice();
    const have = try a.alloc([]const u8, pins.len);
    for (have, pins.items(.name)) |*h, n| h.* = d.strings.get(n);
    var ops: std.ArrayList(Op) = .empty;
    var remove: std.ArrayList([]const u8) = .empty;
    var redir: std.ArrayList(Redir) = .empty;
    var add: std.ArrayList(Port) = .empty;
    for (have) |h| {
        if (has(ports, h)) continue;
        try remove.append(a, h);
        try ops.append(a, .{ .delete = .{ .kind = .pin, .key = h } });
    }
    for (ports) |p| {
        var found = false;
        for (have, pins.items(.dir)) |h, dir| {
            if (!std.mem.eql(u8, h, p.name)) continue;
            found = true;
            if (dir == p.dir) continue;
            try redir.append(a, .{ .name = p.name, .from = dir, .to = p.dir });
            const t: Target = .{ .kind = .pin, .key = p.name };
            const op: Op = .{ .set_field = .{ .target = t, .index = 1, .value = p.dir.asStr() } };
            try ops.append(a, op);
        }
        if (!found) try add.append(a, p);
    }
    try addPins(a, &ops, pins.items(.x), pins.items(.y), add.items);
    const reorder = try reorderPins(a, &ops, have, ports, add.items);
    const plan: Plan = .{
        .add = add.items,
        .remove = remove.items,
        .redir = redir.items,
        .reorder = reorder,
    };
    assert(plan.isEmpty() == (ops.items.len == 0));
    return .{ .plan = plan, .ops = ops.items };
}

/// Appends an insert per new pin: below the lowest pin, inputs left, the rest right.
fn addPins(
    a: Allocator,
    ops: *std.ArrayList(Op),
    xs: []const i32,
    ys: []const i32,
    add: []const Port,
) Err!void {
    assert(xs.len == ys.len);
    const grid = 10 * scene.UNIT;
    var left: i32 = -2 * grid;
    var right: i32 = 2 * grid;
    var bottom: i32 = 0;
    if (xs.len > 0) {
        left = std.mem.min(i32, xs);
        right = std.mem.max(i32, xs);
        if (right == left) right = left + 4 * grid;
        bottom = std.mem.max(i32, ys);
    }
    for (add, 1..) |p, k| {
        const x = if (p.dir == .in) left else right;
        const y = bottom + @as(i32, @intCast(k)) * grid;
        var rec = try (try RecordBuf.init(.pin).field(a, p.name)).field(a, p.dir.asStr());
        rec = try rec.field(a, try scene.xrecord.coord(a, x));
        rec = try rec.field(a, try scene.xrecord.coord(a, y));
        try ops.append(a, .{ .insert = .{ .rec = rec } });
    }
}

/// Appends the reorders that put the pins (after the deletes and appends) in port order;
/// whether any was needed.
fn reorderPins(
    a: Allocator,
    ops: *std.ArrayList(Op),
    have: []const []const u8,
    ports: []const Port,
    add: []const Port,
) Err!bool {
    var order: std.ArrayList([]const u8) = .empty;
    for (have) |h| if (has(ports, h)) try order.append(a, h);
    for (add) |p| try order.append(a, p.name);
    assert(order.items.len == ports.len);
    var reorder = false;
    for (ports, 0..) |p, k| {
        if (std.mem.eql(u8, order.items[k], p.name)) continue;
        var from = k;
        while (!std.mem.eql(u8, order.items[from], p.name)) from += 1; // every port has a pin
        const moved = order.orderedRemove(from);
        try order.insert(a, k, moved);
        reorder = true;
        const t: Target = .{ .kind = .pin, .key = p.name };
        try ops.append(a, .{ .reorder = .{ .target = t, .to = @intCast(k) } });
    }
    return reorder;
}
