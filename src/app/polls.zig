//! What goes on in a window without input: the agent's turn, fetches and installs, the update
//! check, saves and the look at the files on the disk. Each asks for the frame it needs next by a
//! timer, so that a window with nothing to wait for sleeps.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const editor = @import("../interactor/commands/editor.zig");
const canvas_area = @import("canvas_area.zig");
const config_watch = @import("config_watch.zig");
const focus = @import("focus.zig");
const title = @import("title.zig");
const Screen = @import("../app.zig").Screen;
const Frame = lcgf.frame.Frame;

/// One step of the chat, the Marketplace's jobs and the update check, after the editor's.
pub fn jobs(s: *Screen, f: *Frame) !void {
    if (s.chat) |c| {
        assert(c.stage.e == &s.ed); // the chat drives this screen's editor
        // A running turn is polled every 50 ms until it ends (its stream and tools land
        // with no input), and new pane records want the next frame (`owedFrame`).
        // The composer draws the draft from the records when it has no keyboard, and a key
        // does not present them (`commands/chat.zig`): they are presented when focus moves.
        if (s.chat_focus != s.chrome.focus) c.key +%= 1;
        s.chat_focus = s.chrome.focus;
        s.ed.chat.typing = @intFromBool(focus.inChat(s));
        if (canvas_area.nodeRect(s, f, "agent.pane")) |r| s.ed.chat.high = r.y1 - r.y0;
        const more = try c.frame(&s.ed);
        if (more) _ = lcgf.scheduler.timer(f, .from("sfy.chat"), 0.05, .repeat);
        if (c.agent) |agent| {
            const secs = @as(f32, @floatFromInt(agent.wakeMs(&c.h))) / 1000;
            _ = lcgf.scheduler.timer(f, .from("sfy.agent"), secs, .repeat);
        }
    }
    try config_watch.look(s);
    if (s.store) |st| {
        // A fetch or an install runs on a lent task: poll it every 50 ms until it lands.
        if (try st.frame(&s.ed)) _ = lcgf.scheduler.timer(f, .from("sfy.store"), 0.05, .repeat);
    }
    if (s.update) |u| {
        // An update check runs on a lent task: poll it every 50 ms until it lands.
        if (try u.frame(&s.ed)) _ = lcgf.scheduler.timer(f, .from("sfy.update"), 0.05, .repeat);
    }
}

/// The timers of the editor's own work, and the window's title, as the frame left them.
pub fn wakes(s: *Screen, f: *Frame) !void {
    f.ctx.platform.title = try title.of(s.arena.allocator(), &s.ed);
    if (editor.frame.wakeMs(&s.ed, .{})) |ms| {
        const secs = @as(f32, @floatFromInt(ms)) / 1000;
        // A repeat, not a one-shot: a one-shot that fires is dropped, so a save that is
        // still on the writer would wake nobody again.
        _ = lcgf.scheduler.timer(f, .from("sfy.wake"), secs, .repeat);
    }
    // Another program may write an open file while nothing happens here.
    const look = editor.disk.LOOK_MS / 1000;
    if (s.writing == 1) _ = lcgf.scheduler.timer(f, .from("sfy.disk"), look, .repeat);
}
