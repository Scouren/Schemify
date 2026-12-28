//! Shared helpers of the elab integration tests: projects from file texts, ids, the splitmix64
//! `Mix`, random schematics, the naive O(n^2) connectivity oracle and partition comparison.
//! Fixtures are read from tests/fixtures/elab (run from the repo root).
// tidy: allow-file(missing-assertion) test generators and dumps: expect* are the checks
// tidy: allow-file(function-too-long) generators mirror the test helpers draw for draw
// tidy: allow-file(print-in-loop) a failing case prints its inputs once, then fails
// tidy: allow-file(large-generic-function) test-only helpers, one instantiation each

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and oracles: built once
// per test, their sizes depend on the fixture

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../doc/doc.zig");
const format = @import("../../format/format.zig");
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Document = doc.Document;

pub const gpa = std.testing.allocator;

/// splitmix64.
pub const Mix = struct {
    s: u64,

    pub fn next(m: *Mix) u64 {
        m.s +%= 0x9e37_79b9_7f4a_7c15;
        var z = m.s;
        z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
        z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
        return z ^ (z >> 31);
    }
    pub fn below(m: *Mix, n: u64) u64 {
        assert(n > 0);
        return m.next() % n;
    }
    pub fn range(m: *Mix, lo: i64, hi: i64) i64 {
        assert(hi >= lo);
        return lo + @as(i64, @intCast(m.below(@intCast(hi - lo + 1))));
    }
    pub fn chance(m: *Mix, percent: u64) bool {
        return m.below(100) < percent;
    }
};

/// The 6-char id of `n` (a bijection on 30 bits).
pub fn id(n: u64) [6]u8 {
    const A = "0123456789abcdefghjkmnpqrstvwxyz";
    const v = (n *% 0x9e37_79b1) & ((1 << 30) - 1);
    var out: [6]u8 = undefined;
    for (0..6) |i| out[i] = A[@intCast((v >> @intCast(5 * (5 - i))) & 31)];
    return out;
}

/// Coordinate text of milli-units (in `arena`).
pub fn c(arena: Allocator, milli: i64) ![]const u8 {
    var b: [12]u8 = undefined;
    return arena.dupe(u8, format.formatCoord(@intCast(milli), &b));
}

/// One file of a test project.
pub const File = struct { []const u8, []const u8 };

/// A project with every file indexed in the project library and opened.
pub const Proj = struct {
    p: Project,
    hs: std.ArrayList(DocHandle) = .empty,

    pub fn init(files: []const File) !Proj {
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        var p = try Project.init(gpa, null, null, 11, &diags);
        errdefer p.deinit(gpa);
        var listing: std.ArrayList(doc.index.File) = .empty;
        defer listing.deinit(gpa);
        for (files) |f| try listing.append(gpa, .{ .path = f[0], .bytes = f[1] });
        var pd: std.ArrayList(doc.index.PathDiag) = .empty;
        defer pd.deinit(gpa);
        _ = try p.indexLibrary(gpa, "", "", listing.items, &pd);
        if (pd.items.len != 0) {
            std.debug.print("index diags: {any}\n", .{pd.items});
            return error.IndexDiags;
        }
        var out: Proj = .{ .p = p };
        for (files) |f| {
            const o = p.open(gpa, "", f[0], f[1], null, &diags) catch |e| {
                std.debug.print("{s}: {any} {any}\n", .{ f[0], e, diags.items });
                return e;
            };
            gpa.free(o.diags);
            try out.hs.append(gpa, o.handle);
        }
        out.p = p;
        return out;
    }

    pub fn deinit(pr: *Proj) void {
        pr.p.deinit(gpa);
        pr.hs.deinit(gpa);
    }

    pub fn docAt(pr: *const Proj, k: usize) *const Document {
        return pr.p.doc(pr.hs.items[k]).?;
    }

    pub fn last(pr: *const Proj) DocHandle {
        return pr.hs.items[pr.hs.items.len - 1];
    }
};

/// A three-pin device: pins at (0,0), (20,0) and (0,30) symbol-local units.
pub const DEV = "schemify 1 shprim\n\npin A inout 0 0\npin B inout 20 0\npin C inout 0 30\n\n" ++
    "param w 1\n\nimpl spice spice\n  format spice \"X{name} {A} {B} {C} dev\"\n";

const ORIENTS = [_][]const u8{ "R0", "R90", "R180", "R270", "MR0", "MR90", "MR180", "MR270" };

/// A random bench of `n` objects on a coarse grid.
pub fn randomBench(arena: Allocator, rng: *Mix, n: usize, base: u64) ![]const u8 {
    var insts: std.ArrayList(u8) = .empty;
    var rest: std.ArrayList(u8) = .empty;
    for (0..n) |k| {
        const i = id(base + k);
        switch (rng.below(10)) {
            0...2 => {
                const o = ORIENTS[@intCast(rng.below(8))];
                const x = try c(arena, g(rng));
                const y = try c(arena, g(rng));
                try insts.print(
                    arena,
                    "inst {s} ./dev\n  at {s} {s} {s}\n  name X{d}\n",
                    .{ &i, x, y, o, k },
                );
            },
            3...7 => {
                const x1 = g(rng);
                const y1 = g(rng);
                var x2 = x1;
                var y2 = y1;
                switch (rng.below(5)) {
                    0 => {
                        x2 = x1 + rng.range(-3, 3) * 10_000;
                        y2 = y1 + rng.range(-3, 3) * 10_000;
                    },
                    1, 2 => y2 = y1 + rng.range(1, 6) * 10_000,
                    else => x2 = x1 + rng.range(1, 6) * 10_000,
                }
                if (x1 == x2 and y1 == y2) continue;
                try rest.print(
                    arena,
                    "wire {s} {s} {s} {s} {s}\n",
                    .{ &i, try c(arena, x1), try c(arena, y1), try c(arena, x2), try c(arena, y2) },
                );
            },
            8 => {
                const labels = [_][]const u8{ "a", "b", "c", "0", "vdd!" };
                const name = labels[@intCast(rng.below(5))];
                const x = try c(arena, g(rng));
                const y = try c(arena, g(rng));
                try rest.print(arena, "label {s} {s} {s} R0 {s}\n", .{ &i, x, y, name });
            },
            else => {
                const x = try c(arena, g(rng));
                const y = try c(arena, g(rng));
                try rest.print(arena, "noconn {s} {s} {s}\n", .{ &i, x, y });
            },
        }
    }
    return std.fmt.allocPrint(arena, "schemify 1 shbench\n\n{s}{s}", .{ insts.items, rest.items });
}

fn g(rng: *Mix) i64 {
    return rng.range(-6, 6) * 10_000;
}

/// Places a symbol-local point, written independently of elab.
pub fn placeRef(x0: i64, y0: i64, orient: []const u8, at: [2]i64) [2]i64 {
    const mirrored = orient[0] == 'M';
    const o = if (mirrored) orient[1..] else orient;
    const turns: u2 = if (std.mem.eql(u8, o, "R0")) 0 else if (std.mem.eql(u8, o, "R90"))
        1
    else if (std.mem.eql(u8, o, "R180")) 2 else 3;
    const x = if (mirrored) -x0 else x0;
    const r: [2]i64 = switch (turns) {
        0 => .{ x, y0 },
        1 => .{ -y0, x },
        2 => .{ -x, -y0 },
        3 => .{ y0, -x },
    };
    return .{ r[0] + at[0], r[1] + at[1] };
}

/// A partition: object keys (`w:<id>`, `l:<id>`, `p:<inst id>:<pin>`) and their block.
pub const Partition = std.StringArrayHashMapUnmanaged(usize);

fn idText(d: *const Document, oid: doc.ObjId, arena: Allocator) ![]const u8 {
    return oid.dupe(arena, &d.strings);
}

/// The naive oracle: union every coincident pair, every node on a wire (ends included),
/// and the two ends of each wire. O(n^2).
pub fn naivePartition(arena: Allocator, d: *const Document, pins: []const [2]i64) !Partition {
    var pts: std.ArrayList([2]i64) = .empty;
    var keys: std.ArrayList(?[]const u8) = .empty;
    const w = d.wires.slice();
    for (0..w.len) |k| {
        try pts.append(arena, .{ w.items(.x1)[k], w.items(.y1)[k] });
        try keys.append(
            arena,
            try std.fmt.allocPrint(arena, "w:{s}", .{try idText(d, w.items(.id)[k], arena)}),
        );
        try pts.append(arena, .{ w.items(.x2)[k], w.items(.y2)[k] });
        try keys.append(arena, null);
    }
    const inst = d.instances.slice();
    for (0..inst.len) |i| {
        const o = inst.items(.orient)[i].asStr();
        for (pins, 0..) |pp, p| {
            try pts.append(
                arena,
                placeRef(pp[0], pp[1], o, .{ inst.items(.x)[i], inst.items(.y)[i] }),
            );
            try keys.append(
                arena,
                try std.fmt.allocPrint(
                    arena,
                    "p:{s}:{d}",
                    .{ try idText(d, inst.items(.id)[i], arena), p },
                ),
            );
        }
    }
    for (0..d.labels.len) |k| {
        try pts.append(arena, .{ d.labels.items(.x)[k], d.labels.items(.y)[k] });
        try keys.append(
            arena,
            try std.fmt.allocPrint(arena, "l:{s}", .{try idText(d, d.labels.items(.id)[k], arena)}),
        );
    }
    for (0..d.noconns.len) |k| {
        try pts.append(arena, .{ d.noconns.items(.x)[k], d.noconns.items(.y)[k] });
        try keys.append(arena, null);
    }
    const n = pts.items.len;
    const parent = try arena.alloc(usize, n);
    for (parent, 0..) |*p, i| p.* = i;
    for (0..w.len) |k| unite(parent, 2 * k, 2 * k + 1);
    const P = pts.items;
    for (0..n) |a| for (a + 1..n) |b| if (P[a][0] == P[b][0] and P[a][1] == P[b][1]) unite(
        parent,
        a,
        b,
    );
    for (0..w.len) |k| {
        const p1 = P[2 * k];
        const p2 = P[2 * k + 1];
        for (P, 0..) |q, a| {
            const cross = (q[0] - p1[0]) * (p2[1] - p1[1]) - (q[1] - p1[1]) * (p2[0] - p1[0]);
            const inside = q[0] >= @min(p1[0], p2[0]) and q[0] <= @max(p1[0], p2[0]) and
                q[1] >= @min(p1[1], p2[1]) and q[1] <= @max(p1[1], p2[1]);
            if (cross == 0 and inside) unite(parent, a, 2 * k);
        }
    }
    var out: Partition = .empty;
    for (keys.items, 0..) |key, a| if (key) |k| try out.put(arena, k, root(parent, a));
    return out;
}

fn root(p: []usize, x0: usize) usize {
    var x = x0;
    while (p[x] != x) x = p[x];
    return x;
}

fn unite(p: []usize, a: usize, b: usize) void {
    const ra = root(p, a);
    const rb = root(p, b);
    p[ra] = rb;
}

/// The extractor's geometric partition in the same keys.
pub fn realPartition(arena: Allocator, d: *const Document, nets: anytype) !Partition {
    var out: Partition = .empty;
    for (nets.wire_net.items, 0..) |net, k| {
        try out.put(
            arena,
            try std.fmt.allocPrint(arena, "w:{s}", .{try idText(d, d.wires.items(.id)[k], arena)}),
            net,
        );
    }
    for (nets.label_net.items, 0..) |net, k| {
        try out.put(
            arena,
            try std.fmt.allocPrint(arena, "l:{s}", .{try idText(d, d.labels.items(.id)[k], arena)}),
            net,
        );
    }
    for (0..d.instances.len) |i| {
        for (nets.pins(i), 0..) |net, p| {
            const key = try std.fmt.allocPrint(
                arena,
                "p:{s}:{d}",
                .{ try idText(d, d.instances.items(.id)[i], arena), p },
            );
            try out.put(arena, key, net);
        }
    }
    return out;
}

/// Canonical form: sorted `key=smallest key of its block` lines, one text.
pub fn canon(arena: Allocator, p: *const Partition) ![]const u8 {
    const keys = try arena.dupe([]const u8, p.keys());
    std.mem.sort([]const u8, keys, {}, lessStr);
    var first: std.AutoHashMapUnmanaged(usize, []const u8) = .empty;
    for (keys) |k| {
        const r = try first.getOrPut(arena, p.get(k).?);
        if (!r.found_existing) r.value_ptr.* = k;
    }
    var out: std.ArrayList(u8) = .empty;
    for (keys) |k| try out.print(arena, "{s}={s}\n", .{ k, first.get(p.get(k).?).? });
    return out.items;
}

pub fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Reads a file under tests/fixtures/ (caller frees).
pub fn readFixture(path: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const full = try std.fmt.bufPrint(&buf, "tests/fixtures/{s}", .{path});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, gpa, .limited(64 << 20));
}

const names_mod = @import("../names.zig");
const values = @import("../values.zig");
const iface_mod = @import("../iface.zig");
const nets_mod = @import("../nets.zig");
const connect = @import("../connect.zig");
const cells = @import("../cells.zig");
const violations = @import("../violations.zig");

/// The connectivity part of a cell state (until `CellState` lands): own interface, one
/// interface per instantiated cell (first-use order), nets and their findings.
const NetState = struct {
    names: names_mod.Names = .{},
    ev: values.Ev,
    ifaces: std.ArrayList(iface_mod.Iface) = .empty,
    inst_iface: std.ArrayList(u32) = .empty,
    nets: nets_mod.CellNets = .{},
    violations: violations.Violations = .{},

    pub fn build(p: *const Project, h: DocHandle) !NetState {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const d = p.doc(h).?;
        var st: NetState = .{ .ev = .init(gpa) };
        const cn = if (cells.rowOf(p, d)) |r| try cells.display(ar, p, r) else cells.CellName.top;
        try st.ifaces.append(
            gpa,
            try .fromDoc(
                gpa,
                &st.ev,
                d,
                .{ .cell = cn.cell, .stem = cn.stem, .row = values.NONE, .held = .open },
                &st.names,
            ),
        );
        var by_row: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer by_row.deinit(gpa);
        for (d.instances.items(.cell)) |sym| {
            const text = d.strings.get(sym);
            const found = p.resolve(h, text) catch null;
            switch (try cells.readable(ar, p, found, text)) {
                .reason => try st.inst_iface.append(gpa, values.NONE),
                .row => |row| {
                    const next: u32 = @intCast(st.ifaces.items.len);
                    const e = try by_row.getOrPut(gpa, row);
                    if (!e.found_existing) {
                        e.value_ptr.* = next;
                        const n = try cells.display(ar, p, row);
                        const held: iface_mod.Held = if (p.openHandle(
                            row,
                        ) != null) .open else .indexed;
                        try st.ifaces.append(
                            gpa,
                            try .fromDoc(
                                gpa,
                                &st.ev,
                                p.interface(row).?,
                                .{ .cell = n.cell, .stem = n.stem, .row = row, .held = held },
                                &st.names,
                            ),
                        );
                    }
                    try st.inst_iface.append(gpa, e.value_ptr.*);
                },
            }
        }
        var globals: std.ArrayList(names_mod.Name) = .empty;
        defer globals.deinit(gpa);
        try nets_mod.globalLabels(gpa, d, &st.names, &globals);
        std.mem.sort(names_mod.Name, globals.items, {}, std.sort.asc(names_mod.Name));
        var found: std.ArrayList(violations.Violation) = .empty;
        const cx: connect.Cx = .{
            .doc = d,
            .own = &st.ifaces.items[0],
            .ifaces = st.ifaces.items,
            .inst_iface = st.inst_iface.items,
            .globals = dedup(globals.items),
        };
        st.nets = try connect.connect(gpa, cx, &st.names, &found);
        st.violations = try .fromRows(gpa, found, &st.names);
        return st;
    }

    pub fn deinit(st: *NetState, a: Allocator) void {
        _ = a;
        for (st.ifaces.items) |*f| f.deinit(gpa);
        st.ifaces.deinit(gpa);
        st.inst_iface.deinit(gpa);
        st.nets.deinit(gpa);
        st.violations.deinit(gpa);
        st.names.deinit(gpa);
        st.ev.deinit(gpa);
    }
};

fn dedup(v: []names_mod.Name) []names_mod.Name {
    var k: usize = 0;
    for (v) |x| {
        if (k > 0 and v[k - 1] == x) continue;
        v[k] = x;
        k += 1;
    }
    return v[0..k];
}
