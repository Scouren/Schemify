//! One cell, bench or interface file as tables (`Document`) and its read API: table columns,
//! lookups by id, records as text, canonical bytes. Format (canonical form) (ranks, kinds)
//! (versions).
//!
//! Only this module writes a document: load and save are in `load.zig`, the row
//! primitives in `rows.zig` (bound here as methods). Which tables have rows is the file
//! kind. `by_id` maps every live id-bearing row; `log` records every row write (see
//! `changes.zig`). A document with `version > format.VERSION` is read-only.
//! Memory: one `gpa` owns the arena, pool, columns, index and log (`deinit`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const strings_mod = @import("strings.zig");
const pool_mod = @import("pool.zig");
const tables = @import("tables.zig");
const schematic = @import("schematic.zig");
const changes = @import("changes.zig");
const record_mod = @import("record.zig");
const load = @import("load.zig");
const rows = @import("rows.zig");

const Strings = strings_mod.Strings;
const Sym = strings_mod.Sym;
const ObjId = strings_mod.ObjId;
const Pool = pool_mod.Pool;
const Span = pool_mod.Span;
const TableId = tables.TableId;
const Loc = tables.Loc;
const RecordBuf = record_mod.RecordBuf;
const FileKind = format.FileKind;
const RecordKind = format.RecordKind;

/// One cell, bench or interface file as tables. Read the columns directly
/// (`doc.instances.items(.x)`); write only through `apply_edits`.
pub const Document = struct {
    kind: FileKind,
    version: u16 = format.VERSION,
    strings: Strings = .{},
    pool: Pool = .{},
    /// Header attribute lines.
    header: Span = .{},
    pins: tables.Pins = .{},
    params: tables.Records = .{},
    impls: tables.Records = .{},
    graphics: tables.Graphics = .{},
    instances: schematic.Instances = .{},
    wires: schematic.Wires = .{},
    labels: schematic.Placed = .{},
    ports: schematic.Placed = .{},
    noconns: schematic.Noconns = .{},
    texts: schematic.Placed = .{},
    shapes: schematic.Shapes = .{},
    constraints: tables.Records = .{},
    waivers: tables.Records = .{},
    doc_blocks: tables.Records = .{},
    bodies: tables.Records = .{},
    corners: tables.Records = .{},
    configs: tables.Records = .{},
    sweeps: tables.Records = .{},
    montecarlos: tables.Records = .{},
    optimizes: tables.Records = .{},
    outputs: tables.Records = .{},
    specs: tables.Records = .{},
    codes: tables.Records = .{},
    eof_comments: std.ArrayList(Sym) = .empty,
    /// Every id-bearing row, for O(1) lookup by id. Never iterated for output.
    by_id: std.AutoHashMapUnmanaged(ObjId, Loc) = .empty,
    /// Every row write since the load.
    log: changes.ChangeLog,
    /// Records of a newer format version this reader does not know (read-only).
    unknown_records: u32 = 0,
    /// The file's own text while the document is read-only, else "": a record this reader does not
    /// know is in it alone.
    newer: []u8 = &.{},
    /// Reused buffers for record views (not document state).
    scratch: pool_mod.Scratch = .{},

    pub const fromFormat = load.fromFormat;
    pub const fromText = load.fromText;
    pub const toFormat = load.toFormat;
    pub const compactDue = load.compactDue;
    pub const compact = load.compact;
    pub const pushRow = rows.pushRow;
    pub const replaceRow = rows.replaceRow;
    pub const insert = rows.insert;
    pub const delete = rows.delete;
    pub const put = rows.put;
    pub const reorder = rows.reorder;
    pub const putHeader = rows.putHeader;
    pub const check = rows.check;
    pub const locate = rows.locate;
    pub const kindAt = rows.kindAt;
    pub const keyOf = rows.keyOf;
    pub const idAt = rows.idAt;
    pub const kindRulesOk = rows.kindRulesOk;
    pub const dangling = rows.dangling;
    pub const wireZero = rows.wireZero;

    /// Creates an empty document of a cell kind at the current version; `origin` comes
    /// from the project's `Origins`.
    pub fn init(kind: FileKind, origin: u64) Document {
        assert(kind == .shprim or kind == .shcomp or kind == .shbench);
        const doc: Document = .{ .kind = kind, .log = .init(origin) };
        assert(!doc.readOnly());
        return doc;
    }

    /// Frees everything the document owns.
    pub fn deinit(doc: *Document, gpa: Allocator) void {
        assert(doc.pool.dead <= doc.pool.size());
        assert(doc.version >= 1);
        doc.strings.deinit(gpa);
        doc.pool.deinit(gpa);
        inline for (TableId.ALL) |t| doc.table(t).deinit(gpa);
        doc.eof_comments.deinit(gpa);
        doc.by_id.deinit(gpa);
        doc.log.deinit(gpa);
        doc.scratch.deinit(gpa);
        gpa.free(doc.newer);
        doc.* = undefined;
    }

    /// Returns a deep copy with a fresh change log (`origin`): a copy is another document.
    pub fn clone(doc: *const Document, gpa: Allocator, origin: u64) Allocator.Error!Document {
        var out: Document = .init(doc.kind, origin);
        errdefer out.deinit(gpa);
        out.version = doc.version;
        out.header = doc.header;
        out.unknown_records = doc.unknown_records;
        out.newer = try gpa.dupe(u8, doc.newer);
        out.strings = try doc.strings.clone(gpa);
        out.pool = try doc.pool.clone(gpa);
        inline for (TableId.ALL) |t| out.table(t).* = try doc.tableConst(t).clone(gpa);
        out.eof_comments = try doc.eof_comments.clone(gpa);
        out.by_id = try doc.by_id.clone(gpa);
        assert(out.by_id.count() == doc.by_id.count());
        assert(out.instances.len == doc.instances.len);
        return out;
    }

    /// Returns table `t`.
    pub fn table(doc: *Document, comptime t: TableId) *tables.Table(t) {
        return &@field(doc, @tagName(t));
    }

    /// Returns table `t` read-only.
    pub fn tableConst(doc: *const Document, comptime t: TableId) *const tables.Table(t) {
        return &@field(doc, @tagName(t));
    }

    /// Where the change log ends now.
    pub fn cursor(doc: *const Document) changes.Cursor {
        assert(doc.log.origin >= 1);
        return doc.log.cursor();
    }

    /// The row writes made since `c`, oldest first (a row may repeat), or null when the log
    /// no longer reaches `c` (another document, more than `LOG_MAX` changes, a
    /// compaction): the consumer rebuilds.
    pub fn changesSince(doc: *const Document, c: changes.Cursor) ?[]const changes.Change {
        const out = doc.log.since(c);
        if (out) |list| for (list) |x| assert(x.row < x.table.capacity());
        return out;
    }

    /// Returns whether edits and saves are refused (a newer format version, `E044`).
    pub fn readOnly(doc: *const Document) bool {
        assert(doc.version >= 1);
        return doc.version > format.VERSION;
    }

    /// Returns the first value of header attribute `key` (e.g. `default`).
    pub fn headerValue(doc: *const Document, key: []const u8) ?[]const u8 {
        assert(key.len > 0);
        const v = doc.pool.findAttr(&doc.strings, doc.header, key) orelse return null;
        if (v.len == 0) return null;
        assert(v[0] != .none);
        return doc.strings.get(v[0]);
    }

    /// Returns every value of header attribute `key` as symbols (empty when absent).
    pub fn headerValues(doc: *const Document, key: []const u8) []const Sym {
        const v = doc.pool.findAttr(&doc.strings, doc.header, key) orelse &.{};
        assert(v.len < pool_mod.POOL_MAX);
        return v;
    }

    /// Returns the row holding the record with id `id`, in any table.
    pub fn findId(doc: *const Document, id: ObjId) ?Loc {
        const loc = doc.by_id.get(id) orelse return null;
        assert(loc.row < doc.tableLen(loc.table));
        return loc;
    }

    /// Returns the number of rows in table `t`.
    pub fn tableLen(doc: *const Document, t: TableId) u32 {
        const n: usize = switch (t) {
            inline else => |ct| doc.tableConst(ct).len,
        };
        assert(n <= t.capacity());
        return @intCast(n);
    }

    /// Returns the record at `loc` as text in `arena` (cold path).
    pub fn record(doc: *const Document, arena: Allocator, loc: Loc) Allocator.Error!RecordBuf {
        assert(loc.row < doc.tableLen(loc.table));
        var sink: pool_mod.BufSink = .{ .arena = arena };
        switch (loc.table) {
            inline else => |ct| try tables.Ops(ct).emit(
                doc.tableConst(ct),
                loc.row,
                &doc.strings,
                &doc.pool,
                &sink,
            ),
        }
        const rec = try sink.finish();
        assert(rec.kind != .header);
        return rec;
    }

    /// Returns the header as a record (no fields, attributes in order).
    pub fn headerRecord(doc: *const Document, arena: Allocator) Allocator.Error!RecordBuf {
        var sink: pool_mod.BufSink = .{ .arena = arena };
        try pool_mod.emitAttrs(doc.header, &doc.strings, &doc.pool, &sink);
        const rec = try sink.finish();
        assert(rec.kind == .header);
        assert(rec.attrs.len == doc.header.len);
        return rec;
    }

    /// Returns the canonical file bytes, owned by `gpa`; of a read-only document the bytes read.
    pub fn canonical(doc: *const Document, gpa: Allocator) Allocator.Error![]u8 {
        if (doc.readOnly()) return gpa.dupe(u8, doc.newer);
        var fd = try doc.toFormat(gpa);
        defer fd.deinit(gpa);
        assert(fd.fileKind() == doc.kind);
        const text = try format.write(gpa, &fd);
        assert(std.mem.startsWith(u8, text, "schemify "));
        return text;
    }
};

/// `format.freshId`'s collision probe: whether `doc` already holds an id with this text.
pub const Taken = struct {
    doc: *const Document,

    /// Returns whether `text` is the id of a live row.
    pub fn isTaken(t: Taken, text: []const u8) bool {
        const id = ObjId.find(text, &t.doc.strings) orelse return false;
        assert(id != .none);
        return t.doc.by_id.contains(id);
    }
};
