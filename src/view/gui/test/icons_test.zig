//! The default UI's icons in the atlas the rows draw from (`icons.zig`).
// tidy: allow-file(missing-assertion) test file: expect* are the checks

const std = @import("std");
const t = std.testing;
const ui = @import("../../../entity/ui/ui.zig");
const default_ui = @import("default_ui");
const core_tail = @import("core_tail.zig");
const icons = @import("../icons.zig");

const gpa = t.allocator;

/// The default UI composed with the core's records and `state` as the last layer.
const Tables = struct {
    strings: ui.Strings = .{},
    state: ui.Contribution = .{},
    t: ui.UiTables = .{},

    fn init(x: *Tables, state: []const u8) !void {
        var rej: [2]std.ArrayList(ui.Reject) = .{ .empty, .empty };
        defer for (&rej) |*r| r.deinit(gpa);
        var srej: std.ArrayList(ui.Reject) = .empty;
        defer srej.deinit(gpa);
        const text = try std.mem.concat(gpa, u8, &.{ core_tail.TAIL, state });
        defer gpa.free(text);
        try ui.records.parse(gpa, &x.strings, text, &x.state, &srej);
        try t.expectEqual(@as(usize, 0), srej.items.len);
        const name = try x.strings.intern(gpa, "core.state");
        x.t = try ui.composeSets(gpa, &x.strings, .{
            .base = default_ui.ui ++ "\n" ++ default_ui.keymap,
            .sets = &.{.{ .name = "theme.modern", .body = default_ui.modern, .from = .app }},
            .tail = &.{.{ .name = name, .contribution = &x.state, .from = .app }},
        }, &rej);
    }

    fn deinit(x: *Tables) void {
        x.t.deinit(gpa);
        x.state.deinit(gpa);
        x.strings.deinit(gpa);
    }
};

/// Static: too large for the stack.
var atlas: icons.Icons = .{};

test "the default UI's toolbar and activity icons are placed in the atlas" {
    var tb: Tables = .{};
    try tb.init("");
    defer tb.deinit();
    atlas.init();
    atlas.fill(&tb.t, &tb.strings);
    const wire = tb.t.nodes.find(tb.strings.find("tb.wire").?).?;
    const ic = atlas.get(tb.strings.get(tb.t.nodes.items(.icon)[wire])).?;
    try t.expectEqual(icons.TEXTURE, ic.texture);
    try t.expect(atlas.len > 20);
}
