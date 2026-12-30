//! Which agent programs are on this machine, which one the pane uses, and signing in to it. The
//! sign-in is the program's own: Schemify runs the words a person would type, the program opens
//! their browser, and no credential passes here. What was used last (program, model, effort) is
//! kept in `<state>/agent` for every project. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const agents = @import("../../entity/agent/agents.zig");
const presenter = @import("../../presenter/chat/chat.zig");
const platform = @import("../platform/platform.zig");
const cli = @import("../agent/cli.zig");
const offers = @import("offers.zig");
const picks = @import("picks.zig");
const editor = @import("../commands/editor.zig");
const Chat = @import("chat.zig").Chat;
const Editor = editor.Editor;

const N = agents.ALL.len;
const FILE = "agent";
const MISSING = "{s} is not installed. Get it at [{s}]({s}), then pick it again.";

pub const State = struct {
    here: [N]bool = @splat(false),
    /// The sign-in that runs, and what the pane says of the last one ("" nothing).
    login: ?platform.process.Spawned = null,
    /// The person asked for the sign-in while they are signed in: it can be left.
    asked: bool = false,
    said: []const u8 = "",
    said_buf: [160]u8 = undefined,
    offers: [N]offers.Offer = @splat(.{}),

    pub fn deinit(s: *State) void {
        // ponytail: the window waits here for a sign-in left open in the browser; its child is
        // ended with the window's own group on most desktops. Kill it when Spawned can.
        if (s.login) |*x| x.deinit();
        for (&s.offers) |*o| o.deinit();
        s.* = undefined;
    }
};

/// Looks for the programs on `PATH`, and takes up what was used last.
pub fn look(c: *Chat, a: Allocator) !void {
    const s = &c.programs;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (&agents.ALL, &s.here) |*x, *h| h.* = cli.found(c.ctx, &buf, x.program) != null;
    const v = &c.conv;
    if (c.setup.state.len > 0) {
        const path = try std.fs.path.join(a, &.{ c.setup.state, FILE });
        switch (try platform.fs.read(c.ctx.io, a, path)) {
            .ok => |text| try c.take(try picks.of(a, text)),
            .err => {},
        }
    }
    if (s.here[@backingInt(v.cfg.which)] or v.rows.len() > 0) return;
    for (&agents.ALL, s.here) |*x, h| if (h) {
        try v.use(x.which);
        c.pane.pick("");
        return;
    };
}

/// What the pane can do: whether it needs a program or a sign-in first.
pub fn gate(c: *const Chat) presenter.Gate {
    if (!c.setup.org_allows) return .off;
    if (c.conv.lack == .login) return .{ .need = .login };
    const here = c.programs.here[@backingInt(c.conv.cfg.which)];
    return if (here and c.conv.lack == .none) .open else .{ .need = .program };
}

/// The programs as the pane lists them.
pub fn rows(c: *const Chat, out: *[N]presenter.Program) []const presenter.Program {
    for (&agents.ALL, c.programs.here, out) |*x, h, *o| {
        o.* = .{
            .name = x.name,
            .here = h,
            .used = x.which == c.conv.cfg.which,
            .site = x.site,
            .terminal = if (x.login.len == 0) x.login_words else "",
            .key = if (x.login_key.len > 0) .browser else .{ .terminal = x.key_words },
            .models = offers.of(c, x.which),
            .asks = if (!x.lists) .unused else if (offers.pending(c, x.which)) .now else .unsaid,
        };
    }
    return out;
}

/// The person uses program `k` from here on.
pub fn use(c: *Chat, e: *Editor, k: u32) !void {
    if (k >= N) return;
    const x = &agents.ALL[k];
    try look(c, e.frame.allocator()); // it may have been installed since
    if (!c.programs.here[k]) {
        return e.sayf(MISSING, .{ x.name, x.site, x.site });
    }
    if (c.conv.busy) return e.say("The agent is still working. Stop it first, then pick another.");
    try c.conv.use(x.which);
    c.pane.pick("");
    c.pane.effort = 0; // its levels are its own
    try c.picked(e.frame.allocator());
}

/// The person picks model `k` of program `i` (0: its own choice), and the program with it.
pub fn pick(c: *Chat, e: *Editor, i: u32, k: u32) !void {
    if (i >= N) return;
    const which = agents.ALL[i].which;
    if (which != c.conv.cfg.which) try use(c, e, i);
    if (which != c.conv.cfg.which) return; // it said why
    const all = offers.of(c, which);
    c.pane.pick(if (k > 0 and k <= all.len) all[k - 1].id else "");
    try c.picked(e.frame.allocator());
}

/// Shows the sign-in to a person who is signed in (`open`): to another account, or with an API key
/// in place of their plan; or goes back from it.
pub fn account(c: *Chat, e: *Editor, open: bool) Allocator.Error!void {
    if (open and c.conv.busy) return e.say("The agent is still working. Stop it first.");
    if (!open and !c.programs.asked) return;
    c.programs.asked = open;
    c.programs.said = "";
    c.conv.lack_why.clearRetainingCapacity();
    c.conv.lack = if (open) .login else .none;
}

/// Runs the program's own sign-in, which opens the person's browser: with the account of their
/// plan, or (`key`) the one their API key is of.
pub fn signIn(c: *Chat, e: *Editor, how: enum { plan, key }) !void {
    const s = &c.programs;
    if (s.login != null) return;
    const x = agents.of(c.conv.cfg.which);
    const given = if (how == .key) x.login_key else x.login;
    if (given.len == 0) { // the person did it in a terminal
        c.conv.lack = .none;
        return;
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const words = try e.frame.allocator().dupe([]const u8, given);
    words[0] = cli.found(c.ctx, &buf, x.program) orelse
        return e.sayf(MISSING, .{ x.name, x.site, x.site });
    s.login = platform.process.spawnStart(c.ctx, c.setup.root, words, "", null) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return e.sayf("{s}: {t}", .{ x.name, err }),
        };
    say(s, "{s} opened your browser: sign in there.", .{x.name});
}

/// One frame: the sign-in that ended.
pub fn poll(c: *Chat) !void {
    const s = &c.programs;
    const task = if (s.login) |*x| x else return;
    var out = try task.tryFinish() orelse return;
    defer out.deinit(c.ctx.gpa);
    task.deinit();
    s.login = null;
    c.key +%= 1;
    if (out.status == 0) {
        s.said = "";
        s.asked = false;
        c.conv.signedIn();
        c.conv.lack = .none;
        offers.again(c);
        return;
    }
    const why = std.mem.trim(u8, out.bytes, " \r\n");
    say(s, "Not signed in. {s}", .{why[0..@min(why.len, 100)]});
}

fn say(s: *State, comptime f: []const u8, args: anytype) void {
    var w: std.Io.Writer = .fixed(&s.said_buf);
    w.print(f, args) catch {}; // tidy: allow(swallowed-error) what fits is what is said
    s.said = w.buffered();
    assert(s.said.len <= s.said_buf.len);
}

/// Keeps what is used now for the next conversation, of any project.
pub fn keep(c: *Chat, a: Allocator) !void {
    if (c.setup.state.len == 0) return;
    const path = try std.fs.path.join(a, &.{ c.setup.state, FILE });
    const text = try picks.write(a, c.pick(), "");
    if (try platform.fs.writeAtomic(c.ctx.io, a, path, text)) |why| {
        std.log.warn("{s}: {s}", .{ path, why });
    }
}
