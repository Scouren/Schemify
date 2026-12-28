//! What `netlist.read` adds for a bench: its variables, outputs, specs with their limits, corners,
//! sweeps and Monte Carlo, one line each as the file has them, the analyses, and the code blocks,
//! so the model does not read the file as well. A code block is one string: the kit scrub follows
//! a model card over its lines. In: the bench's document and the reply under construction.
//! Allocation failure is the only error.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, one call's rows

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const doc = @import("../../../entity/doc/doc.zig");
const entity = @import("../../../entity/harness/harness.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const Harness = call_mod.Harness;
const Out = std.ArrayList(u8);

/// Rows one section shows, and bytes of the code blocks together: a reply is at most 16 KiB.
const ROWS_MAX = 48;
const CODE_MAX = 4 << 10;
/// Bytes of one row (a long list of sweep values).
const ROW_MAX = 240;
const MORE = "{d} more lines: doc.read";

const Section = struct { []const u8, doc.TableId };
const SECTIONS = [_]Section{
    .{ "vars", .doc_blocks },
    .{ "outputs", .outputs },
    .{ "specs", .specs },
    .{ "corners", .corners },
    .{ "sweeps", .sweeps },
    .{ "montecarlo", .montecarlos },
    .{ "optimize", .optimizes },
    .{ "configs", .configs },
};
/// Attributes that are layout or prose, not what the bench measures.
const SKIP = [_][]const u8{ "cached", "doc" };

/// Appends the bench members of `d` to the open object `out`; nothing for another kind of cell.
pub fn fields(h: *Harness, a: Allocator, d: *const doc.Document, out: *Out) Allocator.Error!void {
    if (d.kind != .shbench) return;
    assert(out.items.len > 0);
    for (SECTIONS) |s| try section(a, d, s, out);
    try analyses(a, d, out);
    try code(h, a, d, out);
}

/// `,"<name>":[rows]` of table `s[1]`, left out when it has none.
fn section(a: Allocator, d: *const doc.Document, s: Section, out: *Out) Allocator.Error!void {
    const start = out.items.len;
    var n: usize = 0;
    for (0..d.tableLen(s[1])) |i| {
        const rec = try d.record(a, .at(s[1], @intCast(i)));
        if (rec.fields.len == 0 or rec.kind == .prose) continue;
        n += 1;
        if (n > ROWS_MAX) continue;
        if (n == 1) try out.print(a, ",\"{s}\":[", .{s[0]}) else try out.append(a, ',');
        try json.writeStr(try line(a, &rec), a, out);
    }
    if (n > ROWS_MAX) {
        try out.append(a, ',');
        try json.writeStr(try std.fmt.allocPrint(a, MORE, .{n - ROWS_MAX}), a, out);
    }
    if (n > 0) try out.append(a, ']');
    assert(n > 0 or out.items.len == start);
}

/// A record as one line: `CL=1p dist gauss 30f`, `pm = phase_margin(v(out))`, `pm min 60`.
fn line(a: Allocator, rec: anytype) Allocator.Error![]const u8 {
    assert(rec.fields.len > 0);
    var x: Out = .empty;
    try x.appendSlice(a, rec.fields[0]);
    for (rec.fields[1..], 1..) |f, i| {
        const eq = i == 1 and (rec.kind == .@"var" or rec.kind == .output);
        const gap = if (!eq) " " else if (rec.kind == .@"var") "=" else " = ";
        try x.appendSlice(a, gap);
        try x.appendSlice(a, f);
    }
    for (rec.attrs) |at| {
        for (SKIP) |k| {
            if (std.mem.eql(u8, at.key, k)) break;
        } else {
            try x.print(a, " {s}", .{at.key});
            for (at.values) |v| try x.print(a, " {s}", .{v});
        }
    }
    if (x.items.len <= ROW_MAX) return x.items;
    var n: usize = ROW_MAX;
    while (n > 0 and x.items[n] & 0xC0 == 0x80) n -= 1;
    return std.fmt.allocPrint(a, "{s}…", .{x.items[0..n]});
}

/// The words a simulator runs, of a code line.
const ANALYSES = [_][]const u8{
    ".op", ".dc", ".ac", ".tran", ".noise", ".tf", ".pz", ".sens", ".four", ".disto", ".stb",
};

/// `,"analyses":[…]`: the code lines that start one.
fn analyses(a: Allocator, d: *const doc.Document, out: *Out) Allocator.Error!void {
    var n: usize = 0;
    for (0..d.tableLen(.codes)) |i| {
        const rec = try d.record(a, .at(.codes, @intCast(i)));
        for (rec.verbatim) |raw| {
            const l = std.mem.trim(u8, raw, " \t\r");
            const word = l[0 .. std.mem.indexOfAny(u8, l, " \t") orelse l.len];
            for (ANALYSES) |k| {
                if (!std.ascii.eqlIgnoreCase(word, k) or n == ROWS_MAX) continue;
                try out.appendSlice(a, if (n == 0) ",\"analyses\":[" else ",");
                n += 1;
                try json.writeStr(l[0..@min(l.len, ROW_MAX)], a, out);
            }
        }
    }
    assert(n <= ROWS_MAX);
    if (n > 0) try out.append(a, ']');
}

/// `,"code":[{name, lang, text}]`, the first `CODE_MAX` bytes of it, and what the scrub withholds.
fn code(h: *Harness, a: Allocator, d: *const doc.Document, out: *Out) Allocator.Error!void {
    if (d.tableLen(.codes) == 0) return;
    var room: usize = CODE_MAX;
    var left: usize = 0;
    var all: Out = .empty;
    try out.appendSlice(a, ",\"code\":[");
    for (0..d.tableLen(.codes)) |i| {
        const rec = try d.record(a, .at(.codes, @intCast(i)));
        if (rec.fields.len < 2) continue;
        var text: Out = .empty;
        for (rec.verbatim) |l| {
            if (l.len + 1 > room) room = 0;
            if (room == 0) left += 1 else room -= l.len + 1;
            if (room == 0) continue;
            if (text.items.len > 0) try text.append(a, '\n');
            try text.appendSlice(a, l);
        }
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(rec.fields[0], a, out);
        try reply.field(a, out, "lang", rec.fields[1]);
        try reply.field(a, out, "text", text.items);
        try out.append(a, '}');
        try all.print(a, "{s}\n", .{text.items});
    }
    try out.append(a, ']');
    if (left > 0) {
        try reply.field(a, out, "more", try std.fmt.allocPrint(a, MORE, .{left}));
    }
    const k = if (h.kits) |*k| k else return;
    try k.learnIncludes(h.ports.ctx.?.io, a, all.items, h.ports.root);
    try k.withheld(a, out, all.items, 0);
}
