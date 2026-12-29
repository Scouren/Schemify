//! The deck around the blocks: elab's bench, globals, ports and leaf impls in; the title, globals,
//! setup lines, bench vars and code, definition ports and parameter tuples, net respellings and
//! once-only text (OSDI loads, models, espice's `.verilog` loads, impl bodies) out. Everything is
//! allocated in the caller's per-emit arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const layout = @import("layout.zig");
const plan_mod = @import("plan.zig");
const Dialect = dialect.Dialect;
const Name = dialect.Name;
const NONE = dialect.NONE;
const Elab = elab.Elab;
const Respelling = dialect.Respelling;

/// Returns whether leaf impl row `leaf` is source the runner compiles: a `veriloga` or `verilog`
/// impl with a `file`, a `verilog` impl with a `body`, or a `veriloga` impl whose body has a line
/// whose first word starts with `endmodule`.
pub fn compiledSource(e: *const Elab, leaf: u32) bool {
    assert(leaf < e.impls.cell.items.len);
    assert(e.impls.index.items.len == e.impls.cell.items.len);
    const iface = &e.cells.items[e.impls.cell.items[leaf]];
    const k = e.impls.index.items[leaf];
    const has_file = iface.impl_file.items[k] != NONE;
    const word = lang(e, leaf);
    if (std.mem.eql(u8, word, "verilog")) return has_file or body(e, leaf).len > 0;
    if (!std.mem.eql(u8, word, "veriloga")) return false;
    if (has_file) return true;
    for (body(e, leaf)) |n| {
        if (std.mem.startsWith(u8, firstWord(e.names.get(n)), "endmodule")) return true;
    }
    return false;
}

/// The first Unicode-whitespace-separated word of `s` (Rust `split_whitespace().next()`),
/// empty when there is none.
fn firstWord(s: []const u8) []const u8 {
    assert(s.len < std.math.maxInt(u32));
    const uni = @import("../../entity/text/text.zig").unicode;
    var i: usize = 0;
    while (i < s.len) {
        const c = uni.decode(s, i);
        if (!uni.isWhitespace(c[0])) break;
        i += c[1];
    }
    var j = i;
    while (j < s.len) {
        const c = uni.decode(s, j);
        if (uni.isWhitespace(c[0])) break;
        j += c[1];
    }
    assert(i <= j);
    return s[i..j];
}

/// The extension of `verilog` impl row `leaf`'s source in an espice job: `sv` when its
/// `file` extension is `sv` (ASCII case-insensitive), else `v`.
pub fn verilogExt(e: *const Elab, leaf: u32) []const u8 {
    assert(leaf < e.impls.cell.items.len);
    assert(std.mem.eql(u8, lang(e, leaf), "verilog"));
    const iface = &e.cells.items[e.impls.cell.items[leaf]];
    const file = iface.impl_file.items[e.impls.index.items[leaf]];
    if (file == NONE) return "v";
    return if (std.ascii.eqlIgnoreCase(extension(e.names.get(file)), "sv")) "sv" else "v";
}

/// Rust `Path::extension` on a `/`-separated path: the text after the last `.` of the last
/// component, unless that `.` starts the name; empty when none.
fn extension(path: []const u8) []const u8 {
    assert(path.len < std.math.maxInt(u32));
    var p = path;
    while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    const name = if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[i + 1 ..] else p;
    if (std.mem.eql(u8, name, "..")) return "";
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    assert(dot < name.len);
    return if (dot == 0) "" else name[dot + 1 ..];
}

/// The deck around the blocks: title, globals, bench vars (the top's params), corner lines in file
/// order and the bench code. The top block is filled in by the caller.
pub fn frame(a: Allocator, e: *const Elab, d: Dialect) Allocator.Error!layout.Deck {
    assert(e.defs.cell.items.len == e.defs.name.items.len);
    const b = &e.bench;
    assert(b.var_name.items.len == b.var_text.items.len);
    const corners = b.corner_kind.items.len;
    if (corners > 0) assert(b.corner_start.items.len == corners + 1);
    const setup = try a.alloc(layout.SetupLine, b.corner_kind.items.len);
    for (setup, 0..) |*s, k| {
        const args = b.corner_args.items[b.corner_start.items[k]..b.corner_start.items[k + 1]];
        s.* = .{
            .kind = b.corner_kind.items[k],
            .path = if (args.len > 0) e.names.get(args[0]) else "",
            .section = if (args.len > 1) e.names.get(args[1]) else "",
        };
    }
    const code = try a.alloc([]const u8, b.code_lines.items.len);
    for (code, b.code_lines.items) |*c, n| c.* = e.names.get(n);
    const params = try a.alloc(layout.Param, b.var_name.items.len);
    for (params, 0..) |*p, v| {
        p.* = .{
            .name = e.names.get(b.var_name.items[v]),
            .value = e.names.get(b.var_text.items[v]),
        };
    }
    const globals = try a.alloc([]const u8, e.globals.items.len);
    for (globals, e.globals.items) |*g, n| g.* = e.names.get(n);
    assert(setup.len == b.corner_kind.items.len);
    return .{
        .title = try title(a, e, d.asStr()),
        .globals = globals,
        .setup = setup,
        .code = code,
        .top = .{ .params = params },
    };
}

/// The first line of `e`'s netlist for simulator `word`.
pub fn title(a: Allocator, e: *const Elab, word: []const u8) Allocator.Error![]const u8 {
    const top = if (e.cells.items.len > 0) e.names.get(e.cells.items[0].cell) else "top";
    return std.fmt.allocPrint(a, "{s} (schemify {s})", .{ top, word });
}

/// Definition `def`'s parameter tuple, CDL's `.SUBCKT` line.
pub fn cdlParams(a: Allocator, e: *const Elab, def: u32) Allocator.Error![]layout.Param {
    const ds = &e.defs;
    const from = ds.param_start.items[def];
    const to = ds.param_start.items[def + 1];
    assert(from <= to);
    assert(to <= ds.param_name.items.len);
    const out = try a.alloc(layout.Param, to - from);
    for (out, from..) |*p, k| {
        p.* = .{
            .name = e.names.get(ds.param_name.items[k]),
            .value = e.names.get(ds.param_text.items[k]),
        };
    }
    return out;
}

/// Definition `def`'s ports: their nets under `respellings`, with directions: ordinary pins
/// bit by bit, then declared inherited pins, then `inout` up to the port count.
pub fn ports(a: Allocator, e: *const Elab, def: u32, resp: []const Respelling) ![]layout.Port {
    const iface = &e.cells.items[e.defs.cell.items[def]];
    assert(iface.pin_alias.items.len == iface.pin_name.items.len);
    const nets = e.ports(def);
    const out = try a.alloc(layout.Port, nets.len);
    for (out, nets) |*p, n| p.* = .{ .name = dialect.spelled(e, resp, n), .dir = .inout };
    var k: usize = 0;
    for ([_]bool{ false, true }) |inherited| {
        for (0..iface.pin_name.items.len) |p| {
            const alias = iface.pin_alias.items[p] != NONE;
            if ((iface.pin_inherit.items[p] != NONE) != inherited or alias) continue;
            const dir: layout.PortDir = switch (iface.pin_dir.items[p]) {
                .in => .input,
                .out => .output,
                .inout => .inout,
            };
            // Tolerates a port list that disagrees with the pins (`E012`).
            for (0..iface.bits(p).len) |_| {
                if (k < out.len) out[k].dir = dir;
                k += 1;
            }
        }
    }
    assert(out.len == nets.len);
    return out;
}

/// Respelled net names, sorted by `Name`: ngspice only; every net some emitted row writes inside an
/// XSPICE port vector is spelled with `[k]` → `_k`, plus `_` until no other net has that text.
pub fn xspiceSpellings(
    a: Allocator,
    e: *const Elab,
    plans: *const plan_mod.Plans,
    d: Dialect,
) ![]Respelling {
    if (d != .ngspice) return &.{};
    var hits: std.ArrayList(Name) = .empty;
    for (0..e.defs.cell.items.len) |def| {
        if (!e.defs.used.items[def]) continue;
        const r = e.instsOf(@intCast(def));
        for (r[0]..r[1]) |row| {
            if (e.insts.ignore.items[row] != .no) continue;
            const p = plans.ofRow(e, row);
            const conns = e.conns(row);
            for (p.vector, p.slots) |v, slot| {
                if (!v) continue;
                for (slot.of(conns)) |n| {
                    if (n != NONE and std.mem.indexOfScalar(u8, e.names.get(n), '[') != null) {
                        try hits.append(a, n);
                    }
                }
            }
        }
    }
    if (hits.items.len == 0) return &.{};
    e.names.sort(hits.items);
    const uniq = dedup(hits.items);
    // Every net text of the netlist: a respelling must not merge two nets.
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const Name{ e.insts.conn.items, e.defs.port_net.items }) |col| {
        for (col) |n| if (n != NONE) try taken.put(a, e.names.get(n), {});
    }
    const out = try a.alloc(Respelling, uniq.len);
    for (uniq, out) |net, *r| {
        var text: dialect.List = .empty;
        for (e.names.get(net)) |c| switch (c) {
            '[' => try text.append(a, '_'),
            ']' => {},
            else => try text.append(a, c),
        };
        // Each `_` steps past one taken name, so `taken.count()` steps always suffice.
        var appended: usize = 0;
        while (taken.contains(text.items)) : (appended += 1) {
            assert(appended <= taken.count());
            try text.append(a, '_');
        }
        try taken.put(a, text.items, {});
        r.* = .{ .net = net, .text = text.items };
    }
    std.mem.sort(Respelling, out, {}, lessNet);
    for (out[1..], out[0 .. out.len - 1]) |x, y| assert(y.net < x.net);
    return out;
}

fn lessNet(_: void, x: Respelling, y: Respelling) bool {
    return x.net < y.net;
}

/// Removes adjacent duplicates in place; returns the kept prefix.
fn dedup(v: []Name) []Name {
    assert(v.len < std.math.maxInt(u32));
    if (v.len == 0) return v;
    var n: usize = 1;
    for (v[1..]) |x| {
        if (x != v[n - 1]) {
            v[n] = x;
            n += 1;
        }
    }
    assert(n <= v.len);
    return v[0..n];
}

/// The body lines of leaf impl row `leaf`.
fn body(e: *const Elab, leaf: u32) []const Name {
    const im = &e.impls;
    assert(leaf < im.cell.items.len);
    assert(im.body_start.items.len == im.cell.items.len + 1);
    return im.body.items[im.body_start.items[leaf]..im.body_start.items[leaf + 1]];
}

/// The lang word of leaf impl row `leaf`.
pub fn lang(e: *const Elab, leaf: u32) []const u8 {
    assert(e.impls.index.items.len == e.impls.cell.items.len);
    assert(leaf < e.impls.cell.items.len);
    const iface = &e.cells.items[e.impls.cell.items[leaf]];
    return e.names.get(iface.impl_lang.items[e.impls.index.items[leaf]]);
}

/// The source stem of leaf impl row `leaf`: its `file`'s base name without its last
/// extension, else the cell stem.
pub fn stem(e: *const Elab, leaf: u32) []const u8 {
    assert(leaf < e.impls.cell.items.len);
    const iface = &e.cells.items[e.impls.cell.items[leaf]];
    const file = iface.impl_file.items[e.impls.index.items[leaf]];
    if (file == NONE) return e.names.get(iface.stem);
    const path = e.names.get(file);
    const base = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |i| path[i + 1 ..] else path;
    const s = if (std.mem.lastIndexOfScalar(u8, base, '.')) |i| base[0..i] else base;
    assert(std.mem.indexOfAny(u8, s, "/\\") == null);
    return s;
}
