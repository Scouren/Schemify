//! The name map: hierarchical paths (`/X1/M1`, `/X1/n1`) ↔ emitted hierarchical names (`X1.XM1`,
//! `X1.n1`), for instances and nets.
//!
//! Stored hierarchically: one group of instance rows and one group of nets per emitted definition
//! (definition 0 is the top), so a design of 10^6 leaves in a few definitions costs only its rows.
//! A forward lookup walks the path, one binary search per level. The reverse lookups (`instPath`,
//! `netPath`) need the index, built once by `buildIndex` (here the owner builds it when it stores
//! the map, so a reader never allocates for it). Immutable after `emit`; `deinit` frees it.
//!
//! Every lookup asserts the map's own invariants; a panic is a bug here, never a bad path.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const dialect = @import("dialect.zig");
const Dialect = dialect.Dialect;
const NONE = dialect.NONE;
const DEPTH_MAX = dialect.DEPTH_MAX;
const List = dialect.List;

/// A range of `NameMap.text`.
pub const Span = extern struct {
    start: u32,
    len: u32,
};

comptime {
    assert(@sizeOf(Span) == 8);
}

/// Reverse-lookup orders.
pub const Index = struct {
    /// Per definition (same CSR as the rows): rows by emitted name.
    rows: []u32,
    /// Per definition (same CSR as the nets): net ids by name.
    nets: []u32,
    /// Global net ids by name.
    globals: []u32,
};

/// Paths ↔ emitted names of one netlist. Reverse lookups compare ASCII case-insensitively
/// for the SPICE dialects and take net names with or without the dialect's escapes.
pub const NameMap = struct {
    dialect: ?Dialect = null,
    text: List = .empty,
    /// CSR offsets (`defs + 1`) into the row columns; definition 0 is the top.
    def_rows: std.ArrayList(u32) = .empty,
    def_ports: std.ArrayList(u32) = .empty,
    def_nets: std.ArrayList(u32) = .empty,
    /// Port net ids in port order.
    port: std.ArrayList(u32) = .empty,
    /// Distinct net ids of each definition.
    net: std.ArrayList(u32) = .empty,
    /// Instance rows, per definition in elab's local-name order.
    row_local: std.ArrayList(Span) = .empty,
    row_emitted: std.ArrayList(Span) = .empty,
    /// Child definition, or `NONE` for a leaf.
    row_child: std.ArrayList(u32) = .empty,
    /// CSR offsets (`rows + 1`) into `conn`.
    row_conn: std.ArrayList(u32) = .empty,
    /// Net id per connection bit (`NONE`: unconnected).
    conn: std.ArrayList(u32) = .empty,
    /// Net names (one per distinct elab name, after XSPICE respelling).
    net_name: std.ArrayList(Span) = .empty,
    net_global: std.ArrayList(bool) = .empty,
    index: ?Index = null,

    /// Frees every column and the index.
    pub fn deinit(m: *NameMap, gpa: Allocator) void {
        assert(m.row_child.items.len == m.row_local.items.len);
        assert(m.row_emitted.items.len == m.row_local.items.len);
        if (m.index) |ix| {
            gpa.free(ix.rows);
            gpa.free(ix.nets);
            gpa.free(ix.globals);
        }
        inline for (.{
            "text",       "def_rows",    "def_ports", "def_nets", "port", "net",
            "row_local",  "row_emitted", "row_child", "row_conn", "conn", "net_name",
            "net_global",
        }) |f| @field(m, f).deinit(gpa);
        m.* = undefined;
    }

    /// Builds the reverse-lookup index; call once before `instPath` or `netPath`.
    pub fn buildIndex(m: *NameMap, gpa: Allocator) Allocator.Error!void {
        assert(m.row_conn.items.len == m.row_local.items.len + 1);
        assert(m.index == null);
        const rows = try gpa.alloc(u32, m.row_local.items.len);
        errdefer gpa.free(rows);
        for (rows, 0..) |*r, i| r.* = @intCast(i);
        const nets = try gpa.dupe(u32, m.net.items);
        errdefer gpa.free(nets);
        var g: usize = 0;
        for (m.net_global.items) |x| g += @intFromBool(x);
        const globals = try gpa.alloc(u32, g);
        errdefer gpa.free(globals);
        g = 0;
        for (m.net_global.items, 0..) |x, id| if (x) {
            globals[g] = @intCast(id);
            g += 1;
        };
        const tmp = try gpa.alloc(Keyed, @max(rows.len, nets.len, globals.len));
        defer gpa.free(tmp);
        const keys = if (m.foldsCase()) try std.ascii.allocLowerString(
            gpa,
            m.text.items,
        ) else m.text.items;
        defer if (m.foldsCase()) gpa.free(keys);
        const defs = if (m.def_rows.items.len > 0) m.def_rows.items.len - 1 else 0;
        for (0..defs) |def| {
            const r = group(m.def_rows.items, @intCast(def)).?;
            m.sortIds(keys, rows[r[0]..r[1]], m.row_emitted.items, tmp);
            const n = group(m.def_nets.items, @intCast(def)).?;
            m.sortIds(keys, nets[n[0]..n[1]], m.net_name.items, tmp);
        }
        m.sortIds(keys, globals, m.net_name.items, tmp);
        m.index = .{ .rows = rows, .nets = nets, .globals = globals };
        assert(rows.len == m.row_local.items.len);
        assert(nets.len == m.net.items.len);
    }

    /// `keys` is the map's text, ASCII-lowercased when the dialect folds case, so `keyCmp`
    /// is a plain byte order on it.
    const SortCtx = struct { keys: []const u8, text: []const Span };
    /// An id and its position before sorting: the tie-break that makes pdq stable.
    const Keyed = struct { id: u32, pos: u32 };

    fn keyedLess(c: SortCtx, x: Keyed, y: Keyed) bool {
        const a = c.text[x.id];
        const b = c.text[y.id];
        const o = std.mem.order(u8, c.keys[a.start..][0..a.len], c.keys[b.start..][0..b.len]);
        return o == .lt or (o == .eq and x.pos < y.pos);
    }

    /// Sorts `ids` by `keyCmp` of their text, stably, through `tmp`.
    fn sortIds(
        m: *const NameMap,
        keys: []const u8,
        ids: []u32,
        text: []const Span,
        tmp: []Keyed,
    ) void {
        assert(tmp.len >= ids.len);
        const k = tmp[0..ids.len];
        for (k, ids, 0..) |*x, id, pos| x.* = .{ .id = id, .pos = @intCast(pos) };
        std.sort.pdq(Keyed, k, SortCtx{ .keys = keys, .text = text }, keyedLess);
        for (ids, k) |*id, x| id.* = x.id;
        assert(ids.len < 2 or m.keyCmp(
            m.spanText(text[ids[0]]),
            m.spanText(text[ids[ids.len - 1]]),
        ) != .gt);
    }

    /// The text of `s`.
    pub fn spanText(m: *const NameMap, s: Span) []const u8 {
        assert(m.text.items.len < std.math.maxInt(u32));
        assert(@as(usize, s.start) + s.len <= m.text.items.len);
        return m.text.items[s.start..][0..s.len];
    }

    /// Group `def` of the CSR offsets `csr`; null past the last group (`NONE` included).
    fn group(csr: []const u32, def: u32) ?[2]usize {
        assert(csr.len <= std.math.maxInt(u32));
        if (def == NONE or @as(usize, def) + 1 >= csr.len) return null;
        assert(csr[def] <= csr[def + 1]);
        return .{ csr[def], csr[def + 1] };
    }

    fn foldsCase(m: *const NameMap) bool {
        assert(m.net_name.items.len == m.net_global.items.len);
        const d = m.dialect orelse return false;
        return dialect.isSpice(d);
    }

    /// SPICE dialects compare ASCII-lowercased bytes; spectre and verilog exact.
    fn keyCmp(m: *const NameMap, x: []const u8, y: []const u8) std.math.Order {
        if (!m.foldsCase()) return std.mem.order(u8, x, y);
        const n = @min(x.len, y.len);
        for (x[0..n], y[0..n]) |p, q| {
            const o = std.math.order(std.ascii.toLower(p), std.ascii.toLower(q));
            if (o != .eq) return o;
        }
        return std.math.order(x.len, y.len);
    }

    /// The emitted hierarchical name of the instance at `path` (`/X1/M1` → `X1.XM1`) into
    /// `out`; false (and `out` unchanged) when no emitted instance has that path.
    pub fn instName(m: *const NameMap, gpa: Allocator, path: []const u8, out: *List) !bool {
        assert(m.def_rows.items.len != 1);
        if (path.len < 2 or path[0] != '/') return false;
        const start = out.items.len;
        var def: u32 = 0;
        var it = std.mem.splitScalar(u8, path[1..], '/');
        while (it.next()) |seg| {
            const row = m.findLocal(def, seg) orelse {
                out.shrinkRetainingCapacity(start);
                return false;
            };
            if (out.items.len > start) try out.append(gpa, '.');
            try out.appendSlice(gpa, m.spanText(m.row_emitted.items[row]));
            def = m.row_child.items[row];
        }
        assert(out.items.len > start);
        assert(def == NONE or @as(usize, def) + 1 < m.def_rows.items.len);
        return true;
    }

    /// The ngspice name of the device at instance path `path` for `op()`: emitted names lowercased
    /// and joined with `.`, with the device's type letter and a dot in front inside a subcircuit
    /// (`/X1/M2` → `m.x1.mm2`); segments past a leaf verbatim; the leading `/` optional. On error
    /// `out` holds the message.
    pub fn spiceDevice(m: *const NameMap, gpa: Allocator, path: []const u8, out: *List) !void {
        const rest = if (path.len > 0 and path[0] == '/') path[1..] else path;
        const start = out.items.len;
        var empty = rest.len == 0;
        var check = std.mem.splitScalar(u8, rest, '/');
        while (check.next()) |seg| empty = empty or seg.len == 0;
        if (empty) {
            try out.print(gpa, "`{s}` is not an instance path", .{path});
            return error.NotAPath;
        }
        var def: u32 = 0;
        var last: []const u8 = "";
        var it = std.mem.splitScalar(u8, rest, '/');
        while (it.next()) |seg| {
            if (out.items.len > start) try out.append(gpa, '.');
            if (def == NONE) { // inside a leaf's own subcircuit
                try out.appendSlice(gpa, seg);
                last = seg;
                continue;
            }
            const row = m.findLocal(def, seg) orelse {
                out.shrinkRetainingCapacity(start);
                try out.print(gpa, "no instance `{s}` on the path `{s}`", .{ seg, path });
                return error.NoInstance;
            };
            last = m.spanText(m.row_emitted.items[row]);
            try out.appendSlice(gpa, last);
            def = m.row_child.items[row];
        }
        if (def != NONE) {
            assert(@as(usize, def) + 1 < m.def_rows.items.len);
            out.shrinkRetainingCapacity(start);
            try out.print(gpa, "`{s}` is a subcircuit instance, not a device", .{path});
            return error.NotADevice;
        }
        const dev = out.items[start..];
        for (dev) |*c| c.* = std.ascii.toLower(c.*);
        if (std.mem.indexOfScalar(u8, dev, '.') != null and last.len > 0) {
            // The first character of the last segment, ASCII-lowercased, then a dot.
            const n: usize = @min(last.len, leadLen(last[0]));
            var head: [4]u8 = undefined;
            @memcpy(head[0..n], last[0..n]);
            head[0] = std.ascii.toLower(head[0]);
            try out.insertSlice(gpa, start, head[0..n]);
            try out.insert(gpa, start + n, '.');
        }
        assert(out.items.len > start);
    }

    /// The row of definition `def` (`NONE`: a leaf, none) whose local name is `seg`.
    pub fn findLocal(m: *const NameMap, def: u32, seg: []const u8) ?usize {
        assert(m.row_local.items.len == m.row_emitted.items.len);
        const r = group(m.def_rows.items, def) orelse return null;
        const Ctx = struct { m: *const NameMap, seg: []const u8 };
        const k = std.sort.binarySearch(Span, m.row_local.items[r[0]..r[1]], Ctx{
            .m = m,
            .seg = seg,
        }, struct {
            fn cmp(c: Ctx, s: Span) std.math.Order {
                return std.mem.order(u8, c.seg, c.m.spanText(s));
            }
        }.cmp) orelse return null;
        assert(r[0] + k < r[1]);
        return r[0] + k;
    }

    /// The row of definition `def` emitted as `name`.
    pub fn findEmitted(m: *const NameMap, def: u32, name: []const u8) ?usize {
        assert(m.index != null); // buildIndex first
        const r = group(m.def_rows.items, def) orelse return null;
        const ix = m.index.?;
        const row = m.findSpelled(
            ix.rows[r[0]..r[1]],
            m.row_emitted.items,
            name,
        ) orelse return null;
        assert(row >= r[0]);
        assert(row < r[1]);
        return row;
    }

    /// The net of definition `def` (`NONE`: none) named `name` (unescaped).
    pub fn findNet(m: *const NameMap, def: u32, name: []const u8) ?u32 {
        assert(m.index != null); // buildIndex first
        const r = group(m.def_nets.items, def) orelse return null;
        const ix = m.index.?;
        const id = m.findSpelled(ix.nets[r[0]..r[1]], m.net_name.items, name) orelse return null;
        assert(id < m.net_name.items.len);
        return id;
    }

    /// The id among `ids` (sorted by `keyCmp` of their text) whose text is `name`,
    /// preferring the exact spelling over a case-folded match.
    pub fn findSpelled(
        m: *const NameMap,
        ids: []const u32,
        text: []const Span,
        name: []const u8,
    ) ?u32 {
        assert(ids.len <= text.len);
        const Ctx = struct { m: *const NameMap, text: []const Span, name: []const u8 };
        const c: Ctx = .{ .m = m, .text = text, .name = name };
        const first_equal = std.sort.partitionPoint(u32, ids, c, struct {
            fn below(x: Ctx, id: u32) bool {
                return x.m.keyCmp(x.m.spanText(x.text[id]), x.name) == .lt;
            }
        }.below);
        var first: ?u32 = null;
        for (ids[first_equal..]) |id| {
            const t = m.spanText(text[id]);
            if (m.keyCmp(t, name) != .eq) break;
            if (std.mem.eql(u8, t, name)) return id;
            if (first == null) first = id;
        }
        assert(first == null or m.keyCmp(m.spanText(text[first.?]), name) == .eq);
        return first;
    }

    /// Port net ids of definition `def`.
    pub fn portsOf(m: *const NameMap, def: u32) []const u32 {
        assert(def != NONE);
        const r = group(m.def_ports.items, def).?;
        return m.port.items[r[0]..r[1]];
    }

    /// Rows of definition `def`.
    pub fn rowsOf(m: *const NameMap, def: u32) [2]usize {
        assert(def != NONE);
        const r = group(m.def_rows.items, def).?;
        assert(r[1] <= m.row_local.items.len);
        return r;
    }

    /// Removes the dialect's identifier escapes (spectre `\c`, verilog `\name `) into `out`.
    pub fn unescape(m: *const NameMap, gpa: Allocator, name: []const u8, out: *List) ![]const u8 {
        assert(name.len < std.math.maxInt(u32));
        const start = out.items.len;
        if (m.dialect == .spectre) {
            var escaped = false;
            for (name) |c| {
                if (c == '\\' and !escaped) {
                    escaped = true;
                    continue;
                }
                escaped = false;
                try out.append(gpa, c);
            }
        } else if (m.dialect == .verilog and name.len > 0 and name[0] == '\\') {
            try out.appendSlice(gpa, std.mem.trimEnd(u8, name[1..], " "));
        } else {
            try out.appendSlice(gpa, name);
        }
        assert(out.items.len - start <= name.len);
        return out.items[start..];
    }

    /// See `name_map_walk.netName`.
    pub const netName = walk.netName;
    /// See `name_map_walk.instPath`.
    pub const instPath = walk.instPath;
    /// See `name_map_walk.netPath`.
    pub const netPath = walk.netPath;
    /// See `name_map_walk.leaves`.
    pub const leaves = walk.leaves;
};

const walk = @import("name_map_walk.zig");

/// The byte length of the UTF-8 sequence led by `b` (1 for a stray byte).
fn leadLen(b: u8) usize {
    const n: usize = if (b < 0xC0) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
    assert(n >= 1);
    assert(n <= 4);
    return n;
}
