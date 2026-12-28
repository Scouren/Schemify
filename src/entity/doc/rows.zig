//! Validated records -> row writes on a document (insert, delete, put, reorder), each logged to the
//! change log and the id index; plus record lookups and the whole-document rules a transaction
//! checks at its end. Edits (`E040`-`E043`) (kind rules `E025`, keys). Exactly which writes each
//! primitive logs: doc.md
//!
//! Failure: a code error leaves the document unchanged. Allocation failure leaves every
//! invariant intact (columns in step, index and log consistent with the rows) but may
//! leave a row written without its log entry; the caller treats OOM as fatal to the edit.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const text_mod = @import("../text/text.zig");
const document = @import("document.zig");
const tables = @import("tables.zig");
const record = @import("record.zig");
const strings_mod = @import("strings.zig");
const pool_mod = @import("pool.zig");
const code_mod = @import("code.zig");
const Document = document.Document;
const TableId = tables.TableId;
const Loc = tables.Loc;
const RecordBuf = record.RecordBuf;
const RecordKind = format.RecordKind;
const ObjId = strings_mod.ObjId;
const Sym = strings_mod.Sym;
const Write = @import("changes.zig").Write;

/// What a row primitive may fail with: a code, or allocation failure.
pub const Error = Allocator.Error || code_mod.CodeError;

/// An in-file reference whose target does not exist (`E042`). Orders by kind, then key,
/// then target text; texts live in the caller's arena.
pub const Dangling = struct {
    /// Kind of the referencing record (`.header` for the header's `default`).
    kind: RecordKind,
    /// Key of the referencing record (empty for the header).
    key: []const u8,
    /// The text that names no record.
    target: []const u8,

    /// Total order: kind (declaration order), key, target (bytewise).
    pub fn lessThan(_: void, a: Dangling, b: Dangling) bool {
        return order(a, b) == .lt;
    }

    /// Compares two entries.
    pub fn order(a: Dangling, b: Dangling) std.math.Order {
        if (a.kind != b.kind) return std.math.order(@backingInt(a.kind), @backingInt(b.kind));
        const k = std.mem.order(u8, a.key, b.key);
        if (k != .eq) return k;
        return std.mem.order(u8, a.target, b.target);
    }
};

/// Appends a validated record to table `t` and indexes its id (first occurrence wins).
/// Logs nothing. Asserts the table has room.
pub fn pushRow(
    doc: *Document,
    gpa: Allocator,
    t: TableId,
    rec: *const pool_mod.RecView,
) Allocator.Error!Loc {
    const row = switch (t) {
        inline else => |ct| blk: {
            const tab = doc.table(ct);
            try tables.Ops(ct).push(tab, gpa, rec, &doc.strings, &doc.pool);
            break :blk tab.len - 1;
        },
    };
    assert(row < t.capacity());
    const loc = Loc.at(t, @intCast(row));
    const id = doc.idAt(loc);
    if (id != .none) {
        const gop = try doc.by_id.getOrPut(gpa, id);
        if (!gop.found_existing) gop.value_ptr.* = loc;
    }
    assert(doc.tableLen(t) == row + 1);
    return loc;
}

/// Replaces a row: push the new one, then swap it into place (no other row moves).
pub fn replaceRow(
    doc: *Document,
    gpa: Allocator,
    loc: Loc,
    rec: *const RecordBuf,
) Allocator.Error!void {
    const t = loc.table;
    assert(loc.row < doc.tableLen(t));
    assert(TableId.of(rec.kind).? == t);
    try doc.log.rows.ensureUnusedCapacity(gpa, 2);
    try doc.scratch.fillBuf(gpa, rec);
    const len = doc.tableLen(t);
    const view = doc.scratch.view(rec.kind);
    switch (t) {
        inline else => |ct| {
            const tab = doc.table(ct);
            try tables.Ops(ct).push(tab, gpa, &view, &doc.strings, &doc.pool);
        },
    }
    const old_id = unindex(doc, loc);
    switch (t) {
        inline else => |ct| doc.table(ct).swapRemove(loc.row),
    }
    assert(doc.tableLen(t) == len);
    try reindex(doc, gpa, t, loc.row, loc.row + 1, .content);
    const new_id = doc.idAt(loc);
    if (old_id != new_id and old_id != .none) try doc.log.push(gpa, t, .deleted, loc.row, old_id);
}

/// Inserts a validated record at row `at` of an ordered table (default: after the last
/// row of its kind), anywhere in an unordered one. `E041` id taken, `E024` name taken,
/// `E043` position out of range, position on an unordered table, or table full.
pub fn insert(doc: *Document, gpa: Allocator, rec: *const RecordBuf, at: ?u32) Error!Loc {
    const t = TableId.of(rec.kind).?; // validated records have a table
    try checkKeyFree(doc, rec, null);
    const len = doc.tableLen(t);
    if (len >= t.capacity()) return error.E043;
    const pos: u32 = if (at) |p| blk: {
        if (!t.ordered() or p > len) return error.E043;
        break :blk p;
    } else if (t.ordered()) defaultPosition(doc, t, rec.kind) else len;
    try doc.scratch.fillBuf(gpa, rec);
    const view = doc.scratch.view(rec.kind);
    var loc = try pushRow(doc, gpa, t, &view);
    if (pos != len) {
        try moveRows(doc, gpa, t, len, pos);
        loc.row = pos;
    }
    try doc.log.push(gpa, t, .content, loc.row, doc.idAt(loc));
    assert(doc.kindAt(loc) == rec.kind);
    assert(doc.tableLen(t) == len + 1);
    return loc;
}

/// Deletes the row at `loc`: ordered tables shift, unordered ones swap the last row in.
pub fn delete(doc: *Document, gpa: Allocator, loc: Loc) Allocator.Error!void {
    const t = loc.table;
    const len = doc.tableLen(t);
    assert(loc.row < len);
    try doc.log.rows.ensureUnusedCapacity(gpa, 1);
    const id = unindex(doc, loc);
    try doc.log.push(gpa, t, .deleted, loc.row, id);
    if (t.ordered()) {
        switch (t) {
            inline else => |ct| doc.table(ct).orderedRemove(loc.row),
        }
        try reindex(doc, gpa, t, loc.row, len - 1, .moved);
    } else {
        switch (t) {
            inline else => |ct| doc.table(ct).swapRemove(loc.row),
        }
        try reindex(doc, gpa, t, loc.row, @min(loc.row + 1, len - 1), .moved);
    }
    assert(doc.tableLen(t) == len - 1);
}

/// Replaces the row at `loc` with a validated record of the same table, keeping its
/// position. `E041`/`E024` key held by another record; `E043` record of another table.
pub fn put(doc: *Document, gpa: Allocator, loc: Loc, rec: *const RecordBuf) Error!Loc {
    if (TableId.of(rec.kind) != loc.table) return error.E043;
    try checkKeyFree(doc, rec, loc);
    const len = doc.tableLen(loc.table);
    assert(loc.row < len);
    try replaceRow(doc, gpa, loc, rec);
    assert(doc.kindAt(loc) == rec.kind);
    assert(doc.tableLen(loc.table) == len);
    return loc;
}

/// Moves the row at `loc` to row `to` of its ordered table (`E043` otherwise).
pub fn reorder(doc: *Document, gpa: Allocator, loc: Loc, to: u32) Error!Loc {
    const len = doc.tableLen(loc.table);
    if (!loc.table.ordered() or to >= len) return error.E043;
    const kind = doc.kindAt(loc);
    try moveRows(doc, gpa, loc.table, loc.row, to);
    const moved = Loc.at(loc.table, to);
    assert(doc.tableLen(loc.table) == len);
    assert(doc.kindAt(moved) == kind);
    return moved;
}

/// Replaces the header's attribute lines with those of a validated header record.
pub fn putHeader(doc: *Document, gpa: Allocator, rec: *const RecordBuf) Allocator.Error!void {
    assert(rec.kind == .header);
    assert(rec.verbatim.len == 0);
    assert(rec.comments.len == 0);
    try doc.scratch.fillBuf(gpa, rec);
    const view = doc.scratch.view(.header);
    const span = try doc.pool.pushAttrs(gpa, &view, &.{}, &doc.strings);
    doc.pool.orphan(doc.header, 0);
    doc.header = span;
    assert(doc.header.len == rec.attrs.len);
}

/// Validates a record for this document's file kind (see `checkRecord`).
pub fn check(doc: *const Document, rec: *const RecordBuf) code_mod.CodeError!void {
    if (record.checkRecord(rec, doc.kind)) |e| return e.code.toError();
    assert(rec.kind != .unknown);
}

/// Finds a record by kind and key: id text, name, or draw-order index for graphics.
/// The header is not a table row.
pub fn locate(doc: *const Document, kind: RecordKind, key: []const u8) ?Loc {
    const t = TableId.of(kind) orelse return null;
    assert(kind != .header);
    const loc: Loc = switch (kind.keyRule()) {
        .id => blk: {
            const id = ObjId.find(key, &doc.strings) orelse return null;
            const l = doc.findId(id) orelse return null;
            if (l.table != t) return null;
            break :blk l;
        },
        .name => blk: {
            const name = doc.strings.find(key) orelse return null;
            break :blk findName(doc, t, kind, name) orelse return null;
        },
        .position => blk: {
            const row = parseDigits(key) orelse return null;
            if (row >= doc.graphics.len) return null;
            break :blk Loc.at(t, row);
        },
        .header, .type_name => return null,
    };
    if (doc.kindAt(loc) != kind) return null;
    assert(loc.table == t);
    return loc;
}

/// Returns the record kind at `loc`.
pub fn kindAt(doc: *const Document, loc: Loc) RecordKind {
    assert(loc.row < doc.tableLen(loc.table));
    return switch (loc.table) {
        inline else => |ct| tables.Ops(ct).kindAt(doc.tableConst(ct), loc.row),
    };
}

/// Returns the id at `loc`, or `.none` for a table without ids.
pub fn idAt(doc: *const Document, loc: Loc) ObjId {
    assert(loc.row < doc.tableLen(loc.table));
    return switch (loc.table) {
        inline else => |ct| tables.Ops(ct).idAt(doc.tableConst(ct), loc.row, &doc.strings),
    };
}

/// Returns the key text addressing `loc` in op text (id, name or graphic index), in `arena`.
pub fn keyOf(doc: *const Document, arena: Allocator, loc: Loc) Allocator.Error![]const u8 {
    assert(loc.row < doc.tableLen(loc.table));
    const rule = doc.kindAt(loc).keyRule();
    const key: []const u8 = switch (rule) {
        .id => try doc.idAt(loc).dupe(arena, &doc.strings),
        .name => try arena.dupe(u8, doc.strings.get(nameAt(doc, loc))),
        .position => try std.fmt.allocPrint(arena, "{d}", .{loc.row}),
        .header, .type_name => unreachable, // rows are id, name or position keyed
    };
    assert(key.len > 0 or rule == .name);
    return key;
}

/// Spec kind rules (`E025`), the reader's rules, so a passing document parses.
pub fn kindRulesOk(doc: *const Document) bool {
    const impls = doc.impls.len;
    var schematic: usize = 0;
    for (doc.impls.items(.fields)) |f| {
        if (std.mem.eql(u8, doc.strings.get(f[1]), "schematic")) schematic += 1;
    }
    assert(schematic <= impls);
    assert(doc.kind != .shbench or impls == 0);
    const ok = switch (doc.kind) {
        .shprim => doc.pins.len >= 1 and impls >= 1 and schematic == 0,
        .shcomp => schematic == 1,
        .shbench => true,
        else => unreachable, // documents are cell files
    };
    const cell = doc.kind == .shprim or doc.kind == .shcomp;
    return ok and !(cell and impls > 1 and doc.headerValue("default") == null);
}

/// In-file references whose target does not exist (`E042`): `waive` -> instance id,
/// constraint `member` -> any id, `body` -> impl name, `spec` -> output name, header
/// `default` -> impl name. Sorted; texts in `arena`.
pub fn dangling(doc: *const Document, arena: Allocator) Allocator.Error![]Dangling {
    // tidy: allow(missing-reserve) dangling references: few, count not known up front
    var out: std.ArrayList(Dangling) = .empty;
    const s = &doc.strings;
    for (doc.waivers.items(.fields)) |f| {
        const target = s.get(f[1]);
        const l = idRow(doc, target);
        if (l == null or l.?.table != .instances) {
            try out.append(arena, try dang(arena, .waive, s.get(f[0]), target));
        }
    }
    const member = s.find("member");
    for (doc.constraints.items(.fields), doc.constraints.items(.attrs)) |f, sp| {
        for (sp.start..sp.end()) |a| {
            if (member == null or doc.pool.attr_key.items[a] != member.?) continue;
            const vals = doc.pool.values(@intCast(a));
            const target = if (vals.len > 0) s.get(vals[0]) else "";
            if (idRow(doc, target) == null) try out.append(
                arena,
                try dang(arena, .constraint, s.get(f[0]), target),
            );
        }
    }
    const pairs = [_]struct { t: *const tables.Records, kind: RecordKind, named: RecordKind }{
        .{ .t = &doc.bodies, .kind = .body, .named = .impl },
        .{ .t = &doc.specs, .kind = .spec, .named = .output },
    };
    for (pairs) |p| {
        for (p.t.items(.fields)) |f| {
            const name = s.get(f[0]);
            if (locate(doc, p.named, name) == null) try out.append(
                arena,
                try dang(arena, p.kind, name, name),
            );
        }
    }
    if (doc.headerValue("default")) |d| {
        if (locate(doc, .impl, d) == null) try out.append(arena, try dang(arena, .header, "", d));
    }
    std.mem.sort(Dangling, out.items, {}, Dangling.lessThan);
    for (out.items) |x| assert(x.kind != .unknown);
    const bound = doc.waivers.len + doc.pool.attr_key.items.len +
        doc.bodies.len + doc.specs.len + 1;
    assert(out.items.len <= bound);
    return out.items;
}

/// Returns whether the wire at `loc` has equal endpoints (`E026`).
pub fn wireZero(doc: *const Document, loc: Loc) bool {
    assert(loc.table == .wires);
    assert(loc.row < doc.wires.len);
    const w = doc.wires.get(loc.row);
    return w.x1 == w.x2 and w.y1 == w.y2;
}

fn dang(
    arena: Allocator,
    kind: RecordKind,
    key: []const u8,
    target: []const u8,
) Allocator.Error!Dangling {
    assert(key.len < 1 << 30);
    const d: Dangling = .{
        .kind = kind,
        .key = try arena.dupe(u8, key),
        .target = try arena.dupe(u8, target),
    };
    assert(d.target.len == target.len);
    return d;
}

fn idRow(doc: *const Document, text: []const u8) ?Loc {
    const id = ObjId.find(text, &doc.strings) orelse return null;
    assert(id != .none);
    return doc.findId(id);
}

fn nameAt(doc: *const Document, loc: Loc) Sym {
    assert(loc.row < doc.tableLen(loc.table));
    return switch (loc.table) {
        inline else => |ct| tables.Ops(ct).nameAt(doc.tableConst(ct), loc.row),
    };
}

fn findName(doc: *const Document, t: TableId, kind: RecordKind, name: Sym) ?Loc {
    assert(name != .none);
    switch (t) {
        inline else => |ct| {
            const tab = doc.tableConst(ct);
            const O = tables.Ops(ct);
            assert(tab.len == doc.tableLen(t));
            for (0..tab.len) |r| {
                if (O.nameAt(tab, r) == name and O.kindAt(tab, r) == kind) return Loc.at(
                    t,
                    @intCast(r),
                );
            }
        },
    }
    return null;
}

/// Row number as Rust's `u32::from_str` reads it (optional `+`, digits only).
fn parseDigits(key: []const u8) ?u32 {
    assert(key.len < 1 << 30);
    const v = text_mod.int.parse(u32, key, 10) catch return null;
    assert(v <= std.math.maxInt(u32));
    return v;
}

/// Drops the id index entry of the row at `loc` (when it points there) and counts the
/// row's pool entries as garbage. Returns the row's id.
fn unindex(doc: *Document, loc: Loc) ObjId {
    assert(loc.row < doc.tableLen(loc.table));
    const id = doc.idAt(loc);
    if (id != .none) {
        if (doc.by_id.get(id)) |l| {
            if (l.eql(loc)) _ = doc.by_id.remove(id);
        }
    }
    const own = switch (loc.table) {
        inline else => |ct| tables.Ops(ct).owned(doc.tableConst(ct), loc.row),
    };
    doc.pool.orphan(own.attrs, own.others);
    assert(id == .none or doc.by_id.get(id) == null or !doc.by_id.get(id).?.eql(loc));
    return id;
}

fn defaultPosition(doc: *const Document, t: TableId, kind: RecordKind) u32 {
    assert(t.ordered());
    assert(TableId.of(kind).? == t);
    var r = doc.tableLen(t);
    while (r > 0) : (r -= 1) {
        if (doc.kindAt(Loc.at(t, r - 1)) == kind) return r;
    }
    return doc.tableLen(t);
}

fn moveRows(doc: *Document, gpa: Allocator, t: TableId, from: u32, to: u32) Allocator.Error!void {
    const len = doc.tableLen(t);
    assert(t.ordered());
    assert(from < len);
    assert(to < len);
    if (from == to) return;
    switch (t) {
        inline else => |ct| tables.moveRow(tables.Ops(ct).Row, doc.table(ct), from, to),
    }
    try reindex(doc, gpa, t, @min(from, to), @max(from, to) + 1, .moved);
    assert(doc.tableLen(t) == len);
}

/// Re-points `by_id` at rows `start..end` after they were written (`what`), logging each.
fn reindex(
    doc: *Document,
    gpa: Allocator,
    t: TableId,
    start: u32,
    end: u32,
    what: Write,
) Allocator.Error!void {
    const len = doc.tableLen(t);
    assert(start <= end);
    assert(start <= len);
    try doc.log.rows.ensureUnusedCapacity(gpa, @min(end, len) -| start);
    for (start..@min(end, len)) |r| {
        const loc = Loc.at(t, @intCast(r));
        const id = doc.idAt(loc);
        try doc.log.push(gpa, t, what, loc.row, id);
        // tidy: allow(allocation-in-loop) the id index grows with the rows it maps
        if (id != .none) try doc.by_id.put(gpa, id, loc);
    }
}

/// Fails when `rec`'s id or name is held by a record other than `own`.
fn checkKeyFree(doc: *const Document, rec: *const RecordBuf, own: ?Loc) code_mod.CodeError!void {
    assert(own == null or TableId.of(rec.kind).? == own.?.table);
    const rule = rec.kind.keyRule();
    assert(rule == .position or rec.fields.len > 0);
    const key = if (rec.fields.len > 0) rec.fields[0] else "";
    const held: ?Loc = switch (rule) {
        .id => idRow(doc, key),
        .name => locate(doc, rec.kind, key),
        else => null,
    };
    const taken = if (held) |h| own == null or !h.eql(own.?) else false;
    if (taken) return if (rule == .id) error.E041 else error.E024;
}
