//! The consent of one tool call: in a harness, a row and its checked arguments → the gate's verdict
//! (`gate`), what an ask tells the person (`asked`), and the texts of a refusal (`refusal`: the
//! gate said deny; `declined`: the person or an unattended run said no). The gate and the words
//! that explain it start here; the decision is `toolcenter.policy`'s, and the settings and Python
//! cards are `config.zig`'s and `python_run.zig`'s. The door (`call.zig`) runs the spine; nothing
//! here runs an executor.
//!
//! Always in this chat (L9): `Grants`, the asks of this door the person answered for good. A
//! grant is made only from an ask that waits, for what its card showed (`always` takes the hash
//! of the words, tool, host and effect, and judges the ask again): no tool, command, plugin, rule
//! or file makes one. It answers a later ask of the same core tool and host; it lifts no denial
//! and no ask of the organisation's, because `gate` decides first, every time. It lives in memory,
//! is not a child's, and goes with New chat.
//!
//! Contents: gate, automatic, Grants, mayAlways, always, asked, refusal, declined.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const options = @import("../../../entity/config/config.zig").options;
const call_mod = @import("call.zig");
const config_tools = @import("config.zig");
const python_run = @import("python_run.zig");
const net_page = @import("net_page.zig");
const Harness = call_mod.Harness;
const Tool = toolcenter.Tool;

const Decision = toolcenter.policy.Decision;

/// The gate: the row's verdict as the agent's; `commands.run` also takes its target's.
pub fn gate(h: *const Harness, t: *const Tool, args: toolcenter.Args) toolcenter.policy.Verdict {
    const d = decided(h, t, args);
    if (d.verdict != .ask or h.grants.list().len == 0) return d.verdict;
    var buf: [WORDS_MAX]u8 = undefined;
    const words = grantable(t, args, d, &buf) orelse return .ask;
    return if (h.grants.has(words, t.effect)) .allow else .ask;
}

/// Grants one door holds; past them the person is asked each time.
pub const GRANTS_MAX = 32;
/// Bytes of a grant's words: a tool's name, a space, a host.
const WORDS_MAX = toolcenter.row.NAME_MAX + 1 + net_page.HOST_MAX;

/// One Always of the person's: `words` is the tool, and the host when it leaves the machine
/// (`web.fetch example.com`); owned. Only a row of the same effect is answered by it.
pub const Grant = struct { id: u32, effect: toolcenter.Effect, words: []u8 };

/// The Always answers of one door. Memory only.
pub const Grants = struct {
    rows: std.ArrayList(Grant) = .empty,
    next: u32 = 1,

    /// Oldest first.
    pub fn list(g: *const Grants) []const Grant {
        assert(g.rows.items.len <= GRANTS_MAX);
        return g.rows.items;
    }

    /// The person takes grant `id` back; whether there was one.
    pub fn drop(g: *Grants, gpa: Allocator, id: u32) bool {
        assert(g.rows.items.len < g.next);
        for (g.rows.items, 0..) |x, i| if (x.id == id) {
            gpa.free(g.rows.orderedRemove(i).words);
            return true;
        };
        return false;
    }

    /// Forgets all of them: New chat, another project, another account.
    pub fn clear(g: *Grants, gpa: Allocator) void {
        for (g.rows.items) |x| gpa.free(x.words);
        g.rows.clearRetainingCapacity();
        assert(g.list().len == 0);
    }

    /// Frees the table.
    pub fn deinit(g: *Grants, gpa: Allocator) void {
        g.clear(gpa);
        g.rows.deinit(gpa);
        g.* = undefined;
    }

    fn has(g: *const Grants, words: []const u8, effect: toolcenter.Effect) bool {
        assert(words.len > 0);
        for (g.list()) |x| {
            if (x.effect == effect and std.mem.eql(u8, x.words, words)) return true;
        }
        return false;
    }
};

/// What an Always of this call would grant, in `buf`; null when it may not be granted: the
/// gate does not ask, the organisation does, the row is a package's or a command's (what stands
/// behind its name may change), it does more than read, run a job or leave, or it leaves for a
/// place that is not named.
fn grantable(t: *const Tool, args: toolcenter.Args, d: Decision, buf: *[WORDS_MAX]u8) ?[]const u8 {
    assert(t.name.len > 0);
    if (d.verdict != .ask or d.why == .org or d.why == .hard) return null;
    if (t.source != .core or t.name.len > toolcenter.row.NAME_MAX) return null;
    switch (t.effect) {
        .read, .spawn => return std.fmt.bufPrint(buf, "{s}", .{t.name}) catch null,
        .leaves => {},
        .view, .stage, .writes, .settings, .install, .exec, .commit, .consent => return null,
    }
    if (!std.mem.eql(u8, t.name, "web.fetch")) return null;
    var host_buf: [net_page.HOST_MAX]u8 = undefined;
    const host = net_page.hostOf(args.str("url"), &host_buf) orelse return null;
    // A name of this machine is every server on it: the person is asked each time.
    for ([_][]const u8{ "localhost", "127.0.0.1" }) |own| {
        if (std.mem.eql(u8, host, own)) return null;
    }
    return std.fmt.bufPrint(buf, "web.fetch {s}", .{host}) catch null;
}

/// An asked call as it waits: its row and checked arguments, in `a`.
const Waiting = struct { t: Tool, args: toolcenter.Args };

/// Asked call `id` of `h`, if it waits and its row still takes its arguments.
fn waiting(h: *const Harness, a: Allocator, id: u32) Allocator.Error!?Waiting {
    const q = for (h.asks.items) |q| {
        if (q.id == id) break q;
    } else return null;
    const t = try a.create(Tool);
    t.* = call_mod.rowOf(h, q.name) orelse return null;
    const tree = try a.create(json.Tree);
    tree.* = .empty;
    const node = switch (try json.parse(tree, a, q.args)) {
        .ok => |n| n,
        .err => return null,
    };
    var sink: std.Io.Writer.Allocating = .init(a);
    const args = toolcenter.Args.check(t, tree, a, node, &sink.writer) catch
        return error.OutOfMemory;
    return .{ .t = t.*, .args = args orelse return null };
}

/// What an ask's Always would grant, as the card draws it: the words, and the hash of all they
/// stand for. The button carries the hash.
pub const Offer = struct { words: []const u8, hash: u64 };

/// The hash that binds an Always to what was shown: of the ask, the tool, the host it goes to
/// (both in `words`), and the effect.
fn offerHash(id: u32, t: *const Tool, words: []const u8) u64 {
    assert(words.len > 0);
    assert(t.name.len > 0);
    var hs: std.crypto.hash.sha2.Sha256 = .init(.{});
    var n: [4]u8 = undefined;
    std.mem.writeInt(u32, &n, id, .little);
    for ([_][]const u8{ "always", &n, t.name, @tagName(t.effect), words }) |part| {
        var len: [4]u8 = undefined; // each part by its length: none runs into the next
        std.mem.writeInt(u32, &len, @intCast(part.len), .little);
        hs.update(&len);
        hs.update(part);
    }
    var d: [32]u8 = undefined;
    hs.final(&d);
    return std.mem.readInt(u64, d[0..8], .little);
}

const Judged = struct { offer: Offer, effect: toolcenter.Effect };

/// The offer of asked call `id` under the policy and the row as they are now.
fn judge(h: *const Harness, a: Allocator, id: u32) Allocator.Error!?Judged {
    const w = try waiting(h, a, id) orelse return null;
    var buf: [WORDS_MAX]u8 = undefined;
    const now = grantable(&w.t, w.args, decided(h, &w.t, w.args), &buf) orelse return null;
    const words = try a.dupe(u8, now);
    return .{
        .offer = .{ .words = words, .hash = offerHash(id, &w.t, words) },
        .effect = w.t.effect,
    };
}

/// What Always would grant if the person said it to asked call `id`, in `a`; null when that ask
/// takes only Allow once and Deny.
pub fn mayAlways(h: *const Harness, a: Allocator, id: u32) Allocator.Error!?Offer {
    if (h.grants.list().len >= GRANTS_MAX) return null;
    const j = try judge(h, a, id) orelse return null;
    return j.offer;
}

/// The person's Always to asked call `id`, as the card showed it (`hash`): kept, when that is
/// what it would grant now. False: nothing is granted. It answers nothing: the caller does.
pub fn always(h: *Harness, a: Allocator, id: u32, hash: u64) Allocator.Error!bool {
    const j = try judge(h, a, id) orelse return false;
    if (j.offer.hash != hash) return false;
    if (h.grants.has(j.offer.words, j.effect)) return true;
    if (h.grants.list().len >= GRANTS_MAX) return false;
    const own = try h.gpa.dupe(u8, j.offer.words);
    errdefer h.gpa.free(own);
    try h.grants.rows.append(h.gpa, .{ .id = h.grants.next, .effect = j.effect, .words = own });
    h.grants.next += 1;
    assert(h.grants.list().len <= GRANTS_MAX);
    return true;
}

/// Whether Dangerously Allow (the person's mode of one conversation) may answer this call's ask:
/// the gate still asks, and not because the organisation wants a person asked. An init file may
/// hold options only the person sets (`agent_python`, `privacy_mode`) and Lua that runs, so its
/// change is read first: one that could lift what those deny waits for the person.
pub fn automatic(
    h: *const Harness,
    a: std.mem.Allocator,
    t: *const Tool,
    args: toolcenter.Args,
) std.mem.Allocator.Error!bool {
    assert(t.name.len > 0);
    if (std.mem.eql(u8, t.name, "config.stage") and !try config_tools.ordinary(h, a, args)) {
        return false;
    }
    const d = decided(h, t, args);
    assert(d.verdict != .ask or d.why != .hard);
    return d.verdict == .ask and d.why != .org;
}

fn decided(h: *const Harness, t: *const Tool, args: toolcenter.Args) Decision {
    assert(t.name.len > 0);
    const deny: Decision = .{ .verdict = .deny, .why = .hard };
    var p = h.policy;
    p.ask_mode = h.ports.ask_mode;
    // `tools.call` runs its target through `call` again, gated as that row.
    if (std.mem.eql(u8, t.name, "tools.call")) return .{ .verdict = .allow, .why = .default };
    // tools.md: `python.run` is off unless option `agent_python` allows it: no ask.
    if (std.mem.eql(u8, t.name, "python.run") and python_run.mode(h) == .off) return deny;
    // A command, named by `commands.run` or called as a tool: gated as that command.
    const named: ?[2][]const u8 = if (std.mem.eql(u8, t.name, "commands.run"))
        .{ args.str("name"), args.optStr("arg") orelse "" }
    else if (t.source == .command) .{ t.name, args.optStr("arg") orelse "" } else null;
    if (named == null) {
        var host: [net_page.HOST_MAX]u8 = undefined;
        const d = toolcenter.policy.decide(t, .agent, &p, callOf(t, args, &host));
        // tools.md: the user's init file is outside the project, so reading it asks.
        const user = std.mem.eql(u8, t.name, "config.read") and
            std.mem.eql(u8, args.str("scope"), "user");
        return if (user) stricter(d) else d;
    }
    // tools.md #7: `commands.run` is gated as the command it runs.
    const c = h.ports.commandOf(named.?[0]) orelse return deny;
    // Running a project script is running code: what `python.run` needs, it needs.
    const code = std.mem.eql(u8, c.name(), "script.run");
    if (code and python_run.mode(h) == .off) return deny;
    // Gate 3's kit rule for a command's argument: a kit file is used, never opened.
    if (h.kits) |*k| if (h.ports.ctx) |ctx| {
        if (k.namesKit(ctx.io, named.?[1])) return deny;
    };
    const target = toolcenter.table.commandRow(c);
    const d = toolcenter.policy.decide(&target, .agent, &p, .{});
    return if (code) stricter(d) else d;
}

/// `d`, asking where it allowed.
fn stricter(d: Decision) Decision {
    return if (d.verdict == .allow) .{ .verdict = .ask, .why = .default } else d;
}

/// What an ask says; a settings write shows its change.
pub fn asked(h: *const Harness, a: Allocator, t: *const Tool, args: toolcenter.Args) ![]const u8 {
    if (std.mem.eql(u8, t.name, "settings.set")) return config_tools.setCard(h, a, args);
    if (std.mem.eql(u8, t.name, "config.stage")) return config_tools.stageCard(h, a, args);
    if (std.mem.eql(u8, t.name, "config.read")) return std.fmt.allocPrint(a, "show the agent " ++
        "your user init.lua? It may name hosts and paths outside the project", .{});
    if (t.effect == .install and t.source == .core) return std.fmt.allocPrint(a, "{s} `{s}`? The store then asks for " ++
        "its permissions before anything installs", .{ t.name, args.str("name") });
    if (std.mem.eql(u8, t.name, "commands.run")) return std.fmt.allocPrint(a, "run `{s} {s}`? " ++
        "It may leave the machine or write outside the design", .{
        args.str("name"), args.optStr("arg") orelse "",
    });
    if (std.mem.eql(u8, t.name, "python.run")) return python_run.card(h, a, args);
    if (std.mem.eql(u8, t.name, "web.fetch")) return std.fmt.allocPrint(a, "read the web page " ++
        "{s}? Its text is not trusted: the agent reads it as data", .{args.str("url")});
    if (std.mem.eql(u8, t.name, "gate.add_block")) return std.fmt.allocPrint(a, "add `{s}` " ++
        "({s}) as a design-flow block? It writes the flow's gate state", .{
        args.str("block"), args.str("cell"),
    });
    if (t.source != .package) return std.fmt.allocPrint(a, "run {s}? A rule asks for it", .{t.name});
    // A package's tool: the person sees what it is asked to do, not only its name.
    var body: std.ArrayList(u8) = .empty;
    try json.write(args.tree, args.node, a, &body);
    var n = @min(body.items.len, ASK_ARGS_MAX);
    while (n > 0 and n < body.items.len and body.items[n] & 0xC0 == 0x80) n -= 1;
    const more = if (n < body.items.len) "…" else "";
    return std.fmt.allocPrint(a, "run the plugin tool {s} with {s}{s}?", .{
        t.name, body.items[0..n], more,
    });
}

/// Why the gate refused row `t`.
pub fn refusal(a: Allocator, h: *const Harness, t: *const Tool, args: toolcenter.Args) ![]const u8 {
    assert(t.name.len > 0);
    if (h.ports.ask_mode and t.effect != .read) return std.fmt.allocPrint(a, "denied in Ask " ++
        "mode: {s} is not a read; the person switches to Agent mode to let you stage edits " ++
        "or run benches", .{t.name});
    if (std.mem.eql(u8, t.name, "python.run") and python_run.mode(h) == .off) {
        return python_run.OFF_WHY;
    }
    if (std.mem.eql(u8, t.name, "settings.set")) {
        const row = @import("../../../entity/config/config.zig").options.find(args.str("key"));
        if (row != null and @import("../../../entity/config/config.zig").options.OPTIONS[row.?].user_only) {
            return std.fmt.allocPrint(a, "denied: {s} is the person's own option " ++
                "(user_only): only they set it", .{args.str("key")});
        }
    }
    if (!std.mem.eql(u8, t.name, "commands.run") and t.source != .command) {
        if (h.policy.private and t.effect == .leaves) return std.fmt.allocPrint(a, "denied: {s} " ++
            "leaves the machine, and this project is private or under NDA", .{t.name});
        return std.fmt.allocPrint(a, "denied by a rule: {s}", .{t.name});
    }
    const name = if (t.source == .command) t.name else args.str("name");
    const why = if (h.ports.commandOf(name)) |c| if (std.mem.eql(u8, c.name(), "script.run") and
        python_run.mode(h) == .off) python_run.OFF_WHY else switch (toolcenter.Effect.of(c.effect())) {
        .commit => if (std.mem.eql(u8, name, "layout.annotate"))
            "it commits the design: layout.pex with annotate stages the same for the person"
        else
            "it commits the design: stage the change with edit.stage instead",
        .settings => "it changes the person's settings, options or dialogs",
        .consent => "it stands for the person's consent (accept, reject, trust, delete)",
        else => if (c.needsUser())
            "it stands for the person's consent (accept, reject, trust, delete)"
        else
            "a rule denies it, or its argument names a PDK file",
    } else if (call_mod.rowOf(h, name) != null)
        "it is a tool, not a command: call it with tools.call"
    else
        "no such command (commands.search finds one)";
    return std.fmt.allocPrint(a, "denied: {s}: {s}", .{ name, why });
}

/// The text of a call the person (or an unattended run) said no to.
pub fn declined(a: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "denied by you: {s}", .{name});
}

// ---- private ----

/// What the policy sees of a call: `settings.set` names its option (a rule may match
/// `settings.set:<key>`; a `user_only` row is denied).
fn callOf(
    t: *const Tool,
    args: toolcenter.Args,
    host: *[net_page.HOST_MAX]u8,
) toolcenter.policy.Call {
    // A rule matches `web.fetch:<host>`; a url the executor refuses has no host to match.
    if (std.mem.eql(u8, t.name, "web.fetch")) {
        return .{ .subject = net_page.hostOf(args.str("url"), host) orelse "" };
    }
    if (!std.mem.eql(u8, t.name, "settings.set")) return .{};
    const key = args.str("key");
    const row = options.find(key);
    return .{ .subject = key, .user_only = row != null and options.OPTIONS[row.?].user_only };
}

/// Bytes of a package tool's arguments its ask shows.
const ASK_ARGS_MAX = 400;
