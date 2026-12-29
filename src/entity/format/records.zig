//! The record schema tables:'s record tables as `pub const` data, one row per `RecordKind` and one
//! allowed-kind list per `FileKind`. Owns the tables; adding a record kind is one enum variant, one
//! `RECORDS` row and one entry per file kind's list. The `comptime` block checks the table
//! invariants, so a bad row is a compile error.

const std = @import("std");
const assert = std.debug.assert;
const schema = @import("schema.zig");

const AttrSchema = schema.AttrSchema;
const RecordKind = schema.RecordKind;
const RecordSchema = schema.RecordSchema;
const Shape = schema.Shape;
const Ty = schema.Ty;

const A: Ty = .any;
const C: Ty = .coord;
const N: Ty = .number;
const B: Ty = .bool;
const O: Ty = .orient;
const I: Ty = .id;
/// A `lib` source.
const LIB_SOURCE: Ty = .{ .choice = &.{ "path", "git", "url", "map" } };
const LAYER = attr("layer", &.{N});
const FILL = attr("fill", &.{B});
const DASH = attr("dash", &.{N});
const WIDTH = attr("width", &.{N});
const DOC = attr("doc", &.{A});
const UNIT = attr("unit", &.{A});
const MIN = attr("min", &.{A});
const MAX = attr("max", &.{A});
const CACHED = attr("cached", &.{ A, A });
/// Stroke and fill of a graphic that can close (`poly`, rank-3 `shape`).
const GRAPHIC_CLOSED = &[_]AttrSchema{ LAYER, FILL, DASH, WIDTH, attr("closed", &.{B}) };
const PLACED = &[_]Ty{ I, C, C, O, A };
/// Which way a pin, or the port that a pin is made of, carries its signal.
const DIR: Ty = .{ .choice = &.{ "in", "out", "inout" } };
/// Header attributes: the union over all cell kinds.
const HEADER_ATTRS = &[_]AttrSchema{
    DOC,                     attr("default", &.{A}),    attr("prefix", &.{A}),
    attr("category", &.{A}), attr("provenance", &.{A}), attr("corner", &.{A}),
    attr("config", &.{A}),
};

/// One row per `RecordKind`, in declaration order.
pub const RECORDS = [_]RecordSchema{
    // Header: fields are `<version> <kind>`, checked by the lexer, not by shape.
    rec("schemify", 0, .header, fixed(&.{ A, A }), HEADER_ATTRS),
    // rank 1: symbol interface
    rec("pin", 1, .name, fixed(&.{ A, DIR, C, C }), &.{
        attr("domain", &.{.{ .choice = &.{ "analog", "digital", "real" } }}),
        attr("inherit", &.{A}),
        attr("number", &.{A}),
    }),
    rec("param", 1, .name, fixed(&.{ A, A }), &.{
        attr("kind", &.{.{ .choice = &.{ "number", "int", "bool", "string", "choice" } }}),
        UNIT,
        MIN,
        MAX,
        attr("step", &.{A}),
        attr("grid", &.{A}),
        many("choices", &.{A}),
        attr("computed", &.{A}),
        attr("show", &.{A}),
        attr("valid", &.{A}),
        DOC,
        CACHED,
    }),
    rec("impl", 1, .name, fixed(&.{ A, A }), &.{
        repeat("format", &.{ A, A }), attr("model", &.{A}), attr("file", &.{A}),
    }),
    // rank 2: symbol graphics, draw order
    rec("line", 2, .position, fixed(&.{ C, C, C, C }), &.{ LAYER, DASH, WIDTH }),
    rec("rect", 2, .position, fixed(&.{ C, C, C, C }), &.{ LAYER, FILL, DASH, WIDTH }),
    rec("arc", 2, .position, fixed(&.{ C, C, C, N, N }), &.{ LAYER, FILL, DASH, WIDTH }),
    rec("circle", 2, .position, fixed(&.{ C, C, C }), &.{ LAYER, FILL, DASH, WIDTH }),
    rec(
        "poly",
        2,
        .position,
        .{ .fixed = &.{ C, C, C, C }, .rest = .{ .pairs = C } },
        GRAPHIC_CLOSED,
    ),
    rec("stext", 2, .position, fixed(&.{ C, C, O, A }), &.{
        attr("size", &.{N}), attr("hcenter", &.{}), attr("vcenter", &.{}), LAYER,
    }),
    // rank 3: schematic, kinds in writer order, each sorted by id
    open(rec("inst", 3, .id, fixed(&.{ I, A }), &.{
        required("at", &.{ C, C, O }),
        required("name", &.{A}),
        repeat("inherit", &.{ A, A }),
        repeat("cached", &.{ A, A, A }),
    })),
    rec("wire", 3, .id, fixed(&.{ I, C, C, C, C }), &.{attr("bus", &.{B})}),
    rec("label", 3, .id, fixed(PLACED), &.{}),
    rec("port", 3, .id, fixed(PLACED), &.{attr("dir", &.{DIR})}),
    rec("noconn", 3, .id, fixed(&.{ I, C, C }), &.{}),
    rec("text", 3, .id, fixed(PLACED), &.{attr("size", &.{N})}),
    rec("shape", 3, .id, .{
        .fixed = &.{ I, .{ .choice = &schema.SHAPE_FORMS } },
        .rest = .{ .many = C },
    }, GRAPHIC_CLOSED),
    open(rec("constraint", 3, .id, fixed(&.{ I, A }), &.{repeat("member", &.{.id_ref})})),
    rec("waive", 3, .id, fixed(&.{ I, .id_ref, A }), &.{required("reason", &.{A})}),
    // rank 4: docs, document order
    verbatim(rec("prose", 4, .id, fixed(&.{I}), &.{})),
    rec("var", 4, .name, fixed(&.{ A, A }), &.{
        UNIT, MIN, MAX, DOC, CACHED,
        // `dist gauss|uniform <spread> [rel]`.
        .{ .key = "dist", .shape = .{
            .fixed = &.{ .{ .choice = &.{ "gauss", "uniform" } }, A },
            .rest = .{ .optional = .{ .choice = &.{"rel"} } },
        } },
    }),
    // rank 5: impl bodies
    verbatim(rec("body", 5, .name, fixed(&.{A}), &.{})),
    // rank 6: bench, sorted by (kind, name)
    rec("corner", 6, .name, fixed(&.{A}), &.{
        repeat("lib", &.{ A, A }), repeat("include", &.{A}), repeat("set", &.{ A, A }),
        attr("temp", &.{A}),
    }),
    rec("config", 6, .name, fixed(&.{A}), &.{
        many("order", &.{A}), repeat("cell", &.{ A, A }), repeat("inst", &.{ A, A }),
    }),
    rec("sweep", 6, .name, fixed(&.{A}), &.{
        attr("var", &.{A}),         many("values", &.{A}),
        attr("lin", &.{ A, A, A }), attr("log", &.{ A, A, A }),
    }),
    rec("montecarlo", 6, .name, fixed(&.{A}), &.{ attr("samples", &.{N}), attr("seed", &.{N}) }),
    rec("optimize", 6, .name, fixed(&.{A}), &.{
        attr("algo", &.{A}),
        // `<output> min|max|target <expr> [weight <w>]`: run checks the tail.
        repeated(many("goal", &.{ A, .{ .choice = &.{ "min", "max", "target" } } })),
        repeat("vary", &.{A}),
        repeat("config", &.{A}),
        repeat("corner", &.{A}),
        attr("budget", &.{N}),
        attr("seed", &.{N}),
        // `yield <min> [<confidence>]`.
        .{ .key = "yield", .shape = .{ .fixed = &.{A}, .rest = .{ .optional = A } } },
    }),
    rec("output", 6, .name, fixed(&.{ A, A }), &.{UNIT}),
    rec("spec", 6, .name, fixed(&.{A}), &.{ MIN, MAX }),
    verbatim(rec("code", 6, .name, fixed(&.{ A, A }), &.{})),
    // project manifest
    rec("lib", 1, .name, .{ .fixed = &.{ A, LIB_SOURCE, A }, .rest = .{ .optional = A } }, &.{
        attr("subdir", &.{A}),
    }),
    // `plugin <name> [path <module.wasm>]`: a package with
    // only a skill and/or Python names no module.
    rec("plugin", 1, .name, .{ .fixed = &.{A}, .rest = .{ .many = A } }, &.{
        repeat("grant", &.{A}),
        // The namespace of its functions and tools, and its `tools.records`.
        attr("prefix", &.{A}),
        attr("tools", &.{A}),
        // `skill.md` (<= 1 KiB, for the agent's prompt), a Python directory, and the warm
        // child the module may spawn (`child python3 plugin.py`).
        attr("skill", &.{A}),
        attr("python", &.{A}),
        many("child", &.{A}),
        attr("version", &.{A}),
    }),
    rec("set", 1, .name, fixed(&.{ A, A }), &.{}),
    // lockfile
    sorted(rec("locked", 1, .type_name, fixed(&.{
        .{ .choice = &.{ "lib", "plugin", "simulator", "layout" } }, A, A, A, A,
    }), &.{})),
    // user config
    rec("key", 1, .name, fixed(&.{ A, A }), &.{}),
    open(rec("sim", 1, .name, fixed(&.{A}), &.{ attr("path", &.{A}), many("args", &.{}) })),
    rec("plugin", 1, .name, fixed(&.{A}), &.{}),
    // techmap
    rec("class", 1, .type_name, fixed(&.{ A, A }), &.{
        required("cell", &.{A}),
        repeat("param", &.{ A, A }),
        attr("vdd", &.{A}),
        repeat("limits", &.{ A, .{ .choice = &.{ "min", "max" } }, A }),
    }),
    // Unknown: kept verbatim; identified by its word and first field.
    .{
        .word = "",
        .rank = schema.RANK_INHERIT,
        .key = .name,
        .sorted = false,
        .fields = .{ .fixed = &.{}, .rest = .{ .many = A } },
        .attrs = &.{},
        .open = true,
        .verbatim = true,
    },
};

const SYMBOL = [_]RecordKind{ .pin, .param, .impl, .line, .rect, .arc, .circle, .poly, .stext };
const BENCH = [_]RecordKind{
    .corner,
    .config,
    .sweep,
    .montecarlo,
    .optimize,
    .output,
    .spec,
    .code,
};
const SHCOMP_REST = [_]RecordKind{
    .inst, .wire, .label, .port, .noconn, .text, .shape, .constraint, .waive, .prose, .@"var",
    .body, .code,
};
const SHBENCH_HEAD = [_]RecordKind{
    .inst, .wire, .label, .noconn, .text, .shape, .constraint, .waive, .prose, .@"var",
};

/// Allowed record kinds per `FileKind`, each list in canonical writer order.
pub const FILE_RECORDS = [_][]const RecordKind{
    &(SYMBOL ++ [_]RecordKind{ .prose, .@"var", .body }),
    &(SYMBOL ++ SHCOMP_REST),
    &(SHBENCH_HEAD ++ BENCH),
    &.{ .lib, .plugin, .set },
    &.{.locked},
    &.{ .set, .key, .sim, .plugin_order },
    // journal: no known words, every record is free-form
    &.{},
    &.{.class},
};

fn fixed(slots: []const Ty) Shape {
    assert(slots.len < 9);
    assert(slots.len <= 8);
    return .{ .fixed = slots };
}

fn attr(key: []const u8, values: []const Ty) AttrSchema {
    assert(key.len > 0);
    assert(std.ascii.isAlphabetic(key[0]));
    return .{ .key = key, .shape = fixed(values) };
}

fn repeat(key: []const u8, values: []const Ty) AttrSchema {
    assert(key.len > 0);
    assert(values.len > 0);
    return repeated(attr(key, values));
}

fn repeated(a: AttrSchema) AttrSchema {
    assert(a.key.len > 0);
    assert(!a.repeat);
    var r = a;
    r.repeat = true;
    return r;
}

fn required(key: []const u8, values: []const Ty) AttrSchema {
    assert(key.len > 0);
    assert(values.len > 0);
    var a = attr(key, values);
    a.required = true;
    return a;
}

/// An attribute of `head` values, then any number of `Any`.
fn many(key: []const u8, head: []const Ty) AttrSchema {
    assert(key.len > 0);
    assert(head.len <= 8);
    var a = attr(key, head);
    a.shape.rest = .{ .many = A };
    return a;
}

fn rec(
    word: []const u8,
    rank: u8,
    key: schema.KeyRule,
    fields: Shape,
    attrs: []const AttrSchema,
) RecordSchema {
    assert(rank <= schema.RANK_MAX);
    assert(word.len > 0);
    assert(attrs.len <= 32);
    return .{
        .word = word,
        .rank = rank,
        .key = key,
        .sorted = rank == 3 or rank == 6,
        .fields = fields,
        .attrs = attrs,
    };
}

fn verbatim(r: RecordSchema) RecordSchema {
    assert(r.word.len > 0);
    assert(!r.verbatim);
    var v = r;
    v.verbatim = true;
    return v;
}

fn open(r: RecordSchema) RecordSchema {
    assert(r.word.len > 0);
    assert(!r.open);
    var v = r;
    v.open = true;
    return v;
}

fn sorted(r: RecordSchema) RecordSchema {
    assert(!r.sorted);
    assert(r.key != .position);
    var v = r;
    v.sorted = true;
    return v;
}

comptime {
    @setEvalBranchQuota(20_000);
    assert(RECORDS.len == @typeInfo(RecordKind).@"enum".field_names.len);
    assert(FILE_RECORDS.len == schema.FileKind.ALL.len);
    for (RECORDS, 0..) |row, i| {
        assert((row.word.len == 0) == (i == @backingInt(RecordKind.unknown)));
        assert(row.fields.fixed.len <= 8);
        assert(row.attrs.len <= 32);
        for (row.attrs) |a| {
            if (a.repeat or a.required) assert(a.shape.fixed.len > 0);
        }
    }
    for (FILE_RECORDS) |list| {
        for (list, 0..) |k, i| {
            const row = RECORDS[@backingInt(k)];
            assert((row.key == .position) == (row.rank == schema.RANK_POSITIONAL));
            if (i > 0) {
                const prev = RECORDS[@backingInt(list[i - 1])];
                assert(prev.rank <= row.rank);
                assert(@backingInt(list[i - 1]) < @backingInt(k));
                if (prev.rank == row.rank) assert(prev.sorted == row.sorted);
            }
        }
    }
}
