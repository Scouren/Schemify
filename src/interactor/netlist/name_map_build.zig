//! The name map's writer: the emitted rows and nets of each definition in, as the emitter writes
//! them, one finished `NameMap` out. Nets are interned on first sight (elab name → id), and each
//! definition lists a net once. The map's columns are `gpa`-owned; the remap is scratch.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const name_map = @import("name_map.zig");
const Name = dialect.Name;
const NONE = dialect.NONE;
const NameMap = name_map.NameMap;
const Span = name_map.Span;
const Elab = elab.Elab;

/// Builds a `NameMap` while the emitter writes, definition by definition.
pub const Builder = struct {
    gpa: Allocator,
    map: *NameMap,
    /// Elab name → net id (`NONE`: not seen).
    remap: []u32,
    /// Net id → the last definition that listed it.
    stamp: std.ArrayList(u32) = .empty,
    /// The definition being recorded.
    current: u32 = NONE,
    /// Net respellings of the netlist (sorted by name).
    respellings: []const dialect.Respelling,

    /// Starts `map` (empty) for `d`; `defs` and `rows` are capacity hints; the remap lives in
    /// the arena `a`.
    pub fn init(
        gpa: Allocator,
        a: Allocator,
        map: *NameMap,
        e: *const Elab,
        d: dialect.Dialect,
        sizes: struct {
            defs: usize,
            rows: usize,
            conns: usize,
            /// Net respellings, sorted by name.
            respellings: []const dialect.Respelling,
        },
    ) Allocator.Error!Builder {
        const respellings = sizes.respellings;
        assert(map.row_local.items.len == 0);
        assert(map.def_rows.items.len == 0);
        for (respellings[0..respellings.len -| 1], respellings[@min(1, respellings.len)..]) |x, y| {
            assert(x.net < y.net);
        }
        map.dialect = d;
        try map.def_rows.ensureTotalCapacity(gpa, sizes.defs + 1);
        try map.row_local.ensureTotalCapacity(gpa, sizes.rows);
        try map.row_emitted.ensureTotalCapacity(gpa, sizes.rows);
        try map.row_child.ensureTotalCapacity(gpa, sizes.rows);
        try map.row_conn.ensureTotalCapacity(gpa, sizes.rows + 1);
        // Local and emitted names per row plus net names: ~32 bytes a row.
        try map.text.ensureTotalCapacity(gpa, sizes.rows * 32);
        // Connections and port bits bound the map's net lists; distinct nets also the names.
        const nets = @min(sizes.conns, e.names.len());
        try map.conn.ensureTotalCapacity(gpa, sizes.conns);
        try map.port.ensureTotalCapacity(gpa, sizes.conns);
        try map.net.ensureTotalCapacity(gpa, sizes.conns);
        try map.net_name.ensureTotalCapacity(gpa, nets);
        try map.net_global.ensureTotalCapacity(gpa, nets);
        try map.def_ports.ensureTotalCapacity(gpa, sizes.defs + 1);
        try map.def_nets.ensureTotalCapacity(gpa, sizes.defs + 1);
        try map.row_conn.append(gpa, 0);
        const remap = try a.alloc(u32, e.names.len());
        @memset(remap, NONE);
        var b: Builder = .{ .gpa = gpa, .map = map, .remap = remap, .respellings = respellings };
        try b.stamp.ensureTotalCapacity(gpa, nets);
        return b;
    }

    /// Starts elab definition `def`; map definitions are numbered in call order, which must
    /// be `def_map`'s numbering.
    pub fn def(b: *Builder, e: *const Elab, d: u32, def_map: []const u32) Allocator.Error!void {
        const m = b.map;
        assert(def_map[d] == m.def_rows.items.len);
        b.current = @intCast(m.def_rows.items.len);
        try m.def_rows.append(b.gpa, @intCast(m.row_local.items.len));
        try m.def_ports.append(b.gpa, @intCast(m.port.items.len));
        try m.def_nets.append(b.gpa, @intCast(m.net.items.len));
        const first = m.port.items.len;
        const ports = e.ports(d);
        for (ports) |p| {
            const id = try b.net(e, p);
            try m.port.append(b.gpa, id);
        }
        assert(m.def_ports.items.len == m.def_rows.items.len);
        assert(m.port.items.len - first == ports.len);
    }

    /// Records emitted row `row` of the current definition under its element name.
    pub fn row(b: *Builder, e: *const Elab, r: usize, emitted: []const u8, child: u32) !void {
        assert(r < e.insts.name.items.len);
        const m = b.map;
        assert(m.def_rows.items.len > 0);
        const local = try b.span(e.names.get(e.insts.name.items[r]));
        const em = try b.span(emitted);
        try m.row_local.append(b.gpa, local);
        try m.row_emitted.append(b.gpa, em);
        try m.row_child.append(b.gpa, child);
        for (e.conns(r)) |c| {
            const id = try b.net(e, c);
            try m.conn.append(b.gpa, id);
        }
        try m.row_conn.append(b.gpa, @intCast(m.conn.items.len));
        assert(m.row_emitted.items.len == m.row_local.items.len);
        assert(m.row_child.items.len == m.row_local.items.len);
    }

    /// Closes the last definition's groups.
    pub fn finish(b: *Builder) Allocator.Error!void {
        const m = b.map;
        if (m.def_rows.items.len > 0) {
            try m.def_rows.append(b.gpa, @intCast(m.row_local.items.len));
            try m.def_ports.append(b.gpa, @intCast(m.port.items.len));
            try m.def_nets.append(b.gpa, @intCast(m.net.items.len));
        }
        assert(m.row_conn.items.len == m.row_local.items.len + 1);
        assert(m.net_name.items.len == m.net_global.items.len);
    }

    /// Appends `s` to the text arena and returns its span.
    fn span(b: *Builder, s: []const u8) Allocator.Error!Span {
        assert(s.len < std.math.maxInt(u32));
        const t = &b.map.text;
        const start = t.items.len;
        try t.appendSlice(b.gpa, s);
        assert(t.items.len < std.math.maxInt(u32)); // name map holds < 4 GiB
        return .{ .start = @intCast(start), .len = @intCast(s.len) };
    }

    /// The net id of elab name `n` (interning it), listed in the current definition.
    fn net(b: *Builder, e: *const Elab, n: Name) Allocator.Error!u32 {
        assert(b.remap.len == e.names.len());
        if (n == NONE) return NONE;
        const m = b.map;
        var id = b.remap[n];
        if (id == NONE) {
            id = @intCast(m.net_name.items.len);
            b.remap[n] = id;
            try m.net_name.append(b.gpa, try b.span(dialect.spelled(e, b.respellings, n)));
            const global = std.sort.binarySearch(
                Name,
                e.globals.items,
                CmpCtx{ .e = e, .n = n },
                cmpGlobal,
            );
            try m.net_global.append(b.gpa, global != null);
            try b.stamp.append(b.gpa, NONE);
        }
        assert(id < m.net_name.items.len);
        assert(b.current != NONE);
        if (b.stamp.items[id] != b.current) {
            b.stamp.items[id] = b.current;
            try m.net.append(b.gpa, id);
        }
        return id;
    }

    /// Frees the scratch the builder owns (the map is the caller's).
    pub fn deinit(b: *Builder) void {
        assert(b.remap.len >= b.map.net_name.items.len);
        assert(b.stamp.items.len == b.map.net_name.items.len);
        b.stamp.deinit(b.gpa);
    }
};

const CmpCtx = struct { e: *const Elab, n: Name };

fn cmpGlobal(c: CmpCtx, g: Name) std.math.Order {
    return c.e.names.cmp(c.n, g);
}
