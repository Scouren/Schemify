//! Editor reads for Lua: the plugin snapshot tables a `View` lends to one Lua call -> Lua values
//! for `schemify.api.list_docs`, `get_current_doc`, `get_selection`, `doc_get_info` and
//! `doc_get_objects`. `View` is a plain struct of borrowed rows (no vtable): the editor fills it
//! from its snapshot. The config module cannot import `src/abi`, so the column names of the five
//! tables are copied here from `src/abi/schema.zig` (`col.*`, plugin ABI v1, frozen).

const std = @import("std");
const assert = std.debug.assert;
const lua = @import("lua.zig");
const api = @import("api.zig");

const Cx = lua.Cx;
const H = lua.H;

/// One cell: an integer column's value or a string column's text.
pub const Cell = union(enum) { int: i64, text: []const u8 };

/// One table's rows, each row its cells in ABI column order.
pub const Rows = struct {
    rows: []const []const Cell = &.{},

    fn count(r: Rows) u32 {
        return @intCast(r.rows.len);
    }

    /// Row `row` of integer column `column`, null for a string column or past the end.
    pub fn int(r: Rows, column: u32, row: u32) ?i64 {
        if (row >= r.rows.len or column >= r.rows[row].len) return null;
        return switch (r.rows[row][column]) {
            .int => |v| v,
            .text => null,
        };
    }

    /// Row `row` of string column `column`, null for an integer column or past the end.
    pub fn text(r: Rows, column: u32, row: u32) ?[]const u8 {
        if (row >= r.rows.len or column >= r.rows[row].len) return null;
        return switch (r.rows[row][column]) {
            .text => |s| s,
            .int => null,
        };
    }
};

/// The editor state one Lua call may read: the snapshot tables and the active document.
pub const View = struct {
    current: ?u32 = null,
    docs: Rows = .{},
    selection: Rows = .{},
    instances: Rows = .{},
    wires: Rows = .{},
    labels: Rows = .{},
};

/// An editor with nothing open.
pub const NONE: View = .{};

const DOCS_HANDLE = 0;
const DOCS_KIND = 1;
const DOCS_DIRTY = 2;
const DOCS_PATH = 3;
const DOCS_CELL = 4;
const SELECTION_ID = 1;
/// Net id of an object not on any net.
const NO_NET: i64 = std.math.maxInt(u32);

/// One object table: its kind word and its columns (name, is a string column).
const Object = struct { word: []const u8, cols: []const struct { []const u8, bool } };
const OBJECTS = [_]Object{
    .{
        .word = "instance",
        .cols = &.{
            .{ "doc", false },
            .{ "id", false },
            .{ "x", false },
            .{ "y", false },
            .{ "orient", false },
            .{ "cell", true },
            .{ "name", true },
        },
    },
    .{
        .word = "wire",
        .cols = &.{
            .{ "doc", false },
            .{ "id", false },
            .{ "x1", false },
            .{ "y1", false },
            .{ "x2", false },
            .{ "y2", false },
            .{ "net", false },
        },
    },
    .{
        .word = "label",
        .cols = &.{
            .{ "doc", false },
            .{ "id", false },
            .{ "x", false },
            .{ "y", false },
            .{ "net", false },
            .{ "text", true },
        },
    },
};

/// The cell name `Docs.cell` gives document `doc`, when it is open and names one.
pub fn docCell(v: *const View, doc: u32) ?[]const u8 {
    const row = docRow(v, doc) orelse return null;
    const cell = v.docs.text(DOCS_CELL, row) orelse return null;
    assert(row < v.docs.count());
    return if (cell.len == 0) null else cell;
}

fn docId(v: *const View, row: u32) ?i64 {
    const id = v.docs.int(DOCS_HANDLE, row) orelse return null;
    assert(id >= 0);
    assert(id <= NO_NET);
    return id;
}

fn docRow(v: *const View, doc: u32) ?u32 {
    const n = v.docs.count();
    for (0..n) |r| {
        if (docId(v, @intCast(r)) == @as(i64, doc)) return @intCast(r);
    }
    return null;
}

/// Answers `raw.view(what, doc, kind)`: pushes the value and the error (2 results).
pub fn read(h: *api.Host, x: Cx, v: *const View) !i32 {
    const what = x.string(0) orelse "";
    const doc_arg: H = 1;
    const kind_arg: H = 2;
    if (std.mem.eql(u8, what, "list_docs")) {
        const t = x.newTable();
        var n: i64 = 0;
        for (0..v.docs.count()) |r| if (docId(v, @intCast(r))) |id| {
            n += 1;
            x.set(t, x.newInt(n), x.newInt(id));
        };
        return api.ret2(x, t, null);
    }
    if (std.mem.eql(u8, what, "get_current_doc")) {
        return api.ret2(x, if (v.current) |d| x.newInt(d) else x.newNil(), null);
    }
    if (std.mem.eql(u8, what, "get_selection")) {
        const t = x.newTable();
        var n: i64 = 0;
        for (0..v.selection.count()) |r| if (v.selection.int(SELECTION_ID, @intCast(r))) |id| {
            n += 1;
            x.set(t, x.newInt(n), x.newInt(id));
        };
        return api.ret2(x, t, null);
    }
    assert(std.mem.eql(u8, what, "doc_get_info") or std.mem.eql(u8, what, "doc_get_objects"));
    const found = switch (try document(h, x, v, doc_arg, what)) {
        .ok => |f| f,
        .err => |e| return api.ret2(x, x.newNil(), e),
    };
    if (std.mem.eql(u8, what, "doc_get_info")) return api.ret2(
        x,
        info(x, v, found[0], found[1]),
        null,
    );
    return objects(h, x, v, found[0], kind_arg);
}

/// The document a `doc` argument names (nil = the active one) and its `Docs` row.
fn document(
    h: *api.Host,
    x: Cx,
    v: *const View,
    arg: H,
    what: []const u8,
) !union(enum) { ok: [2]u32, err: []const u8 } {
    const s = h.scratch;
    const doc: u32 = switch (x.kind(arg)) {
        .nil => v.current orelse return .{
            .err = try std.fmt.allocPrint(s, "{s}: no document is open", .{what}),
        },
        .integer => blk: {
            const i = x.int(arg);
            if (i < 0 or i > std.math.maxInt(u32)) return .{
                .err = try std.fmt.allocPrint(s, "{s}: invalid document id {d}", .{ what, i }),
            };
            break :blk @intCast(i);
        },
        else => return .{ .err = try api.badArg(s, 1, what, "document id", x.typeName(arg)) },
    };
    const row = docRow(v, doc) orelse return .{
        .err = try std.fmt.allocPrint(s, "{s}: invalid document id {d}", .{ what, doc }),
    };
    return .{ .ok = .{ doc, row } };
}

/// `{ id, kind, dirty, path, cell }` of `Docs` row `row`.
fn info(x: Cx, v: *const View, doc: u32, row: u32) H {
    const t = x.newTable();
    x.setField(t, "id", x.newInt(doc));
    x.setField(t, "kind", x.newInt(v.docs.int(DOCS_KIND, row) orelse 0));
    const dirty = v.docs.int(DOCS_DIRTY, row) orelse 0;
    x.setField(t, "dirty", x.newBool(dirty != 0));
    x.setField(t, "path", x.newStr(v.docs.text(DOCS_PATH, row) orelse ""));
    x.setField(t, "cell", x.newStr(v.docs.text(DOCS_CELL, row) orelse ""));
    assert(dirty == 0 or dirty == 1);
    return t;
}

/// Every instance, wire and label of `doc` (or of one kind), each a table of its ABI columns
/// but `doc`, plus `kind`; `net` is absent off any net.
fn objects(h: *api.Host, x: Cx, v: *const View, doc: u32, kind: H) !i32 {
    const s = h.scratch;
    if (v.current != doc) {
        return api.ret2(
            x,
            x.newNil(),
            try std.fmt.allocPrint(
                s,
                "doc_get_objects: document {d} is not the active one (only its " ++
                    "objects are in the snapshot)",
                .{doc},
            ),
        );
    }
    const wanted = x.string(kind);
    if (x.kind(kind) != .nil) {
        var known = false;
        for (OBJECTS) |o| known = known or (wanted != null and std.mem.eql(u8, o.word, wanted.?));
        if (!known) {
            const shown = wanted orelse x.typeName(kind);
            return api.ret2(
                x,
                x.newNil(),
                try std.fmt.allocPrint(
                    s,
                    "doc_get_objects: unknown kind `{s}` (instance, wire, label)",
                    .{shown},
                ),
            );
        }
    }
    const out = x.newTable();
    var n: i64 = 0;
    const tables = [_]Rows{ v.instances, v.wires, v.labels };
    for (OBJECTS, tables) |o, rows| {
        if (wanted) |w| if (!std.mem.eql(u8, w, o.word)) continue;
        for (0..rows.count()) |r| {
            const row: u32 = @intCast(r);
            const obj = x.newTable();
            x.setField(obj, "kind", x.newStr(o.word));
            for (o.cols[1..], 1..) |col, c| {
                if (col[1]) {
                    if (rows.text(@intCast(c), row)) |t| x.setField(obj, col[0], x.newStr(t));
                } else if (rows.int(@intCast(c), row)) |val| {
                    if (!(std.mem.eql(u8, col[0], "net") and val == NO_NET)) x.setField(
                        obj,
                        col[0],
                        x.newInt(val),
                    );
                }
            }
            n += 1;
            x.set(out, x.newInt(n), obj);
        }
    }
    assert(n >= 0);
    return api.ret2(x, out, null);
}
