//! The flattened netlist, the hierarchical emitter's test oracle and the GUI's "Flat netlist"
//! option: one `Elab` in, one SPICE deck with every leaf at the top level out. Leaf names become
//! `<local>__<path>`, internal nets `<dotted path>.<net>`; a component's own `code` lines and
//! failed or empty rows are left out. Recursion depth is the elaboration's hierarchy depth (≤
//! `DEPTH_MAX`, asserted).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const layout = @import("layout.zig");
const inst = @import("inst.zig");
const plan_mod = @import("plan.zig");
const deck = @import("deck.zig");
const once_only = @import("once_only.zig");
const Name = dialect.Name;
const NONE = dialect.NONE;
const List = dialect.List;
const Elab = elab.Elab;

/// One flattening: the read-only inputs, the scratch, and the leaf lines so far.
const Flat = struct {
    a: Allocator,
    ctx: inst.Context,
    scratch: inst.RowScratch,
    lines: std.ArrayList([]const u8) = .empty,
    /// `elab.globals` by handle, for a binary search per net.
    globals: []const Name,
};

/// Appends `e` with the hierarchy flattened into top-level lines, in `d` (a SPICE dialect:
/// asserted). Scratch lives in `scratch`, reset by the caller.
pub fn emitFlat(
    gpa: Allocator,
    scratch: *std.heap.ArenaAllocator,
    e: *const Elab,
    d: dialect.Dialect,
    text: *List,
) Allocator.Error!void {
    assert(e.top == NONE or e.top < e.defs.cell.items.len);
    assert(dialect.isSpice(d)); // flat emission is a SPICE-dialect test oracle
    assert(e.defs.inst_start.items.len == e.defs.cell.items.len + 1);
    const a = scratch.allocator();
    const plans = try a.create(plan_mod.Plans);
    plans.* = try .init(a, e, d);
    const globals = try a.dupe(Name, e.globals.items);
    std.mem.sort(Name, globals, {}, std.sort.asc(Name));
    var out = try deck.frame(a, e, d);
    var f: Flat = .{
        .a = a,
        .ctx = .{ .elab = e, .dialect = d, .plans = plans },
        .scratch = try .init(a, e),
        .globals = globals,
    };
    var top: layout.Lines = .{};
    if (e.top != NONE) {
        const pnets = e.ports(e.top);
        const ports = try a.alloc([]const u8, pnets.len);
        for (ports, pnets) |*p, n| p.* = dialect.netText(e, n);
        try def(&f, e.top, "", "", ports, 0);
        std.mem.sort([]const u8, f.lines.items, {}, dialect.lessStr);
        for (f.lines.items) |l| try top.push(a, l);
        out.top.name = e.names.get(e.defs.name.items[e.top]);
        out.top.ports = try deck.ports(a, e, e.top, &.{});
        if (d == .cdl) out.top.params = try deck.cdlParams(a, e, e.top);
    }
    assert(top.len() == f.lines.items.len);
    out.top.lines = top;
    try once_only.onceOnly(a, &out, e, d, &f.scratch.uses);
    try layout.write(gpa, a, &out, d, text);
}

const PortOf = struct { net: Name, j: u32 };

fn lessPort(_: void, x: PortOf, y: PortOf) bool {
    return x.net < y.net or (x.net == y.net and x.j < y.j);
}

fn join(a: Allocator, x: []const u8, sep: []const u8, y: []const u8) ![]const u8 {
    assert(y.len > 0);
    assert(sep.len > 0);
    if (x.len == 0) return y;
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ x, sep, y });
}

/// The flat text of net `n` at a level whose ports are bound to `ports`.
fn flatNet(
    f: *const Flat,
    n: Name,
    port_of: []const PortOf,
    ports: []const []const u8,
    prefix: []const u8,
) ![]const u8 {
    assert(port_of.len == ports.len);
    assert(prefix.len == 0 or prefix[prefix.len - 1] == '.');
    if (n == NONE) return "?";
    const at = std.sort.partitionPoint(PortOf, port_of, n, struct {
        fn below(net: Name, p: PortOf) bool {
            return p.net < net;
        }
    }.below);
    if (at < port_of.len and port_of[at].net == n) return ports[port_of[at].j];
    const t = f.ctx.elab.names.get(n);
    const global = std.sort.binarySearch(Name, f.globals, n, struct {
        fn cmp(x: Name, y: Name) std.math.Order {
            return std.math.order(x, y);
        }
    }.cmp) != null;
    if (prefix.len == 0 or global) return t;
    return std.fmt.allocPrint(f.a, "{s}{s}", .{ prefix, t });
}

fn lessOrder(names: []const Name, x: u32, y: u32) bool {
    return names[x] < names[y] or (names[x] == names[y] and x < y);
}

// tidy: allow-fn(recursion) depth is the elaboration's hierarchy depth, asserted <= DEPTH_MAX
/// Flattens definition `def` at instance path `path` (`__`-joined, empty at the top; `dotted`
/// the same path `.`-joined) whose ports are bound to `ports`, appending its leaf lines.
fn def(
    f: *Flat,
    d: u32,
    path: []const u8,
    dotted: []const u8,
    ports: []const []const u8,
    depth: u32,
) Allocator.Error!void {
    assert(d < f.ctx.elab.defs.cell.items.len);
    const e = f.ctx.elab;
    const a = f.a;
    assert(depth <= dialect.DEPTH_MAX);
    assert(ports.len == e.ports(d).len);
    assert((path.len == 0) == (dotted.len == 0));
    const pn = e.ports(d);
    const port_of = try a.alloc(PortOf, pn.len);
    for (port_of, pn, 0..) |*p, n, j| p.* = .{ .net = n, .j = @intCast(j) };
    std.mem.sort(PortOf, port_of, {}, lessPort); // first port wins
    const prefix = if (dotted.len == 0) "" else try std.fmt.allocPrint(a, "{s}.", .{dotted});
    const r = e.instsOf(d);
    for (r[0]..r[1]) |row| {
        if (e.insts.ignore.items[row] != .no) continue;
        const local = e.names.get(e.insts.name.items[row]);
        const conn = e.conns(row);
        const texts = try a.alloc([]const u8, conn.len);
        for (texts, conn) |*t, n| t.* = try flatNet(f, n, port_of, ports, prefix);
        switch (e.insts.target.items[row]) {
            .def => |child| {
                const cp = try join(a, path, "__", local);
                const cd = try join(a, dotted, ".", local);
                try def(f, child, cp, cd, texts, depth + 1);
            },
            .leaf => {
                // `<local>__<path>`: the device letter stays first.
                const name = if (path.len == 0) local else try std.fmt.allocPrint(
                    a,
                    "{s}__{s}",
                    .{ local, path },
                );
                const order = try a.alloc(u32, conn.len);
                for (order, 0..) |*o, k| o.* = @intCast(k);
                std.mem.sort(u32, order, conn, lessOrder);
                const nets: inst.Nets = .{ .flat = .{
                    .names = conn,
                    .texts = texts,
                    .order = order,
                } };
                var out: List = .empty;
                const failed = try inst.line(f.ctx, row, name, nets, &out, &f.scratch);
                if (failed == null and out.items.len > 0) try f.lines.append(a, out.items);
            },
        }
    }
}
