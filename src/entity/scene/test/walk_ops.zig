//! The random edits of the scene walk, draw for draw.
// tidy: allow-file(missing-assertion) a test generator: the walk's comparisons are the checks
// tidy: allow-file(function-too-long) the generator, branch for branch

const std = @import("std");
const doc = @import("../../doc/doc.zig");

const Allocator = std.mem.Allocator;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;

pub const Rng = struct {
    s: u64,

    pub fn below(r: *Rng, n: u64) u64 {
        r.s +%= 0x9e37_79b9_7f4a_7c15;
        var z = r.s;
        z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
        z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
        return (z ^ (z >> 31)) % n;
    }

    pub fn at(r: *Rng) i64 {
        return (@as(i64, @intCast(r.below(13))) - 6) * 20;
    }
};

pub fn id(n: u64) [6]u8 {
    const A = "0123456789abcdefghjkmnpqrstvwxyz";
    const v = (n *% 0x9e37_79b1) & ((1 << 30) - 1);
    var out: [6]u8 = undefined;
    for (0..6) |i| out[i] = A[@intCast((v >> @intCast(5 * (5 - i))) & 31)];
    return out;
}

fn idText(d: *const doc.Document, x: doc.ObjId, buf: *[13]u8) []const u8 {
    return x.str(&d.strings, buf);
}

fn choose(list: []const []const u8, i: u64) []const u8 {
    return list[@intCast(i)];
}

fn pick(r: *Rng, n: usize) ?usize {
    return if (n > 0) @intCast(r.below(n)) else null;
}

/// One random edit as op text (`""`: nothing; `undo`, `redo`).
pub fn randomOps(a: Allocator, r: *Rng, p: *const Project, h: DocHandle, next: *u64) ![]const u8 {
    const d = p.doc(h).?;
    var b: [13]u8 = undefined;
    const choice = r.below(18);
    switch (choice) {
        0...2 => {
            const x = r.at();
            const y = r.at();
            const len = (@as(i64, @intCast(r.below(4))) + 1) * 20;
            const e: [2]i64 = switch (r.below(5)) {
                0, 1 => .{ x + len, y },
                2, 3 => .{ x, y + len },
                else => .{ x + len, y + len },
            };
            next.* += 1;
            return std.fmt.allocPrint(a, "insert wire {s} {d} {d} {d} {d}\n", .{
                id(next.*),
                x,
                y,
                e[0],
                e[1],
            });
        },
        3 => {
            next.* += 1;
            const x = r.at();
            const y = r.at();
            const o = choose(&.{ "R0", "R90", "R180", "MR270" }, r.below(4));
            const fmt = "insert inst {s} ./res\n  at {d} {d} {s}\n  name R{d}\n";
            return std.fmt.allocPrint(a, fmt, .{
                id(next.*),
                x,
                y,
                o,
                next.*,
            });
        },
        4 => {
            next.* += 1;
            const x = r.at();
            const y = r.at();
            return std.fmt.allocPrint(a, "insert label {s} {d} {d} R0 n{d}\n", .{
                id(next.*),
                x,
                y,
                r.below(5),
            });
        },
        5 => {
            next.* += 1;
            const x = r.at();
            return std.fmt.allocPrint(a, "insert noconn {s} {d} {d}\n", .{ id(next.*), x, r.at() });
        },
        6 => {
            next.* += 1;
            const x = r.at();
            const y = r.at();
            const o = choose(&.{ "R0", "R90", "R180", "R270", "MR90" }, r.below(5));
            return std.fmt.allocPrint(a, "insert text {s} {d} {d} {s} t{d}\n", .{
                id(next.*),
                x,
                y,
                o,
                r.below(9),
            });
        },
        14, 15 => {
            const x = r.at();
            const y = r.at();
            const dd = (@as(i64, @intCast(r.below(3))) + 1) * 20;
            const form: []const u8, const values: []const u8 = switch (r.below(5)) {
                0 => .{
                    "line",
                    try std.fmt.allocPrint(a, "{d} {d} {d} {d}", .{ x, y, x + dd, y }),
                },
                1 => .{
                    "rect",
                    try std.fmt.allocPrint(a, "{d} {d} {d} {d}", .{ x, y, x + dd, y + dd }),
                },
                2 => .{ "circle", try std.fmt.allocPrint(a, "{d} {d} {d}", .{ x, y, dd }) },
                3 => .{ "arc", try std.fmt.allocPrint(a, "{d} {d} {d} 0 90", .{ x, y, dd }) },
                else => .{
                    "poly",
                    try std.fmt.allocPrint(a, "{d} {d} {d} {d} {d} {d}", .{
                        x, y, x + dd, y, x, y + dd,
                    }),
                },
            };
            const layer = choose(&.{
                "",
                "  layer 7\n",
                "  width 2\n",
                "  dash 3\n  width 3\n",
            }, r.below(4));
            next.* += 1;
            return std.fmt.allocPrint(a, "insert shape {s} {s} {s}\n{s}", .{
                id(next.*),
                form,
                values,
                layer,
            });
        },
        16 => {
            const t = d.shapes.items(.id);
            const i = pick(r, t.len) orelse return "";
            const key = idText(d, t[i], &b);
            if (r.below(3) == 0) return std.fmt.allocPrint(a, "delete shape {s}\n", .{key});
            if (r.below(2) == 0) {
                const attr = choose(&.{ "layer", "width", "dash" }, r.below(3));
                return std.fmt.allocPrint(a, "set_attr shape {s} {s} {d}\n", .{
                    idText(d, t[i], &b),
                    attr,
                    r.below(8) + 1,
                });
            }
            const f = r.below(2) + 2;
            return std.fmt.allocPrint(a, "set_field shape {s} {d} {d}\n", .{
                idText(d, t[i], &b),
                f,
                r.at(),
            });
        },
        17 => {
            const t = d.texts.items(.id);
            const i = pick(r, t.len) orelse return "";
            const o = choose(&.{ "R0", "R90", "R180", "R270" }, r.below(4));
            return std.fmt.allocPrint(a, "set_field text {s} 3 {s}\n", .{ idText(d, t[i], &b), o });
        },
        7, 8 => {
            const k = r.below(3);
            const word = choose(&.{ "wire", "inst", "label" }, k);
            const ids = switch (k) {
                0 => d.wires.items(.id),
                1 => d.instances.items(.id),
                else => d.labels.items(.id),
            };
            const i = pick(r, ids.len) orelse return "";
            return std.fmt.allocPrint(a, "delete {s} {s}\n", .{ word, idText(d, ids[i], &b) });
        },
        9 => {
            const w = d.wires.items(.id);
            const i = pick(r, w.len) orelse return "";
            const f = r.below(4) + 1;
            return std.fmt.allocPrint(a, "set_field wire {s} {d} {d}\n", .{
                idText(d, w[i], &b),
                f,
                r.at(),
            });
        },
        10 => {
            const t = d.instances.items(.id);
            const i = pick(r, t.len) orelse return "";
            const x = r.at();
            return std.fmt.allocPrint(a, "set_attr inst {s} at {d} {d} R90\n", .{
                idText(d, t[i], &b),
                x,
                r.at(),
            });
        },
        11 => return valueOps(a, r, d),
        12 => return "undo",
        else => return "redo",
    }
}

fn valueOps(a: Allocator, r: *Rng, d: *const doc.Document) ![]const u8 {
    var b: [13]u8 = undefined;
    const t = d.instances.items(.id);
    const n = r.below(9) + 1;
    const i = pick(r, t.len) orelse return "";
    if (r.below(3) == 0) {
        const v = choose(&.{ "rv", "rw" }, r.below(2));
        const pre = choose(&.{ "", "rv*" }, r.below(2));
        const rv = std.mem.eql(u8, v, "rv");
        if (rv) return std.fmt.allocPrint(a, "set_field var rv 1 {d}\n", .{n});
        return std.fmt.allocPrint(a, "set_field var {s} 1 {s}{d}\n", .{ v, pre, n });
    }
    const key = idText(d, t[i], &b);
    if (r.below(4) == 0) return std.fmt.allocPrint(a, "remove_attr inst {s} R\n", .{key});
    const k = r.below(4);
    const value = switch (k) {
        0 => try std.fmt.allocPrint(a, "{d}k", .{n}),
        1 => try std.fmt.allocPrint(a, "rv*{d}", .{n}),
        2 => try std.fmt.allocPrint(a, "rw+{d}", .{n}),
        else => "rv",
    };
    return std.fmt.allocPrint(a, "set_attr inst {s} R {s}\n", .{ idText(d, t[i], &b), value });
}
