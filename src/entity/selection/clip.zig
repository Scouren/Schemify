//! Clipboard fragments as line-record text: a whole `.shcomp` file (header, the one schematic
//! `impl` a cell needs, then the records in rank order, canonical), so a fragment pasted into a
//! text editor, another editor process or a chat stays readable, parses back with `format.parse`
//! and could be saved as a cell.
//!
//! Pure: records in, text out, and back. A fragment holds what one selection holds (≤ 2^22
//! records); nothing is kept. The system clipboard is `interactor/platform`'s. A fragment that does
//! not parse, or holds no drawable record, decodes to `.err` with the text.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const doc = @import("../doc/doc.zig");
const RecordBuf = doc.RecordBuf;
const RecordKind = format.RecordKind;

/// What `decode` read: the drawable records in file order, or the message for the user.
pub const Decoded = union(enum) { ok: []RecordBuf, err: []const u8 };

/// Writes `recs` as a fragment file (caller frees). Records a `.shcomp` cannot hold or that
/// are not drawable are skipped; the rest are written by rank (stable), pins first, then
/// `impl clipboard schematic`, then the rest.
pub fn encode(gpa: Allocator, scratch: Allocator, recs: []const RecordBuf) Allocator.Error![]u8 {
    const order = try scratch.alloc(*const RecordBuf, recs.len);
    var n: usize = 0;
    for (recs) |*r| {
        if (!allowed(r.kind) or !drawable(r.kind)) continue;
        order[n] = r;
        n += 1;
    }
    assert(n <= recs.len);
    std.mem.sort(*const RecordBuf, order[0..n], {}, byRank);
    var pins: usize = 0;
    while (pins < n and order[pins].kind == .pin) pins += 1;
    var d = try format.Document.init(gpa, .shcomp);
    defer d.deinit(gpa);
    for (order[0..pins]) |r| try writeRec(&d, gpa, r);
    _ = try d.beginRecord(gpa, .impl);
    try d.pushField(gpa, "clipboard");
    try d.pushField(gpa, "schematic");
    for (order[pins..n]) |r| {
        assert(r.kind != .pin);
        try writeRec(&d, gpa, r);
    }
    const out = try format.write(gpa, &d);
    assert(std.mem.startsWith(u8, out, "schemify "));
    return out;
}

/// Reads a fragment back: every known record of ranks 1–3 (pins, symbol graphics, schematic
/// objects) in file order, copied into `arena`. `.err` is `<line>:<col>: <detail>` of the
/// first diagnostic, `not a Schemify fragment`, or `the clipboard holds no schematic
/// objects`.
pub fn decode(arena: Allocator, text: []const u8) Allocator.Error!Decoded {
    assert(text.len < 1 << 30);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(arena);
    var d = format.parse(arena, text, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            if (diags.items.len == 0) return .{ .err = "not a Schemify fragment" };
            const first = diags.items[0];
            const msg = try std.fmt.allocPrint(arena, "{d}:{d}: {s}", .{
                first.line, first.col, first.detail,
            });
            return .{ .err = msg };
        },
    };
    defer d.deinit(arena);
    var out: std.ArrayList(RecordBuf) = .empty;
    for (1..d.recordCount()) |i| {
        const r: u32 = @intCast(i);
        const k = d.recordKind(r);
        if (k == .unknown or !drawable(k)) continue;
        try out.append(arena, try RecordBuf.fromFormat(arena, &d, r));
    }
    if (out.items.len == 0) return .{ .err = "the clipboard holds no schematic objects" };
    for (out.items) |r| assert(drawable(r.kind));
    return .{ .ok = out.items };
}

/// Whether a record kind is a fragment record: a symbol pin, a symbol graphic or a
/// schematic object (no params, impls, docs or bench records).
fn drawable(kind: RecordKind) bool {
    assert(kind != .unknown);
    const rank = kind.rank();
    return kind == .pin or rank == 2 or rank == 3;
}

fn allowed(kind: RecordKind) bool {
    assert(kind != .unknown);
    for (format.FileKind.shcomp.records()) |k| if (k == kind) return true;
    return false;
}

fn byRank(_: void, a: *const RecordBuf, b: *const RecordBuf) bool {
    assert(a.kind != .unknown);
    assert(b.kind != .unknown);
    return a.kind.rank() < b.kind.rank();
}

fn writeRec(d: *format.Document, gpa: Allocator, r: *const RecordBuf) Allocator.Error!void {
    assert(drawable(r.kind));
    _ = try d.beginRecord(gpa, r.kind);
    for (r.fields) |f| try d.pushField(gpa, f);
    for (r.attrs) |a| {
        _ = try d.pushAttr(gpa, a.key);
        for (a.values) |v| try d.pushValue(gpa, v);
    }
    assert(d.recordCount() > 1);
}

test "fragments round trip in rank order" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    var wire = RecordBuf.init(.wire);
    for ([_][]const u8{ "0abcde", "0", "0", "10", "0" }) |f| wire = try wire.field(ar, f);
    var pin = RecordBuf.init(.pin);
    for ([_][]const u8{ "A", "in", "0", "0" }) |f| pin = try pin.field(ar, f);
    var inst = try (try RecordBuf.init(.inst).field(ar, "1abcde")).field(ar, "core:res");
    inst = try inst.attr(ar, "at", &.{ "0", "0", "R0" });
    inst = try inst.attr(ar, "name", &.{"R1"});
    inst = try inst.attr(ar, "R", &.{"1k"});
    const text = try encode(t.allocator, ar, &.{ wire, pin, inst });
    defer t.allocator.free(text);
    try t.expect(std.mem.startsWith(u8, text, "schemify 1 shcomp\n"));
    const back = (try decode(ar, text)).ok;
    try t.expectEqual(@as(usize, 3), back.len);
    try t.expect(back[0].eql(&pin)); // rank order, then the writer's kind order
    try t.expect(back[1].eql(&inst));
    try t.expect(back[2].eql(&wire));
    try t.expect((try decode(ar, "hello")) == .err);
    try t.expect((try decode(ar, "schemify 1 shcomp\n")) == .err);
}
