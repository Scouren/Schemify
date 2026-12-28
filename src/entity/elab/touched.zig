//! Applied ops in, what they touched out: the record an op is about, and the classification
//! `CellState.recompute` dispatches on. Texts borrow the ops.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const format = @import("../format/format.zig");

/// The record an op is about, and the attribute key for attribute ops.
pub const Subject = struct { kind: format.RecordKind, key: []const u8, attr: ?[]const u8 };

/// Returns the record `op` is about.
pub fn subject(op: *const doc.Op) Subject {
    const s = op.subject();
    const attr: ?[]const u8 = switch (op.*) {
        .set_attr => |a| a.key,
        .remove_attr => |a| a.key,
        else => null,
    };
    assert(s.kind != .unknown);
    return .{ .kind = s.kind, .key = s.key, .attr = attr };
}

/// What one recompute must redo, one bit each.
pub const Flags = bitpack struct(u8) {
    /// Rebuild the connectivity (`inherit`, `ignore`).
    nets: bool = false,
    /// Patch the connectivity (geometry moved).
    geom: bool = false,
    /// Rebuild the graph (a var added or removed, a Virtuoso-derived `cached`).
    graph: bool = false,
    /// A var's expression changed.
    vars: bool = false,
    /// A waiver or a model's text changed: the whole check pass reruns.
    waived: bool = false,
    _pad: u3 = 0,
};

/// What the ops of one recompute touched.
pub const Touched = struct {
    flags: Flags = .{},
    /// Instances whose override attributes changed.
    insts: std.ArrayList(doc.ObjId) = .empty,
    /// Own vars and params whose `cached` stand-in changed.
    cached_vars: std.ArrayList([]const u8) = .empty,
    cached_params: std.ArrayList([]const u8) = .empty,
    /// Instances whose `name` changed.
    renamed: std.ArrayList(doc.ObjId) = .empty,

    /// Frees the lists.
    pub fn deinit(t: *Touched, gpa: Allocator) void {
        assert(t.insts.items.len <= doc.ops.OPS_MAX);
        t.insts.deinit(gpa);
        t.cached_vars.deinit(gpa);
        t.cached_params.deinit(gpa);
        t.renamed.deinit(gpa);
        t.* = undefined;
    }

    /// Classifies `ops` (applied to `d`); null when one moves rows or interfaces.
    pub fn of(
        gpa: Allocator,
        ops: []const doc.Op,
        d: *const doc.Document,
    ) Allocator.Error!?Touched {
        var t: Touched = .{};
        errdefer t.deinit(gpa);
        assert(ops.len <= doc.ops.OPS_MAX);
        for (ops) |*op| {
            if (!try t.one(gpa, op, d)) {
                t.deinit(gpa);
                return null;
            }
        }
        assert(t.insts.items.len <= ops.len);
        assert(t.renamed.items.len <= ops.len);
        return t;
    }

    fn one(
        t: *Touched,
        gpa: Allocator,
        op: *const doc.Op,
        d: *const doc.Document,
    ) Allocator.Error!bool {
        assert(t.insts.items.len <= doc.ops.OPS_MAX);
        const s = subject(op);
        const attr_op = op.* == .set_attr or op.* == .remove_attr;
        const attr = s.attr orelse "";
        switch (s.kind) {
            .wire, .label, .port, .noconn => t.flags.geom = true,
            .inst => {
                if (!attr_op) return false;
                if (eq(attr, "at")) {
                    t.flags.geom = true;
                } else if (eq(attr, "name")) {
                    if (doc.ObjId.find(s.key, &d.strings)) |id| try t.renamed.append(gpa, id);
                } else if (eq(attr, "inherit") or eq(attr, "ignore")) {
                    t.flags.nets = true;
                } else if (eq(attr, "cached")) {
                    t.flags.graph = true;
                } else if (doc.ObjId.find(s.key, &d.strings)) |id| try t.insts.append(gpa, id);
            },
            .@"var" => {
                if (op.* == .set_field and op.set_field.index == 1) {
                    t.flags.vars = true;
                } else if (attr_op and eq(attr, "cached")) {
                    try t.cached_vars.append(gpa, s.key);
                } else t.flags.graph = true;
            },
            .waive, .body => t.flags.waived = true,
            .param => {
                if (!(attr_op and eq(attr, "cached"))) return false;
                try t.cached_params.append(gpa, s.key);
            },
            .pin, .impl, .header => return false,
            else => {},
        }
        assert(t.renamed.items.len <= doc.ops.OPS_MAX);
        return true;
    }
};

comptime {
    assert(@sizeOf(Flags) == 1);
}

fn eq(a: []const u8, b: []const u8) bool {
    assert(b.len > 0);
    return std.mem.eql(u8, a, b);
}
