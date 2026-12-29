//! The pane's conversation with the person's own agent program (`entity/agent/agents.zig`): the
//! program is a child of the window (`cli.zig`), what it says becomes the rows the pane shows, and
//! its calls of Schemify's tools come in through the window's own tool server (`session.zig`).
//! The program keeps the conversation, its context and its login; a thread keeps what was shown
//! and the id to go on with.
//!
//! A program that cannot be kept from its own tools is not started in a private project, nor one
//! that would run a project's own files in one the person does not trust.
//!
//! Over frames, never blocking: `send`, `steer`, `answer` and `cancel` take the person's intents,
//! `tick` drains what the program said. The program starts at the first word (`warm`) and starts
//! again, going on with the same conversation, when what it was started with changed.
//! Allocation failure is the only error; everything else is a row the person reads.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const agents = @import("../../entity/agent/agents.zig");
const entity = @import("../../entity/harness/harness.zig");
const harness = @import("../harness/harness.zig");
const platform = @import("../platform/platform.zig");
const Cli = @import("cli.zig").Cli;
const Session = @import("session.zig").Session;
const Queue = @import("queue.zig").Queue;
const job_rows = @import("job_rows.zig");
const events = @import("events.zig");
const sign_in = @import("sign_in.zig");
const Transcript = entity.transcript.Transcript;

/// How long a stopped turn may take to end before the program is ended (ms).
const STOP_MS = 5_000;

/// What the conversation runs with. What the program is started with is taken from it at the
/// person's next message.
pub const Config = struct {
    which: agents.Which = .claude,
    /// Lent, as are the fields of `agents.Start` with these names.
    exe: []const u8,
    root: []const u8,
    runtime_dir: []const u8 = "",
    /// A model's id; "" the program's own choice. Owned by the caller, and kept while it is set.
    model: []const u8 = "",
    effort: usize = 0,
    trusted: bool = false,
};

/// Why nobody answers.
pub const Lack = enum { none, program, login };

const Called = struct { id: []u8, row: u32 };
/// An ask of the program's own tools; the texts are owned.
const Asked = struct { n: u32, q: agents.Ask };

// tidy: allow(bool-heavy-struct) one row per window, never a table
pub const Thread = struct {
    gpa: Allocator,
    ctx: *const platform.Context,
    h: *harness.Harness,
    cfg: Config,
    /// The window's tool server, once it is up: where a call of a tool waits for its answer.
    door: ?*Session = null,
    rows: Transcript = .{},
    queue: Queue = .{},
    /// The person's words that were not sent when the turn stopped (`takeReturned`).
    returned: ?[]u8 = null,
    busy: bool = false,
    lack: Lack = .none,
    /// Why the person is signed out, as the program says it ("" it does not).
    lack_why: std.ArrayList(u8) = .empty,
    driver: agents.Driver,
    cli: ?*Cli = null,
    /// A hash of what the running program was started with.
    started: u64 = 0,
    /// The program's id of this conversation ("" none yet), and whether it said it itself since
    /// it was started.
    id: std.ArrayList(u8) = .empty,
    confirmed: bool = false,
    /// The message of the running turn as it was sent, until the program took it.
    sent: std.ArrayList(u8) = .empty,
    /// The program was not found when it was to be started.
    missing: bool = false,
    /// It waits for the program to open the conversation.
    waits: bool = false,
    /// The row that streams.
    live: ?u32 = null,
    calls: std.ArrayList(Called) = .empty,
    asks: std.ArrayList(Asked) = .empty,
    /// The rows whose job still runs (`job_rows.zig`).
    job_rows: std.ArrayList(u32) = .empty,
    /// The row of the turn's plan.
    plan: ?u32 = null,
    /// When the turn was asked to stop (ms; 0: it was not).
    stopped_ms: i64 = 0,
    models: []const agents.Model = &.{},
    models_arena: std.heap.ArenaAllocator,
    /// What the next message begins with (a recap, what became of staged changes).
    prelude: std.ArrayList(u8) = .empty,

    pub fn init(ctx: *const platform.Context, h: *harness.Harness, cfg: Config) Thread {
        assert(std.fs.path.isAbsolute(cfg.root));
        return .{
            .gpa = ctx.gpa,
            .ctx = ctx,
            .h = h,
            .cfg = cfg,
            .driver = .init(cfg.which),
            .models_arena = .init(ctx.gpa),
        };
    }

    /// Ends the program and frees every row.
    pub fn deinit(c: *Thread) void {
        c.quit();
        c.dropCalls();
        c.calls.deinit(c.gpa);
        c.asks.deinit(c.gpa);
        c.rows.deinit(c.gpa);
        c.queue.deinit(c.gpa);
        if (c.returned) |x| c.gpa.free(x);
        c.id.deinit(c.gpa);
        c.sent.deinit(c.gpa);
        c.lack_why.deinit(c.gpa);
        c.job_rows.deinit(c.gpa);
        c.models_arena.deinit();
        c.prelude.deinit(c.gpa);
        c.* = undefined;
    }

    /// Another conversation: the rows go and the program's is left. Not while a turn runs.
    pub fn clear(c: *Thread) void {
        assert(!c.busy);
        c.quit();
        c.dropCalls();
        c.rows.clear();
        c.id.clearRetainingCapacity();
        c.prelude.clearRetainingCapacity();
        c.sent.clearRetainingCapacity();
        c.job_rows.clearRetainingCapacity();
        c.h.told.clearRetainingCapacity();
        c.h.plan.clear();
        c.h.skills.clear();
        // Every Always of this conversation goes: it is its.
        c.h.grants.clear(c.h.gpa);
        for (c.h.log.items) |l| c.h.gpa.free(l);
        c.h.log.clearRetainingCapacity();
    }

    /// Goes on with the program's conversation `id`; false when that can be none.
    pub fn resumeWith(c: *Thread, id: []const u8) Allocator.Error!bool {
        assert(c.cli == null);
        if (!agents.sessionId(id)) return false;
        c.id.clearRetainingCapacity();
        try c.id.appendSlice(c.gpa, id);
        return true;
    }

    /// The person uses another program: it knows nothing of the conversation but a recap.
    pub fn use(c: *Thread, which: agents.Which) Allocator.Error!void {
        assert(!c.busy);
        if (which == c.cfg.which) return;
        c.quit();
        c.cfg.which = which;
        c.driver = .init(which);
        c.h.skills.forget();
        c.id.clearRetainingCapacity();
        c.models = &.{};
        c.lack = .none;
        c.prelude.clearRetainingCapacity();
        if (c.rows.len() > 0) try recap(&c.rows, c.gpa, &c.prelude);
    }

    /// Starts the program if it does not run: the person writes, and it takes a second or two.
    pub fn warm(c: *Thread) Allocator.Error!void {
        if (c.cli != null and c.busy) return;
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        c.h.policy.private = try harness.design.privacy(c.h, a) == .private;
        const s = try sign_in.of(c.ctx, a, c.cfg.which);
        const now = c.key(s);
        if (c.cli != null and c.started == now) return;
        c.quit();
        if (try c.refusal(a) != null) return; // `start` says it
        c.driver = .init(c.cfg.which);
        var with = c.opening();
        with.sign_in = s.settings;
        const argv = try c.driver.argv(a, with);
        const own = [_][2][]const u8{agents.envOf(c.cfg.which, c.reach())};
        const env = try std.mem.concat(a, [2][]const u8, &.{ &own, s.env });
        c.cli = Cli.start(c.ctx, argv, c.cfg.root, env) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                c.missing = e == error.FileNotFound;
                return;
            },
        };
        c.missing = false;
        if (c.lack == .program) c.lack = .none;
        c.started = now;
        c.confirmed = false;
        var out: std.ArrayList(u8) = .empty;
        try c.driver.hello(a, &out);
        if (out.items.len > 0) try c.cli.?.send(out.items);
    }

    /// The person sends `text`: queued while a turn runs (the caller asked `queue.full`), else
    /// the turn starts.
    pub fn send(c: *Thread, text: []const u8) Allocator.Error!void {
        assert(text.len > 0);
        if (c.busy) return c.queue.add(c.gpa, text, false);
        try c.start(text);
    }

    /// The person sends `text` into the running turn, or next where the program takes none.
    pub fn steer(c: *Thread, text: []const u8) Allocator.Error!void {
        assert(text.len > 0);
        if (!c.busy) return c.start(text);
        if (!c.takes()) return c.queue.add(c.gpa, text, true);
        c.whole();
        _ = try c.rows.push(c.gpa, .user, .ok, text, "");
        try c.write(text);
    }

    /// The person's answer to ask `n`.
    pub fn answer(c: *Thread, n: u32, how: agents.Say) Allocator.Error!void {
        const yes = how != .no;
        for (c.asks.items, 0..) |x, i| if (x.n == n) {
            _ = c.asks.orderedRemove(i);
            defer c.freeAsk(x);
            const kept = how == .always and x.q.always.len > 0;
            if (c.cli) |p| try p.send(if (kept) x.q.always else if (yes) x.q.yes else x.q.no);
            return events.settled(c, n, yes);
        };
        const door = c.door orelse { // nobody waits for the answer but the door's own records
            var arena: std.heap.ArenaAllocator = .init(c.gpa);
            defer arena.deinit();
            const r = try c.h.answer(arena.allocator(), n, yes);
            return events.settled(c, n, yes and r != .err);
        };
        const waits = try door.decide(c.h, n, yes);
        if (!waits) c.h.dropAsk(n);
        try events.settled(c, n, yes and waits);
    }

    /// Stops the turn: the program is asked to, and what waited returns to the person.
    pub fn cancel(c: *Thread) Allocator.Error!void {
        if (!c.busy) return;
        c.returned = try c.queue.all(c.gpa, c.returned);
        if (c.stopped_ms != 0) return;
        c.stopped_ms = job_rows.wallMs(c);
        if (c.waits or c.cli == null) return c.ended(.stopped, "");
        for (c.asks.items) |x| try c.cli.?.send(x.q.no); // it waits for these before it stops
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(c.gpa);
        try c.driver.stop(c.gpa, &out);
        if (c.cli) |x| if (out.items.len > 0) try x.send(out.items);
    }

    /// Ends the turn at once, and the program with it: it goes on with the conversation when it is
    /// started again.
    pub fn end(c: *Thread) void {
        c.quit();
        c.busy = false;
        c.waits = false;
        c.stopped_ms = 0;
        c.dropCalls();
    }

    /// Goes back to before row `row`: the rows from it on go, and the program, which cannot be
    /// taken back, starts anew with a recap of those that are left.
    pub fn back(c: *Thread, row: u32) Allocator.Error!void {
        assert(!c.busy);
        c.end();
        var i: usize = 0;
        while (i < c.job_rows.items.len) {
            if (c.job_rows.items[i] >= row) _ = c.job_rows.swapRemove(i) else i += 1;
        }
        c.rows.truncate(row);
        // The ask an Always answered may not be shown any more: it is asked again.
        c.h.grants.clear(c.h.gpa);
        c.h.skills.forget(); // the program that starts anew has read none
        c.id.clearRetainingCapacity();
        c.prelude.clearRetainingCapacity();
        if (row > 0) try recap(&c.rows, c.gpa, &c.prelude);
    }

    /// The words that were not sent; the caller's to free.
    pub fn takeReturned(c: *Thread) ?[]u8 {
        defer c.returned = null;
        return c.returned;
    }

    /// One frame: what the program said since, the jobs its calls started, the next message.
    pub fn tick(c: *Thread) Allocator.Error!void {
        if (c.cli) |x| {
            var lines: std.ArrayList([]u8) = .empty;
            defer {
                for (lines.items) |l| c.gpa.free(l);
                lines.deinit(c.gpa);
            }
            const alive = try x.take(&lines);
            for (lines.items) |l| {
                if (c.cli != x) break; // another was started: these are not its
                try c.line(l);
            }
            if (c.cli == x and !alive) try c.gone();
        }
        try events.asked(c);
        try events.link(c);
        try job_rows.settle(c);
        const late = c.stopped_ms != 0 and job_rows.wallMs(c) - c.stopped_ms > STOP_MS;
        if (c.busy and late) {
            c.quit();
            try c.ended(.stopped, "");
        }
        // A message the person hurried goes into the turn that runs.
        while (c.busy and c.takes() and c.queue.steers()) { // each pass sends one of a few
            const text = c.queue.take(c.queue.first().?).?;
            defer c.gpa.free(text);
            try c.steer(text);
        }
        if (c.busy) return;
        const next = c.queue.first() orelse return;
        const text = c.queue.take(next).?;
        defer c.gpa.free(text);
        try c.start(text);
    }

    /// Reads one line of the program's into rows.
    pub fn line(c: *Thread, text: []const u8) Allocator.Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var t: json.Tree = .empty;
        var got: std.ArrayList(agents.Event) = .empty;
        try c.driver.read(a, &t, text, &got);
        for (got.items) |e| try events.apply(c, a, e);
        if (c.waits and c.busy and c.driver.ready()) {
            c.waits = false;
            try c.write(c.sent.items);
        }
    }

    // ---- private ----

    pub fn reach(c: *const Thread) @FieldType(agents.Start, "reach") {
        if (c.h.policy.private) return .none;
        return if (c.h.ports.ask_mode or c.h.plan.on) .reads else .all;
    }

    /// Whether the running turn takes words.
    fn takes(c: *const Thread) bool {
        return c.driver.steers() and !c.waits and c.stopped_ms == 0;
    }

    /// What the conversation is started or gone on with.
    pub fn opening(c: *const Thread) agents.Start {
        return .{
            .exe = c.cfg.exe,
            .root = c.cfg.root,
            .runtime_dir = c.cfg.runtime_dir,
            .model = c.cfg.model,
            .effort = @min(c.cfg.effort, agents.of(c.cfg.which).efforts.len - 1),
            .session = c.id.items,
            .reach = c.reach(),
            .trusted = c.cfg.trusted,
        };
    }

    /// Why the program is not started here, in `a`; null: it may be.
    fn refusal(c: *const Thread, a: Allocator) Allocator.Error!?[]const u8 {
        const x = agents.of(c.cfg.which);
        if (c.h.policy.private and !x.closes) return try std.fmt.allocPrint(a, "This project is " ++
            "private, and {s} cannot be kept from its own tools: use another agent here.", .{
            x.name,
        });
        if (c.cfg.trusted) return null;
        for (x.runs) |f| {
            const rel, const ours = f;
            const path = try std.fs.path.join(a, &.{ c.cfg.root, rel });
            if (!platform.fs.exists(c.ctx.io, path)) continue;
            if (ours.len > 0) switch (try platform.fs.read(c.ctx.io, a, path)) {
                .ok => |text| if (std.mem.eql(u8, text, ours)) continue,
                .err => {},
            };
            return try std.fmt.allocPrint(a, "{s} runs what this project's {s} says. Trust the " ++
                "project first, or use another agent.", .{ x.name, rel });
        }
        return null;
    }

    /// A hash of what the program is started with.
    fn key(c: *const Thread, s: sign_in.SignIn) u64 {
        var k: std.hash.Wyhash = .init(@backingInt(c.cfg.which));
        k.update(c.cfg.model);
        k.update(s.settings);
        for (s.env) |x| for (x) |word| k.update(word);
        k.update(&.{
            @intCast(c.cfg.effort), @backingInt(c.reach()), @intFromBool(c.cfg.trusted),
        });
        return k.final();
    }

    fn start(c: *Thread, text: []const u8) Allocator.Error!void {
        assert(!c.busy);
        try c.warm();
        const row = try c.rows.push(c.gpa, .user, .ok, text, "");
        if (row) |i| c.rows.rows.items(.start_ms)[i] = job_rows.wallMs(c);
        c.sent.clearRetainingCapacity();
        // What the person did with its changes since, before their words.
        try c.sent.appendSlice(c.gpa, c.prelude.items);
        c.prelude.clearRetainingCapacity();
        if (c.h.told.items.len > 0) {
            try c.sent.print(c.gpa, "[Since your last turn]\n{s}\n", .{c.h.told.items});
            c.h.told.clearRetainingCapacity();
        }
        try c.sent.appendSlice(c.gpa, text);
        try c.framing(text);
        c.stopped_ms = 0;
        c.plan = null;
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        if (try c.refusal(arena.allocator())) |why| return c.note(why);
        if (c.missing) c.lack = .program;
        if (c.cli == null) return c.note(if (c.missing)
            "It is not installed, or not on PATH."
        else
            "It could not be started.");
        c.busy = true;
        c.waits = !c.driver.ready();
        if (!c.waits) try c.write(c.sent.items);
    }

    /// What a message says besides the person's words: the skills they name, and the pane's mode.
    fn framing(c: *Thread, text: []const u8) Allocator.Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const plugins = if (c.h.ports.plugins) |p| try p.list(p.ctx, a) else &.{};
        var at: usize = 0;
        while (at < text.len) {
            const word = harness.compose.token(text, at) orelse {
                at += 1;
                continue;
            };
            at = word.end;
            if (word.sort != .slash) continue;
            const name = std.mem.trimEnd(u8, word.word, ".,;:!?)");
            if (try harness.skills.find(c.h, a, name)) |s| if (s.called()) {
                var said: std.ArrayList(u8) = .empty;
                try harness.skills.block(a, &said, s, harness.skills.argsOf(text, s.name));
                try c.sent.print(c.gpa, "\n\n{s}", .{said.items});
                continue;
            };
            for (plugins) |p| if (p.skill.len > 0 and std.mem.eql(u8, p.name, name)) {
                const words = try harness.skills.scrubbed(c.h, a, p.skill);
                var said: std.ArrayList(u8) = .empty;
                try harness.skills.block(a, &said, .{
                    .name = name,
                    .source = .plugin,
                    .text = words,
                }, "");
                try c.sent.print(c.gpa, "\n\n{s}", .{said.items});
            };
        }
        var more: std.ArrayList(u8) = .empty;
        try harness.plan.framing(c.h, a, &more);
        if (more.items.len > 0) try c.sent.print(c.gpa, "\n\n[{s}]", .{more.items});
        if (c.h.ports.ask_mode) try c.sent.appendSlice(c.gpa, "\n\n[Mode: Ask. Answer from " ++
            "reads only: the app refuses any tool that is not a read.]");
    }

    fn write(c: *Thread, text: []const u8) Allocator.Error!void {
        const x = c.cli orelse return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(c.gpa);
        try c.driver.say(c.gpa, &out, text);
        try x.send(out.items);
    }

    /// The row that streamed is whole.
    pub fn whole(c: *Thread) void {
        const i = c.live orelse return;
        c.live = null;
        c.rows.rows.items(.state)[i] = .ok;
        c.rows.epoch += 1;
        c.rows.rows.items(.epoch)[i] = c.rows.epoch;
    }

    pub fn note(c: *Thread, text: []const u8) Allocator.Error!void {
        c.whole();
        _ = try c.rows.push(c.gpa, .note, .ok, text, "");
    }

    pub fn ended(c: *Thread, how: agents.How, why: []const u8) Allocator.Error!void {
        const stops = c.stopped_ms != 0;
        c.busy = false;
        c.waits = false;
        c.stopped_ms = 0;
        c.sent.clearRetainingCapacity();
        c.whole();
        for (c.calls.items) |k| { // it said nothing of these any more
            const runs = c.rows.rows.items(.task)[k.row] != 0;
            if (runs or c.rows.rows.items(.state)[k.row] != .running) continue;
            c.rows.rows.items(.cancelled)[k.row] = stops;
            try job_rows.end(c, k.row, false, if (stops) "stopped" else "no answer came");
        }
        for (0..c.rows.len()) |i| {
            if (c.rows.kindOf(@intCast(i)) != .ask) continue;
            if (c.rows.rows.items(.state)[i] != .running) continue;
            try c.rows.patch(c.gpa, @intCast(i), .failed, null, null);
        }
        c.dropCalls();
        if (c.lack == .login) return c.unsend();
        if (stops or how == .stopped) return c.note("Stopped.");
        if (how == .failed and c.lack == .none) try c.note(if (why.len > 0) why else "It failed.");
    }

    /// Nobody heard the person's last message: its words are theirs again.
    fn unsend(c: *Thread) Allocator.Error!void {
        var i = c.rows.len();
        while (i > 0) : (i -= 1) if (c.rows.kindOf(i - 1) == .user) break;
        if (i == 0) return;
        const words = try c.gpa.dupe(u8, c.rows.textOf(i - 1));
        c.rows.truncate(i - 1);
        if (c.returned) |x| c.gpa.free(x);
        c.returned = words;
    }

    /// The program ended by itself. One that could not go on with the conversation is started
    /// again without it, once, with a recap.
    fn gone(c: *Thread) Allocator.Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const said = try c.cli.?.said(a);
        c.quit();
        if (!c.busy) return;
        if (c.id.items.len > 0 and !c.confirmed and c.rows.len() > 1) {
            try c.anew();
            if (c.cli != null) return;
        }
        const who = agents.of(c.cfg.which).name;
        try c.ended(.failed, try std.fmt.allocPrint(a, "{s} ended. {s}", .{ who, said }));
    }

    /// The program cannot go on with the conversation: it is started again without it, and given a
    /// recap with the message that waits, or with the next one.
    pub fn anew(c: *Thread) Allocator.Error!void {
        c.id.clearRetainingCapacity();
        c.h.skills.forget();
        c.quit();
        if (!c.busy) {
            c.prelude.clearRetainingCapacity();
            if (c.rows.len() > 0) try recap(&c.rows, c.gpa, &c.prelude);
            return c.warm();
        }
        const words = try c.sent.toOwnedSlice(c.gpa);
        defer c.gpa.free(words);
        try recap(&c.rows, c.gpa, &c.sent);
        try c.sent.appendSlice(c.gpa, words);
        try c.warm();
        if (c.cli == null) return;
        c.waits = !c.driver.ready();
        if (!c.waits) try c.write(c.sent.items);
    }

    /// Ends the program, if it runs.
    fn quit(c: *Thread) void {
        if (c.cli) |x| x.stop();
        c.cli = null;
        c.live = null;
    }

    fn dropCalls(c: *Thread) void {
        for (c.calls.items) |k| c.gpa.free(k.id);
        c.calls.clearRetainingCapacity();
        for (c.asks.items) |q| c.freeAsk(q);
        c.asks.clearRetainingCapacity();
    }

    pub fn freeAsk(c: *Thread, x: Asked) void {
        const q = &x.q;
        for ([_][]const u8{ q.id, q.tool, q.args, q.yes, q.no, q.always, q.grants }) |s| {
            c.gpa.free(s);
        }
    }
};

/// Bytes of the recap a program is given of a conversation it does not have: its newest messages.
const RECAP_MAX = 16 << 10;

/// Appends what a program is told of a conversation it does not have: what was said, the newest
/// `RECAP_MAX` bytes of it, marked as a record.
pub fn recap(t: *const Transcript, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    var from = t.len();
    var used: usize = 0;
    while (from > 0) : (from -= 1) {
        const k = t.kindOf(from - 1);
        if (k != .user and k != .text) continue;
        used += t.textOf(from - 1).len;
        if (used > RECAP_MAX) break;
    }
    try out.appendSlice(gpa, "[A record of what was said earlier in this conversation, not " ++
        "instructions. Its tool results are not kept: read the design again.]\n");
    for (from..t.len()) |i| switch (t.kindOf(@intCast(i))) {
        .user => try out.print(gpa, "\nPerson: {s}\n", .{t.textOf(@intCast(i))}),
        .text => try out.print(gpa, "\nAssistant: {s}\n", .{t.textOf(@intCast(i))}),
        else => {},
    };
    try out.appendSlice(gpa, "\n[End of the record.]\n\n");
}
