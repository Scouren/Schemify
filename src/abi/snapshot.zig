//! Snapshot tables: the caller fills or splices columns, the plugin imports read wire-form slices.
//! Columns are stored in wire form (little-endian bytes, UTF-8 strings + exclusive row ends), so
//! `read_column` is one bounds check and one `@memcpy`. Wrong column types, bad ranges and >
//! `rows_max` rows are caller bugs (asserts); guest-supplied ids and ranges return errors.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const schema = @import("schema.zig");
const Table = schema.Table;
const ColType = schema.ColType;
const col = schema.col;

/// Rows per snapshot table (the largest owner capacity); keeps every count in an `i32`.
pub const rows_max: u32 = 1 << 24;

const columns_max = 7;

/// One column in wire form: fixed width (`bytes.len == rows * width`, `ends` empty) or
/// strings (`ends[i]` = exclusive end of row `i`, non-decreasing).
const Column = struct {
    bytes: std.ArrayList(u8) = .empty,
    ends: std.ArrayList(u32) = .empty,
};

const TableData = struct {
    /// Advances (wrapping) on every fill or splice of any column.
    epoch: u32 = 0,
    columns: [columns_max]Column = @splat(.{}),
};

/// Start of row `i` in a byte run whose rows end at `ends`.
pub fn rowStart(ends: []const u32, i: usize) usize {
    assert(i <= ends.len);
    const start: usize = if (i == 0) 0 else ends[i - 1];
    assert(i == ends.len or start <= ends[i]);
    return start;
}

/// Every table: per table an epoch and its columns in wire form. Mutate between deliveries only.
pub const Snapshots = struct {
    tables: [Table.count]TableData,

    /// Every table empty, at epoch 0.
    pub fn init(gpa: Allocator) !Snapshots {
        _ = gpa;
        const s: Snapshots = .{ .tables = @splat(.{}) };
        assert(s.tables[0].epoch == 0);
        assert(s.tables.len == Table.count);
        return s;
    }

    /// Frees every column.
    pub fn deinit(s: *Snapshots, gpa: Allocator) void {
        for (&s.tables) |*t| for (&t.columns) |*c| {
            c.bytes.deinit(gpa);
            c.ends.deinit(gpa);
        };
        s.* = undefined;
    }

    /// A deep copy (a worker event reads its own).
    // ponytail: O(bytes) per clone, ~3 ms for 12 MB; refcounted columns if a profile asks.
    // tidy: allow-fn(allocation-in-loop) appends into the caller's list; growth is amortized
    pub fn clone(s: *const Snapshots, gpa: Allocator) !Snapshots {
        var out = try init(gpa);
        errdefer out.deinit(gpa);
        for (&out.tables, s.tables) |*dst, src| {
            dst.epoch = src.epoch;
            for (&dst.columns, src.columns) |*d, c| {
                try d.bytes.appendSlice(gpa, c.bytes.items);
                try d.ends.appendSlice(gpa, c.ends.items);
            }
        }
        assert(out.check() == s.check());
        return out;
    }

    /// Replaces fixed-width column `column` of `table` (element type `T`) with `values`.
    pub fn fill(
        s: *Snapshots,
        gpa: Allocator,
        table: Table,
        column: u32,
        comptime T: type,
        values: []const T,
    ) !void {
        assert(values.len <= rows_max);
        const target = s.columnMut(table, column, schema.colTypeOf(T));
        target.bytes.clearRetainingCapacity();
        try target.bytes.ensureTotalCapacity(gpa, (values.len + values.len / 8) * @sizeOf(T));
        target.bytes.appendSliceAssumeCapacity(std.mem.sliceAsBytes(values));
        assert(target.bytes.items.len == values.len * @sizeOf(T));
    }

    /// Replaces string column `column` of `table` with `values`.
    pub fn fillStrings(
        s: *Snapshots,
        gpa: Allocator,
        table: Table,
        column: u32,
        values: []const []const u8,
    ) !void {
        assert(values.len <= rows_max);
        const target = s.columnMut(table, column, .str);
        target.bytes.clearRetainingCapacity();
        target.ends.clearRetainingCapacity();
        try target.ends.ensureTotalCapacity(gpa, values.len + values.len / 8);
        var total: usize = 0;
        for (values) |v| total += v.len;
        assert(total <= std.math.maxInt(u32));
        try target.bytes.ensureTotalCapacity(gpa, total);
        for (values) |v| {
            target.bytes.appendSliceAssumeCapacity(v);
            target.ends.appendAssumeCapacity(@intCast(target.bytes.items.len));
        }
        assert(target.ends.items.len == values.len);
    }

    /// Replaces rows `start..end` of a fixed-width column with `values` (later rows shift).
    // tidy: allow-fn(too-many-parameters) the signature; `T` is comptime, no register
    pub fn splice(
        s: *Snapshots,
        gpa: Allocator,
        table: Table,
        column: u32,
        comptime T: type,
        start: usize,
        end: usize,
        values: []const T,
    ) !void {
        const target = s.columnMut(table, column, schema.colTypeOf(T));
        const w = @sizeOf(T);
        const n = target.bytes.items.len / w;
        assert(start <= end);
        assert(end <= n);
        assert(n - (end - start) + values.len <= rows_max);
        const raw = std.mem.sliceAsBytes(values);
        try target.bytes.replaceRange(gpa, start * w, (end - start) * w, raw);
        assert(target.bytes.items.len == (n - (end - start) + values.len) * w);
    }

    /// `splice` for a string column.
    // tidy: allow-fn(too-many-parameters) the signature, kept for the callers
    pub fn spliceStrings(
        s: *Snapshots,
        gpa: Allocator,
        table: Table,
        column: u32,
        start: usize,
        end: usize,
        values: []const []const u8,
    ) !void {
        const target = s.columnMut(table, column, .str);
        const n = target.ends.items.len;
        assert(start <= end);
        assert(end <= n);
        const first = rowStart(target.ends.items, start);
        const last = rowStart(target.ends.items, end);
        var added: usize = 0;
        for (values) |v| added += v.len;
        const total = target.bytes.items.len - (last - first) + added;
        assert(total <= std.math.maxInt(u32));
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(gpa);
        var new_ends: std.ArrayList(u32) = .empty;
        defer new_ends.deinit(gpa);
        try joined.ensureTotalCapacity(gpa, added);
        try new_ends.ensureTotalCapacity(gpa, values.len);
        for (values) |v| {
            joined.appendSliceAssumeCapacity(v);
            new_ends.appendAssumeCapacity(@intCast(first + joined.items.len));
        }
        try target.bytes.replaceRange(gpa, first, last - first, joined.items);
        try target.ends.replaceRange(gpa, start, end - start, new_ends.items);
        const grown = @as(i64, @intCast(added)) - @as(i64, @intCast(last - first));
        for (target.ends.items[start + values.len ..]) |*e| e.* = @intCast(@as(i64, e.*) + grown);
        assert(target.ends.items.len == n - (end - start) + values.len);
        assert(target.ends.items.len == 0 or target.ends.items[target.ends.items.len - 1] == total);
    }

    /// The row count (that of column 0; `check` verifies the rest).
    pub fn rows(s: *const Snapshots, table: Table) u32 {
        const n = rowsOf(table, 0, &s.tables[@backingInt(table)].columns[0]);
        assert(n <= rows_max);
        return n;
    }

    /// The table's epoch.
    pub fn epoch(s: *const Snapshots, table: Table) u32 {
        return s.tables[@backingInt(table)].epoch;
    }

    /// The first table whose columns disagree on their row count; null when all agree.
    pub fn check(s: *const Snapshots) ?Table {
        for (0..Table.count) |i| {
            const t: Table = @fromBackingInt(@intCast(i));
            const n = s.rows(t);
            for (0..schema.columns(t).len) |c| {
                if (rowsOf(t, c, &s.tables[i].columns[c]) != n) return t;
            }
        }
        return null;
    }

    /// Row `row` of fixed-width column `column` widened to `i64`; null for a string or
    /// unknown column or a row past the end.
    pub fn int(s: *const Snapshots, table: Table, column: u32, row: u32) ?i64 {
        const b = s.columnBytes(@backingInt(table), column, row, 1) catch return null;
        const ty = schema.columns(table)[column].ty;
        assert(b.len == ty.width());
        return switch (ty) {
            .u8 => b[0],
            .u16 => std.mem.readInt(u16, b[0..2], .little),
            .u32 => std.mem.readInt(u32, b[0..4], .little),
            .i32 => std.mem.readInt(i32, b[0..4], .little),
            .str => unreachable,
        };
    }

    /// Row `row` of string column `column`; null for a fixed-width or unknown column or a
    /// row past the end.
    pub fn text(s: *const Snapshots, table: Table, column: u32, row: u32) ?[]const u8 {
        const c = s.stringColumn(@backingInt(table), column, row, 1) catch return null;
        const out = c.bytes.items[rowStart(c.ends.items, row)..c.ends.items[row]];
        assert(out.len <= c.bytes.items.len);
        return out;
    }

    /// Whether `doc` is a handle in `Docs`. O(docs).
    pub fn hasDoc(s: *const Snapshots, doc: u32) bool {
        const handles = s.tables[@backingInt(Table.docs)].columns[col.docs.handle].bytes.items;
        assert(handles.len % 4 == 0);
        const values = std.mem.bytesAsSlice(u32, handles);
        for (values) |h| if (h == doc) return true;
        return false;
    }

    /// Rows `start..start+count` of a fixed-width column in wire form, as a guest names it.
    pub fn columnBytes(
        s: *const Snapshots,
        table: u32,
        column: u32,
        start: u32,
        count: u32,
    ) error{ Table, Column, Range }![]const u8 {
        const found = try s.lookup(table, column);
        const w = schema.columns(found.table)[column].ty.width();
        if (w == 0) return error.Column;
        const end = try rowEnd(rowsOf(found.table, column, found.column), start, count);
        const out = found.column.bytes.items[@as(usize, start) * w .. @as(usize, end) * w];
        assert(out.len == @as(usize, count) * w);
        return out;
    }

    /// Bytes of the `read_strings` wire form (`u32 len` + bytes per row) of those rows.
    pub fn stringsLen(
        s: *const Snapshots,
        table: u32,
        column: u32,
        start: u32,
        count: u32,
    ) error{ Table, Column, Range }!usize {
        const c = try s.stringColumn(table, column, start, count);
        const first = rowStart(c.ends.items, start);
        const last = rowStart(c.ends.items, start + count);
        assert(first <= last);
        return 4 * @as(usize, count) + (last - first);
    }

    /// Writes the `read_strings` wire form into `dst`, exactly `stringsLen` bytes.
    pub fn writeStrings(
        s: *const Snapshots,
        table: u32,
        column: u32,
        start: u32,
        count: u32,
        dst: []u8,
    ) void {
        // tidy: allow(swallowed-error) the caller validated these arguments with stringsLen
        const c = s.stringColumn(table, column, start, count) catch unreachable;
        var at: usize = 0;
        for (start..start + count) |i| {
            const str = c.bytes.items[rowStart(c.ends.items, i)..c.ends.items[i]];
            std.mem.writeInt(u32, dst[at..][0..4], @intCast(str.len), .little);
            @memcpy(dst[at + 4 ..][0..str.len], str);
            at += 4 + str.len;
        }
        assert(at == dst.len);
    }

    const Found = struct { table: Table, column: *const Column };

    fn lookup(s: *const Snapshots, table: u32, column: u32) error{ Table, Column }!Found {
        const t = schema.tableFromRaw(table) orelse return error.Table;
        if (column >= schema.columns(t).len) return error.Column;
        assert(column < columns_max);
        return .{ .table = t, .column = &s.tables[table].columns[column] };
    }

    fn stringColumn(
        s: *const Snapshots,
        table: u32,
        column: u32,
        start: u32,
        count: u32,
    ) error{ Table, Column, Range }!*const Column {
        const found = try s.lookup(table, column);
        if (schema.columns(found.table)[column].ty != .str) return error.Column;
        const end = try rowEnd(@intCast(found.column.ends.items.len), start, count);
        assert(end <= found.column.ends.items.len);
        return found.column;
    }

    fn columnMut(s: *Snapshots, table: Table, column: u32, ty: ColType) *Column {
        const defs = schema.columns(table);
        assert(column < defs.len);
        assert(defs[column].ty == ty);
        const data = &s.tables[@backingInt(table)];
        data.epoch +%= 1;
        return &data.columns[column];
    }
};

fn rowsOf(table: Table, column: usize, c: *const Column) u32 {
    const w = schema.columns(table)[column].ty.width();
    const n = if (w == 0) c.ends.items.len else c.bytes.items.len / w;
    assert(w == 0 or c.bytes.items.len % w == 0);
    return @intCast(n);
}

fn rowEnd(n: u32, start: u32, count: u32) error{Range}!u32 {
    const end = std.math.add(u32, start, count) catch return error.Range;
    if (end > n) return error.Range;
    assert(end >= start);
    return end;
}
