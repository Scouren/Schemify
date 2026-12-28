//! Seeded document generator: a seed and a file kind -> a random, valid document in canonical model
//! order, so `parse(write(d)) == d`. Draws in this order (pinned by generated.golden). Everything
//! lives in the caller's arena.

// tidy: allow-file(allocation-in-loop) test generator: allocates into a per-seed arena
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format.zig");
const common = @import("common.zig");

const Document = format.Document;
const Rng = common.Rng;
const Set = common.Set;

/// A random, valid `shcomp` or `shbench` document in canonical model order.
pub fn genDoc(ar: Allocator, rng: *Rng, kind: format.FileKind) !Document {
    assert(kind == .shcomp or kind == .shbench);
    var d = try Document.init(ar, kind);
    const two_impls = kind == .shcomp and rng.chance(40);
    if (rng.chance(50)) try attr(ar, &d, "doc", &.{try common.value(ar, rng)});
    if (two_impls) try attr(ar, &d, "default", &.{"sch"});
    if (rng.chance(30)) try attr(ar, &d, "pdk", &.{"sky130"});
    var ids: Set = .empty;
    var names: Set = .empty;
    if (kind == .shcomp) try symbol(ar, rng, &d, two_impls, &names);
    try schematic(ar, rng, &d, kind, &ids);
    try docs(ar, rng, &d, &ids);
    if (two_impls) {
        _ = try d.beginRecord(ar, .body);
        try maybeComment(ar, rng, &d);
        try d.pushField(ar, "sp");
        for (0..rng.below(3)) |_| try d.pushVerbatim(ar, try common.verbatimLine(ar, rng));
    }
    if (kind == .shbench) try bench(ar, rng, &d);
    for (0..rng.below(3)) |_| try d.pushEofComment(ar, try common.comment(ar, rng));
    return d;
}

fn maybeComment(ar: Allocator, rng: *Rng, d: *Document) !void {
    const n = if (rng.chance(20)) rng.below(3) else 0;
    for (0..n) |_| try d.pushComment(ar, try common.comment(ar, rng));
}

fn attr(ar: Allocator, d: *Document, key: []const u8, values: []const []const u8) !void {
    _ = try d.pushAttr(ar, key);
    for (values) |v| try d.pushValue(ar, v);
}

/// An attribute word unknown to every closed record schema (written after known ones).
fn unknownAttr(ar: Allocator, rng: *Rng, d: *Document) !void {
    if (!rng.chance(15)) return;
    const key = rng.word(&.{ "zz-extra", "x.future", "v2:hint" });
    try attr(ar, d, key, &.{try common.value(ar, rng)});
}

fn symbol(ar: Allocator, rng: *Rng, d: *Document, two_impls: bool, names: *Set) !void {
    assert(d.recordCount() >= 1);
    // Rank 1 is file order, so pins, params and impls may interleave.
    var items: std.ArrayList(u8) = .empty;
    try items.appendNTimes(ar, 0, 1 + rng.below(4));
    try items.appendNTimes(ar, 1, rng.below(3));
    try items.append(ar, 2);
    if (two_impls) try items.append(ar, 3);
    rng.shuffle(u8, items.items);
    for (items.items) |item| switch (item) {
        0 => {
            _ = try d.beginRecord(ar, .pin);
            try maybeComment(ar, rng, d);
            try d.pushField(ar, try common.uniqueValue(ar, rng, names));
            try d.pushField(ar, rng.word(&.{ "in", "out", "inout" }));
            try d.pushFieldCoord(ar, common.coord(rng));
            try d.pushFieldCoord(ar, common.coord(rng));
            if (rng.chance(30)) try attr(
                ar,
                d,
                "domain",
                &.{rng.word(&.{ "analog", "digital", "real" })},
            );
            if (rng.chance(20)) try attr(ar, d, "number", &.{"1"});
            try unknownAttr(ar, rng, d);
        },
        1 => {
            _ = try d.beginRecord(ar, .param);
            try maybeComment(ar, rng, d);
            const name = try common.uniqueValue(ar, rng, names);
            const default = try common.value(ar, rng);
            try d.pushField(ar, name);
            try d.pushField(ar, default);
            if (rng.chance(40)) try attr(
                ar,
                d,
                "kind",
                &.{rng.word(&.{ "number", "int", "bool", "string", "choice" })},
            );
            if (rng.chance(30)) try attr(ar, d, "doc", &.{try common.value(ar, rng)});
            if (rng.chance(30)) {
                const x = try common.value(ar, rng);
                const y = try common.value(ar, rng);
                try attr(ar, d, "choices", &.{ x, y, "c" });
            }
            try unknownAttr(ar, rng, d);
        },
        2 => {
            _ = try d.beginRecord(ar, .impl);
            try d.pushField(ar, "sch");
            try d.pushField(ar, "schematic");
        },
        else => {
            _ = try d.beginRecord(ar, .impl);
            try maybeComment(ar, rng, d);
            try d.pushField(ar, "sp");
            try d.pushField(ar, "spice");
            try attr(ar, d, "format", &.{ "spice", try common.value(ar, rng) });
            try attr(ar, d, "format", &.{ "cdl", "X{name}" });
            try attr(ar, d, "model", &.{"nfet"});
        },
    };
    for (0..rng.below(5)) |_| try graphic(ar, rng, d);
}

fn graphic(ar: Allocator, rng: *Rng, d: *Document) !void {
    assert(d.fileKind() == .shcomp);
    const kinds = [_]format.RecordKind{ .line, .rect, .arc, .circle, .poly, .stext };
    const kind = kinds[@intCast(rng.below(kinds.len))];
    _ = try d.beginRecord(ar, kind);
    try maybeComment(ar, rng, d);
    const coords: u64 = switch (kind) {
        .line, .rect => 4,
        .arc, .circle => 3,
        .poly => 4 + 2 * rng.below(3),
        else => 2,
    };
    for (0..coords) |_| try d.pushFieldCoord(ar, common.coord(rng));
    if (kind == .arc) {
        try d.pushField(ar, "0");
        try d.pushField(ar, "-90.5");
    } else if (kind == .stext) {
        try d.pushField(ar, common.orient(rng).asStr());
        try d.pushField(ar, try common.value(ar, rng));
        if (rng.chance(50)) try attr(ar, d, "size", &.{"0.2"});
        if (rng.chance(30)) try attr(ar, d, "hcenter", &.{});
    }
    if (rng.chance(40)) try attr(ar, d, "layer", &.{"4"});
    if (kind != .line and kind != .stext and rng.chance(30)) try attr(
        ar,
        d,
        "fill",
        &.{rng.word(&.{ "true", "false" })},
    );
    try unknownAttr(ar, rng, d);
}

fn strLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Pushes rank-3 records, each kind sorted by id.
fn schematic(ar: Allocator, rng: *Rng, d: *Document, kind: format.FileKind, ids: *Set) !void {
    assert(kind == d.fileKind());
    const comp = [_]format.RecordKind{
        .inst,
        .wire,
        .label,
        .port,
        .noconn,
        .text,
        .constraint,
        .waive,
    };
    const bnch = [_]format.RecordKind{ .inst, .wire, .label, .noconn, .text, .constraint, .waive };
    const kinds: []const format.RecordKind = if (kind == .shcomp) &comp else &bnch;
    var lists: [8][]const []const u8 = undefined;
    for (kinds, 0..) |k, ki| {
        const n = rng.below(if (k == .inst or k == .wire) 6 else 3);
        const v = try ar.alloc([]const u8, n);
        for (v) |*x| x.* = try common.newId(ar, rng, ids);
        std.mem.sort([]const u8, v, {}, strLess);
        lists[ki] = v;
    }
    const insts = lists[0];
    for (kinds, 0..) |k, ki| for (lists[ki]) |id| try schematicRecord(ar, rng, d, k, id, insts);
}

fn schematicRecord(
    ar: Allocator,
    rng: *Rng,
    d: *Document,
    k: format.RecordKind,
    id: []const u8,
    insts: []const []const u8,
) !void {
    assert(id.len == format.ID_LEN_NEW);
    _ = try d.beginRecord(ar, k);
    try maybeComment(ar, rng, d);
    try d.pushField(ar, id);
    switch (k) {
        .inst => {
            try d.pushField(ar, rng.word(&.{ "sky130:nfet_01v8", "./ota5t", "core:res" }));
            _ = try d.pushAttr(ar, "at");
            try d.pushValueCoord(ar, common.coord(rng));
            try d.pushValueCoord(ar, common.coord(rng));
            try d.pushValue(ar, common.orient(rng).asStr());
            try attr(ar, d, "name", &.{try common.value(ar, rng)});
            var keys = [_][]const u8{ "W", "L", "nf", "m", "model", "x.y", "a-b:c" };
            rng.shuffle([]const u8, &keys);
            for (keys[0..@intCast(rng.below(4))]) |key| try attr(
                ar,
                d,
                key,
                &.{try common.value(ar, rng)},
            );
            if (rng.chance(20)) {
                try attr(ar, d, "inherit", &.{ "VDD", "vdd!" });
                try attr(ar, d, "inherit", &.{ "VSS", "gnd" });
            }
        },
        .wire => {
            const x1 = common.coord(rng);
            const y1 = common.coord(rng);
            var x2 = common.coord(rng);
            const y2 = common.coord(rng);
            if (x1 == x2 and y1 == y2) x2 +%= 1;
            const swap = x2 < x1 or (x2 == x1 and y2 < y1);
            const c = if (swap) [4]i32{ x2, y2, x1, y1 } else [4]i32{ x1, y1, x2, y2 };
            for (c) |v| try d.pushFieldCoord(ar, v);
            if (rng.chance(20)) try attr(ar, d, "bus", &.{"true"});
        },
        .label, .port, .text => {
            try d.pushFieldCoord(ar, common.coord(rng));
            try d.pushFieldCoord(ar, common.coord(rng));
            try d.pushField(ar, common.orient(rng).asStr());
            try d.pushField(ar, try common.value(ar, rng));
            if (k == .text and rng.chance(30)) try attr(ar, d, "size", &.{"0.4"});
        },
        .noconn => {
            try d.pushFieldCoord(ar, common.coord(rng));
            try d.pushFieldCoord(ar, common.coord(rng));
        },
        .constraint => {
            try d.pushField(ar, rng.word(&.{ "match", "symmetry", "plugin.thing" }));
            const n: usize = @intCast(rng.below(3));
            for (insts[0..@min(n, insts.len)]) |m| try attr(ar, d, "member", &.{m});
            if (rng.chance(50)) try attr(ar, d, "tolerance", &.{try common.value(ar, rng)});
        },
        else => {
            try d.pushField(ar, if (insts.len > 0) insts[0] else "0");
            try d.pushField(ar, "W");
            try attr(ar, d, "reason", &.{try common.value(ar, rng)});
        },
    }
}

fn docs(ar: Allocator, rng: *Rng, d: *Document, ids: *Set) !void {
    assert(d.recordCount() >= 1);
    var vars: Set = .empty;
    for (0..rng.below(4)) |_| {
        if (rng.chance(50)) {
            _ = try d.beginRecord(ar, .prose);
            try maybeComment(ar, rng, d);
            try d.pushField(ar, try common.newId(ar, rng, ids));
            for (0..rng.below(4)) |_| try d.pushVerbatim(ar, try common.verbatimLine(ar, rng));
        } else {
            _ = try d.beginRecord(ar, .@"var");
            try maybeComment(ar, rng, d);
            const name = try common.uniqueValue(ar, rng, &vars);
            const expr = try common.value(ar, rng);
            try d.pushField(ar, name);
            try d.pushField(ar, expr);
            if (rng.chance(40)) try attr(ar, d, "unit", &.{"um"});
            try unknownAttr(ar, rng, d);
        }
    }
}

fn bench(ar: Allocator, rng: *Rng, d: *Document) !void {
    assert(d.fileKind() == .shbench);
    const kinds = [_]format.RecordKind{
        .corner,
        .config,
        .sweep,
        .montecarlo,
        .optimize,
        .output,
        .spec,
        .code,
    };
    for (kinds) |k| {
        var used: Set = .empty;
        const names = try ar.alloc([]const u8, rng.below(3));
        for (names) |*n| n.* = try common.uniqueValue(ar, rng, &used);
        std.mem.sort([]const u8, names, {}, strLess);
        for (names) |name| {
            _ = try d.beginRecord(ar, k);
            try maybeComment(ar, rng, d);
            try d.pushField(ar, name);
            switch (k) {
                .corner => {
                    try attr(ar, d, "lib", &.{ "models.lib", "tt" });
                    try attr(ar, d, "lib", &.{ "models.lib", "mos_tt" });
                    try attr(ar, d, "set", &.{ "vdd", "1.8" });
                    try attr(ar, d, "temp", &.{"27"});
                },
                .config => try attr(ar, d, "order", &.{ "sch", "sp" }),
                .sweep => {
                    try attr(ar, d, "var", &.{"vdd"});
                    try attr(ar, d, "lin", &.{ "1", "2", "11" });
                },
                .montecarlo => try attr(ar, d, "samples", &.{"100"}),
                .optimize => {
                    try attr(ar, d, "goal", &.{ "gain", "max" });
                    try attr(ar, d, "goal", &.{ "power", "target", "1m" });
                },
                .output => try d.pushField(ar, try common.value(ar, rng)),
                .spec => try attr(ar, d, "min", &.{"60"}),
                else => {
                    try d.pushField(ar, rng.word(&.{ "spice", "ngspice", "python" }));
                    for (0..rng.below(4)) |_| try d.pushVerbatim(
                        ar,
                        try common.verbatimLine(ar, rng),
                    );
                },
            }
        }
    }
}
