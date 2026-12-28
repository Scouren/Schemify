//! Record schemas: the types that describe as data, and the lookups the reader, writer and merge
//! make into the tables of `records.zig`. Owns nothing at run time; every rule and ordering
//! decision of the codec comes from those `pub const` tables. Lookups never fail; out-of-range
//! ranks are asserted.

const std = @import("std");
const assert = std.debug.assert;
const diag = @import("diag.zig");
const id = @import("id.zig");
const scalar = @import("scalar.zig");
const tables = @import("records.zig");

/// The file kinds, named by the third word of the header line.
pub const FileKind = enum(u8) {
    shprim,
    shcomp,
    shbench,
    project,
    lock,
    config,
    journal,
    techmap,

    /// Every file kind, in declaration order.
    pub const ALL = [_]FileKind{
        .shprim,
        .shcomp,
        .shbench,
        .project,
        .lock,
        .config,
        .journal,
        .techmap,
    };

    /// Returns the header word (`shcomp`, `project`, ...).
    pub fn asStr(k: FileKind) []const u8 {
        assert(@backingInt(k) < ALL.len);
        const word = @tagName(k);
        assert(word.len > 0);
        return word;
    }

    /// Parses a header kind word; `error.UnknownWord` for anything not in
    pub fn parse(word: []const u8) error{UnknownWord}!FileKind {
        assert(ALL.len == 8);
        assert(word.len < 1 << 30);
        for (ALL) |k| {
            if (std.mem.eql(u8, k.asStr(), word)) return k;
        }
        return error.UnknownWord;
    }

    /// Returns the record kinds this file kind allows, in canonical writer order (the header
    /// is always allowed and not listed).
    pub fn records(k: FileKind) []const RecordKind {
        assert(@backingInt(k) < tables.FILE_RECORDS.len);
        const list = tables.FILE_RECORDS[@backingInt(k)];
        assert(list.len <= 22);
        return list;
    }

    /// Resolves a record word for this file kind only (`pin` in a `.shbench` is null).
    pub fn lookup(k: FileKind, word: []const u8) ?RecordKind {
        for (k.records()) |r| {
            if (std.mem.eql(u8, r.asStr(), word)) {
                assert(r != .header);
                assert(r != .unknown);
                return r;
            }
        }
        return null;
    }

    /// Returns whether the writer sorts rank `rank` of this file kind by (kind, key).
    pub fn rankSorted(k: FileKind, rank: u8) bool {
        assert(rank <= RANK_MAX);
        var sorted = false;
        for (k.records()) |r| sorted = sorted or (r.rank() == rank and r.schema().sorted);
        if (rank == RANK_POSITIONAL) assert(!sorted);
        return sorted;
    }
};

/// Every record word the reader knows, across all file kinds. Declaration order is the
/// writer's kind order inside sorted ranks and the identity order of merge and diff.
pub const RecordKind = enum(u8) {
    header,
    pin,
    param,
    impl,
    line,
    rect,
    arc,
    circle,
    poly,
    stext,
    inst,
    wire,
    label,
    port,
    noconn,
    text,
    shape,
    constraint,
    waive,
    prose,
    @"var",
    body,
    corner,
    config,
    sweep,
    montecarlo,
    optimize,
    output,
    spec,
    code,
    lib,
    plugin,
    set,
    locked,
    key,
    sim,
    plugin_order,
    class,
    /// A word unknown to this reader, kept because the file's version is newer.
    unknown,

    /// Returns this kind's schema row.
    pub fn schema(k: RecordKind) *const RecordSchema {
        assert(@backingInt(k) < tables.RECORDS.len);
        const row = &tables.RECORDS[@backingInt(k)];
        assert((row.word.len == 0) == (k == .unknown));
        return row;
    }

    /// Returns the record word (`"schemify"` for the header, `""` for `unknown`).
    pub fn asStr(k: RecordKind) []const u8 {
        assert(@backingInt(k) < tables.RECORDS.len);
        const word = k.schema().word;
        assert((word.len == 0) == (k == .unknown));
        return word;
    }

    /// Returns the section rank; `unknown` returns `RANK_INHERIT`.
    pub fn rank(k: RecordKind) u8 {
        const r = k.schema().rank;
        if (k == .unknown) assert(r == RANK_INHERIT) else assert(r <= RANK_MAX);
        return r;
    }

    /// Returns how records of this kind are identified.
    pub fn keyRule(k: RecordKind) KeyRule {
        assert(@backingInt(k) < tables.RECORDS.len);
        const rule = k.schema().key;
        assert((rule == .header) == (k == .header));
        return rule;
    }
};

/// How a record is identified.
pub const KeyRule = enum(u8) {
    /// The single header record.
    header,
    /// Field 0 is an id, unique per file across all id-bearing kinds (`W001`).
    id,
    /// Field 0 is a name, unique within the kind (`E024`).
    name,
    /// Fields 0 and 1 together are the name (`locked <type> <name>`).
    type_name,
    /// No identity: position is identity (rank 2 graphics).
    position,
};

/// What a value in a positional slot must look like.
pub const Ty = union(enum) {
    any,
    /// An object id defining this record.
    id,
    /// An object id referring to another record; merge rewrites it on re-id.
    id_ref,
    coord,
    number,
    orient,
    bool,
    /// One of the listed words.
    choice: []const []const u8,

    /// The outcome of `check`.
    pub const Checked = union(enum) {
        ok,
        /// A valid coordinate and its milli-units.
        coord: i32,
        bad: struct { code: diag.Code, detail: []const u8 },
    };

    /// Checks value `v` against this slot type; the reader and the doc layer's record checks share
    /// it, so both report the same code and detail.
    pub fn check(ty: Ty, v: []const u8) Checked {
        assert(v.len < 1 << 30);
        const ok: bool, const detail: []const u8 = switch (ty) {
            .any => return .ok,
            .coord => {
                const m = scalar.parseCoord(v) catch |e| return .{ .bad = switch (e) {
                    error.NotNumber => .{ .code = .E029, .detail = "expected a coordinate number" },
                    error.NotRepresentable => .{
                        .code = .E022,
                        .detail = "needs more than 3 fractional digits or overflows " ++
                            "i32 milli-units",
                    },
                } };
                return .{ .coord = m };
            },
            .id, .id_ref => .{
                id.isId(v),
                "expected an id (1-13 lowercase Crockford base32 chars)",
            },
            .number => .{ scalar.isNumber(v), "expected a number `-?digits(.digits)?`" },
            .orient => .{
                if (scalar.Orient.parse(v)) |_| true else |_| false,
                "expected R0 R90 R180 R270 MR0 MR90 MR180 MR270",
            },
            .bool => .{
                std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "false"),
                "expected true or false",
            },
            .choice => |words| .{ inList(words, v), "value not in the allowed set" },
        };
        assert(detail.len > 0);
        return if (ok) .ok else .{ .bad = .{ .code = .E029, .detail = detail } };
    }
};

/// How many values may follow the fixed slots.
pub const Rest = union(enum) {
    none,
    /// Zero or one.
    optional: Ty,
    /// Zero or more.
    many: Ty,
    /// An even number (coordinate pairs).
    pairs: Ty,
};

/// The values a record line or attribute line carries after its word.
pub const Shape = struct {
    /// Required slots, in order (at most 8).
    fixed: []const Ty,
    rest: Rest = .none,

    /// Returns null when `n` values fit this shape's arity, else the `E029` detail.
    pub fn checkArity(s: Shape, n: usize) ?[]const u8 {
        assert(n < 1 << 30);
        assert(s.fixed.len <= 8);
        if (n < s.fixed.len) return "too few values";
        const extra = n - s.fixed.len;
        const ok = switch (s.rest) {
            .none => extra == 0,
            .optional => extra <= 1,
            .many => true,
            .pairs => extra % 2 == 0,
        };
        return if (ok) null else "wrong number of values";
    }

    /// Returns the type of slot `i`, or null past the end of an arity-bounded shape.
    pub fn ty(s: Shape, i: usize) ?Ty {
        assert(s.fixed.len <= 8);
        assert(i < 1 << 30);
        if (i < s.fixed.len) return s.fixed[i];
        return switch (s.rest) {
            .none => null,
            .optional, .many, .pairs => |t| t,
        };
    }
};

/// A known attribute of a record kind.
pub const AttrSchema = struct {
    key: []const u8,
    shape: Shape,
    /// Missing -> `E029`.
    required: bool = false,
    /// May appear more than once; merge then identifies each line by key + first value.
    repeat: bool = false,
};

/// Everything the format layer knows about one record kind.
// tidy: allow(bool-heavy-struct) comptime schema rows, read per record, never a hot table
pub const RecordSchema = struct {
    word: []const u8,
    /// Positional values on the record line.
    fields: Shape,
    /// Known attributes (at most 32); unknown ones are kept and written after them.
    attrs: []const AttrSchema,
    key: KeyRule,
    /// Section rank; records must appear in non-decreasing rank (`E023`).
    rank: u8,
    /// The writer sorts this kind by key (ranks 3 and 6, the lockfile).
    sorted: bool,
    /// Any attribute word is a known attribute.
    open: bool = false,
    /// The record may carry `| text` verbatim lines.
    verbatim: bool = false,

    /// A known attribute and its index in `attrs`.
    pub const Hit = struct { index: u5, schema: *const AttrSchema };

    /// Finds a known attribute by word.
    pub fn attr(s: *const RecordSchema, key: []const u8) ?Hit {
        assert(key.len < 1 << 30);
        assert(s.attrs.len <= 32);
        for (s.attrs, 0..) |*a, i| {
            if (std.mem.eql(u8, a.key, key)) return .{ .index = @intCast(i), .schema = a };
        }
        return null;
    }

    /// Returns whether the writer treats attribute `key` as known (written first).
    pub fn knowsAttr(s: *const RecordSchema, key: []const u8) bool {
        assert(key.len < 1 << 30);
        const known = s.open or s.attr(key) != null;
        assert(known or !s.open);
        return known;
    }
};

/// Rank of `unknown`: the record takes the rank of the known record before it.
pub const RANK_INHERIT: u8 = std.math.maxInt(u8);
/// The one rank whose records have no identity (symbol graphics).
pub const RANK_POSITIONAL: u8 = 2;
/// Highest rank any record kind has.
pub const RANK_MAX: u8 = 6;
/// The forms of a rank-3 `shape`.
pub const SHAPE_FORMS = [_][]const u8{ "line", "rect", "arc", "circle", "poly" };

/// Whether `n` values may follow `shape <id> <form>`: 4 for `line`/`rect`, 5 for `arc`,
/// 3 for `circle`, an even count >= 4 for `poly`; null for a form outside `SHAPE_FORMS`.
pub fn shapeArity(form: []const u8, n: usize) ?bool {
    const eq = std.mem.eql;
    const ok = if (eq(u8, form, "line") or eq(u8, form, "rect"))
        n == 4
    else if (eq(u8, form, "arc"))
        n == 5
    else if (eq(u8, form, "circle"))
        n == 3
    else if (eq(u8, form, "poly"))
        n >= 4 and n % 2 == 0
    else {
        assert(!inList(&SHAPE_FORMS, form));
        return null;
    };
    assert(inList(&SHAPE_FORMS, form));
    return ok;
}

fn inList(words: []const []const u8, v: []const u8) bool {
    assert(words.len > 0);
    for (words) |w| {
        if (std.mem.eql(u8, w, v)) return true;
    }
    return false;
}

test "table rows are consistent" {
    const t = std.testing;
    for (FileKind.ALL) |fk| {
        try t.expectEqual(fk, try FileKind.parse(fk.asStr()));
        const kinds = fk.records();
        for (kinds, 0..) |k, i| {
            try t.expect(k != .header and k != .unknown);
            try t.expectEqual(@as(?RecordKind, k), fk.lookup(k.asStr()));
            if (i > 0) {
                try t.expect(kinds[i - 1].rank() <= k.rank());
                try t.expect(@backingInt(kinds[i - 1]) < @backingInt(k));
            }
            for (kinds) |p| {
                if (p.rank() == k.rank()) try t.expectEqual(k.schema().sorted, p.schema().sorted);
            }
            try t.expectEqual(k.keyRule() == .position, k.rank() == RANK_POSITIONAL);
            try t.expect(k.rank() <= RANK_MAX);
            try t.expect(k.schema().attrs.len <= 32);
        }
    }
    try t.expectError(error.UnknownWord, FileKind.parse("schematic"));
    try t.expectEqual(@as(?RecordKind, null), FileKind.shbench.lookup("pin"));
    try t.expectEqual(@as(?RecordKind, .code), FileKind.shcomp.lookup("code"));
    for (
        [_][]const u8{ "corner", "config", "sweep", "montecarlo", "optimize", "output", "spec" },
    ) |w| {
        try t.expectEqual(@as(?RecordKind, null), FileKind.shcomp.lookup(w));
    }
    try t.expectEqual(@as(?RecordKind, null), FileKind.shprim.lookup("code"));
    try t.expectEqual(@as(?RecordKind, .plugin_order), FileKind.config.lookup("plugin"));
    try t.expectEqual(@as(?RecordKind, .plugin), FileKind.project.lookup("plugin"));
}

test "rows match the spec tables" {
    const t = std.testing;
    const rows = [_]struct { RecordKind, []const u8, u8, KeyRule }{
        .{ .pin, "pin", 1, .name },          .{ .line, "line", 2, .position },
        .{ .inst, "inst", 3, .id },          .{ .waive, "waive", 3, .id },
        .{ .prose, "prose", 4, .id },        .{ .body, "body", 5, .name },
        .{ .code, "code", 6, .name },        .{ .locked, "locked", 1, .type_name },
        .{ .class, "class", 1, .type_name },
    };
    for (rows) |r| {
        try t.expectEqualStrings(r[1], r[0].asStr());
        try t.expectEqual(r[2], r[0].rank());
        try t.expectEqual(r[3], r[0].keyRule());
    }
    const inst = RecordKind.inst.schema();
    try t.expect(inst.open and inst.sorted and !inst.verbatim);
    try t.expect(inst.attr("at").?.schema.required);
    try t.expect(inst.attr("cached").?.schema.repeat);
    try t.expect(RecordKind.locked.schema().sorted and !RecordKind.lib.schema().sorted);
    try t.expect(RecordKind.prose.schema().verbatim and RecordKind.code.schema().verbatim);
    try t.expect(!RecordKind.@"var".schema().verbatim);
    try t.expectEqual(RANK_INHERIT, RecordKind.unknown.rank());
}
