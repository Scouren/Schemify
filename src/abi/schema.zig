//! Snapshot tables: table ids, column ids and column types, fixed per ABI version (columns are only
//! appended). `columns` is the schema; `col` names every column id and a comptime loop checks it
//! against `columns`. Fixed-width columns travel little-endian, so a `[]const u32` column is its
//! own wire bytes on every supported target.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

comptime {
    assert(builtin.cpu.arch.endian() == .little);
}

/// Column element types.
pub const ColType = enum(u8) {
    u8,
    u16,
    u32,
    i32,
    str,

    /// Element width in bytes; 0 for `str` (variable).
    pub fn width(t: ColType) u8 {
        return switch (t) {
            .u8 => 1,
            .u16 => 2,
            .u32, .i32 => 4,
            .str => 0,
        };
    }

    /// The wire name (`u8` … `str`).
    pub fn wireName(t: ColType) []const u8 {
        return @tagName(t);
    }
};

/// The column type a fixed-width Zig element type reads and writes.
pub fn colTypeOf(comptime T: type) ColType {
    return switch (T) {
        u8 => .u8,
        u16 => .u16,
        u32 => .u32,
        i32 => .i32,
        else => @compileError("not a snapshot scalar: " ++ @typeName(T)),
    };
}

/// One column of a table schema.
pub const ColumnDef = struct { name: []const u8, ty: ColType };

/// Snapshot table ids; `@tagName` is the wire name, the discriminant the import argument.
pub const Table = enum(u8) {
    docs,
    instances,
    wires,
    labels,
    nets,
    inst_params,
    paths,
    name_map,
    violations,
    doc_vars,
    bench_specs,
    bench_outputs,
    results,
    selection,
    ui_nodes,
    tabs,
    tool,
    status,
    options,
    camera,
    dialog,
    dialog_rows,

    /// Number of tables.
    pub const count = @typeInfo(Table).@"enum".field_names.len;
};

fn c(name: []const u8, ty: ColType) ColumnDef {
    return .{ .name = name, .ty = ty };
}

const schema = [Table.count][]const ColumnDef{
    &.{ c("handle", .u32), c("kind", .u8), c("dirty", .u8), c("path", .str), c("cell", .str) },
    &.{
        c("doc", .u32),   c("id", .u32),   c("x", .i32),    c("y", .i32),
        c("orient", .u8), c("cell", .str), c("name", .str),
    },
    &.{
        c("doc", .u32), c("id", .u32), c("x1", .i32),  c("y1", .i32),
        c("x2", .i32),  c("y2", .i32), c("net", .u32),
    },
    &.{
        c("doc", .u32), c("id", .u32),  c("x", .i32),
        c("y", .i32),   c("net", .u32), c("text", .str),
    },
    &.{ c("name", .str), c("width", .u16), c("global", .u8), c("pin_count", .u32) },
    &.{ c("inst_row", .u32), c("name", .str), c("value", .str), c("source", .u8) },
    &.{ c("path", .str), c("cell", .str), c("impl", .str), c("parent", .u32) },
    &.{ c("path", .str), c("emitted", .str) },
    &.{ c("code", .str), c("severity", .u8), c("object", .u32), c("param", .str) },
    &.{ c("name", .str), c("expr", .str), c("value", .str) },
    &.{ c("name", .str), c("expr", .str), c("min", .str), c("max", .str) },
    &.{ c("name", .str), c("expr", .str), c("min", .str), c("max", .str) },
    &.{ c("job", .u32), c("output", .str), c("value", .str), c("pass", .u8) },
    &.{ c("doc", .u32), c("id", .u32) },
    &.{ c("id", .str), c("kind", .u8), c("parent", .str), c("owner", .u16) },
    &.{
        c("doc", .u32),  c("title", .str), c("active", .u8),
        c("dirty", .u8), c("symbol", .u8), c("text", .u8),
    },
    &.{ c("name", .str), c("owner", .u32) },
    &.{ c("x", .i32), c("y", .i32), c("selected", .u32), c("path", .str), c("message", .str) },
    &.{ c("name", .str), c("value", .str) },
    &.{ c("x", .i32), c("y", .i32), c("scale", .u32) },
    &.{ c("kind", .str), c("purpose", .str), c("title", .str), c("text", .str), c("note", .str) },
    &.{ c("label", .str), c("value", .str), c("editable", .u8) },
};

/// One doc line set per table, rendered into the Rust SDK's `tables!` region.
const table_docs = [Table.count][]const u8{
    \\Open documents.
    ,
    \\Instances of the active document.
    ,
    \\Wires of the active document.
    ,
    \\Labels of the active document.
    ,
    \\Nets of the active document.
    ,
    \\Instance parameters of the active document; `source` is default/override/computed.
    ,
    \\Elaborated paths of the active bench.
    ,
    \\Hierarchical path to emitted name, from the last netlist.
    ,
    \\Check violations of the active document.
    ,
    \\Variables of the active cell.
    ,
    \\Specs of the active bench.
    ,
    \\Outputs of the active bench.
    ,
    \\Results of finished jobs.
    ,
    \\Current selection.
    ,
    \\The composed UI tree.
    ,
    \\Editor tabs in tab order (session state): `doc` is the `Docs.handle` of the shown
    \\document (`u32::MAX` for a text tab), `title` its bare name, `symbol` 1 while a
    \\descended symbol level shows, `text` 1 for a read-only text tab (a netlist).
    ,
    \\The canvas tool in progress: one row. `owner` is the plugin id of a plugin tool,
    \\`u32::MAX` for a core tool.
    ,
    \\The status line's data: one row. `x`, `y` are the snapped pointer in world
    \\milli-units; `message` is the core's last status message.
    ,
    \\Editor options, one row per option: `value` is canonical text (integers in decimal,
    \\lengths in milli-units, booleans `0`/`1`).
    ,
    \\The canvas camera: one row. `x`, `y` are the world point (milli-units) at the view
    \\centre; `scale` is the zoom in logical pixels per 10^6 milli-units.
    ,
    \\The open core dialog: no row while none is open, else one.
    ,
    \\The open dialog's rows: chooser rows (`label`) or property fields (`label`, `value`,
    \\`editable`).
    ,
};

/// The table's doc text (lines joined by LF), as the Rust SDK documents it.
pub fn doc(t: Table) []const u8 {
    const text = table_docs[@backingInt(t)];
    assert(text.len > 0);
    assert(text[text.len - 1] != '\n');
    return text;
}

/// The schema of `t`: one entry per column id, in id order.
pub fn columns(t: Table) []const ColumnDef {
    const defs = schema[@backingInt(t)];
    assert(defs.len > 0);
    assert(defs.len <= 7);
    return defs;
}

/// The table with id `raw`; null (-> `E_TABLE`) when out of range.
pub fn tableFromRaw(raw: u32) ?Table {
    if (raw >= Table.count) return null;
    const t: Table = @fromBackingInt(@intCast(raw));
    assert(@backingInt(t) == raw);
    return t;
}

/// Column ids per table: `col.nets.pin_count`. Checked against `columns` at comptime.
pub const col = struct {
    pub const docs = struct {
        pub const handle: u32 = 0;
        pub const kind: u32 = 1;
        pub const dirty: u32 = 2;
        pub const path: u32 = 3;
        pub const cell: u32 = 4;
    };
    pub const instances = struct {
        pub const doc: u32 = 0;
        pub const id: u32 = 1;
        pub const x: u32 = 2;
        pub const y: u32 = 3;
        pub const orient: u32 = 4;
        pub const cell: u32 = 5;
        pub const name: u32 = 6;
    };
    pub const wires = struct {
        pub const doc: u32 = 0;
        pub const id: u32 = 1;
        pub const x1: u32 = 2;
        pub const y1: u32 = 3;
        pub const x2: u32 = 4;
        pub const y2: u32 = 5;
        pub const net: u32 = 6;
    };
    pub const labels = struct {
        pub const doc: u32 = 0;
        pub const id: u32 = 1;
        pub const x: u32 = 2;
        pub const y: u32 = 3;
        pub const net: u32 = 4;
        pub const text: u32 = 5;
    };
    pub const nets = struct {
        pub const name: u32 = 0;
        pub const width: u32 = 1;
        pub const global: u32 = 2;
        pub const pin_count: u32 = 3;
    };
    pub const inst_params = struct {
        pub const inst_row: u32 = 0;
        pub const name: u32 = 1;
        pub const value: u32 = 2;
        pub const source: u32 = 3;
    };
    pub const paths = struct {
        pub const path: u32 = 0;
        pub const cell: u32 = 1;
        pub const impl: u32 = 2;
        pub const parent: u32 = 3;
    };
    pub const name_map = struct {
        pub const path: u32 = 0;
        pub const emitted: u32 = 1;
    };
    pub const violations = struct {
        pub const code: u32 = 0;
        pub const severity: u32 = 1;
        pub const object: u32 = 2;
        pub const param: u32 = 3;
    };
    pub const doc_vars = struct {
        pub const name: u32 = 0;
        pub const expr: u32 = 1;
        pub const value: u32 = 2;
    };
    pub const bench_specs = struct {
        pub const name: u32 = 0;
        pub const expr: u32 = 1;
        pub const min: u32 = 2;
        pub const max: u32 = 3;
    };
    pub const bench_outputs = bench_specs;
    pub const results = struct {
        pub const job: u32 = 0;
        pub const output: u32 = 1;
        pub const value: u32 = 2;
        pub const pass: u32 = 3;
    };
    pub const selection = struct {
        pub const doc: u32 = 0;
        pub const id: u32 = 1;
    };
    pub const ui_nodes = struct {
        pub const id: u32 = 0;
        pub const kind: u32 = 1;
        pub const parent: u32 = 2;
        pub const owner: u32 = 3;
    };
    pub const tabs = struct {
        pub const doc: u32 = 0;
        pub const title: u32 = 1;
        pub const active: u32 = 2;
        pub const dirty: u32 = 3;
        pub const symbol: u32 = 4;
        pub const text: u32 = 5;
    };
    pub const tool = struct {
        pub const name: u32 = 0;
        pub const owner: u32 = 1;
    };
    pub const status = struct {
        pub const x: u32 = 0;
        pub const y: u32 = 1;
        pub const selected: u32 = 2;
        pub const path: u32 = 3;
        pub const message: u32 = 4;
    };
    pub const options = struct {
        pub const name: u32 = 0;
        pub const value: u32 = 1;
    };
    pub const camera = struct {
        pub const x: u32 = 0;
        pub const y: u32 = 1;
        pub const scale: u32 = 2;
    };
    pub const dialog = struct {
        pub const kind: u32 = 0;
        pub const purpose: u32 = 1;
        pub const title: u32 = 2;
        pub const text: u32 = 3;
        pub const note: u32 = 4;
    };
    pub const dialog_rows = struct {
        pub const label: u32 = 0;
        pub const value: u32 = 1;
        pub const editable: u32 = 2;
    };
};

comptime {
    @setEvalBranchQuota(20_000);
    for (0..Table.count) |i| {
        const t: Table = @fromBackingInt(@intCast(i));
        const ids = @field(col, @tagName(t));
        const names = @typeInfo(ids).@"struct".decl_names;
        assert(names.len == columns(t).len);
        for (columns(t), 0..) |def, j| {
            assert(@field(ids, def.name) == j);
            for (columns(t)[j + 1 ..]) |other| assert(!std.mem.eql(u8, other.name, def.name));
        }
    }
}

const testing = std.testing;

test "ids index the schema and names are unique" {
    try testing.expectEqual(22, Table.count);
    for (0..Table.count) |i| {
        const t: Table = @fromBackingInt(@intCast(i));
        try testing.expectEqual(t, tableFromRaw(@intCast(i)).?);
    }
    try testing.expectEqual(null, tableFromRaw(Table.count));
    try testing.expectEqualStrings("pin_count", columns(.nets)[col.nets.pin_count].name);
    try testing.expectEqual(ColType.u32, columns(.wires)[col.wires.net].ty);
    try testing.expectEqual(ColType.u16, columns(.ui_nodes)[col.ui_nodes.owner].ty);
}

test "scalars round trip little endian" {
    var out: [10]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], 0x1234_5678, .little);
    std.mem.writeInt(i32, out[4..8], -2, .little);
    std.mem.writeInt(u16, out[8..10], 0xbeef, .little);
    try testing.expectEqualSlices(u8, &.{ 0x78, 0x56, 0x34, 0x12 }, out[0..4]);
    try testing.expectEqual(-2, std.mem.readInt(i32, out[4..8], .little));
    try testing.expectEqual(0xbeef, std.mem.readInt(u16, out[8..10], .little));
    try testing.expectEqual(2, colTypeOf(u16).width());
}
