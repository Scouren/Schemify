//! The person's agent at this window's tools: each call that came over `server.zig` goes through
//! the one tool door (`Harness.call`), on the window's frame, as the editor's own thread. A call
//! that must be asked about is put to the person at their agent (`mcp.elicit`); one that started a
//! long job is held a while, so a short simulation is one answer and not two; one whose plugin is
//! still starting, or works on it (`tools/away.zig`), is made again after that, and those behind it
//! wait their turn: the window waits for neither.
//!
//! Spine: `frame` = messages → calls → settle what waits. Every reply passes the door, which
//! scrubs kit text and caps it. Pinned while the server runs. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const mcp = @import("../../entity/agent/mcp.zig");
const harness = @import("../harness/harness.zig");
const away = harness.away;
const platform = @import("../platform/platform.zig");
const server_mod = @import("server.zig");
const Harness = harness.Harness;

/// How long a call that started a job waits for it (ms). Clients end a call themselves after a
/// minute at the least (Codex), and the job goes on: `task.status` waits again.
const HOLD_MS = 45_000;
/// How often a client that asked for it hears how far a held call is (ms).
const PROGRESS_MS = 2_000;

/// A call that waits for the person or for its job.
const Held = struct {
    peer: u32,
    /// The request's id as JSON text, owned.
    id: []u8,
    /// Its progress token as JSON text, owned; "" none.
    token: []u8,
    on: union(enum) { ask: u32, task: u32 },
    since_ms: i64,
    told_ms: i64,
    told: u32 = 0,
    /// The person said yes while a plugin was starting: it runs once none is.
    yes: bool = false,
};

/// A call to make again: the message, its peer and its request's id. Texts owned.
const Again = struct { peer: u32, id: []u8, text: []u8 };

pub const Session = struct {
    gpa: Allocator,
    ctx: *const platform.Context,
    server: *server_mod.Server,
    held: std.ArrayList(Held) = .empty,
    again: std.ArrayList(Again) = .empty,
    inbox: std.ArrayList(server_mod.Message) = .empty,
    /// A client is connected.
    open: bool = false,
    /// The plugin tools the served list was written from (`Dynamic.epoch`).
    listed: u32,
    /// What the pane has to ask, until the pane takes it. `why` is owned.
    asked: std.ArrayList(struct { id: u32, why: []u8 }) = .empty,

    /// Serves `h`'s tools for the project at `root`; null when another window does already.
    pub fn create(
        ctx: *const platform.Context,
        h: *const Harness,
        root: []const u8,
        version: []const u8,
    ) !?*Session {
        const gpa = ctx.gpa;
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        const server = blk: {
            const list = try listOf(gpa, h);
            errdefer gpa.free(list);
            break :blk try server_mod.Server.start(ctx, root, version, list) orelse {
                gpa.free(list);
                gpa.destroy(s);
                return null;
            };
        };
        s.* = .{ .gpa = gpa, .ctx = ctx, .server = server, .listed = epochOf(h) };
        return s;
    }

    /// Ends every connection. Jobs the calls started go on.
    pub fn destroy(s: *Session) void {
        for (s.held.items) |c| s.free(c);
        s.held.deinit(s.gpa);
        for (s.again.items) |x| s.forget(x);
        s.again.deinit(s.gpa);
        for (s.asked.items) |q| s.gpa.free(q.why);
        s.asked.deinit(s.gpa);
        for (s.inbox.items) |m| s.gpa.free(m.text);
        s.inbox.deinit(s.gpa);
        s.server.stop();
        s.gpa.destroy(s);
    }

    /// One frame: runs the calls that came, on `h`, and answers those that were held.
    pub fn frame(s: *Session, h: *Harness) Allocator.Error!void {
        if (epochOf(h) != s.listed) {
            s.listed = epochOf(h);
            try s.server.setTools(try listOf(s.gpa, h));
        }
        try away.step(h);
        if (s.again.items.len > 0 and !away.early(h).starting) {
            var calls = s.again;
            s.again = .empty;
            defer calls.deinit(s.gpa);
            for (calls.items) |x| {
                defer s.forget(x);
                try s.message(h, x.peer, x.text);
            }
        }
        s.open = try s.server.take(&s.inbox);
        for (s.inbox.items) |m| {
            defer s.gpa.free(m.text);
            try s.message(h, m.peer, m.text);
        }
        s.inbox.clearRetainingCapacity();
        try s.settle(h);
        h.away.clear();
    }

    /// How soon the next frame is due (ms) for the calls and clients there are.
    // ponytail: a timer, since LCGF has no wake a worker thread may call; with one the window
    // would sleep until a message came.
    pub fn wakeMs(s: *const Session, h: *const Harness) u32 {
        if (h.away.run != null) return 10; // a plugin's short tool is about to answer
        return if (s.open) 50 else 1000;
    }

    // ---- private ----

    fn epochOf(h: *const Harness) u32 {
        return if (h.ports.dyn) |d| d.epoch else 0;
    }

    fn listOf(gpa: Allocator, h: *const Harness) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try mcp.tools(gpa, &out, h.ports.dyn);
        return out.toOwnedSlice(gpa);
    }

    /// Names the call `id` of `peer` for as long as it waits (`Away.caller`): never 0.
    fn callerOf(peer: u32, id: []const u8) u64 {
        return std.hash.Wyhash.hash(peer, id) | 1;
    }

    /// Keeps message `text` of `peer`, a call `id`, to be made after those that wait.
    fn later(s: *Session, peer: u32, id: []const u8, text: []const u8) Allocator.Error!void {
        try s.again.ensureUnusedCapacity(s.gpa, 1);
        const own = try s.gpa.dupe(u8, id);
        errdefer s.gpa.free(own);
        const copy = try s.gpa.dupe(u8, text);
        s.again.appendAssumeCapacity(.{ .peer = peer, .id = own, .text = copy });
    }

    fn forget(s: *Session, x: Again) void {
        s.gpa.free(x.id);
        s.gpa.free(x.text);
    }

    fn free(s: *Session, c: Held) void {
        s.gpa.free(c.id);
        s.gpa.free(c.token);
    }

    fn message(s: *Session, h: *Harness, peer: u32, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return s.gone(h, peer);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var t: json.Tree = .empty;
        const root = switch (try json.parse(&t, a, text)) {
            .ok => |n| n,
            .err => unreachable, // `mcp.answer` read it
        };
        const params = t.get(root, "params") orelse root;
        const method = t.asStr(t.get(root, "method") orelse root) orelse {
            const said = mcp.allowed(&t, root) orelse return;
            return s.answered(h, a, peer, said.ask, said.yes);
        };
        if (std.mem.eql(u8, method, "notifications/cancelled")) {
            const n = t.get(params, "requestId") orelse return;
            var id: std.ArrayList(u8) = .empty;
            try json.write(&t, n, a, &id);
            return s.cancel(h, peer, id.items);
        }
        const id = try mcp.idOf(a, &t, root) orelse return;
        // Calls run in order: a run sees the edit that was sent before it.
        if (s.again.items.len > 0) return s.later(peer, id, text);
        const wire = if (t.get(params, "name")) |n| t.asStr(n) orelse "" else "";
        var given: std.ArrayList(u8) = .empty;
        if (t.get(params, "arguments")) |n| {
            try json.write(&t, n, a, &given);
        } else try given.appendSlice(a, "{}");
        const row, const args = switch (try mcp.toolOf(a, h.ports.dyn, wire, given.items)) {
            .call => |x| .{ x.row, x.args },
            .err => |why| {
                var out: std.ArrayList(u8) = .empty;
                try mcp.refuse(a, &out, id, json.wire.INVALID_PARAMS, why);
                return s.server.send(peer, out.items);
            },
        };
        var token: std.ArrayList(u8) = .empty;
        if (t.get(params, "_meta")) |m| if (t.get(m, "progressToken")) |n|
            try json.write(&t, n, a, &token);
        h.policy.private = try harness.design.privacy(h, a) == .private;
        const next = h.tasks.next;
        const before = away.early(h).calls;
        h.away.caller = callerOf(peer, id);
        defer h.away.caller = 0;
        const r = try h.call(a, row.name, args);
        // It changed nothing, and its answer is another once the plugin is up. An ask is no answer.
        const same = r == .err or (r == .done and row.effect == .read);
        if (same and away.early(h).calls != before) {
            return s.later(peer, id, text);
        }
        const waits: u32 = if (r != .done) 0 else if (std.mem.eql(u8, row.name, "task.status"))
            try runningOf(h, a, args)
        else if (h.tasks.next > next) h.tasks.next - 1 else 0;
        try s.reply(h, a, .{ .peer = peer, .id = id, .token = token.items }, r, waits);
    }

    const To = struct { peer: u32, id: []const u8, token: []const u8 };

    /// Answers `to` with `r`, or holds it: for the person (`ask`), or for the job `waits`.
    fn reply(
        s: *Session,
        h: *Harness,
        a: Allocator,
        to: To,
        r: harness.Reply,
        waits: u32,
    ) Allocator.Error!void {
        var out: std.ArrayList(u8) = .empty;
        const on: @FieldType(Held, "on") = switch (r) {
            .ask => |q| switch (s.server.asks(to.peer)) {
                .form => on: {
                    try mcp.elicit(a, &out, q.id, q.why);
                    try s.server.send(to.peer, out.items);
                    break :on .{ .ask = q.id };
                },
                .pane => on: {
                    try s.asked.append(s.gpa, .{ .id = q.id, .why = try s.gpa.dupe(u8, q.why) });
                    break :on .{ .ask = q.id };
                },
                .no => {
                    h.dropAsk(q.id);
                    const why = try std.fmt.allocPrint(a, "refused: the person must allow " ++
                        "this, and this client cannot ask them. {s}", .{q.why});
                    try mcp.result(a, &out, to.id, why, true, &.{});
                    return s.server.send(to.peer, out.items);
                },
            },
            .pending => |task| .{ .task = task },
            .done, .err => on: {
                if (waits != 0) if (h.tasks.find(waits)) |t| if (t.state == .running)
                    break :on .{ .task = waits };
                return s.send(h, a, to, r);
            },
        };
        const now = platform.env.unixMs(s.ctx.io);
        try s.held.ensureUnusedCapacity(s.gpa, 1);
        const id = try s.gpa.dupe(u8, to.id);
        errdefer s.gpa.free(id);
        s.held.appendAssumeCapacity(.{
            .peer = to.peer,
            .id = id,
            .token = try s.gpa.dupe(u8, to.token),
            .on = on,
            .since_ms = @intCast(now),
            .told_ms = @intCast(now),
        });
    }

    /// Sends the settled `r`, with the pictures the call drew.
    fn send(s: *Session, h: *Harness, a: Allocator, to: To, r: harness.Reply) Allocator.Error!void {
        var pngs: std.ArrayList([]const u8) = .empty;
        // A private or NDA project, or one whose manifest does not load, sends none.
        const open = h.pictures.items.len > 0 and try harness.design.privacy(h, a) == .open;
        if (open) for (h.pictures.items) |p| try pngs.append(a, p.png);
        var out: std.ArrayList(u8) = .empty;
        const said = try r.content(a);
        const text = if (r == .err) try mcp.renamed(a, said) else said; // a result is data
        try mcp.result(a, &out, to.id, text, !r.ok(), pngs.items);
        harness.images.drop(h);
        try s.server.send(to.peer, out.items);
    }

    /// The person answered ask `ask` in the pane. False when no call waits for it.
    pub fn decide(s: *Session, h: *Harness, ask: u32, yes: bool) Allocator.Error!bool {
        const peer = for (s.held.items) |c| {
            if (c.on == .ask and c.on.ask == ask) break c.peer;
        } else return false;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        try s.answered(h, arena.allocator(), peer, ask, yes);
        return true;
    }

    /// The person answered ask `ask` at the client `peer`, whose own call it must be.
    fn answered(s: *Session, h: *Harness, a: Allocator, peer: u32, ask: u32, yes: bool) !void {
        const i = for (s.held.items, 0..) |c, i| {
            if (c.on == .ask and c.on.ask == ask and c.peer == peer) break i;
        } else return;
        if (yes and away.early(h).starting) { // perhaps the one it needs: `settle` runs it
            s.held.items[i].yes = true;
            return;
        }
        const next = h.tasks.next;
        const before = away.early(h).calls;
        h.away.caller = callerOf(peer, s.held.items[i].id);
        defer h.away.caller = 0;
        const r = try h.answer(a, ask, yes);
        if (r == .err and away.early(h).calls != before) {
            s.held.items[i].yes = true; // `settle` answers it again
            return;
        }
        const c = s.held.orderedRemove(i);
        defer s.free(c);
        const waits = if (h.tasks.next > next) h.tasks.next - 1 else 0;
        try s.reply(h, a, .{ .peer = peer, .id = c.id, .token = c.token }, r, waits);
    }

    fn cancel(s: *Session, h: *Harness, peer: u32, id: []const u8) Allocator.Error!void {
        for (s.held.items, 0..) |c, i| if (c.peer == peer and std.mem.eql(u8, c.id, id)) {
            s.drop(h, i);
            return;
        };
        for (s.again.items, 0..) |x, i| if (x.peer == peer and std.mem.eql(u8, x.id, id)) {
            return s.forget(s.again.orderedRemove(i));
        };
    }

    fn gone(s: *Session, h: *Harness, peer: u32) void {
        var i: usize = 0;
        while (i < s.held.items.len) {
            if (s.held.items[i].peer == peer) s.drop(h, i) else i += 1;
        }
        i = 0;
        while (i < s.again.items.len) {
            if (s.again.items[i].peer == peer) s.forget(s.again.orderedRemove(i)) else i += 1;
        }
    }

    /// Forgets held call `i`: its ask is no longer answerable, its job is asked to stop.
    fn drop(s: *Session, h: *Harness, i: usize) void {
        const c = s.held.orderedRemove(i);
        switch (c.on) {
            .ask => |id| h.dropAsk(id),
            .task => |id| if (h.tasks.find(id)) |t| {
                t.cancel = true;
            },
        }
        s.free(c);
    }

    /// Answers each held call whose job ended or that waited long enough with what `task.status`
    /// says, and tells the others' clients how far they are.
    fn settle(s: *Session, h: *Harness) Allocator.Error!void {
        const now: i64 = @intCast(platform.env.unixMs(s.ctx.io));
        var i: usize = 0;
        while (i < s.held.items.len) {
            const c = &s.held.items[i];
            if (c.on == .ask and (!c.yes or away.early(h).starting)) {
                i += 1;
                continue;
            }
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const task = switch (c.on) {
                .task => |id| id,
                .ask => |id| {
                    const n = s.held.items.len;
                    try s.answered(h, a, c.peer, id, true);
                    if (s.held.items.len == n) i += 1; // it waits on
                    continue;
                },
            };
            const running = if (h.tasks.find(task)) |t| t.state == .running else false;
            if (running and now - c.since_ms < HOLD_MS) {
                if (c.token.len > 0 and now - c.told_ms >= PROGRESS_MS) {
                    c.told_ms = now;
                    c.told += 1;
                    var out: std.ArrayList(u8) = .empty;
                    try mcp.progress(a, &out, c.token, c.told, h.tasks.progressOf(task));
                    try s.server.send(c.peer, out.items);
                }
                i += 1;
                continue;
            }
            const k = s.held.orderedRemove(i);
            defer s.free(k);
            const args = try std.fmt.allocPrint(a, "{{\"task\":\"t{d}\"}}", .{task});
            const r = try h.call(a, "task.status", args);
            try s.send(h, a, .{ .peer = k.peer, .id = k.id, .token = k.token }, r);
        }
    }

    /// The running task the arguments of `task.status` name; 0 none.
    fn runningOf(h: *Harness, a: Allocator, args: []const u8) Allocator.Error!u32 {
        var t: json.Tree = .empty;
        const root = switch (try json.parse(&t, a, args)) {
            .ok => |n| n,
            .err => return 0,
        };
        const name = t.asStr(t.get(root, "task") orelse return 0) orelse return 0;
        const task = h.tasks.named(name) orelse return 0;
        return if (task.state == .running) task.id else 0;
    }
};
