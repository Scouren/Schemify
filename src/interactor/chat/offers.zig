//! What each agent program offers, before the person says a word to it: its models, its own
//! commands, and how much of the person's plan is used. When the pane is open, each program here is
//! started, says it and is ended. Nothing of the project
//! and no words go to it. One that speaks ACP offers its models with a conversation only, so it is
//! not asked: they show once the person uses it. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const agents = @import("../../entity/agent/agents.zig");
const json = @import("../../entity/json/json.zig");
const Cli = @import("../agent/cli.zig").Cli;
const sign_in = @import("../agent/sign_in.zig");
const events = @import("../agent/events.zig");
const Chat = @import("chat.zig").Chat;

/// How long a program may take to say it, and its use of the plan after its models (ms).
const WAIT_MS = 20_000;
const USAGE_MS = 5_000;

/// What one program offers.
pub const Offer = struct {
    asked: bool = false,
    cli: ?*Cli = null,
    driver: agents.Driver = undefined,
    since_ms: u64 = 0,
    /// When it said its models (0: it did not).
    models_ms: u64 = 0,
    models: []const agents.Model = &.{},
    commands: []const agents.Command = &.{},
    /// Null: it did not say.
    usage: ?[]const agents.Limit = null,
    /// Holds what it said since it was asked last.
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(o: *Offer) void {
        if (o.cli) |x| x.stop();
        if (o.arena) |*x| x.deinit();
        o.* = undefined;
    }
};

/// The models program `w` offers: what the conversation's own said, else what it said when asked.
pub fn of(c: *const Chat, w: agents.Which) []const agents.Model {
    if (w == c.conv.cfg.which and c.conv.models.len > 0) return c.conv.models;
    return c.programs.offers[@backingInt(w)].models;
}

/// The commands program `w` has, and how much of the plan is used with it, as `of`.
pub fn commandsOf(c: *const Chat, w: agents.Which) []const agents.Command {
    if (w == c.conv.cfg.which and c.conv.commands.len > 0) return c.conv.commands;
    return c.programs.offers[@backingInt(w)].commands;
}

pub fn usageOf(c: *const Chat, w: agents.Which) []const agents.Limit {
    if (w == c.conv.cfg.which) if (c.conv.usage) |x| return x;
    return c.programs.offers[@backingInt(w)].usage orelse &.{};
}

/// Whether program `w` has yet to say what it offers.
pub fn pending(c: *const Chat, w: agents.Which) bool {
    const o = &c.programs.offers[@backingInt(w)];
    return o.cli != null or !o.asked;
}

/// The programs are asked again: the person signed in, and another account has other models.
pub fn again(c: *Chat) void {
    for (&c.programs.offers) |*o| o.asked = false;
}

/// One frame: asks the programs that were not while the pane is `open`, and hears those that were.
/// Whether one has yet to say it.
pub fn frame(c: *Chat, open: bool) Allocator.Error!bool {
    var waits = false;
    for (&c.programs.offers, c.programs.here, &agents.ALL) |*o, here, *x| {
        if (o.cli != null) try hear(c, o);
        if (open and here and !o.asked and o.cli == null and x.lists) try ask(c, o, x.which);
        waits = waits or o.cli != null;
    }
    return waits;
}

fn ask(c: *Chat, o: *Offer, w: agents.Which) Allocator.Error!void {
    o.asked = true;
    o.models_ms = 0;
    if (o.arena) |*x| _ = x.reset(.retain_capacity); // what it said the time before
    o.models = &.{};
    o.commands = &.{};
    o.usage = null;
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    o.driver = .init(w);
    const s = try sign_in.of(c.ctx, a, w);
    // Where nothing is: a program that looks around finds no project.
    const with: agents.Start = .{ .exe = "", .root = "/", .reach = .none, .sign_in = s.settings };
    const argv = try o.driver.argv(a, with);
    o.cli = Cli.start(c.ctx, argv, "/", s.env) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // the picker lists its own choice alone
    };
    o.since_ms = c.wallMs();
    try send(o, a, .hello);
}

fn send(o: *Offer, a: Allocator, what: enum { hello, list }) Allocator.Error!void {
    var out: std.ArrayList(u8) = .empty;
    switch (what) {
        .hello => try o.driver.hello(a, &out),
        .list => try o.driver.list(a, &out),
    }
    if (out.items.len > 0) try o.cli.?.send(out.items);
}

fn hear(c: *Chat, o: *Offer) Allocator.Error!void {
    const cli = o.cli.?;
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| c.gpa.free(l);
        lines.deinit(c.gpa);
    }
    const alive = try cli.take(&lines);
    var all: std.ArrayList(agents.Model) = .empty; // it says them in one line
    for (lines.items) |l| {
        var t: json.Tree = .empty;
        var got: std.ArrayList(agents.Event) = .empty;
        try o.driver.read(a, &t, l, &got);
        for (got.items) |e| switch (e) {
            .opens => try send(o, a, .list),
            .model => |m| try all.append(a, m.it),
            .commands => |x| o.commands = try events.ownCommands(try own(c, o), x),
            .usage => |x| o.usage = try events.ownLimits(try own(c, o), x),
            else => {},
        };
    }
    const now = c.wallMs();
    if (all.items.len > 0) {
        o.models = try copied(try own(c, o), all.items);
        o.models_ms = now;
        c.key +%= 1;
    }
    const said = o.models_ms > 0 and (o.usage != null or now -| o.models_ms >= USAGE_MS);
    if (alive and !said and now -| o.since_ms < WAIT_MS) return;
    cli.stop();
    o.cli = null;
    c.key +%= 1;
}

/// Where what `o` says is kept until it is asked again.
fn own(c: *Chat, o: *Offer) Allocator.Error!Allocator {
    if (o.arena == null) o.arena = .init(c.gpa);
    return o.arena.?.allocator();
}

fn copied(a: Allocator, all: []const agents.Model) Allocator.Error![]const agents.Model {
    const out = try a.alloc(agents.Model, all.len);
    for (out, all) |*m, x| m.* = .{
        .id = try a.dupe(u8, x.id),
        .name = try a.dupe(u8, x.name),
        .note = try a.dupe(u8, x.note),
        .thinks = x.thinks,
    };
    return out;
}
