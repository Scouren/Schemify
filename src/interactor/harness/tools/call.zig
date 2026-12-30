//! The harness's one tool door: find the row → check its arguments → the consent gate → one
//! `switch (row.runs)` over the executors → cap and log. Every tool runs here and only here; the
//! gate runs before any executor, so no row reaches an effect the policy refused. An `ask` waits
//! for the person (`answer`), or in an unattended run takes the run's scripted answer (deny when it
//! says nothing).
//!
//! Replies live in the caller's allocator `a` (an arena per call); the harness keeps its
//! asks and its outcome log in `gpa`. Allocation failure is the only error; a bad call is
//! an `err` reply the model reads and corrects.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const text_utf8 = @import("../../../entity/text/text.zig").utf8;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const ports_mod = @import("ports.zig");
const exec = @import("exec.zig");
const reads = @import("reads.zig");
const consent = @import("consent.zig");
const receipts = @import("receipts.zig");
const undo = @import("undo.zig");
const kits_mod = @import("kits.zig");
const state = @import("state.zig");
const entity = @import("../../../entity/harness/harness.zig");
const away = @import("away.zig");
const jobs = @import("jobs.zig");
const errors = @import("errors.zig");
const cut = @import("cut.zig");
const plan_mode = @import("../agent/plan.zig");
const Tool = toolcenter.Tool;
const Policy = toolcenter.Policy;

pub const Ports = ports_mod.Ports;
pub const Reply = ports_mod.Reply;

/// Calls waiting for the person's answer.
const ASKS_MAX = 16;
/// Outcome lines kept verbatim across summaries.
pub const LOG_MAX = 200;

const Asked = struct { id: u32, name: []u8, args: []u8 };

/// Files `file.stage` keeps waiting for the person at once.
pub const FILES_MAX = 16;

/// One staged file: written to `abs` only when the person accepts (owned). `id` is new for
/// every stage, of the same path too; `hash` is of the path and the bytes (`fileHash`).
const StagedFile = struct { id: u32, hash: u64, rel: []u8, abs: []u8, text: []u8, label: []u8 };

/// A staged file as the person was shown it: its id and hash, and the hash of what the file
/// held then (`undo.baseOf`).
pub const Shown = struct { id: u32, hash: u64, base: u64 };

/// What became of an accept: written and no longer staged; `stale`: what was shown is not what
/// would be written, or not over what was shown, so nothing was; `failed`: the write failed,
/// and it stays staged.
pub const Landed = enum { written, stale, failed };

/// One conversation's tool door and the session state its tools keep.
pub const Harness = struct {
    gpa: Allocator,
    ports: Ports,
    policy: Policy = .{},
    asks: std.ArrayList(Asked) = .empty,
    /// The pictures the step's calls drew, until the step's results are sent (`images.zig`).
    pictures: std.ArrayList(@import("images.zig").Picture) = .empty,
    /// The asks the person answered for this chat (`consent.zig`).
    grants: consent.Grants = .{},
    next_id: u32 = 1,
    /// The short tool of a plugin that runs while the frame goes on.
    away: away.Away,
    /// The last `LOG_MAX` outcome lines (`<tool>: ok|error|denied`), oldest first.
    log: std.ArrayList([]u8) = .empty,
    /// How the call that ended last ended (`errors.Class`); `ok` while one runs.
    class: errors.Class = .ok,
    /// The project's kit roots and learned kit lines (set at the first call with a context).
    kits: ?kits_mod.Kits = null,
    /// The session's long tasks (`task.*`); starters add and settle rows.
    tasks: entity.tasks.Tasks = .{},
    /// Whole results the cap cut, for `artifact.read`.
    artifacts: std.ArrayList(state.Artifact) = .empty,
    /// What of the skills the conversation's history holds.
    skills: @import("../agent/skills.zig").Loaded = .{},
    /// Runs and layout checks in flight (`jobs.zig`); `tick` advances them.
    jobs: std.ArrayList(*jobs.Job) = .empty,
    /// Bumped by each init file `config.stage` wrote: the app reloads the config when it
    /// moves.
    config_writes: u32 = 0,
    /// `file.stage`'s files waiting for the person, oldest first; one a path.
    files: std.ArrayList(StagedFile) = .empty,
    /// What the agent last read of each file (`seen.zig`).
    seen: @import("seen.zig").Seen = .{},
    /// What became of its staged changes that it has to hear, a line each: the person's next
    /// message brings it (`interactor/agent/thread.zig`).
    told: std.ArrayList(u8) = .empty,
    next_file: u32 = 1,
    /// Plan mode, and the plan its card shows (`agent/plan.zig`).
    plan: plan_mode.Plan = .{},
    /// What the person is told when the turn ends: a kept run is better than the last
    /// (`best.zig`); "" nothing.
    best_note: []const u8 = "",
    /// What Restore takes back besides stages: settings and accepted files (`undo.zig`).
    undos: std.ArrayList(undo.Entry) = .empty,
    /// The receipts of an earlier process were reconciled (`receipts.reconcile`).
    reconciled: bool = false,
    /// Claims and capacity of the jobs in flight (the skeleton's `resources.Scheduler`): a bench or
    /// block one job at a time, `jobs.LIMIT` in all.
    admission: @import("../runtime/resources.zig").Scheduler = .init(jobs.LIMIT),

    /// A door over `ports` under `policy`; nothing is read until the first call.
    pub fn init(gpa: Allocator, ports: Ports, policy: Policy) Harness {
        return .{ .gpa = gpa, .ports = ports, .policy = policy, .away = .init(gpa) };
    }

    /// Stops every job, then frees the door's tables.
    pub fn deinit(h: *Harness) void {
        assert(h.asks.items.len <= ASKS_MAX);
        jobs.deinitAll(h);
        h.away.deinit();
        for (h.asks.items) |q| {
            h.gpa.free(q.name);
            h.gpa.free(q.args);
        }
        h.asks.deinit(h.gpa);
        h.grants.deinit(h.gpa);
        @import("images.zig").drop(h);
        h.pictures.deinit(h.gpa);
        for (h.files.items) |f| freeFile(h.gpa, f);
        h.files.deinit(h.gpa);
        @import("seen.zig").deinit(h);
        h.told.deinit(h.gpa);
        h.plan.deinit(h.gpa);
        if (h.best_note.len > 0) h.gpa.free(h.best_note);
        undo.deinit(h);
        for (h.log.items) |l| h.gpa.free(l);
        h.log.deinit(h.gpa);
        if (h.kits) |*k| k.deinit();
        h.tasks.deinit(h.gpa);
        for (h.artifacts.items) |x| h.gpa.free(x.bytes);
        h.artifacts.deinit(h.gpa);
        h.skills.deinit(h.gpa);
        h.* = undefined;
    }

    /// Runs tool call `name` with `args` (JSON text): the spine above.
    pub fn call(
        h: *Harness,
        a: Allocator,
        name: []const u8,
        args: []const u8,
    ) Allocator.Error!Reply {
        assert(name.len > 0);
        h.class = .ok;
        try h.ensureKits();
        try receipts.reconcile(h);
        const t = rowOf(h, name) orelse return h.refuse(a, name, .not_found, try std.fmt.allocPrint(
            a,
            "no tool named {s}; commands.search finds one",
            .{name},
        ));
        var tree: json.Tree = .empty;
        defer tree.deinit(a);
        const node = switch (try json.parse(&tree, a, args)) {
            .ok => |n| n,
            .err => return h.refuse(a, name, .bad_args, try std.fmt.allocPrint(
                a,
                "{s}: arguments are a JSON object. Example: {s}",
                .{ name, t.example },
            )),
        };
        var msg: std.Io.Writer.Allocating = .init(a);
        const checked = toolcenter.Args.check(&t, &tree, a, node, &msg.writer) catch
            return error.OutOfMemory;
        const ok_args = checked orelse return h.refuse(a, name, .bad_args, msg.written());
        // Before the gate: the person is not asked about a call that cannot run.
        if (exec.providerRefusal(&t)) |core| {
            const why = try std.fmt.allocPrint(a, "{s}: call {s} instead", .{ name, core });
            return h.refuse(a, name, .refused, why);
        }
        const no = try plan_mode.refusal(h, a, &t, ok_args);
        if (no) |x| return h.refuse(a, name, x.class, x.why);
        switch (consent.gate(h, &t, ok_args)) {
            .allow => {},
            .deny => {
                return h.refuse(a, name, .denied, try consent.refusal(a, h, &t, ok_args));
            },
            .ask => switch (h.ports.unattended) {
                .person => return h.ask(a, &t, args, ok_args),
                .yes => {},
                .no => return h.refuse(a, name, .denied, try consent.declined(a, name)),
            },
        }
        return h.finish(a, name, try h.run(a, &t, ok_args, args));
    }

    /// Forgets asked call `id`: its turn was stopped, so nobody waits for the answer.
    pub fn dropAsk(h: *Harness, id: u32) void {
        for (h.asks.items, 0..) |q, i| if (q.id == id) {
            h.gpa.free(q.name);
            h.gpa.free(q.args);
            _ = h.asks.orderedRemove(i);
            return;
        };
    }

    /// The person's answer to asked call `id`: yes runs it as `call` would past the gate, unless
    /// the gate denies it now. One that came too early (`away.early`) can be answered again, by a
    /// caller that can come again.
    pub fn answer(h: *Harness, a: Allocator, id: u32, yes: bool) Allocator.Error!Reply {
        const i = for (h.asks.items, 0..) |q, i| {
            if (q.id == id) break i;
        } else return .{ .err = try std.fmt.allocPrint(a, "no call waits as {d}", .{id}) };
        const q = h.asks.items[i];
        assert(q.name.len > 0);
        const before = away.early(h).calls;
        var stays = false;
        defer if (!stays) h.dropAsk(id);
        h.class = .ok;
        if (!yes) return h.refuse(a, q.name, .denied, try consent.declined(a, q.name));
        // The row may be gone, or another: its package was removed or updated while it waited.
        const gone = "no tool {s}: its package was removed while the call waited";
        const t = rowOf(h, q.name) orelse
            return h.refuse(a, q.name, .not_found, try std.fmt.allocPrint(a, gone, .{q.name}));
        var tree: json.Tree = .empty;
        defer tree.deinit(a);
        const node = (try json.parse(&tree, a, q.args)).ok;
        var sink: std.Io.Writer.Allocating = .init(a);
        const checked = toolcenter.Args.check(&t, &tree, a, node, &sink.writer) catch
            return error.OutOfMemory;
        const ok_args = checked orelse return h.refuse(a, q.name, .bad_args, sink.written());
        // A yes lifts no denial: the rules, the mode and the project may have changed while it
        // waited.
        const no = try plan_mode.refusal(h, a, &t, ok_args);
        if (no) |x| return h.refuse(a, q.name, x.class, x.why);
        if (consent.gate(h, &t, ok_args) == .deny) {
            return h.refuse(a, q.name, .denied, try consent.refusal(a, h, &t, ok_args));
        }
        const r = try h.finish(a, q.name, try h.run(a, &t, ok_args, q.args));
        stays = h.away.caller != 0 and r == .err and away.early(h).calls != before;
        return r;
    }

    /// Whether asked call `id` may be answered yes with no click (`consent.automatic`), under
    /// the policy as it is now.
    pub fn mayAnswer(h: *Harness, a: Allocator, id: u32) Allocator.Error!bool {
        assert(h.asks.items.len <= ASKS_MAX);
        const q = for (h.asks.items) |q| {
            if (q.id == id) break q;
        } else return false;
        const t = rowOf(h, q.name) orelse return false;
        var tree: json.Tree = .empty;
        defer tree.deinit(a);
        const node = switch (try json.parse(&tree, a, q.args)) {
            .ok => |n| n,
            .err => return false,
        };
        var sink: std.Io.Writer.Allocating = .init(a);
        const checked = toolcenter.Args.check(&t, &tree, a, node, &sink.writer) catch
            return error.OutOfMemory;
        return consent.automatic(h, a, &t, checked orelse return false);
    }

    pub const mayAlways = consent.mayAlways;
    pub const always = consent.always;

    /// `exec.run`, with a durable call record around an effect that leaves the design (install,
    /// leaves, exec): the intent before it, the receipt after.
    fn run(
        h: *Harness,
        a: Allocator,
        t: *const Tool,
        args: toolcenter.Args,
        text: []const u8,
    ) Allocator.Error!Reply {
        if (h.ports.pick_sim) |p| try p.run(p.ctx);
        if (!receipts.recorded(t)) return exec.run(h, a, t, args);
        const id = h.next_id;
        h.next_id += 1;
        try receipts.callStarted(h, id, t.name, text);
        // One record is one call: it is not made twice.
        const caller = h.away.caller;
        h.away.caller = 0;
        defer h.away.caller = caller;
        const r = try exec.run(h, a, t, args);
        try receipts.callSettled(h, id, if (r == .err) "failed" else "done");
        if (r != .err) if (undo.reverseOf(t.name)) |how| {
            try undo.recordNote(h, t.name, args.optStr("name") orelse "", how);
        };
        return r;
    }

    /// One frame: advances the long jobs and settles their task rows. Never blocks.
    pub fn tick(h: *Harness) Allocator.Error!void {
        try receipts.reconcile(h);
        try jobs.tick(h);
    }

    /// Reads the kit roots once a context is there (`$PDK_ROOT` is one of them).
    pub fn ensureKits(h: *Harness) Allocator.Error!void {
        if (h.kits != null) return;
        const ctx = h.ports.ctx orelse return;
        const pdk_root = ctx.environ.get("PDK_ROOT") orelse "";
        h.kits = try kits_mod.Kits.init(h.gpa, ctx.io, h.ports.root, pdk_root);
    }

    /// `cap`, keeping a cut result whole for `artifact.read`.
    fn capKept(h: *Harness, a: Allocator, d: []const u8) Allocator.Error![]const u8 {
        if (d.len <= ports_mod.CONTENT_MAX) return d;
        const id = try state.keep(h, d);
        return cap(a, d, &id);
    }

    /// Keeps `text` for `rel` (absolute `abs`) until the person decides, replacing an earlier
    /// stage of the same path. Whether it replaced one; null at `FILES_MAX`.
    pub fn stageFile(h: *Harness, rel: []const u8, abs: []const u8, text: []const u8, label: []const u8) Allocator.Error!?bool {
        assert(rel.len > 0 and abs.len > 0);
        assert(h.next_file > 0);
        const f: StagedFile = .{
            .id = h.next_file,
            .hash = fileHash(abs, text),
            .rel = try h.gpa.dupe(u8, rel),
            .abs = try h.gpa.dupe(u8, abs),
            .text = try h.gpa.dupe(u8, text),
            .label = try h.gpa.dupe(u8, label),
        };
        h.next_file += 1;
        for (h.files.items) |*old| if (std.mem.eql(u8, old.rel, rel)) {
            freeFile(h.gpa, old.*);
            old.* = f;
            return true;
        };
        if (h.files.items.len == FILES_MAX) {
            freeFile(h.gpa, f);
            return null;
        }
        try h.files.append(h.gpa, f);
        return false;
    }

    /// The staged file `id`, while it waits.
    pub fn fileOf(h: *const Harness, id: u32) ?*const StagedFile {
        assert(id < h.next_file);
        for (h.files.items) |*f| if (f.id == id) return f;
        return null;
    }

    /// The person's Accept of the file they were `shown`: written (its directory made),
    /// journalled for Restore and dropped, if that is still what it is. Appends a line to
    /// `said`: written, or why not.
    pub fn acceptFile(
        h: *Harness,
        io: std.Io,
        a: Allocator,
        shown: Shown,
        said: *std.ArrayList(u8),
    ) Allocator.Error!Landed {
        const i = for (h.files.items, 0..) |f, i| {
            if (f.id == shown.id) break i;
        } else return .stale;
        const f = h.files.items[i];
        // Of the bytes that would be written, not of what the stage said of them.
        if (fileHash(f.abs, f.text) != shown.hash) return .stale;
        const old = try undo.readOld(io, a, f.abs);
        if (old == .unreadable and undo.isGds(f.abs)) {
            try said.print(a, "{s}: the GDS baseline is unreadable or exceeds 64 MiB\n", .{f.rel});
            return .failed;
        }
        if (undo.baseOf(old) != shown.base) {
            try said.print(a, "{s}: it changed since it was shown; look at it again\n", .{f.rel});
            return .stale;
        }
        try h.ensureKits(); // their resolve follows links of paths that do not exist yet
        // A link made since the stage leads elsewhere: not the path that was shown.
        const there: ?[]const u8 = switch (try reads.resolve(h, a, f.rel)) {
            .ok => |p| p,
            .err => null,
        };
        if (there == null or !std.mem.eql(u8, there.?, f.abs)) {
            try said.print(a, "{s}: not written (its path leads elsewhere now)\n", .{f.rel});
            return .failed;
        }
        if (std.fs.path.dirname(f.abs)) |dir| std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f.abs, .data = f.text }) catch |err| {
            try said.print(a, "{s}: not written ({t})\n", .{ f.rel, err });
            return .failed;
        };
        try undo.recordFile(h, f.abs, f.rel, old, f.text);
        try @import("seen.zig").note(h, f.abs, f.text);
        try said.print(a, "{s}: written ({s})\n", .{ f.rel, f.label });
        h.dropFile(i);
        assert(h.fileOf(shown.id) == null);
        return .written;
    }

    /// The person's Reject of staged file `id`: dropped, nothing written.
    pub fn rejectFile(h: *Harness, id: u32) void {
        for (h.files.items, 0..) |f, i| if (f.id == id) return h.dropFile(i);
        assert(h.fileOf(id) == null);
    }

    /// The person's Reject of every staged file: dropped, nothing written.
    pub fn rejectFiles(h: *Harness) void {
        for (h.files.items) |f| freeFile(h.gpa, f);
        h.files.clearRetainingCapacity();
    }

    /// Forgets staged file `i`.
    pub fn dropFile(h: *Harness, i: usize) void {
        assert(i < h.files.items.len);
        freeFile(h.gpa, h.files.orderedRemove(i));
    }

    /// Calls that wait for the person.
    pub fn waiting(h: *const Harness) usize {
        return h.asks.items.len;
    }

    fn ask(
        h: *Harness,
        a: Allocator,
        t: *const Tool,
        args: []const u8,
        checked: toolcenter.Args,
    ) Allocator.Error!Reply {
        if (h.asks.items.len >= ASKS_MAX) {
            return h.refuse(a, t.name, .refused, "too many calls wait for the person");
        }
        const id = h.next_id;
        h.next_id += 1;
        const name = try h.gpa.dupe(u8, t.name);
        errdefer h.gpa.free(name);
        const copy = try h.gpa.dupe(u8, args);
        errdefer h.gpa.free(copy);
        try h.asks.append(h.gpa, .{ .id = id, .name = name, .args = copy });
        @import("provider.zig").warm(h, t);
        const why = try consent.asked(h, a, t, checked);
        return h.finish(a, t.name, .{ .ask = .{ .id = id, .why = why } });
    }

    /// An error of the door's own, whose class it knows.
    fn refuse(
        h: *Harness,
        a: Allocator,
        name: []const u8,
        class: errors.Class,
        why: []const u8,
    ) Allocator.Error!Reply {
        assert(class != .ok);
        h.class = class;
        return h.finish(a, name, .{ .err = why });
    }

    /// The class of the call that ends with `r`: what the door said, or `tools.call`'s target
    /// did, else the executor's words'. An `internal` one is logged: it is a bug of ours.
    fn classed(h: *Harness, name: []const u8, r: Reply) void {
        if (r != .err) {
            h.class = .ok;
            return;
        }
        if (h.class != .ok) return;
        const t = rowOf(h, name);
        h.class = errors.classify(if (t) |*row| row else null, r.err);
        if (h.class == .internal) std.log.warn("tool {s}: internal: {s}", .{ name, r.err });
        assert(h.class != .ok);
    }

    /// The last pass: scrubs kit text out, caps a done or error result (the gateway refuses either
    /// past `CONTENT_MAX`) and logs the outcome line.
    fn finish(h: *Harness, a: Allocator, name: []const u8, raw: Reply) Allocator.Error!Reply {
        // Valid UTF-8 first: the scrub reads JSON, and the gateway refuses anything else (a
        // project file in Latin-1 would end the conversation).
        const r0: Reply = switch (raw) {
            .done => |d| .{ .done = try valid(a, d) },
            .err => |e| .{ .err = try valid(a, e) },
            .ask => |q| .{ .ask = .{ .id = q.id, .why = try valid(a, q.why) } },
            .pending => raw,
        };
        const r: Reply = if (h.kits) |*k| switch (r0) {
            .done => |d| .{ .done = try h.capKept(a, try k.scrubJson(a, d)) },
            .err => |e| .{ .err = try h.capKept(a, try k.scrub(a, e)) },
            .ask => |q| .{ .ask = .{ .id = q.id, .why = try k.scrub(a, q.why) } },
            .pending => r0,
        } else switch (r0) {
            .done => |d| .{ .done = try h.capKept(a, d) },
            .err => |e| .{ .err = try h.capKept(a, e) },
            else => r0,
        };
        h.classed(name, r);
        const word = switch (r) {
            .done, .pending => "ok",
            .ask => "waiting",
            .err => |e| if (std.mem.startsWith(u8, e, "denied")) "denied" else "error",
        };
        const line = try std.fmt.allocPrint(h.gpa, "{s}: {s}", .{ name, word });
        errdefer h.gpa.free(line);
        if (h.log.items.len == LOG_MAX) h.gpa.free(h.log.orderedRemove(0));
        try h.log.append(h.gpa, line);
        assert(h.log.items.len <= LOG_MAX);
        return r;
    }
};

/// `bytes`, each invalid UTF-8 sequence replaced by U+FFFD.
fn valid(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    try text_utf8.appendLossy(a, bytes, &out);
    return out.items;
}

/// The tool row named `name`: a core row, else a package row.
pub fn rowOf(h: *const Harness, name: []const u8) ?Tool {
    if (toolcenter.table.lookup(name)) |t| return t;
    const d = h.ports.dyn orelse return null;
    return d.find(name);
}

/// A result past `CONTENT_MAX` as the model reads it (`cut.zig`).
pub const cap = cut.cap;

/// The hash that binds an accept to what was shown: of the path written and its bytes.
fn fileHash(abs: []const u8, text: []const u8) u64 {
    assert(abs.len > 0);
    var d: [32]u8 = undefined;
    var hs: std.crypto.hash.sha2.Sha256 = .init(.{});
    hs.update(abs);
    hs.update("\x00");
    hs.update(text);
    hs.final(&d);
    return std.mem.readInt(u64, d[0..8], .little);
}

fn freeFile(gpa: Allocator, f: StagedFile) void {
    gpa.free(f.rel);
    gpa.free(f.abs);
    gpa.free(f.text);
    gpa.free(f.label);
}
