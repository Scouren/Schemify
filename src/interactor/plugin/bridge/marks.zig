//! Plugin marks on canvas objects: the composed `annotations` records that name an object of the
//! active document become `(scene object, colour)` rows the editor tints with the highlight's marks
//! (`highlight_cmd.refreshMarks`, through `Port.marks`). The colour is the record's
//! `color <rrggbb>`, else its severity's (`error`, `warn`, anything else is info). The `explorer`
//! scope is by project path, not object id: never drawn here. ponytail: the record's `badge` and
//! text (its tooltip) are not drawn; they need text primitives in the scene (`visual_draw.badge`),
//! a rebuild of the scene per change. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../commands/editor.zig");
const selection = @import("../../../entity/selection/selection.zig");
const Bridge = @import("bridge.zig").Bridge;

const Editor = editor.Editor;
const Mark = editor.host_port.Mark;

/// Marks drawn at once.
const MARKS_MAX = 1 << 14;

const ERROR: u32 = 0xe5484dff;
const WARN: u32 = 0xf5a524ff;
const INFO: u32 = 0x4c8dffff;

/// The marks of the active scene, in composition order, appended to `out`.
pub fn collect(
    b: *const Bridge,
    e: *Editor,
    a: Allocator,
    out: *std.ArrayList(Mark),
) Allocator.Error!void {
    const h, _ = e.active() orelse return;
    const d = e.project.doc(h) orelse return;
    assert(out.items.len <= MARKS_MAX);
    for (b.plugins.composed().of(.annotations)) |r| {
        if (out.items.len >= MARKS_MAX) break;
        if (std.mem.eql(u8, r.scope, "explorer")) continue;
        const m = (try parse(a, r.text)) orelse continue;
        const id = doc.ObjId.find(m.target, &d.strings) orelse continue;
        const loc = d.findId(id) orelse continue;
        const key = selection.ObjKey.init(loc.table, @backingInt(id));
        const obj = e.scene.find(key) orelse continue;
        try out.append(a, .{ .obj = obj, .color = m.color });
    }
}

const Parsed = struct { target: []const u8, color: u32 };

/// `mark <target> <severity> <text>` with an optional `color <rrggbb>` line; null when the
/// record is malformed.
fn parse(a: Allocator, record: []const u8) Allocator.Error!?Parsed {
    var lines = std.mem.splitScalar(u8, record, '\n');
    const head = lines.next() orelse return null;
    if (!std.mem.startsWith(u8, head, "mark ")) return null;
    var it = abi.text.values(head["mark ".len..]);
    const target = (it.next(a) catch return null) orelse return null;
    const severity = (it.next(a) catch return null) orelse return null;
    _ = (it.next(a) catch return null) orelse return null; // the text: a tooltip
    var color: u32 = if (std.mem.eql(u8, severity.bytes, "error"))
        ERROR
    else if (std.mem.eql(u8, severity.bytes, "warn")) WARN else INFO;
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (!std.mem.startsWith(u8, t, "color ")) continue;
        const hex = std.mem.trim(u8, t["color ".len..], " ");
        const rgb = std.fmt.parseInt(u24, hex, 16) catch return null;
        color = (@as(u32, rgb) << 8) | 0xff;
    }
    return .{ .target = target.bytes, .color = color };
}

test "a mark record parses its target, severity colour and colour line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const warn = (try parse(a, "mark n5aaaa warn \"hi there\"\n  badge alice\n")).?;
    try std.testing.expectEqualStrings("n5aaaa", warn.target);
    try std.testing.expectEqual(WARN, warn.color);
    const tint = (try parse(a, "mark n5aaaa info x\n  color 4c8dff\n")).?;
    try std.testing.expectEqual(@as(u32, 0x4c8dffff), tint.color);
    try std.testing.expect((try parse(a, "mark onlytarget")) == null);
    try std.testing.expect((try parse(a, "note a b c")) == null);
}
