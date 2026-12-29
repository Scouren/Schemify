//! `theme_mode = "system"`: whether the system asks its programs to be light. LCGF's macOS and
//! Windows windows say so with their input. On Linux it is the desktop's settings portal that knows,
//! asked over D-Bus by the desktop's own programs, off the frame. A desktop that does not answer
//! leaves the window dark.

const std = @import("std");
const builtin = @import("builtin");
const lcgf = @import("lcgf");
const editor = @import("../interactor/commands/editor.zig");
const process = @import("../interactor/platform/process.zig");
const Screen = @import("../app.zig").Screen;

/// Seconds between two questions.
// ponytail: asked again and again; listen to the portal's `SettingChanged` if a minute is too long.
const AGAIN_S = 60;

const PORTAL = "org.freedesktop.portal.Desktop";
const OBJECT = "/org/freedesktop/portal/desktop";
const READ = "org.freedesktop.portal.Settings.Read";
/// The first of these programs that has an answer.
const ASK = "dbus-send --session --print-reply=literal --reply-timeout=2000 --dest=" ++ PORTAL ++
    " " ++ OBJECT ++ " " ++ READ ++ " string:org.freedesktop.appearance string:color-scheme" ++
    " || gdbus call --session --timeout 2 --dest " ++ PORTAL ++ " --object-path " ++ OBJECT ++
    " --method " ++ READ ++ " org.freedesktop.appearance color-scheme" ++
    " || gsettings get org.gnome.desktop.interface color-scheme";

/// The question on its way, and when the next one is due (`Input.time`).
pub const Asked = struct {
    job: ?process.Spawned = null,
    next: f64 = 0,

    /// Waits for the question on its way.
    pub fn deinit(a: *Asked) void {
        if (a.job) |*j| j.deinit();
        a.* = .{};
    }
};

/// Once a frame: brings `Editor.theme.system_light` up to the system's choice while the window
/// follows it.
pub fn follow(s: *Screen, f: *lcgf.frame.Frame) !void {
    const e = &s.ed;
    if (e.opts.theme_mode != editor.theme_cmd.SYSTEM) {
        s.appearance.next = 0;
        return;
    }
    if (builtin.os.tag != .linux) return editor.theme_cmd.systemIs(e, !f.in.appearance.dark);
    const a = &s.appearance;
    if (a.job) |*j| {
        var out = try j.tryFinish() orelse {
            _ = lcgf.scheduler.timer(f, .from("sfy.appearance"), 0.05, .repeat);
            return;
        };
        defer out.deinit(s.gpa);
        j.deinit();
        a.job = null;
        a.next = f.in.time + AGAIN_S;
        if (lightOf(out.bytes)) |light| try editor.theme_cmd.systemIs(e, light);
    }
    if (f.in.time >= a.next) if (s.ctx) |ctx| {
        a.next = f.in.time + AGAIN_S;
        const bus = ctx.environ.get("DBUS_SESSION_BUS_ADDRESS") orelse
            ctx.environ.get("XDG_RUNTIME_DIR");
        if (bus == null) return; // no desktop session to ask
        const argv = [_][]const u8{ "/bin/sh", "-c", ASK };
        // No thread for it: the window stays as it is until the next question.
        a.job = process.spawnStart(ctx, "/", &argv, "", null) catch return;
    };
    const wait: f32 = if (a.job != null) 0.05 else AGAIN_S;
    _ = lcgf.scheduler.timer(f, .from("sfy.appearance"), wait, .repeat);
}

/// What an answer of `ASK` says: `uint32 1` or `prefer-dark` is dark; 2, and no preference (what
/// the desktops call their light default), light. Null when nobody answered.
fn lightOf(answer: []const u8) ?bool {
    const has = std.mem.indexOf;
    const word = "uint32 ";
    if (has(u8, answer, word)) |at| {
        const digit = at + word.len;
        if (digit < answer.len) switch (answer[digit]) {
            '1' => return false,
            '0', '2' => return true,
            else => {},
        };
    }
    if (has(u8, answer, "'prefer-dark'") != null) return false;
    const light = has(u8, answer, "'prefer-light'") orelse has(u8, answer, "'default'");
    return if (light != null) true else null;
}

test "what the desktop's programs answer is light, dark or nothing" {
    const t = std.testing;
    try t.expectEqual(false, lightOf("   variant       variant          uint32 1\n").?);
    try t.expectEqual(true, lightOf("(<<uint32 2>>,)\n").?);
    try t.expectEqual(true, lightOf("(<<uint32 0>>,)\n").?);
    try t.expectEqual(false, lightOf("Error org.freedesktop.DBus.Error\n'prefer-dark'\n").?);
    try t.expectEqual(true, lightOf("'default'\n").?);
    try t.expectEqual(null, lightOf("sh: gsettings: not found\n"));
}
