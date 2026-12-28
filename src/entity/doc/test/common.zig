//! Shared helpers of the doc integration tests: the splitmix64 `Mix`, fixture loading (from
//! tests/fixtures/format, run from the repo root), one-request helpers, and the random record/op
//! generators of the property tests. The generated sequences need not match the bit for bit.

// tidy: allow-file(allocation-in-loop, missing-reserve, io-call-in-loop) small test inputs
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc.zig");
const format = @import("../../format/format.zig");
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Document = doc.Document;
const Op = doc.Op;
const RecordBuf = doc.RecordBuf;
const RecordKind = format.RecordKind;
const Outcome = doc.requests.Outcome;
const Edit = doc.requests.Edit;

pub const gpa = std.testing.allocator;
pub const SEED_DOC = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n";

/// Reads a fixture of tests/fixtures/format (caller frees).
pub fn fixture(name: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/format/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 << 20));
}

/// Reads a file under tests/fixtures/ (caller frees).
pub fn readFixture(path: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    const full = try std.fmt.bufPrint(&buf, "tests/fixtures/{s}", .{path});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, gpa, .limited(64 << 20));
}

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
    pub fn chance(m: *Mix, percent: u64) bool {
        return m.below(100) < percent;
    }
    pub fn word(m: *Mix, xs: []const []const u8) []const u8 {
        return xs[@intCast(m.below(xs.len))];
    }
};

const NAMES = [_][]const u8{ "A", "B", "C", "D", "VDD" };
const KEYS = [_][]const u8{ "W", "L", "nf", "m" };
const VALUES = [_][]const u8{ "1", "2", "0.5", "1u", "\"quoted value\"", "a b" };

/// A project with no manifest holding `text` opened at `relpath`.
pub const Fixture = struct {
    p: Project,
    h: DocHandle,
    arena: std.heap.ArenaAllocator,

    pub fn open(text: []const u8, relpath: []const u8) !Fixture {
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        var p = try Project.init(gpa, null, null, 7, &diags);
        errdefer p.deinit(gpa);
        const o = try p.open(gpa, "", relpath, text, null, &diags);
        gpa.free(o.diags);
        return .{ .p = p, .h = o.handle, .arena = .init(gpa) };
    }

    pub fn deinit(f: *Fixture) void {
        f.p.deinit(gpa);
        f.arena.deinit();
    }

    pub fn ar(f: *Fixture) Allocator {
        return f.arena.allocator();
    }

    pub fn run(f: *Fixture, e: Edit) !Outcome {
        return runOn(&f.p, f.ar(), f.h, e);
    }

    pub fn d(f: *Fixture) *const Document {
        return f.p.doc(f.h).?;
    }

    /// Canonical text in the fixture arena.
    pub fn canon(f: *Fixture) ![]const u8 {
        const t = try f.d().canonical(gpa);
        defer gpa.free(t);
        return f.ar().dupe(u8, t);
    }
};

/// Runs one request on `h`.
pub fn runOn(p: *Project, arena: Allocator, h: DocHandle, e: Edit) !Outcome {
    var out: std.ArrayList(Outcome) = .empty;
    defer out.deinit(gpa);
    try p.applyEdits(gpa, arena, &.{.{ .doc = h, .edit = e, .unix_ms = 1 }}, &out);
    return out.items[0];
}

/// A commit transaction of `ops` (copied into `arena`) labelled "t".
pub fn tx(arena: Allocator, ops: []const Op) !Edit {
    return .{ .tx = .{ .label = "t", .ops = try doc.ops.cloneOps(arena, ops) } };
}

/// Builds a record from field texts.
pub fn rec(arena: Allocator, kind: RecordKind, fields: []const []const u8) !RecordBuf {
    var r = RecordBuf.init(kind);
    for (fields) |f| r = try r.field(arena, f);
    return r;
}

pub fn coord(arena: Allocator, milli: i32) ![]const u8 {
    var b: [12]u8 = undefined;
    return arena.dupe(u8, format.formatCoord(milli, &b));
}

fn small(m: *Mix) i32 {
    const base: i32 = (@as(i32, @intCast(m.below(9))) - 4) * 5_000;
    return base + if (m.chance(10)) @as(i32, 125) else 0;
}

/// The keys of every record of `kind` in `d` (texts in `arena`).
pub fn keys(arena: Allocator, d: *const Document, kind: RecordKind) ![][]const u8 {
    assert(d.version >= 1);
    var out: std.ArrayList([]const u8) = .empty;
    const s = &d.strings;
    switch (kind) {
        .inst => for (d.instances.items(.id)) |id| try out.append(arena, try id.dupe(arena, s)),
        .wire => for (d.wires.items(.id)) |id| try out.append(arena, try id.dupe(arena, s)),
        .label => for (d.labels.items(.id)) |id| try out.append(arena, try id.dupe(arena, s)),
        .pin => for (d.pins.items(.name)) |n| try out.append(arena, s.get(n)),
        .param => for (d.params.items(.fields)) |f| try out.append(arena, s.get(f[0])),
        .@"var", .prose => for (d.doc_blocks.items(.kind), d.doc_blocks.items(.fields)) |k, f| {
            if (k == kind) try out.append(arena, s.get(f[0]));
        },
        .line, .rect => for (d.graphics.items(.shape), 0..) |k, r| {
            if (k == kind) try out.append(arena, try std.fmt.allocPrint(arena, "{d}", .{r}));
        },
        else => {},
    }
    return out.items;
}

fn target(arena: Allocator, d: *const Document, m: *Mix, kind: RecordKind) !doc.Target {
    const ks = try keys(arena, d, kind);
    if (ks.len == 0 or m.chance(8)) {
        const missing: []const u8 = switch (kind.keyRule()) {
            .id => "zzzzzz",
            .position => "999",
            else => "missing",
        };
        return .{ .kind = kind, .key = missing };
    }
    return .{ .kind = kind, .key = m.word(ks) };
}

fn newId(arena: Allocator, d: *const Document, m: *Mix) ![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    for ([_]RecordKind{
        .inst,
        .wire,
        .label,
        .prose,
    }) |k| try all.appendSlice(arena, try keys(arena, d, k));
    if (all.items.len > 0 and m.chance(5)) return m.word(all.items);
    const out = try arena.alloc(u8, 6);
    for (out) |*c| c.* = format.ID_ALPHABET[@intCast(m.below(32))];
    return out;
}

fn genInst(arena: Allocator, m: *Mix, d: *const Document) !RecordBuf {
    assert(d.kind == .shcomp);
    const cell = m.word(&.{ "./cella", "core:res" });
    var r = try rec(arena, .inst, &.{ try newId(arena, d, m), cell });
    const x = try coord(arena, small(m));
    const y = try coord(arena, small(m));
    r = try r.attr(arena, "at", &.{ x, y, m.word(&.{ "R0", "MR90" }) });
    r = try r.attr(arena, "name", &.{try std.fmt.allocPrint(arena, "X{d}", .{m.below(50)})});
    for (KEYS) |k| if (m.chance(40)) {
        r = try r.attr(arena, k, &.{m.word(&VALUES)});
    };
    if (m.chance(10)) r = try r.comment(arena, " placed");
    return r;
}

fn genDocBlock(arena: Allocator, m: *Mix, d: *const Document) !RecordBuf {
    assert(d.kind == .shcomp);
    const name = m.word(&.{ "gm", "id", "vov" });
    if (m.chance(50)) return rec(arena, .@"var", &.{ name, m.word(&VALUES) });
    var r = try rec(arena, .prose, &.{try newId(arena, d, m)});
    r = try r.verbatimLine(arena, "# note");
    r = try r.verbatimLine(arena, "");
    return r.verbatimLine(arena, "$g_m$ text");
}

/// A random record valid in a `.shcomp`.
pub fn genRecord(arena: Allocator, m: *Mix, d: *const Document) !RecordBuf {
    assert(d.version >= 1);
    switch (m.below(9)) {
        0, 1 => return genInst(arena, m, d),
        2, 3 => return rec(
            arena,
            .wire,
            &.{
                try newId(arena, d, m),
                try coord(arena, small(m)),
                try coord(arena, small(m)),
                try coord(arena, small(m)),
                try coord(arena, small(m)),
            },
        ),
        4 => return rec(
            arena,
            .label,
            &.{
                try newId(arena, d, m),
                try coord(arena, small(m)),
                try coord(arena, small(m)),
                "R0",
                m.word(&.{ "vin", "d[3:0]", "net with space" }),
            },
        ),
        5 => return rec(
            arena,
            .pin,
            &.{
                m.word(&NAMES),
                m.word(&.{ "in", "out", "inout" }),
                try coord(arena, small(m)),
                try coord(arena, small(m)),
            },
        ),
        6 => return (try rec(
            arena,
            .param,
            &.{ m.word(&KEYS), m.word(&VALUES) },
        )).attr(arena, "unit", &.{"um"}),
        7 => {
            const k: RecordKind = if (m.chance(50)) .line else .rect;
            return rec(
                arena,
                k,
                &.{
                    try coord(arena, small(m)),
                    try coord(arena, small(m)),
                    try coord(arena, small(m)),
                    try coord(arena, small(m)),
                },
            );
        },
        else => return genDocBlock(arena, m, d),
    }
}

fn have(arena: Allocator, d: *const Document, ks: []const RecordKind) ![]RecordKind {
    var out: std.ArrayList(RecordKind) = .empty;
    for (ks) |k| if ((try keys(arena, d, k)).len > 0) try out.append(arena, k);
    return out.items;
}

fn pickKind(m: *Mix, ks: []const RecordKind) RecordKind {
    return ks[@intCast(m.below(ks.len))];
}

/// A random op on `d`: sometimes invalid on purpose.
pub fn genOp(arena: Allocator, m: *Mix, d: *const Document) !Op {
    assert(d.kind == .shcomp);
    const choice = m.below(10);
    const pool: []RecordKind = switch (choice) {
        3 => try have(arena, d, &.{ .inst, .wire, .label, .pin, .param, .line, .@"var", .prose }),
        4 => try have(arena, d, &.{ .wire, .label, .pin, .@"var" }),
        5, 6, 7 => try have(arena, d, &.{.inst}),
        8, 9 => try have(arena, d, &.{ .pin, .line, .@"var", .wire }),
        else => &.{},
    };
    const header_edit = (choice == 5 or choice == 6) and m.chance(15);
    if (choice <= 2 or (pool.len == 0 and !header_edit)) {
        const r = try genRecord(arena, m, d);
        const ordered = doc.TableId.of(r.kind).?.ordered();
        const at: ?u32 = if (m.chance(30) and ordered) @intCast(m.below(4)) else null;
        return .{ .insert = .{ .rec = r, .at = at } };
    }
    switch (choice) {
        3 => return .{ .delete = try target(arena, d, m, pickKind(m, pool)) },
        4 => return genSetField(arena, m, d, pickKind(m, pool)),
        5, 6 => return genSetAttr(arena, m, d, header_edit),
        7 => return .{ .remove_attr = .{
            .target = try target(arena, d, m, .inst),
            .key = if (m.chance(10)) "at" else m.word(&KEYS),
        } },
        else => {
            const kind = pickKind(m, pool);
            const len = (try keys(arena, d, kind)).len;
            return .{ .reorder = .{
                .target = try target(arena, d, m, kind),
                .to = @intCast(m.below(len + 2)),
            } };
        },
    }
}

fn genSetField(arena: Allocator, m: *Mix, d: *const Document, kind: RecordKind) !Op {
    assert(kind != .header);
    const t = try target(arena, d, m, kind);
    var index: u32 = 1;
    var value: []const u8 = "2*gm";
    switch (kind) {
        .wire => {
            index = 1 + @as(u32, @intCast(m.below(4)));
            value = try coord(arena, small(m));
        },
        .label => {
            index = if (m.chance(10)) 0 else 4;
            value = "vout";
        },
        .pin => if (m.chance(30)) {
            index = 0;
            value = m.word(&NAMES);
        } else {
            index = 2;
            value = try coord(arena, small(m));
        },
        else => index = if (m.chance(10)) 5 else 1,
    }
    return .{ .set_field = .{ .target = t, .index = index, .value = value } };
}

fn genSetAttr(arena: Allocator, m: *Mix, d: *const Document, header_edit: bool) !Op {
    assert(d.kind == .shcomp);
    if (header_edit) return .{ .set_attr = .{
        .target = .header,
        .key = "doc",
        .values = try doc.record.dupeTexts(arena, &.{m.word(&VALUES)}),
    } };
    const t = try target(arena, d, m, .inst);
    if (m.chance(30)) {
        const at = try doc.record.dupeTexts(
            arena,
            &.{ try coord(arena, small(m)), try coord(arena, small(m)), "R180" },
        );
        return .{ .set_attr = .{ .target = t, .key = "at", .values = at } };
    }
    return .{ .set_attr = .{
        .target = t,
        .key = m.word(&KEYS),
        .values = try doc.record.dupeTexts(arena, &.{m.word(&VALUES)}),
    } };
}
