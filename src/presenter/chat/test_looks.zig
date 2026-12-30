//! The chat's colours: what is said reads on its grounds, in both themes, and no theme names a
//! class of the chat. The consent cards' are the core layer's, in plain colours.

const std = @import("std");
const assert = std.debug.assert;
const ui = @import("../../entity/ui/ui.zig");
const default_ui = @import("default_ui");

/// The core layer, and what a light chat lays over it (`app/compose.zig`).
const DARK = @embedFile("core_layer.records");
const LIGHT = DARK ++ @embedFile("core_light.records");

/// The relative luminance of an RGBA8 colour (WCAG 2).
fn luminance(rgba: u32) f64 {
    const weights = [3]f64{ 0.2126, 0.7152, 0.0722 };
    var sum: f64 = 0;
    for (weights, [3]u5{ 24, 16, 8 }) |k, shift| {
        const v = @as(f64, @floatFromInt((rgba >> shift) & 0xff)) / 255;
        sum += k * if (v <= 0.03928) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
    }
    return sum;
}

/// The value of token `name` in `text`'s `color` records.
fn token(text: []const u8, name: []const u8) error{ NoSpaceLeft, NoSuchToken, NotAColour }!u32 {
    var buf: [64]u8 = undefined;
    const key = try std.fmt.bufPrint(&buf, "\ncolor {s} ", .{name});
    const at = std.mem.lastIndexOf(u8, text, key) orelse return error.NoSuchToken;
    const hex = std.mem.trim(u8, std.mem.sliceTo(text[at + key.len ..], '\n'), "\"");
    if (hex[0] == '@') return token(text, hex[1..]); // it stands for another
    return ui.StyleProp.fg.parseValue(hex) orelse error.NotAColour;
}

test "the chat's text reads on its grounds in both themes, and its classes are the UI's" {
    const t = std.testing;
    for ([_][]const u8{ "\n" ++ default_ui.ui, "\n" ++ default_ui.modern }) |theme| {
        for ([_][]const u8{ "fg", "fg2", "muted", "code", "link", "ok", "bad", "warn" }) |name| {
            for ([_][]const u8{ "chat-bg", "chat-card" }) |ground| {
                var buf: [32]u8 = undefined;
                const text = try std.fmt.bufPrint(&buf, "chat-{s}", .{name});
                try reads(try token(theme, text), try token(theme, ground), text);
            }
        }
        try reads(0xffffffff, try token(theme, "chat-primary"), "white on chat-primary");
    }
    try t.expect(std.mem.indexOf(u8, default_ui.modern, "style chat-") == null);
}

/// Text of colour `fg` on `bg` is at least 4.5:1 (WCAG AA); `what` says which is not.
fn reads(fg: u32, bg: u32, what: []const u8) !void {
    const a, const b = .{ luminance(fg), luminance(bg) };
    const ratio = (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
    if (ratio < 4.5) std.debug.print("{s}: {d:.2}\n", .{ what, ratio });
    try std.testing.expect(ratio >= 4.5);
}

/// The last value `text` gives colour `prop` of class `name`.
fn colour(text: []const u8, name: []const u8, prop: []const u8) !u32 {
    var found: ?u32 = null;
    var buf: [64]u8 = undefined;
    const head = try std.fmt.bufPrint(&buf, "style {s}", .{name});
    var here = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "  ")) here = std.mem.eql(u8, l, head);
        const prop_of = std.mem.trimStart(u8, l, " ");
        const k, const v = std.mem.cutScalar(u8, prop_of, ' ') orelse continue;
        if (here and std.mem.eql(u8, k, prop)) found = ui.StyleProp.fg.parseValue(v);
    }
    return found orelse error.NoSuchColour;
}

test "Dangerously Allow's card looks as the chat's cards do in the app's own themes" {
    const t = std.testing;
    const gpa = t.allocator;
    const pairs = [_]struct { []const u8, []const u8, ui.Kind }{
        .{ "chat-card", "core.chat-danger", .panel },
        .{ "chat-card-body", "core.chat-danger-says", .prose },
        .{ "chat-stop", "core.chat-danger-stop", .button },
    };
    for ([_][2][]const u8{ .{ "", LIGHT }, .{ default_ui.modern, DARK } }) |theme| {
        var strings: ui.Strings = .{};
        defer strings.deinit(gpa);
        var rejects: [3]std.ArrayList(ui.Reject) = @splat(.empty);
        defer for (&rejects) |*r| r.deinit(gpa);
        var tables = try ui.composeSets(gpa, &strings, .{ .base = default_ui.ui, .sets = &.{
            .{ .name = "theme", .body = theme[0], .from = .app },
            .{ .name = "core.layer", .body = theme[1], .from = .app },
        } }, &rejects);
        defer tables.deinit(gpa);
        const st = &tables.styles;
        for (pairs) |p| for (std.enums.values(ui.StyleProp)) |prop| {
            errdefer std.debug.print("{s} {t}\n", .{ p[1], prop });
            const was = st.get(st.row(strings.find(p[0]).?), p[2], prop);
            try t.expectEqual(was, st.get(st.row(strings.find(p[1]).?), p[2], prop));
        };
    }
}

test "a consent card reads in both, and Deny looks as Allow does" {
    const t = std.testing;
    for ([_][]const u8{ DARK, LIGHT }) |core| {
        // The words are on the card, the answers in the box on it.
        const on_card = [2][]const u8{ "core.chat-ask", "title|tool|why|about" };
        const in_box = [2][]const u8{ "core.chat-ask-list", "text|says|key" };
        for ([_][2][]const u8{ on_card, in_box }) |x| {
            var names = std.mem.splitScalar(u8, x[1], '|');
            while (names.next()) |n| {
                var buf: [32]u8 = undefined;
                const class = try std.fmt.bufPrint(&buf, "core.chat-ask-{s}", .{n});
                try reads(try colour(core, class, "fg"), try colour(core, x[0], "bg"), class);
            }
        }
        for ([_][2][]const u8{
            .{ "core.chat", "core.chat" },
            .{ "core.chat-quiet", "core.chat-ask" },
            .{ "core.chat-primary", "core.chat-primary" },
            .{ "core.chat-danger-says", "core.chat-danger" },
            .{ "core.chat-danger-stop", "core.chat-danger" },
        }) |x| try reads(try colour(core, x[0], "fg"), try colour(core, x[1], "bg"), x[0]);
        assert(core.len > 0);
        try t.expect(std.mem.indexOf(u8, core, "@") == null); // no theme's token
    }
}
