//! Per-row variable-length data of one document (`Pool`: attribute lines, verbatim lines,
//! comments, graphic coordinates), plus the two row shapes that cross it: a borrowed
//! record going in (`RecView`, from a format document or a `RecordBuf`, built by `Scratch`)
//! and a record coming out (a sink: `FormatSink` for saves, `BufSink` for `RecordBuf`s).
//!
//! Copy on write: edits never write into an existing span; a replaced row appends fresh
//! runs and its old entries become garbage counted in `dead` (a compaction renumbers all
//! spans). Capacity `POOL_MAX` entries per column (asserted). On allocation failure a push
//! leaves the columns in step (whole lines are appended or none).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const strings_mod = @import("strings.zig");
const record = @import("record.zig");
const Strings = strings_mod.Strings;
const Sym = strings_mod.Sym;
const ObjId = strings_mod.ObjId;
const RecordKind = format.RecordKind;
const RecordBuf = record.RecordBuf;

/// Pool capacity per column.
pub const POOL_MAX: usize = 1 << 28;

/// A run of pool entries owned by one row.
pub const Span = extern struct {
    start: u32 = 0,
    len: u32 = 0,

    /// Returns the end offset.
    pub fn end(s: Span) u32 {
        assert(s.start <= std.math.maxInt(u32) - s.len);
        return s.start + s.len;
    }
};

comptime {
    assert(@sizeOf(Span) == 8);
}

/// Per-row variable-length data, shared by every table of a document.
pub const Pool = struct {
    /// Attribute line keys.
    attr_key: std.ArrayList(Sym) = .empty,
    /// Attribute line values as spans into `vals`; parallel to `attr_key`.
    attr_vals: std.ArrayList(Span) = .empty,
    vals: std.ArrayList(Sym) = .empty,
    /// Verbatim lines and comments.
    lines: std.ArrayList(Sym) = .empty,
    /// Coordinates (milli-units).
    coords: std.ArrayList(i32) = .empty,
    /// Entries orphaned by removed or replaced rows.
    dead: u32 = 0,

    /// Frees the columns.
    pub fn deinit(p: *Pool, gpa: Allocator) void {
        assert(p.attr_key.items.len == p.attr_vals.items.len);
        p.attr_key.deinit(gpa);
        p.attr_vals.deinit(gpa);
        p.vals.deinit(gpa);
        p.lines.deinit(gpa);
        p.coords.deinit(gpa);
        p.* = undefined;
    }

    /// Returns a deep copy.
    pub fn clone(p: *const Pool, gpa: Allocator) Allocator.Error!Pool {
        var out: Pool = .{ .dead = p.dead };
        errdefer out.deinit(gpa);
        assert(p.attr_key.items.len == p.attr_vals.items.len);
        out.attr_key = try p.attr_key.clone(gpa);
        out.attr_vals = try p.attr_vals.clone(gpa);
        out.vals = try p.vals.clone(gpa);
        out.lines = try p.lines.clone(gpa);
        out.coords = try p.coords.clone(gpa);
        assert(out.size() == p.size());
        return out;
    }

    /// Returns the values of attribute line `a`.
    pub fn values(p: *const Pool, a: u32) []const Sym {
        assert(a < p.attr_vals.items.len);
        const s = p.attr_vals.items[a];
        return p.vals.items[s.start..s.end()];
    }

    /// Returns the values of the first attribute line of `span` whose key is `key`.
    pub fn findAttr(
        p: *const Pool,
        strings: *const Strings,
        span: Span,
        key: []const u8,
    ) ?[]const Sym {
        assert(span.end() <= p.attr_key.items.len);
        assert(key.len > 0);
        const k = strings.find(key) orelse return null;
        for (span.start..span.end()) |a| {
            if (p.attr_key.items[a] == k) return p.values(@intCast(a));
        }
        return null;
    }

    /// Appends the attribute lines of `rec` whose keys are not in `skip`.
    pub fn pushAttrs(
        p: *Pool,
        gpa: Allocator,
        rec: *const RecView,
        skip: []const []const u8,
        strings: *Strings,
    ) Allocator.Error!Span {
        assert(rec.vals.len == rec.val_milli.len);
        const start = p.attr_key.items.len;
        try p.attr_key.ensureUnusedCapacity(gpa, rec.attrs.len);
        try p.attr_vals.ensureUnusedCapacity(gpa, rec.attrs.len);
        try p.vals.ensureUnusedCapacity(gpa, rec.vals.len);
        for (rec.attrs) |line| {
            if (inList(skip, line.key)) continue;
            const vstart = p.vals.items.len;
            for (rec.vals[line.start..line.end]) |v| p.vals.appendAssumeCapacity(try strings.intern(
                gpa,
                v,
            ));
            const key = try strings.intern(gpa, line.key);
            p.attr_key.appendAssumeCapacity(key);
            p.attr_vals.appendAssumeCapacity(makeSpan(vstart, p.vals.items.len));
        }
        assert(p.attr_key.items.len < POOL_MAX);
        assert(p.vals.items.len < POOL_MAX);
        assert(p.attr_key.items.len == p.attr_vals.items.len);
        return makeSpan(start, p.attr_key.items.len);
    }

    /// Appends lines (verbatim or comments).
    pub fn pushLines(
        p: *Pool,
        gpa: Allocator,
        lines: []const []const u8,
        strings: *Strings,
    ) Allocator.Error!Span {
        const start = p.lines.items.len;
        try p.lines.ensureUnusedCapacity(gpa, lines.len);
        for (lines) |l| p.lines.appendAssumeCapacity(try strings.intern(gpa, l));
        assert(p.lines.items.len < POOL_MAX);
        const out = makeSpan(start, p.lines.items.len);
        assert(out.len == lines.len);
        return out;
    }

    /// Appends coordinates.
    pub fn pushCoords(p: *Pool, gpa: Allocator, milli: []const i32) Allocator.Error!Span {
        const start = p.coords.items.len;
        try p.coords.appendSlice(gpa, milli);
        assert(p.coords.items.len < POOL_MAX);
        const out = makeSpan(start, p.coords.items.len);
        assert(out.len == milli.len);
        return out;
    }

    /// Counts the entries a removed row leaves behind: its attribute lines with their
    /// values, plus `others` (comments, verbatim lines, coordinates).
    pub fn orphan(p: *Pool, attrs: Span, others: u32) void {
        assert(attrs.end() <= p.attr_key.items.len);
        var n: u32 = attrs.len +| others;
        for (attrs.start..attrs.end()) |a| n +|= p.attr_vals.items[a].len;
        p.dead +|= n;
        assert(p.dead <= p.size());
    }

    /// Returns the number of live-or-dead entries, the denominator for compaction.
    pub fn size(p: *const Pool) usize {
        assert(p.attr_key.items.len == p.attr_vals.items.len);
        return p.attr_key.items.len + p.vals.items.len + p.lines.items.len + p.coords.items.len;
    }
};

/// One attribute line of a `RecView`: its key and its values' range in `vals`.
const AttrLine = struct { key: []const u8, start: u32, end: u32 };

/// The values of one attribute line and their milli-units (in step).
const AttrValues = struct { texts: []const []const u8, milli: []const i32 };

/// A borrowed record from a format document or a `RecordBuf`, so one push path serves
/// load and edits without per-record allocation.
pub const RecView = struct {
    kind: RecordKind,
    fields: []const []const u8,
    /// Milli-units of each field: a coordinate slot's value, 0 or unspecified elsewhere.
    field_milli: []const i32,
    attrs: []const AttrLine,
    vals: []const []const u8,
    val_milli: []const i32,
    verbatim: []const []const u8,
    comments: []const []const u8,

    /// The values of attribute `key` and their milli-units.
    pub fn attr(v: *const RecView, key: []const u8) ?AttrValues {
        assert(v.vals.len == v.val_milli.len);
        for (v.attrs) |line| {
            if (!std.mem.eql(u8, line.key, key)) continue;
            const out: AttrValues = .{
                .texts = v.vals[line.start..line.end],
                .milli = v.val_milli[line.start..line.end],
            };
            assert(out.texts.len == out.milli.len);
            return out;
        }
        return null;
    }
};

/// Reusable buffers that build a `RecView`.
pub const Scratch = struct {
    fields: std.ArrayList([]const u8) = .empty,
    field_milli: std.ArrayList(i32) = .empty,
    attrs: std.ArrayList(AttrLine) = .empty,
    vals: std.ArrayList([]const u8) = .empty,
    val_milli: std.ArrayList(i32) = .empty,
    verbatim: std.ArrayList([]const u8) = .empty,
    comments: std.ArrayList([]const u8) = .empty,

    /// Frees the buffers.
    pub fn deinit(s: *Scratch, gpa: Allocator) void {
        // Not in step after an allocation failure mid-fill: nothing to check.
        assert(s.attrs.items.len <= s.attrs.capacity);
        inline for (@typeInfo(Scratch).@"struct".field_names) |n| @field(s, n).deinit(gpa);
        s.* = undefined;
    }

    /// Fills from record `r` of a format document (coordinates parsed once, by format).
    pub fn fillFormat(
        s: *Scratch,
        gpa: Allocator,
        doc: *const format.Document,
        r: u32,
    ) Allocator.Error!void {
        s.clear();
        const f = doc.fieldTexts(r);
        try s.fields.ensureUnusedCapacity(gpa, f.len());
        for (0..f.len()) |i| s.fields.appendAssumeCapacity(f.get(i));
        try s.field_milli.appendSlice(gpa, doc.fieldCoords(r));
        const range = doc.attrs(r);
        for (range.start..range.end) |a| {
            const ai: u32 = @intCast(a);
            const start: u32 = @intCast(s.vals.items.len);
            const v = doc.attrValues(ai);
            try s.vals.ensureUnusedCapacity(gpa, v.len());
            for (0..v.len()) |i| s.vals.appendAssumeCapacity(v.get(i));
            // tidy: allow(allocation-in-loop) reused scratch keeps its capacity
            try s.val_milli.appendSlice(gpa, doc.valueCoords(ai));
            const end: u32 = @intCast(s.vals.items.len);
            // tidy: allow(allocation-in-loop) reused scratch keeps its capacity
            try s.attrs.append(gpa, .{ .key = doc.attrKey(ai), .start = start, .end = end });
        }
        const vb = doc.verbatimTexts(r);
        try s.verbatim.ensureUnusedCapacity(gpa, vb.len());
        for (0..vb.len()) |i| s.verbatim.appendAssumeCapacity(vb.get(i));
        const cm = doc.commentTexts(r);
        try s.comments.ensureUnusedCapacity(gpa, cm.len());
        for (0..cm.len()) |i| s.comments.appendAssumeCapacity(cm.get(i));
        assert(s.fields.items.len == s.field_milli.items.len);
        assert(s.vals.items.len == s.val_milli.items.len);
    }

    /// Fills from a validated `RecordBuf` (the edit path: coordinates parsed here).
    pub fn fillBuf(s: *Scratch, gpa: Allocator, rec: *const RecordBuf) Allocator.Error!void {
        s.clear();
        try s.fields.appendSlice(gpa, rec.fields);
        try s.field_milli.ensureUnusedCapacity(gpa, rec.fields.len);
        for (rec.fields) |t| s.field_milli.appendAssumeCapacity(milliOf(t));
        try s.attrs.ensureUnusedCapacity(gpa, rec.attrs.len);
        for (rec.attrs) |a| {
            const start: u32 = @intCast(s.vals.items.len);
            // tidy: allow(allocation-in-loop) reused scratch keeps its capacity
            try s.vals.appendSlice(gpa, a.values);
            try s.val_milli.ensureUnusedCapacity(gpa, a.values.len);
            for (a.values) |t| s.val_milli.appendAssumeCapacity(milliOf(t));
            const end: u32 = @intCast(s.vals.items.len);
            s.attrs.appendAssumeCapacity(.{ .key = a.key, .start = start, .end = end });
        }
        try s.verbatim.appendSlice(gpa, rec.verbatim);
        try s.comments.appendSlice(gpa, rec.comments);
        assert(s.fields.items.len == s.field_milli.items.len);
        assert(s.vals.items.len == s.val_milli.items.len);
    }

    /// Returns the view of what was filled.
    pub fn view(s: *const Scratch, kind: RecordKind) RecView {
        assert(s.fields.items.len == s.field_milli.items.len);
        assert(s.vals.items.len == s.val_milli.items.len);
        return .{
            .kind = kind,
            .fields = s.fields.items,
            .field_milli = s.field_milli.items,
            .attrs = s.attrs.items,
            .vals = s.vals.items,
            .val_milli = s.val_milli.items,
            .verbatim = s.verbatim.items,
            .comments = s.comments.items,
        };
    }

    fn clear(s: *Scratch) void {
        inline for (@typeInfo(Scratch).@"struct".field_names) |n| {
            @field(s, n).clearRetainingCapacity();
        }
        assert(s.fields.items.len == 0);
        assert(s.vals.items.len == 0);
    }
};

/// The save sink: the format document being built.
pub const FormatSink = struct {
    doc: *format.Document,
    gpa: Allocator,

    /// Starts a record.
    pub fn begin(s: FormatSink, kind: RecordKind) Allocator.Error!void {
        assert(kind != .header);
        _ = try s.doc.beginRecord(s.gpa, kind);
    }
    /// Pushes a field.
    pub fn field(s: FormatSink, text: []const u8) Allocator.Error!void {
        assert(text.len < 1 << 31);
        try s.doc.pushField(s.gpa, text);
    }
    /// Pushes an attribute key.
    pub fn attr(s: FormatSink, key: []const u8) Allocator.Error!void {
        assert(format.isWord(key));
        _ = try s.doc.pushAttr(s.gpa, key);
    }
    /// Pushes a value of the last attribute.
    pub fn value(s: FormatSink, text: []const u8) Allocator.Error!void {
        assert(text.len < 1 << 31);
        try s.doc.pushValue(s.gpa, text);
    }
    /// Pushes a verbatim line.
    pub fn verbatim(s: FormatSink, line: []const u8) Allocator.Error!void {
        assert(line.len < 1 << 31);
        try s.doc.pushVerbatim(s.gpa, line);
    }
    /// Pushes a comment.
    pub fn comment(s: FormatSink, line: []const u8) Allocator.Error!void {
        assert(line.len < 1 << 31);
        try s.doc.pushComment(s.gpa, line);
    }
    /// Pushes a coordinate field.
    pub fn coord(s: FormatSink, milli: i32) Allocator.Error!void {
        assert(s.doc.recordCount() > 1);
        try s.doc.pushFieldCoord(s.gpa, milli);
    }
    /// Pushes a coordinate value.
    pub fn coordValue(s: FormatSink, milli: i32) Allocator.Error!void {
        assert(s.doc.recordCount() > 1);
        try s.doc.pushValueCoord(s.gpa, milli);
    }
    /// Pushes an id field.
    pub fn id(s: FormatSink, oid: ObjId, strings: *const Strings) Allocator.Error!void {
        var buf: [13]u8 = undefined;
        const t = oid.str(strings, &buf);
        assert(format.isId(t));
        try s.doc.pushField(s.gpa, t);
    }
};

/// The record sink: builds one `RecordBuf` in `arena` (`finish` hands it out).
pub const BufSink = struct {
    arena: Allocator,
    kind: RecordKind = .header,
    fields: std.ArrayList([]const u8) = .empty,
    keys: std.ArrayList([]const u8) = .empty,
    /// Start of each attribute's values in `vals`.
    starts: std.ArrayList(u32) = .empty,
    vals: std.ArrayList([]const u8) = .empty,
    verbatims: std.ArrayList([]const u8) = .empty,
    comments: std.ArrayList([]const u8) = .empty,

    /// Starts the record (once).
    pub fn begin(s: *BufSink, kind: RecordKind) Allocator.Error!void {
        assert(kind != .unknown);
        assert(s.fields.items.len == 0);
        s.kind = kind;
    }
    /// Appends a field (copied).
    pub fn field(s: *BufSink, text: []const u8) Allocator.Error!void {
        assert(text.len < 1 << 31);
        try s.fields.append(s.arena, try s.arena.dupe(u8, text));
    }
    /// Appends an attribute key.
    pub fn attr(s: *BufSink, key: []const u8) Allocator.Error!void {
        assert(key.len > 0);
        try s.keys.append(s.arena, try s.arena.dupe(u8, key));
        try s.starts.append(s.arena, @intCast(s.vals.items.len));
    }
    /// Appends a value of the last attribute.
    pub fn value(s: *BufSink, text: []const u8) Allocator.Error!void {
        assert(s.keys.items.len > 0);
        try s.vals.append(s.arena, try s.arena.dupe(u8, text));
    }
    /// Appends a verbatim line.
    pub fn verbatim(s: *BufSink, line: []const u8) Allocator.Error!void {
        assert(line.len < 1 << 31);
        try s.verbatims.append(s.arena, try s.arena.dupe(u8, line));
    }
    /// Appends a comment.
    pub fn comment(s: *BufSink, line: []const u8) Allocator.Error!void {
        assert(line.len < 1 << 31);
        try s.comments.append(s.arena, try s.arena.dupe(u8, line));
    }
    /// Appends a coordinate field as its shortest decimal.
    pub fn coord(s: *BufSink, milli: i32) Allocator.Error!void {
        var buf: [12]u8 = undefined;
        const t = format.formatCoord(milli, &buf);
        assert(milliOf(t) == milli);
        try s.field(t);
    }
    /// Appends a coordinate value as its shortest decimal.
    pub fn coordValue(s: *BufSink, milli: i32) Allocator.Error!void {
        var buf: [12]u8 = undefined;
        const t = format.formatCoord(milli, &buf);
        assert(t.len > 0);
        try s.value(t);
    }
    /// Appends an id field.
    pub fn id(s: *BufSink, oid: ObjId, strings: *const Strings) Allocator.Error!void {
        var buf: [13]u8 = undefined;
        const t = oid.str(strings, &buf);
        assert(format.isId(t));
        try s.field(t);
    }

    /// Returns the record built so far (slices stay in the arena).
    pub fn finish(s: *BufSink) Allocator.Error!RecordBuf {
        assert(s.starts.items.len == s.keys.items.len);
        const attrs = try s.arena.alloc(record.Attr, s.keys.items.len);
        for (attrs, 0..) |*a, i| {
            const lo = s.starts.items[i];
            const hi = if (i + 1 < attrs.len) s.starts.items[i + 1] else s.vals.items.len;
            a.* = .{ .key = s.keys.items[i], .values = s.vals.items[lo..hi] };
        }
        const out: RecordBuf = .{
            .kind = s.kind,
            .fields = s.fields.items,
            .attrs = attrs,
            .verbatim = s.verbatims.items,
            .comments = s.comments.items,
        };
        assert(out.attrs.len == s.keys.items.len);
        return out;
    }
};

/// Writes the attribute lines of `sp` to `sink`.
pub fn emitAttrs(
    sp: Span,
    strings: *const Strings,
    p: *const Pool,
    sink: anytype,
) Allocator.Error!void {
    assert(sp.end() <= p.attr_key.items.len);
    assert(p.attr_key.items.len == p.attr_vals.items.len);
    for (sp.start..sp.end()) |a| {
        try sink.attr(strings.get(p.attr_key.items[a]));
        for (p.values(@intCast(a))) |v| try sink.value(strings.get(v));
    }
}

/// Writes the lines of `sp` to `sink` as comments.
pub fn emitComments(
    sp: Span,
    strings: *const Strings,
    p: *const Pool,
    sink: anytype,
) Allocator.Error!void {
    assert(sp.end() <= p.lines.items.len);
    assert(sp.start <= sp.end());
    for (p.lines.items[sp.start..sp.end()]) |l| try sink.comment(strings.get(l));
}

fn milliOf(t: []const u8) i32 {
    const m = format.parseCoord(t) catch 0;
    assert(m == m);
    return m;
}

fn makeSpan(start: usize, end_: usize) Span {
    assert(start <= end_);
    assert(end_ < POOL_MAX);
    return .{ .start = @intCast(start), .len = @intCast(end_ - start) };
}

fn inList(list: []const []const u8, s: []const u8) bool {
    assert(list.len < 16);
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}
