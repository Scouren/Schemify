//! Two versions of one document -> the ops that turn the first into the second (`diffOps`), used by
//! rebase. Ordered tables that differ are deleted (descending) and re-inserted at their rows;
//! unordered tables are matched by (kind, key). Output: every delete, then every put, then every
//! insert. Ops and records live in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const tables = @import("tables.zig");
const ops_mod = @import("ops.zig");
const edit = @import("edit.zig");
const record = @import("record.zig");
const Document = document.Document;
const TableId = tables.TableId;
const Loc = tables.Loc;
const Op = ops_mod.Op;
const Target = ops_mod.Target;
const RecordBuf = record.RecordBuf;

const Row = struct { rec: RecordBuf, target: Target };

/// Returns the ops that turn `from` into `to` (same kind), in `arena`.
pub fn diffOps(arena: Allocator, from: *const Document, to: *const Document) Allocator.Error![]Op {
    assert(from.kind == to.kind);
    // tidy: allow(missing-reserve) op counts are known only after each table is matched
    var deletes: std.ArrayList(Op) = .empty;
    var puts: std.ArrayList(Op) = .empty;
    // tidy: allow(missing-reserve) op counts are known only after each table is matched
    var inserts: std.ArrayList(Op) = .empty;
    const header = try to.headerRecord(arena);
    if (!(try from.headerRecord(arena)).eql(&header)) {
        try puts.append(arena, .{ .put = .{ .target = .header, .rec = header } });
    }
    var total: usize = 0;
    for (TableId.ALL) |t| {
        const a = try rowsOf(arena, from, t);
        const b = try rowsOf(arena, to, t);
        total += a.len + b.len;
        if (t.ordered()) {
            if (sameRecords(a, b)) continue;
            var i = a.len;
            while (i > 0) {
                i -= 1;
                try deletes.append(arena, .{ .delete = a[i].target });
            }
            for (b, 0..) |r, row| try inserts.append(
                arena,
                .{ .insert = .{ .rec = r.rec, .at = @intCast(row) } },
            );
            continue;
        }
        std.mem.sort(Row, a, {}, rowLess);
        std.mem.sort(Row, b, {}, rowLess);
        try matchUnordered(arena, a, b, &deletes, &puts, &inserts);
    }
    try deletes.appendSlice(arena, puts.items);
    try deletes.appendSlice(arena, inserts.items);
    assert(deletes.items.len <= total + 1);
    return deletes.items;
}

fn matchUnordered(
    arena: Allocator,
    a: []const Row,
    b: []const Row,
    deletes: *std.ArrayList(Op),
    puts: *std.ArrayList(Op),
    inserts: *std.ArrayList(Op),
) Allocator.Error!void {
    var j: usize = 0;
    var new_b: std.ArrayList(Row) = .empty;
    try new_b.ensureTotalCapacity(arena, b.len);
    for (a) |x| {
        while (j < b.len and rowLess({}, b[j], x)) : (j += 1) new_b.appendAssumeCapacity(b[j]);
        if (j < b.len and !rowLess({}, x, b[j])) {
            if (!x.rec.eql(&b[j].rec)) try puts.append(
                arena,
                .{ .put = .{ .target = x.target, .rec = b[j].rec } },
            );
            j += 1;
        } else {
            try deletes.append(arena, .{ .delete = x.target });
        }
    }
    new_b.appendSliceAssumeCapacity(b[j..]);
    for (new_b.items) |r| try inserts.append(arena, .{ .insert = .{ .rec = r.rec } });
    assert(j <= b.len);
    assert(new_b.items.len <= b.len);
}

fn rowsOf(arena: Allocator, d: *const Document, t: TableId) Allocator.Error![]Row {
    const n = d.tableLen(t);
    const out = try arena.alloc(Row, n);
    for (out, 0..) |*r, row| {
        const loc = Loc.at(t, @intCast(row));
        r.* = .{ .rec = try d.record(arena, loc), .target = try edit.targetAt(d, arena, loc) };
    }
    assert(out.len == n);
    return out;
}

fn sameRecords(a: []const Row, b: []const Row) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.rec.eql(&y.rec)) return false;
    assert(a.len == b.len);
    return true;
}

fn rowLess(_: void, x: Row, y: Row) bool {
    if (x.rec.kind != y.rec.kind) return @backingInt(x.rec.kind) < @backingInt(y.rec.kind);
    return std.mem.order(u8, x.target.key, y.target.key) == .lt;
}
