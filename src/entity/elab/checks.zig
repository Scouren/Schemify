//! The Checks table: the active document's findings as columns a pane reads without touching the
//! elab state, rebuilt only when a check pass moved.
//!
//! Columns `code`, `object`, `cell`, `path`, `param`, `detail` are one row per violation, in
//! the state's order (errors by key), but for the net of an unconnected pin, which says the same
//! as the pin's own row under a made-up name, and those of the ports of a cell without a symbol,
//! whose one finding says what is wrong. The texts are copies in the table's own arena, so a
//! pane's row ids stay valid while the state is rebuilt. `epoch` is bumped on every
//! rebuild, `pass` names the check pass the rows came from (0: none), and `doc` the
//! document. Capacity: `violations.VIOLATIONS_MAX` rows. Failure: allocation only.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const state = @import("state.zig");
const violations = @import("violations.zig");
const names_mod = @import("names.zig");

/// Errors of other cells listed at most.
const BELOW_MAX = 1000;

/// The finding columns, one row per violation.
pub const Checks = struct {
    code: std.ArrayList(violations.Code) = .empty,
    object: std.ArrayList(doc.ObjId) = .empty,
    cell: std.ArrayList([]const u8) = .empty,
    path: std.ArrayList([]const u8) = .empty,
    param: std.ArrayList([]const u8) = .empty,
    detail: std.ArrayList([]const u8) = .empty,
    /// Owns the texts.
    arena: std.heap.ArenaAllocator.State = .{},
    /// Bumped on every `rebuild` and `clear`.
    epoch: u32 = 0,
    /// The check pass the rows came from; 0 with no rows.
    pass: u64 = 0,
    /// The document the rows are of.
    doc: ?doc.open.DocHandle = null,

    /// Frees every column and the texts.
    pub fn deinit(c: *Checks, gpa: Allocator) void {
        assert(c.code.items.len == c.detail.items.len);
        inline for (.{ "code", "object", "cell", "path", "param", "detail" }) |f| {
            @field(c, f).deinit(gpa);
        }
        c.arena.promote(gpa).deinit();
        c.* = undefined;
    }

    /// The number of rows.
    pub fn len(c: *const Checks) u32 {
        assert(c.code.items.len == c.object.items.len);
        return @intCast(c.code.items.len);
    }

    /// The rows with severity `s`.
    pub fn count(c: *const Checks, s: violations.Severity) u32 {
        var n: u32 = 0;
        for (c.code.items) |k| n += @intFromBool(k.severity() == s);
        assert(n <= c.len());
        return n;
    }

    /// Whether `st` (of document `h`) holds rows this table does not.
    pub fn stale(c: *const Checks, h: doc.open.DocHandle, st: *const state.CellState) bool {
        assert(st.pass != 0);
        const same = if (c.doc) |d| d.eql(h) else false;
        return !same or c.pass != st.pass;
    }

    // tidy: allow-fn(allocation-in-loop) four short copies per finding, in the table's arena
    /// Replaces the rows with `st`'s violations (`h`'s state); bumps the epoch.
    pub fn rebuild(
        c: *Checks,
        gpa: Allocator,
        h: doc.open.DocHandle,
        st: *const state.CellState,
    ) Allocator.Error!void {
        const rows = st.violations.rows.items;
        // The unconnected pins' nets, by their generated names.
        var alone: std.StringHashMapUnmanaged(void) = .empty;
        defer alone.deinit(gpa);
        c.reset(gpa);
        var arena = c.arena.promote(gpa);
        defer c.arena = arena.state;
        const a = arena.allocator();
        inline for (.{ "code", "object", "cell", "path", "param", "detail" }) |f| {
            try @field(c, f).ensureTotalCapacity(gpa, rows.len);
        }
        for (rows) |v| {
            if (v.code != .W004 or v.object.isAlias()) continue;
            var id: [13]u8 = undefined;
            try alone.put(gpa, try a.dupe(u8, v.object.str(undefined, &id)), {});
        }
        const bare = for (rows) |v| {
            if (v.code == .E012 and v.object == .none) break true;
        } else false;
        if (bare) for (st.nets.port_net.items) |n| for (st.nets.bitsOf(n)) |b| {
            try alone.put(gpa, st.names.get(st.nets.bit_name.items[b]), {});
        };
        for (rows) |v| {
            const net = if (v.code == .W016) st.names.get(v.param) else "";
            if (net.len > 0 and (alone.contains(net) or alone.contains(pinOf(net)))) continue;
            c.code.appendAssumeCapacity(v.code);
            c.object.appendAssumeCapacity(v.object);
            c.cell.appendAssumeCapacity(try text(a, &st.names, v.cell));
            c.path.appendAssumeCapacity(try text(a, &st.names, v.path));
            c.param.appendAssumeCapacity(try text(a, &st.names, v.param));
            c.detail.appendAssumeCapacity(try text(a, &st.names, v.detail));
        }
        c.pass = st.pass;
        c.doc = h;
        assert(c.len() <= rows.len);
        assert(c.detail.items.len == c.len());
    }

    // tidy: allow-fn(allocation-in-loop) four short copies per finding, in the table's arena
    /// Adds the errors of `rows` (names in `names`) this table has not: those of the cells below
    /// `doc`, which keep its netlist from being written and which no check of it alone finds. They
    /// go with the next `rebuild`.
    // ponytail: each against every row there is, `BELOW_MAX` added at most.
    pub fn addErrors(
        c: *Checks,
        gpa: Allocator,
        names: *const names_mod.Names,
        rows: []const violations.Violation,
    ) Allocator.Error!void {
        var arena = c.arena.promote(gpa);
        defer c.arena = arena.state;
        const a = arena.allocator();
        const most = c.code.items.len + BELOW_MAX;
        for (rows) |v| {
            if (v.code.severity() != .err) continue;
            const had = for (c.code.items, c.object.items, c.detail.items) |code, obj, detail| {
                if (code != v.code or obj != v.object) continue;
                if (obj != .none or std.mem.eql(u8, detail, textOf(names, v.detail))) break true;
            } else false;
            if (had or c.code.items.len == most) continue;
            inline for (.{ "code", "object", "cell", "path", "param", "detail" }) |f| {
                try @field(c, f).ensureUnusedCapacity(gpa, 1);
            }
            const texts = .{
                try text(a, names, v.cell),  try text(a, names, v.path),
                try text(a, names, v.param), try text(a, names, v.detail),
            };
            c.code.appendAssumeCapacity(v.code);
            c.object.appendAssumeCapacity(v.object);
            c.cell.appendAssumeCapacity(texts[0]);
            c.path.appendAssumeCapacity(texts[1]);
            c.param.appendAssumeCapacity(texts[2]);
            c.detail.appendAssumeCapacity(texts[3]);
        }
        c.epoch +%= 1;
        assert(c.len() <= most);
    }

    /// Drops the rows (no document is checked); bumps the epoch unless already empty.
    pub fn clear(c: *Checks, gpa: Allocator) void {
        if (c.doc == null and c.code.items.len == 0) return;
        c.reset(gpa);
        c.pass = 0;
        c.doc = null;
        assert(c.len() == 0);
    }

    fn reset(c: *Checks, gpa: Allocator) void {
        inline for (.{ "code", "object", "cell", "path", "param", "detail" }) |f| {
            @field(c, f).clearRetainingCapacity();
        }
        var arena = c.arena.promote(gpa);
        _ = arena.reset(.retain_capacity);
        c.arena = arena.state;
        c.epoch +%= 1;
    }
};

/// The instance id of a net named for one of its pins (`net_<instance id>_<pin>`,
/// `nets.writeKey`); "" for any other.
fn pinOf(net: []const u8) []const u8 {
    const key = std.mem.cutPrefix(u8, net, "net_") orelse return "";
    const id, _ = std.mem.cutScalar(u8, key, '_') orelse return "";
    return id;
}

/// A name's text copied into `a`; "" for no name.
fn text(a: Allocator, names: *const names_mod.Names, n: names_mod.Name) Allocator.Error![]const u8 {
    return a.dupe(u8, textOf(names, n));
}

fn textOf(names: *const names_mod.Names, n: names_mod.Name) []const u8 {
    return if (n == names_mod.NONE) "" else names.get(n);
}

test "a table of no rows is empty and bumps its epoch once" {
    var c: Checks = .{};
    defer c.deinit(std.testing.allocator);
    c.clear(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), c.epoch);
    try std.testing.expectEqual(@as(u32, 0), c.len());
    try std.testing.expectEqual(@as(u32, 0), c.count(.err));
}
