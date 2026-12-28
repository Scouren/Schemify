//! The chat's icons: path data in a 16 unit box, strokes 1.5 wide (`presenter/ui/icon.zig`), drawn
//! at 16 px from the window's atlas (`view/gui/icons.zig`) in the text colour of the node that
//! names them. `F` fills a path, `;` starts the next one.

const std = @import("std");
const icon = @import("../ui/icon.zig");

/// New conversation, Add context.
pub const ICON_PLUS = "M 8 3.33 L 8 12.67 M 3.33 8 L 12.67 8";
/// The conversations' drawer, at the left.
pub const ICON_HISTORY = "M 2 2.5 L 14 2.5 L 14 13.5 L 2 13.5 Z M 6 2.5 L 6 13.5";
/// The activity's drawer, at the right.
pub const ICON_PANE = "M 2 2.5 L 14 2.5 L 14 13.5 L 2 13.5 Z M 10 2.5 L 10 13.5";
/// Search.
pub const ICON_SEARCH = "M 7 2 L 9.8 3.2 L 11 6 L 10 8.8 L 7 10 L 4 8.8 L 3 6 L 4.2 3.2 Z " ++
    "M 10 9 L 14 13";
/// An empty conversation.
pub const ICON_SPARK = "M 8 1.5 L 9.6 6.4 L 14.5 8 L 9.6 9.6 " ++
    "L 8 14.5 L 6.4 9.6 L 1.5 8 L 6.4 6.4 Z";
/// A plan of theirs is missing.
pub const ICON_LOCK = "M 4 7.2 L 12 7.2 L 12 13.2 L 4 13.2 Z " ++
    "M 5.6 7.2 L 5.6 4.8 L 6.8 3 L 9.2 3 L 10.4 4.8 L 10.4 7.2";
/// A shut row.
pub const ICON_SHUT = "M 6.5 5 L 9.5 8 L 6.5 11";
/// An open row.
pub const ICON_OPEN = icon.CARET;
/// Done: a tick of a box.
pub const ICON_OK = "M 3.5 8.5 L 6.5 11.5 L 12.5 4.5";
/// Close.
pub const ICON_BAD = "M 4 4 L 12 12 M 12 4 L 4 12";
/// Copy.
pub const ICON_COPY = "M 6 5.5 L 12.5 5.5 L 12.5 13 L 6 13 Z M 3.5 10.5 L 3.5 3 L 10 3";
/// Back to this point.
pub const ICON_UNDO = "M 6 3.5 L 2.5 7 L 6 10.5 M 2.5 7 L 10.5 7 L 13 9.5 L 13 12.5";
/// Write it again.
pub const ICON_EDIT = "M 3 13 L 3.6 10.4 L 10.6 3.4 L 12.6 5.4 L 5.6 12.4 L 3 13 Z";
/// Send.
pub const ICON_SEND = "M 3.92 8 L 12.08 8 M 8.58 4.5 L 12.08 8 L 8.58 11.5";
/// Stop the turn.
pub const ICON_STOP = "F M 3 3 L 13 3 L 13 13 L 3 13 Z";
/// To the end of the log.
pub const ICON_DOWN = "M 8 3.92 L 8 12.08 M 4.5 8.58 L 8 12.08 L 11.5 8.58";
/// It opens a list.
pub const ICON_CARET = icon.CARET;
/// The one before.
pub const ICON_CARET_UP = "M 5 9.5 L 8 6.5 L 11 9.5";
/// A step nobody began.
pub const ICON_CIRCLE = "M 13.75 8 C 13.75 11.17 11.17 13.75 8 13.75 C 4.83 13.75 2.25 11.17 " ++
    "2.25 8 C 2.25 4.83 4.83 2.25 8 2.25 C 11.17 2.25 13.75 4.83 13.75 8 Z";
/// A step that is done.
pub const ICON_CHECK_CIRCLE = ICON_CIRCLE ++ " M 5.5 8.2 L 7.2 9.9 L 10.6 6.4";
/// Something failed.
pub const ICON_ERROR = ICON_CIRCLE ++ " M 8 4.9 L 8 8.6; " ++
    "F M 7.1 9.8 L 8.9 9.8 L 8.9 11.6 L 7.1 11.6 Z";
/// A call that failed, beside the word for it.
pub const ICON_DOT = dot(8, 8, 3);
/// A step a settled turn left in the middle.
pub const ICON_PAUSE = "F M 4 4 L 7 4 L 7 12 L 4 12 Z M 5 5 L 5 11 L 6 11 L 6 5 Z; " ++
    "F M 9 4 L 12 4 L 12 12 L 9 12 Z M 10 5 L 10 11 L 11 11 L 11 5 Z";
/// A file.
pub const ICON_FILE = "M 4 2 L 8.67 2 L 12 5.33 L 12 14 L 4 14 Z M 8.67 2 L 8.67 5.33 L 12 5.33";
/// A folder, a project.
pub const ICON_FOLDER = "M 2 4 L 6.2 4 L 7.7 5.5 L 14 5.5 L 14 12.5 L 2 12.5 Z";
/// It only reads.
pub const ICON_EYE = "M 1.5 8 C 3 5 5.3 3.5 8 3.5 C 10.7 3.5 13 5 14.5 8 C 13 11 10.7 12.5 8 " ++
    "12.5 C 5.3 12.5 3 11 1.5 8 Z M 10 8 C 10 9.1 9.1 10 8 10 C 6.9 10 6 9.1 6 8 " ++
    "C 6 6.9 6.9 6 8 6 C 9.1 6 10 6.9 10 8 Z";
/// What it may do.
pub const ICON_SHIELD = "M 8 1.8 L 13 3.8 L 13 7.6 C 13 10.8 10.9 13.2 8 14.2 " ++
    "C 5.1 13.2 3 10.8 3 7.6 L 3 3.8 Z";
/// It may do everything.
pub const ICON_SHIELD_ALERT = ICON_SHIELD ++ " M 8 5 L 8 8.6; " ++
    "F M 7.1 9.9 L 8.9 9.9 L 8.9 11.7 L 7.1 11.7 Z";
/// A plan.
pub const ICON_PLAN = "M 2 4.4 L 3.2 5.6 L 5.4 3.2 M 7.6 4.4 L 14 4.4 " ++
    "M 2 10.8 L 3.2 12 L 5.4 9.6 M 7.6 10.8 L 14 10.8";
/// Plugins and skills.
pub const ICON_TOOLBOX = "M 2 6 L 14 6 L 14 13 L 2 13 Z " ++
    "M 5.5 6 L 5.5 3.5 L 10.5 3.5 L 10.5 6 M 2 9.3 L 14 9.3";
/// Delete.
pub const ICON_TRASH = "M 2.5 4 L 13.5 4 M 6 4 L 6 2 L 10 2 L 10 4 " ++
    "M 4 4 L 5 14 L 11 14 L 12 4 M 7 7 L 7 11.5 M 9 7 L 9 11.5";
/// Settings: the icon bar's own.
pub const ICON_GEAR = "M8 6 C9.1 6 10 6.9 10 8 C10 9.1 9.1 10 8 10 C6.9 10 6 9.1 6 8 " ++
    "C6 6.9 6.9 6 8 6 M8 1.33 L8 3.34 M8 12.66 L8 14.67 M1.33 8 L3.34 8 M12.66 8 L14.67 8 " ++
    "M3.34 3.34 L4.66 4.66 M11.34 11.34 L12.66 12.66 M3.34 12.66 L4.66 11.34 M11.34 4.66 " ++
    "L12.66 3.34";
/// What else there is to do with it.
pub const ICON_MORE = dot(8, 3.6, 0.95) ++ "; " ++ dot(8, 8, 0.95) ++ "; " ++ dot(8, 12.4, 0.95);
/// At work.
pub const ICON_BUSY = dot(5.5, 5.5, 1.5) ++ "; " ++ dot(10.5, 5.5, 1.5) ++ "; " ++
    dot(5.5, 10.5, 1.5) ++ "; " ++ dot(10.5, 10.5, 1.5);

/// How much of a plan is done, in eighths of a ring, over the thin whole one.
pub const ICON_RING: [9][]const u8 = rings: {
    @setEvalBranchQuota(100_000);
    const track = dot(8, 8, 4.8) ++ hole(8, 8, 4.2);
    var out: [9][]const u8 = undefined;
    for (&out, 0..) |*o, k| o.* = if (k == 0) track else ring(k) ++ "; " ++ track;
    break :rings out;
};

/// A filled circle of radius `r` around (`x`, `y`), as four curves.
fn dot(comptime x: f32, comptime y: f32, comptime r: f32) []const u8 {
    const c = r * 0.5523;
    return "F M" ++ at(x + r, y) ++
        " C" ++ at(x + r, y + c) ++ at(x + c, y + r) ++ at(x, y + r) ++
        " C" ++ at(x - c, y + r) ++ at(x - r, y + c) ++ at(x - r, y) ++
        " C" ++ at(x - r, y - c) ++ at(x - c, y - r) ++ at(x, y - r) ++
        " C" ++ at(x + c, y - r) ++ at(x + r, y - c) ++ at(x + r, y) ++ " Z";
}

/// The circle of `dot` the other way around: what is in both is not filled.
fn hole(comptime x: f32, comptime y: f32, comptime r: f32) []const u8 {
    const c = r * 0.5523;
    return " M" ++ at(x + r, y) ++
        " C" ++ at(x + r, y - c) ++ at(x + c, y - r) ++ at(x, y - r) ++
        " C" ++ at(x - c, y - r) ++ at(x - r, y - c) ++ at(x - r, y) ++
        " C" ++ at(x - r, y + c) ++ at(x - c, y + r) ++ at(x, y + r) ++
        " C" ++ at(x + c, y + r) ++ at(x + r, y + c) ++ at(x + r, y) ++ " Z";
}

/// `eighths` of a circle of radius 4.5, clockwise from the top.
fn ring(comptime eighths: usize) []const u8 {
    var out: []const u8 = "M";
    for (0..4 * eighths + 1) |i| {
        const a = 2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / 32.0;
        out = out ++ at(8.0 + 4.5 * @sin(a), 8.0 - 4.5 * @cos(a));
    }
    return out;
}

/// The point (`x`, `y`) in the box, to a hundredth.
fn at(comptime x: f32, comptime y: f32) []const u8 {
    var out: [12]u8 = " 00.00 00.00".*;
    for ([2]u32{ @round(x * 100), @round(y * 100) }, [2]usize{ 1, 7 }) |v, k| {
        for ([4]usize{ 0, 1, 3, 4 }, [4]u32{ 1000, 100, 10, 1 }) |i, unit| {
            out[k + i] += @intCast((v / unit) % 10);
        }
    }
    const done = out;
    return &done;
}

/// Every icon, for the tests.
pub const ALL = all: {
    const names = @typeInfo(@This()).@"struct".decl_names;
    var out: [names.len + ICON_RING.len][]const u8 = undefined;
    var n: usize = 0;
    for (names) |name| {
        if (!std.mem.startsWith(u8, name, "ICON_") or std.mem.eql(u8, name, "ICON_RING")) continue;
        out[n] = @field(@This(), name);
        n += 1;
    }
    for (ICON_RING) |r| {
        out[n] = r;
        n += 1;
    }
    const kept = out[0..n].*;
    break :all kept;
};

test "every icon is icon data" {
    const S = struct {
        var raster: icon.Raster = .{};
        var img: [16 * 16]u8 = undefined;
    };
    for (ALL) |path| {
        if (icon.raster(&S.raster, path, 16, &S.img)) continue;
        std.debug.print("not icon data: {s}\n", .{path});
        return error.NotIconData;
    }
    try std.testing.expect(ALL.len > 40);
}
