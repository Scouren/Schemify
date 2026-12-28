//! Findings in, the sorted violations table out: the check code table, a finding's key and its
//! order, and the `Violations` table every check pass writes.
//!
//! A `Violation` is a 24-byte plain row: every text (cell, path, param and the detail) is a `Name`
//! in the arena of the table's owner (`CellState.names`, `Elab.names`), so equal rows are equal
//! bytes. `Violations.rows` is sorted by key and unique per key; capacity `VIOLATIONS_MAX`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const ObjId = doc.ObjId;

/// Check codes (`E035`, `E036`, `W037`, `W040` are elab amendments). Declaration order is the
/// discriminant order.
pub const Code = enum(u8) {
    E001,
    E002,
    E003,
    W004,
    E005,
    E006,
    W007,
    E008,
    E009,
    W010,
    E011,
    E012,
    E013,
    E014,
    W016,
    E030,
    E031,
    E032,
    E033,
    E034,
    E035,
    E036,
    W037,
    E038,
    E039,
    W040,
    I005,

    /// Returns the code as written in reports (`"E005"`).
    pub fn asStr(c: Code) []const u8 {
        const s = @tagName(c);
        assert(s.len == 4);
        return s;
    }

    /// Returns the severity, from the code's letter.
    pub fn severity(c: Code) Severity {
        const letter = c.asStr()[0];
        assert(letter == 'E' or letter == 'W' or letter == 'I');
        return switch (letter) {
            'E' => .err,
            'W' => .warning,
            else => .info,
        };
    }

    /// Returns whether a `waive` record can downgrade it to `I005`.
    pub fn waivable(c: Code) bool {
        const w = switch (c) {
            .E005, .E006, .E032, .E038, .E039 => true,
            else => false,
        };
        assert(!w or c.severity() == .err);
        return w;
    }

    /// Returns the spec meaning.
    pub fn meaning(c: Code) []const u8 {
        const m: []const u8 = switch (c) {
            .E001 => "missing lib/cell, or bench instantiated",
            .E002 => "impl pins differ from symbol pins",
            .E003 => "shorted names on one net",
            .W004 => "instance pin unconnected",
            .E005 => "param outside min/max",
            .E006 => "param not in choices",
            .W007 => "override of unknown param",
            .E008 => "expression error",
            .E009 => "duplicate instance name in a cell",
            .W010 => "real-domain pin on an analog/digital net",
            .E011 => "bus width mismatch",
            .E012 => "port without interface pin, or interface pin without port",
            .E013 => "dialect unsupported by selected impl",
            .E014 => "hierarchy recursion",
            .W016 => "net with a single connection",
            .E030 => "override of computed param",
            .E031 => "config names an impl the cell lacks",
            .E032 => "param off grid/step",
            .E033 => ".control in a code block for xyce, hspice or ltspice",
            .E034 => "undefined ${NAME} in code, body or corner path",
            .E035 => "unknown corner or config",
            .E036 => "inherited pins of one name with different default nets",
            .W037 => "config inst rule names a path no instance has",
            .E038 => "param value fails its valid rule",
            .E039 => "Virtuoso-derived value is stale",
            .W040 => "model ports differ from the symbol pins",
            .I005 => "waived violation",
        };
        assert(m.len > 0);
        return m;
    }
};

/// How much a violation matters: `err` blocks Run and netlisting. Order `err < warning < info` (the
/// annotation order).
pub const Severity = enum(u8) { err, warning, info };

/// One finding, keyed by (code text, cell text, object, path text, param text).
pub const Violation = extern struct {
    code: Code,
    _pad: [3]u8 = .{ 0, 0, 0 },
    /// Display name of the cell whose document holds the object.
    cell: Name,
    /// The object id in that document, or `.none`.
    object: ObjId = .none,
    /// Hierarchical instance path (`/X1/X3`), or `NONE` for every path through the object.
    path: Name = names_mod.NONE,
    /// Param, pin, net or impl name, or `NONE`.
    param: Name = names_mod.NONE,
    /// Human-readable detail, interned in the owner's arena.
    detail: Name = names_mod.NONE,

    /// Returns whether both rows are equal in every field.
    pub fn eql(a: Violation, b: Violation) bool {
        return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    }
};

comptime {
    assert(@sizeOf(Violation) == 24);
    assert(@sizeOf(Code) == 1);
}

/// Most violations one table holds (ARCHITECTURE capacity).
pub const VIOLATIONS_MAX: usize = 1 << 20;

/// Rows that left and rows that entered a findings table, each in key order. A row whose
/// key stayed but whose detail changed is in both.
pub const Delta = struct {
    gone: std.ArrayList(Violation) = .empty,
    added: std.ArrayList(Violation) = .empty,

    /// Frees both lists.
    pub fn deinit(d: *Delta, gpa: Allocator) void {
        assert(d.gone.items.len <= VIOLATIONS_MAX * 2);
        assert(d.added.items.len <= VIOLATIONS_MAX * 2);
        d.gone.deinit(gpa);
        d.added.deinit(gpa);
        d.* = undefined;
    }

    /// Empties both lists, keeping their memory.
    pub fn clear(d: *Delta) void {
        d.gone.clearRetainingCapacity();
        d.added.clearRetainingCapacity();
        assert(d.gone.items.len == 0);
    }
};

/// Sorts `rows` stably by key and keeps the first row of each key, in place; returns how many
/// rows remain (a prefix of `rows`).
pub fn sortFirstOfKey(rows: []Violation, names: *const Names) usize {
    std.mem.sort(Violation, rows, names, lessKey);
    var kept: usize = 0;
    for (rows) |r| {
        if (kept > 0 and cmpKey(&rows[kept - 1], &r, names) == .eq) continue;
        rows[kept] = r;
        kept += 1;
    }
    return kept;
}

/// Violations, sorted by key and unique per key.
pub const Violations = struct {
    rows: std.ArrayList(Violation) = .empty,

    /// Frees the rows.
    pub fn deinit(v: *Violations, gpa: Allocator) void {
        assert(v.rows.items.len <= VIOLATIONS_MAX);
        v.rows.deinit(gpa);
        v.* = undefined;
    }

    /// Takes `rows` (owned by `gpa`), sorts them stably by key and keeps the first row of
    /// each key; past `VIOLATIONS_MAX` rows the tail is dropped.
    pub fn fromRows(
        gpa: Allocator,
        rows: std.ArrayList(Violation),
        names: *const Names,
    ) Allocator.Error!Violations {
        var list = rows;
        list.shrinkRetainingCapacity(@min(sortFirstOfKey(list.items, names), VIOLATIONS_MAX));
        assert(list.items.len <= VIOLATIONS_MAX);
        try list.ensureUnusedCapacity(gpa, list.items.len / 8 + 64);
        return .{ .rows = list };
    }

    /// What changed from `old` to `v` (same arena): appends the rows only `old` has to
    /// `out.gone` and the rows only `v` has to `out.added`. One merge pass.
    pub fn diff(
        v: *const Violations,
        gpa: Allocator,
        old: *const Violations,
        names: *const Names,
        out: *Delta,
    ) Allocator.Error!void {
        const a = old.rows.items;
        const b = v.rows.items;
        const gone0 = out.gone.items.len;
        const added0 = out.added.items.len;
        try out.gone.ensureUnusedCapacity(gpa, a.len); // each old row leaves at most once
        try out.added.ensureUnusedCapacity(gpa, b.len);
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.len and j < b.len) {
            if (a[i].eql(b[j])) {
                i += 1;
                j += 1;
                continue;
            }
            switch (cmpKey(&a[i], &b[j], names)) {
                .lt => {
                    out.gone.appendAssumeCapacity(a[i]);
                    i += 1;
                },
                .gt => {
                    out.added.appendAssumeCapacity(b[j]);
                    j += 1;
                },
                .eq => {
                    out.gone.appendAssumeCapacity(a[i]);
                    out.added.appendAssumeCapacity(b[j]);
                    i += 1;
                    j += 1;
                },
            }
        }
        assert(i == a.len or j == b.len);
        out.gone.appendSliceAssumeCapacity(a[i..]);
        out.added.appendSliceAssumeCapacity(b[j..]);
        assert(a.len - (out.gone.items.len - gone0) == b.len - (out.added.items.len - added0));
    }

    /// Returns whether any row blocks (severity `err`).
    pub fn blocking(v: *const Violations) bool {
        assert(v.rows.items.len <= VIOLATIONS_MAX);
        for (v.rows.items) |r| if (r.code.severity() == .err) return true;
        return false;
    }

    /// Returns how many rows have `code`.
    pub fn count(v: *const Violations, code: Code) usize {
        var n: usize = 0;
        for (v.rows.items) |r| n += @intFromBool(r.code == code);
        assert(n <= v.rows.items.len);
        return n;
    }
};

/// Orders violations by their key (code text, cell, object, path, param).
pub fn cmpKey(a: *const Violation, b: *const Violation, names: *const Names) std.math.Order {
    var order: std.math.Order = if (a.code == b.code)
        .eq
    else
        std.mem.order(u8, a.code.asStr(), b.code.asStr());
    if (order == .eq) order = names.cmp(a.cell, b.cell);
    if (order == .eq) order = std.math.order(@backingInt(a.object), @backingInt(b.object));
    if (order == .eq) order = names.cmp(a.path, b.path);
    if (order == .eq) order = names.cmp(a.param, b.param);
    if (order == .eq) {
        assert(a.code == b.code);
        assert(a.object == b.object);
    }
    return order;
}

/// Formats a detail text and interns it in `names` (the arena the finding's table uses).
pub fn fmt(
    gpa: Allocator,
    names: *Names,
    comptime f: []const u8,
    args: anytype,
) Allocator.Error!Name {
    const t = try std.fmt.allocPrint(gpa, f, args);
    defer gpa.free(t);
    assert(t.len > 0); // every finding has text
    const n = try names.intern(gpa, t);
    assert(n != names_mod.NONE);
    return n;
}

/// `v` with its detail formatted from `f` and `args` and interned in `names`; `v.detail` is
/// ignored. Name fields of `v` that need interning are interned before the detail.
pub fn row(
    gpa: Allocator,
    names: *Names,
    v: Violation,
    comptime f: []const u8,
    args: anytype,
) Allocator.Error!Violation {
    var r = v;
    r.detail = try fmt(gpa, names, f, args);
    return r;
}

/// `cmpKey(a, b) == .lt` (a sort predicate).
pub fn lessKey(names: *const Names, a: Violation, b: Violation) bool {
    return cmpKey(&a, &b, names) == .lt;
}

const testing = std.testing;

test "codes have severity by letter and only gating is waivable" {
    try testing.expectEqual(Severity.err, Code.E005.severity());
    try testing.expectEqual(Severity.warning, Code.W016.severity());
    try testing.expectEqual(Severity.info, Code.I005.severity());
    var got: [5]Code = undefined;
    var n: usize = 0;
    for ([_]Code{ .E001, .E005, .E006, .E032, .E030 }) |c| {
        if (c.waivable()) {
            got[n] = c;
            n += 1;
        }
    }
    try testing.expectEqualSlices(Code, &.{ .E005, .E006, .E032 }, got[0..n]);
    try testing.expect(Code.E039.waivable());
    try testing.expect(Code.E038.waivable());
    try testing.expectEqualStrings("I005", Code.I005.asStr());
    try testing.expectEqualStrings("E035", Code.E035.asStr());
}

fn contains(rows: []const Violation, r: Violation) bool {
    for (rows) |x| if (x.eql(r)) return true;
    return false;
}

test "sortFirstOfKey keeps the first input row of each key, in key order" {
    const gpa = testing.allocator;
    var names: Names = .{};
    defer names.deinit(gpa);
    const cell = try names.intern(gpa, "c");
    const n = 100; // past the insertion-sort size, so an unstable sort would show
    var rows: [n]Violation = undefined;
    var first: [6]?Name = @splat(null); // by (code, object): the detail of the first row
    var rng: Xs = .{ .s = 0x9e37_79b9 };
    for (&rows, 0..) |*r, i| {
        const k = rng.next(6);
        var text: [8]u8 = undefined;
        const mark_text = std.fmt.bufPrint(&text, "r{d}", .{i}) catch unreachable;
        const mark = try names.intern(gpa, mark_text);
        r.* = .{
            .code = if (k < 3) .E005 else .E011,
            .cell = cell,
            .object = @fromBackingInt(@as(u32, @intCast(k % 3))),
            .detail = mark,
        };
        if (first[k] == null) first[k] = mark;
    }
    const kept = sortFirstOfKey(&rows, &names);
    var want: usize = 0;
    for (first) |f| {
        if (f == null) continue;
        try testing.expectEqual(f.?, rows[want].detail);
        want += 1;
    }
    try testing.expectEqual(want, kept);
}

test "diff equals a set difference of sorted unique rows" {
    const gpa = testing.allocator;
    var names: Names = .{};
    defer names.deinit(gpa);
    const cell = try names.intern(gpa, "c");
    const params = [_]Name{
        try names.intern(gpa, "a"),
        try names.intern(gpa, "b"),
        try names.intern(gpa, ""),
    };
    const details = [_]Name{ try names.intern(gpa, "d0"), try names.intern(gpa, "d1") };
    var rng: Xs = .{ .s = 0x2545_f491 };
    for (0..300) |_| {
        var a: std.ArrayList(Violation) = .empty;
        var b: std.ArrayList(Violation) = .empty;
        for ([_]*std.ArrayList(Violation){ &a, &b }) |list| {
            for (0..rng.next(8)) |_| {
                const codes = [_]Code{ .E005, .W016, .E011 };
                const code = codes[rng.next(3)];
                const param = params[rng.next(3)];
                const object: ObjId = @fromBackingInt(@as(u32, @intCast(rng.next(2))));
                try list.append(
                    gpa,
                    .{
                        .code = code,
                        .cell = cell,
                        .object = object,
                        .param = param,
                        .detail = details[rng.next(2)],
                    },
                );
            }
        }
        var old = try Violations.fromRows(gpa, a, &names);
        defer old.deinit(gpa);
        var new = try Violations.fromRows(gpa, b, &names);
        defer new.deinit(gpa);
        var d: Delta = .{};
        defer d.deinit(gpa);
        try new.diff(gpa, &old, &names, &d);
        var want_gone: std.ArrayList(Violation) = .empty;
        defer want_gone.deinit(gpa);
        for (old.rows.items) |r| if (!contains(new.rows.items, r)) try want_gone.append(gpa, r);
        var want_came: std.ArrayList(Violation) = .empty;
        defer want_came.deinit(gpa);
        for (new.rows.items) |r| if (!contains(old.rows.items, r)) try want_came.append(gpa, r);
        try testing.expectEqualSlices(Violation, want_gone.items, d.gone.items);
        try testing.expectEqualSlices(Violation, want_came.items, d.added.items);
    }
}

/// The test xorshift (`seed % n`).
const Xs = struct {
    s: u64,
    fn next(x: *Xs, n: u64) usize {
        x.s ^= x.s << 13;
        x.s ^= x.s >> 7;
        x.s ^= x.s << 17;
        return @intCast(x.s % n);
    }
};
