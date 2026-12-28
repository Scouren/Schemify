//! The edits of `schemify annotate`: the ops that put a planned impl on the cell, the config rule
//! each reaching bench gets, the benches themselves, and the in-memory commit that validates every
//! transaction before anything is written.
//!
//! Ops and texts live in the caller's arena; a committed document's canonical bytes are copied
//! there too. Refusals are texts; only allocation is an error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const platform = @import("../platform/platform.zig");
const spines = @import("../spines/spines.zig");
const scan = @import("../../entity/annotate/annotate.zig").scan;
const paths = platform.paths;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;
const Op = doc.Op;
const RecordBuf = doc.RecordBuf;
const Res = platform.Res;

/// The ops on the cell and whether they replace an impl of that name.
const CellOps = struct { ops: []Op, replaced: bool };

/// The ops that put `plan` on cell `d` as impl `imp`: the header's `default` first when
/// the cell had one impl and none named (so the default stays), then the impl and its body,
/// each a `put` keeping the old record's comments when the name exists, else an insert.
/// Refused: `imp` names an impl of another language.
pub fn cellOps(
    a: Allocator,
    d: *const doc.Document,
    imp: []const u8,
    plan: scan.Plan,
) Allocator.Error!Res(CellOps) {
    assert(imp.len > 0);
    const old = named(d, &d.impls, imp);
    if (old) |r| {
        const lang = d.strings.get(d.impls.items(.fields)[r][1]);
        if (!std.mem.eql(u8, lang, "spice")) return .{ .err = try std.fmt.allocPrint(
            a,
            "impl {s} is a {s} impl; annotate replaces only spice impls (pass --impl)",
            .{ imp, lang },
        ) };
    }
    var rec = try (try RecordBuf.init(.impl).field(a, imp)).field(a, "spice");
    if (plan.format) |f| rec = try rec.attr(a, "format", &.{ "spice", f });
    var body = try RecordBuf.init(.body).field(a, imp);
    body.verbatim = try a.dupe([]const u8, plan.body);
    var ops: std.ArrayList(Op) = try .initCapacity(a, 3);
    if (old == null and d.impls.len == 1 and d.headerValue("default") == null) {
        const only = d.strings.get(d.impls.items(.fields)[0][0]);
        const values = try a.dupe([]const u8, &.{only});
        ops.appendAssumeCapacity(.{ .set_attr = .{
            .target = .header,
            .key = "default",
            .values = values,
        } });
    }
    ops.appendAssumeCapacity(try upsert(a, d, .impls, rec));
    ops.appendAssumeCapacity(try upsert(a, d, .bodies, body));
    assert(ops.items.len >= 2);
    return .{ .ok = .{ .ops = ops.items, .replaced = old != null } };
}

/// A `put` of `rec` over the record of its name in `table` (its comments kept), else an
/// insert.
fn upsert(
    a: Allocator,
    d: *const doc.Document,
    comptime table: doc.TableId,
    rec: RecordBuf,
) Allocator.Error!Op {
    assert(rec.kind != .unknown);
    assert(rec.fields.len > 0);
    const t = d.tableConst(table);
    const row = named(d, t, rec.fields[0]) orelse return .{ .insert = .{ .rec = rec } };
    var r = rec;
    r.comments = (try d.record(a, .{ .table = table, .row = row })).comments;
    return .{ .put = .{ .target = .{ .kind = rec.kind, .key = rec.fields[0] }, .rec = r } };
}

/// The row of the record named `name` (field 0) in `t`.
fn named(d: *const doc.Document, t: *const doc.tables.Records, name: []const u8) ?u32 {
    assert(name.len > 0);
    for (t.items(.fields), 0..) |f, r| {
        if (f[0] != .none and std.mem.eql(u8, d.strings.get(f[0]), name)) return @intCast(r);
    }
    assert(t.len < 1 << 30);
    return null;
}

/// The reference bench `h` writes for cell `row`: `lib:stem` for a cell of a named
/// library, else `./stem`; the first that resolves to the cell from the bench, or null.
pub fn cellref(
    a: Allocator,
    p: *const Project,
    h: DocHandle,
    row: u32,
) Allocator.Error!?[]const u8 {
    assert(row < p.cells.rows.len);
    const stem = p.strings.get(p.cells.rows.items(.stem)[row]);
    const lib = p.libs.rows.items(.name)[p.cells.rows.items(.lib)[row]];
    const tries = [_]?[]const u8{
        if (lib.len > 0) try std.fmt.allocPrint(a, "{s}:{s}", .{ lib, stem }) else null,
        try std.fmt.allocPrint(a, "./{s}", .{stem}),
    };
    for (tries) |t| {
        const r = t orelse continue;
        const got = p.resolve(h, r) catch continue;
        if (got != row) continue;
        assert(std.mem.endsWith(u8, r, stem));
        return r;
    }
    return null;
}

/// What a bench's config gets: the op that adds the rule, or the rule already there
/// (`cell <ref> <impl>`, kept whatever impl it names).
pub const Config = union(enum) { add: Op, kept: []const u8 };

/// What `config <cfg>` of bench `h` needs to select impl `imp` of the cell at `row`
/// (reference `cref`): the config inserted, a `cell` line set on it, or nothing.
pub fn configOp(
    a: Allocator,
    p: *const Project,
    h: DocHandle,
    rule: Rule,
) Allocator.Error!Config {
    assert(rule.cref.len > 0);
    const d = p.doc(h).?; // an open bench
    assert(rule.row < p.cells.rows.len);
    const values = try a.dupe([]const u8, &.{ rule.cref, rule.imp });
    const r = named(d, &d.configs, rule.config) orelse {
        const rec = try (try RecordBuf.init(.config).field(a, rule.config)).attr(a, "cell", values);
        return .{ .add = .{ .insert = .{ .rec = rec } } };
    };
    const span = d.configs.items(.attrs)[r];
    for (span.start..span.end()) |k| {
        if (!std.mem.eql(u8, d.strings.get(d.pool.attr_key.items[k]), "cell")) continue;
        const vals = d.pool.values(@intCast(k));
        if (vals.len != 2) continue;
        const c = d.strings.get(vals[0]);
        const got = p.resolve(h, c) catch continue;
        if (got != rule.row) continue;
        const i = d.strings.get(vals[1]);
        return .{ .kept = try std.fmt.allocPrint(a, "cell {s} {s}", .{ c, i }) };
    }
    return .{ .add = .{ .set_attr = .{
        .target = .{ .kind = .config, .key = rule.config },
        .key = "cell",
        .values = values,
    } } };
}

/// A config rule to place: `config <config>` selects impl `imp` of the cell at `row`,
/// named `cref` from the bench.
pub const Rule = struct { config: []const u8, cref: []const u8, imp: []const u8, row: u32 };

/// One bench and its file.
pub const Bench = struct { row: u32, path: []const u8 };

/// The project's benches with their files, in path order: those of the project and of
/// `path` libraries (a `git` or `url` library is fetched, never written).
pub fn benches(a: Allocator, o: *const spines.Opened) Allocator.Error![]Bench {
    assert(o.lib_dir.len == o.project.libs.rows.len);
    const p = &o.project;
    const c = p.cells.rows.slice();
    var out: std.ArrayList(Bench) = .empty;
    for (c.items(.kind), c.items(.lib), 0..) |kind, lib, r| {
        if (kind != .shbench) continue;
        switch (p.libs.rows.items(.source)[lib]) {
            .project, .path => {},
            else => continue,
        }
        const dir = o.lib_dir[lib] orelse continue;
        const rel = try spines.load.cellRelpath(a, p, @intCast(r));
        try out.append(a, .{ .row = @intCast(r), .path = try spines.load.join(a, dir, rel) });
    }
    std.mem.sortUnstable(Bench, out.items, {}, lessPath);
    assert(out.items.len <= c.len);
    return out.items;
}

fn lessPath(_: void, x: Bench, y: Bench) bool {
    assert(x.path.len > 0);
    assert(y.path.len > 0);
    return paths.order(x.path, y.path) == .lt;
}

/// Commits `ops` to document `h` in memory and returns its canonical bytes (null:
/// unchanged), or why `doc` refused the transaction or the save.
pub fn commit(
    a: Allocator,
    gpa: Allocator,
    p: *Project,
    h: DocHandle,
    ops: []Op,
) Allocator.Error!Res(?[]const u8) {
    assert(ops.len > 0);
    const req: doc.requests.EditRequest = .{
        .doc = h,
        .edit = .{ .tx = .{ .label = "annotate", .mode = .commit, .ops = ops } },
    };
    var outcomes: std.ArrayList(doc.requests.Outcome) = .empty;
    defer outcomes.deinit(gpa);
    try p.applyEdits(gpa, a, &.{req}, &outcomes);
    assert(outcomes.items.len == 1); // one outcome per request
    switch (outcomes.items[0]) {
        .committed => {},
        .rejected => |errs| {
            var why: std.ArrayList(u8) = .empty;
            for (errs, 0..) |e, i| {
                const sep = if (i > 0) ", " else "";
                try why.print(a, "{s}op {d}: {s}", .{ sep, e.op, e.code.asStr() });
            }
            return .{ .err = try std.fmt.allocPrint(a, "edit refused: {s}", .{why.items}) };
        },
        .refused => |code| return .{
            .err = try std.fmt.allocPrint(a, "edit refused: {s}", .{code.asStr()}),
        },
        else => unreachable, // a committed transaction commits or is refused
    }
    const bytes = p.save(gpa, h) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |c| return .{ .err = try std.fmt.allocPrint(a, "save refused: {s}", .{
            doc.Code.fromError(c).asStr(),
        }) },
    };
    const b = bytes orelse return .{ .ok = null };
    defer gpa.free(b);
    return .{ .ok = try a.dupe(u8, b) };
}

/// `path` relative to `cwd` when it lies below it, else absolute; `/`-separated.
pub fn shown(a: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]const u8 {
    assert(cwd.len > 0);
    assert(cwd[0] == '/');
    const abs = try paths.absolute(a, cwd, path);
    return (try paths.relPath(a, try paths.normal(a, cwd), abs)) orelse abs;
}
