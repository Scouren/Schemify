//! The naive model the stateful edit test checks doc against: records as text per table, linear
//! search, a rejection as the first failing check. Everything lives in the caller's arena.

// tidy: allow-file(allocation-in-loop, missing-reserve, io-call-in-loop) small test inputs
const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const RecordBuf = doc.RecordBuf;
const Attr = doc.Attr;
const Op = doc.Op;
const TableId = doc.TableId;
const N = TableId.ALL.len;

pub const Model = struct {
    kind: format.FileKind,
    header: []Attr,
    tables: [N]std.ArrayList(RecordBuf),

    pub fn fromDoc(ar: Allocator, d: *const doc.Document) !Model {
        const text = try d.canonical(ar);
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        var f = try format.parse(ar, text, &diags);
        var m: Model = .{
            .kind = f.fileKind(),
            .header = (try RecordBuf.fromFormatParts(ar, &f, 0, .header)).attrs,
            .tables = @splat(.empty),
        };
        for (1..f.recordCount()) |r| {
            const rec = try RecordBuf.fromFormat(ar, &f, @intCast(r));
            try m.tables[@backingInt(TableId.of(rec.kind).?)].append(ar, rec);
        }
        return m;
    }

    pub fn clone(m: *const Model, ar: Allocator) !Model {
        var out: Model = .{
            .kind = m.kind,
            .header = try ar.dupe(Attr, m.header),
            .tables = undefined,
        };
        for (&out.tables, m.tables) |*o, t| o.* = try t.clone(ar);
        return out;
    }

    pub fn canonical(m: *const Model, ar: Allocator) ![]const u8 {
        std.debug.assert(m.header.len < 1 << 20);
        var d = try format.Document.init(ar, m.kind);
        for (m.header) |a| {
            _ = try d.pushAttr(ar, a.key);
            for (a.values) |v| try d.pushValue(ar, v);
        }
        for (m.tables) |t| for (t.items) |r| {
            _ = try d.beginRecord(ar, r.kind);
            for (r.comments) |c| try d.pushComment(ar, c);
            for (r.fields) |f| try d.pushField(ar, f);
            for (r.attrs) |a| {
                _ = try d.pushAttr(ar, a.key);
                for (a.values) |v| try d.pushValue(ar, v);
            }
            for (r.verbatim) |v| try d.pushVerbatim(ar, v);
        };
        return format.write(ar, &d);
    }

    /// Applies a transaction all-or-nothing; returns whether it was accepted.
    pub fn applyTx(m: *Model, ar: Allocator, ops: []const Op) !bool {
        var next = try m.clone(ar);
        for (ops) |*op| if (!try next.applyOp(ar, op)) return false;
        for (next.tables[@backingInt(TableId.wires)].items) |w| {
            if (std.mem.eql(
                u8,
                w.fields[1],
                w.fields[3],
            ) and std.mem.eql(u8, w.fields[2], w.fields[4])) return false;
        }
        m.* = next;
        return true;
    }

    fn list(m: *Model, t: TableId) *std.ArrayList(RecordBuf) {
        return &m.tables[@backingInt(t)];
    }

    fn applyOp(m: *Model, ar: Allocator, op: *const Op) !bool {
        std.debug.assert(op.subject().kind != .unknown);
        switch (op.*) {
            .insert => |i| {
                const t = TableId.of(i.rec.kind) orelse return false;
                switch (i.rec.kind.keyRule()) {
                    .id => if (m.idTaken(i.rec.fields[0])) return false,
                    .name => if (m.nameTaken(i.rec.kind, i.rec.fields[0], null)) return false,
                    else => {},
                }
                const recs = m.list(t);
                var pos: usize = recs.items.len;
                if (i.at) |p| {
                    if (!t.ordered() or p > recs.items.len) return false;
                    pos = p;
                } else {
                    var r = recs.items.len;
                    while (r > 0) : (r -= 1) if (recs.items[r - 1].kind == i.rec.kind) break;
                    if (r > 0) pos = r;
                }
                try recs.insert(ar, pos, try normalized(ar, i.rec));
                return true;
            },
            .delete => |t| {
                const f = m.find(t) orelse return false;
                _ = m.list(f.t).orderedRemove(f.row);
                return true;
            },
            .set_field => |s| {
                const f = m.find(s.target) orelse return false;
                var rec = try m.list(f.t).items[f.row].clone(ar);
                if (s.index >= rec.fields.len) return false;
                if (s.index == 0 and rec.kind.keyRule() == .id) return false;
                rec.fields[s.index] = s.value;
                return m.put(ar, f.t, f.row, rec);
            },
            .set_attr => |s| {
                if (s.target.kind == .header) {
                    m.header = try setAttr(ar, m.header, s.key, s.values);
                    return true;
                }
                const f = m.find(s.target) orelse return false;
                var rec = try m.list(f.t).items[f.row].clone(ar);
                rec.attrs = try setAttr(ar, rec.attrs, s.key, s.values);
                return m.put(ar, f.t, f.row, rec);
            },
            .remove_attr => |s| {
                const f = m.find(s.target) orelse return false;
                var rec = try m.list(f.t).items[f.row].clone(ar);
                var kept: std.ArrayList(Attr) = .empty;
                for (rec.attrs) |a| if (!std.mem.eql(u8, a.key, s.key)) try kept.append(ar, a);
                if (kept.items.len == rec.attrs.len) return false;
                rec.attrs = kept.items;
                return m.put(ar, f.t, f.row, rec);
            },
            .reorder => |s| {
                const f = m.find(s.target) orelse return false;
                const recs = m.list(f.t);
                if (!f.t.ordered() or s.to >= recs.items.len) return false;
                const r = recs.orderedRemove(f.row);
                try recs.insert(ar, s.to, r);
                return true;
            },
            .put => unreachable, // the generator makes no puts
        }
    }

    const Found = struct { t: TableId, row: usize };

    fn find(m: *Model, t: doc.Target) ?Found {
        const table = TableId.of(t.kind) orelse return null;
        const recs = m.list(table).items;
        var row: usize = undefined;
        if (t.kind.keyRule() == .position) {
            row = std.fmt.parseInt(usize, t.key, 10) catch return null;
            if (row >= recs.len) return null;
        } else {
            row = for (recs, 0..) |r, i| {
                if (r.fields.len > 0 and std.mem.eql(u8, r.fields[0], t.key)) break i;
            } else return null;
        }
        if (recs[row].kind != t.kind) return null;
        return .{ .t = table, .row = row };
    }

    fn idTaken(m: *Model, id: []const u8) bool {
        for (m.tables) |t| for (t.items) |r| {
            if (r.kind.keyRule() == .id and std.mem.eql(u8, r.fields[0], id)) return true;
        };
        return false;
    }

    fn nameTaken(m: *Model, kind: format.RecordKind, name: []const u8, except: ?usize) bool {
        for (m.list(TableId.of(kind).?).items, 0..) |r, i| {
            if (except != null and except.? == i) continue;
            if (r.kind == kind and std.mem.eql(u8, r.fields[0], name)) return true;
        }
        return false;
    }

    fn put(m: *Model, ar: Allocator, t: TableId, row: usize, rec: RecordBuf) !bool {
        if (rec.kind.keyRule() == .name and m.nameTaken(rec.kind, rec.fields[0], row)) return false;
        if (rec.kind == .inst and rec.findAttr("at") == null) return false;
        if (rec.kind == .inst and rec.findAttr("name") == null) return false;
        m.list(t).items[row] = try normalized(ar, rec);
        return true;
    }
};

fn setAttr(ar: Allocator, attrs: []Attr, key: []const u8, values: []const []const u8) ![]Attr {
    const vals = try doc.record.dupeTexts(ar, values);
    for (attrs) |*a| if (std.mem.eql(u8, a.key, key)) {
        a.values = vals;
        return attrs;
    };
    const out = try ar.alloc(Attr, attrs.len + 1);
    @memcpy(out[0..attrs.len], attrs);
    out[attrs.len] = .{ .key = key, .values = vals };
    return out;
}

fn normalized(ar: Allocator, r: RecordBuf) !RecordBuf {
    if (r.kind != .wire) return r;
    var rec = try r.clone(ar);
    const c = struct {
        fn at(x: *const RecordBuf, i: usize) i32 {
            return format.parseCoord(x.fields[i]) catch 0;
        }
    }.at;
    const a = [2]i32{ c(&rec, 1), c(&rec, 2) };
    const b = [2]i32{ c(&rec, 3), c(&rec, 4) };
    if (b[0] < a[0] or (b[0] == a[0] and b[1] < a[1])) {
        std.mem.swap([]const u8, &rec.fields[1], &rec.fields[3]);
        std.mem.swap([]const u8, &rec.fields[2], &rec.fields[4]);
    }
    return rec;
}
