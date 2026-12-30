//! Warm package children: the keep-alive mode of a wasm package's `spawn`. A package whose manifest
//! has a `child` line (a Python plugin's `child python3 plugin.py` beside the shared `pyshim.wasm`)
//! gets one child, kept once it runs and spoken to over stdio (`worker.zig`, `protocol.zig`). The
//! host starts it, does the handshake (its prefix and the functions it declares), and then
//!
//!   - answers `<prefix>.f(...)` expression calls as an `elab.Funcs`: a result cache keyed
//!     by (function, arguments) first, else one synchronous call with a deadline. The cache holds
//!     the plugin's answers until it says `reload`. ponytail: the frame blocks on the first
//!     call of a new value, at most `CALL_MS`; upgrade = prefetch the cell's calls in a batch.
//!   - runs tools: a tool call is a line with the verbatim JSON arguments, answered by progress
//!     lines and one result (`startTool`, `pollTool`), so a long job costs the frame nothing.
//!
//! A `lazy` child starts at its first use, and nothing waits for its handshake: the calls made
//! meanwhile wait in its `queue`, which goes out once `greet` has read its hello (each poll and
//! each `tick` looks). Its prefix is known before, so an expression that uses one of its functions
//! starts it too (`want`): that one is not loaded yet, and `epoch` moves when the child is up. Only
//! `addSlot` of a child that is not lazy and `callTool` wait, at most `HELLO_MS` (`starts.zig`).
//!
//! Names: a function is `<prefix>.<name>`; two plugins may not share a prefix (refused at `add`).
//! The child runs in the plugin's operation directory `<root>/.schemify/plugins/<name>` with
//! exactly the environment `childEnv` builds, under the Landlock sandbox where the kernel has
//! one (`platform.sandbox`, the launcher's exec mode): it reads the package, its Python
//! directories, the programs of its `spawn:` grants and the paths of its `read:NAME` grants,
//! writes its operation directory, and reads or writes the project only with `read_project` or
//! `write_project`. A child that dies is started again, at most `RESTARTS_MAX` times; then its
//! calls answer "not loaded" (null) and its jobs fail.
//!
//! Failure: allocation failure is the only error; a plugin's misbehaviour is a refusal text or
//! an expression error (X008 count, X003 type, the plugin's own code).
// tidy: allow-file(boxed-elements) a plugin is pinned (its worker and cache move by pointer)

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../../../entity/expr/expr.zig");
const elab = @import("../../../entity/elab/elab.zig");
const platform = @import("../../platform/platform.zig");
const proto = @import("protocol.zig");
const worker_mod = @import("worker.zig");
const calls = @import("calls.zig");
const jobs = @import("jobs.zig");
const starts = @import("starts.zig");
const child = @import("child.zig");

const Worker = worker_mod.Worker;

/// A function call waits this long for its answer, a handshake this long for its hello.
const CALL_MS = 5000;
/// How long a function that gave no answer is left alone.
pub const SLOW_MS = 30_000;
pub const HELLO_MS = 20000;
/// A synchronous tool call waits this long for each line of its answer; past it the child is killed
/// (`callTool`).
const TOOL_MS = 60000;
/// A job the plugin works on longer than this is stopped with its child (`pollTool`), unless
/// its arguments' `timeout_s` asks for more.
const JOB_MS = 1800_000;
pub const RESTARTS_MAX = 3;
/// Events kept for a child that is starting; later ones it misses.
const EVENTS_MAX = 256;
pub const PLUGINS_MAX = 16;
pub const CACHE_MAX = 4096;

/// What `add` takes.
pub const Add = struct {
    name: []const u8,
    /// The namespace its functions and tools use.
    prefix: []const u8,
    /// The manifest's `child` line: a bare program name is looked up on PATH, a relative one is
    /// the package's, a later word naming a file of the package becomes its absolute path.
    argv: []const []const u8,
    /// The package directory.
    dir: []const u8,
    /// Put on the child's PYTHONPATH, `:`-separated ("" = nothing); readable in its sandbox.
    pydir: []const u8 = "",
    /// What the package is granted (requested ∩ granted): the parent's variables the child sees
    /// (`read:NAME`) and the paths of its sandbox (see the file header).
    grants: []const []const u8 = &.{},
    /// The package's `tools.records` text.
    tools: []const u8 = "",
    /// More paths its sandbox reads, which the app names (the simulator grammars it configured).
    ro: []const []const u8 = &.{},
    /// A shipped built-in (trusted): it runs without a `spawn:<program>` grant naming its child.
    consented: bool = false,
    /// Its child starts at its first use, not with `add` (see the file header).
    lazy: bool = false,
};

/// A line for a child that is starting: a call, or the editor event `kind`, which goes out if its
/// hello asks for it.
const Queued = struct { kind: []const u8 = "", line: []u8 };

pub const Cached = union(enum) {
    num: f64,
    boolean: bool,
    str: []u8,
    fault: struct { code: expr.Code, msg: []u8 },
};

const Job = struct {
    id: u32,
    /// How long it may be the one its plugin works on.
    limit_ms: i64,
    /// The call that wants its plugin after a `short` one waits for it (`startShort`).
    kind: enum { long, short } = .long,
    running: bool = true,
    ok: bool = true,
    text: []u8 = &.{},
    /// The latest `progress` line while it runs (owned).
    progress: []u8 = &.{},
};

pub const Plugin = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    prefix: []const u8,
    /// The command run: the child's own words, or the sandbox launcher that execs them.
    argv: []const []const u8,
    /// The child's program, resolved.
    program: []const u8,
    cwd: []const u8,
    /// The package directory (`Add.dir`): where a `runs python` tool's script is.
    dir: []const u8,
    hello: []const u8,
    /// The child's own handshake line (in `arena`).
    hello_got: []const u8 = "",
    decls: []const proto.Decl,
    /// The editor events its hello asked for.
    events: []const []const u8 = &.{},
    env: std.process.Environ.Map,
    worker: Worker = .{},
    /// The running child has answered the handshake.
    greeted: bool = false,
    /// When it was started last; zero never: any later start is a restart.
    opened: std.Io.Timestamp = .zero,
    /// What is sent once it has (owned).
    queue: std.ArrayList(Queued) = .empty,
    restarts: u8 = 0,
    /// Why its child did not start last (in `arena`; "" it did); the same until `takeFault`, and
    /// until a caller that came too early was told (`starts.ready`).
    why: []const u8 = "",
    news: []const u8 = "",
    owed: []const u8 = "",
    next_id: u32 = 1,
    cache: std.AutoHashMapUnmanaged(u64, Cached) = .empty,
    /// Functions (by their name's hash) that gave no answer in time, and when: asked again only
    /// `SLOW_MS` later, so one that hangs does not hold every evaluation for `CALL_MS`.
    slow: std.AutoHashMapUnmanaged(u64, std.Io.Timestamp) = .empty,
    /// A string answer and an error's text live here until the next call.
    text: std.ArrayList(u8) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    /// The job the child works on (its oldest; 0 none seen), and since when.
    head: u32 = 0,
    head_since: std.Io.Timestamp = .zero,
    /// The paths its answers said it read, until `takeReads` (owned; oldest first).
    reads: std.ArrayList([]u8) = .empty,
    /// Stopped by `stop`: its slot (the package id) stays, it answers nothing.
    dead: bool = false,

    /// Whether its child runs and has not answered the handshake yet.
    pub fn starting(p: *const Plugin) bool {
        return p.worker.alive() and !p.greeted;
    }

    /// Whether its child answers.
    pub fn up(p: *const Plugin) bool {
        return p.worker.alive() and p.greeted;
    }

    /// Why a call of it is refused when its child cannot run.
    pub fn refusal(p: *const Plugin) []const u8 {
        return if (p.why.len > 0 and !p.dead) p.why else "the plugin process is not running";
    }

    /// The next call id for its child; 0 is never issued (the child's own lines carry it).
    pub fn nextId(p: *Plugin) u32 {
        const id = p.next_id;
        p.next_id +%= 1;
        if (p.next_id == 0) p.next_id = 1;
        return id;
    }
};

/// The process plugins of one project.
pub const Host = struct {
    gpa: Allocator,
    io: std.Io,
    /// The project root (owned).
    root: []u8,
    /// The parent's environment: PATH and the names a plugin may read come from it.
    environ: *const std.process.Environ.Map,
    plugins: std.ArrayList(*Plugin) = .empty,
    /// Moves when a plugin says its answers are stale (and on `reload`).
    epoch: u32 = 0,
    /// How many calls came while their child was starting: asked again they may be answered.
    early: u32 = 0,
    /// How long `callTool` waits for each line of an answer.
    tool_ms: u32 = TOOL_MS,
    /// How long a job may run (`startTool`).
    job_ms: u32 = JOB_MS,
    /// How long a function's answer is waited for.
    call_ms: u32 = CALL_MS,
    /// A refusal's text, valid until the next `add`.
    msg: [256]u8 = undefined,
    /// One call's lines (reset per call).
    scratch: std.heap.ArenaAllocator,
    /// Held by every call that talks to a child: the frame's and the store worker's share them.
    lock: std.Io.Mutex = .init,

    /// A host with no plugin for the project at `root`.
    pub fn create(
        gpa: Allocator,
        io: std.Io,
        root: []const u8,
        environ: *const std.process.Environ.Map,
    ) Allocator.Error!*Host {
        assert(root.len > 0);
        const h = try gpa.create(Host);
        errdefer gpa.destroy(h);
        h.* = .{
            .gpa = gpa,
            .io = io,
            // Absolute: the sandbox opens it from the child's own directory.
            .root = try child.absolute(io, gpa, root),
            .environ = environ,
            .scratch = .init(gpa),
        };
        return h;
    }

    /// Stops every child and frees everything.
    pub fn destroy(h: *Host) void {
        assert(h.plugins.items.len <= PLUGINS_MAX);
        for (h.plugins.items) |p| h.free(p);
        h.plugins.deinit(h.gpa);
        h.scratch.deinit();
        h.gpa.free(h.root);
        h.gpa.destroy(h);
    }

    /// Stops a plugin that joined the list and frees everything of it.
    fn free(h: *Host, p: *Plugin) void {
        p.worker.deinit(h.gpa, h.io);
        h.clearCache(p);
        p.cache.deinit(h.gpa);
        p.slow.deinit(h.gpa);
        p.text.deinit(h.gpa);
        for (p.jobs.items) |j| {
            h.gpa.free(j.text);
            h.gpa.free(j.progress);
        }
        p.jobs.deinit(h.gpa);
        for (p.queue.items) |q| h.gpa.free(q.line);
        p.queue.deinit(h.gpa);
        for (p.reads.items) |r| h.gpa.free(r);
        p.reads.deinit(h.gpa);
        p.env.deinit();
        var arena = p.arena;
        h.gpa.destroy(p);
        arena.deinit();
    }

    /// Tells every plugin whose hello listed `kind` in `"events"` the editor event `line`
    /// (`protocol.event`), one that is starting once it has said hello; a plugin that does not run
    /// misses it. Nothing is answered.
    pub fn notify(h: *Host, kind: []const u8, line: []const u8) Allocator.Error!void {
        assert(line.len > 0);
        if (line.len > worker_mod.LINE_MAX) return;
        h.lock.lockUncancelable(h.io);
        defer h.lock.unlock(h.io);
        for (h.plugins.items) |p| {
            if (p.starting()) {
                if (p.queue.items.len >= EVENTS_MAX) continue;
                try p.queue.ensureUnusedCapacity(h.gpa, 1);
                const copy = try h.gpa.dupe(u8, line);
                p.queue.appendAssumeCapacity(.{ .kind = kind, .line = copy });
            } else if (wants(p, kind)) _ = p.worker.send(h.io, line);
        }
    }

    pub fn wants(p: *const Plugin, kind: []const u8) bool {
        for (p.events) |e| if (std.mem.eql(u8, e, kind)) return true;
        return false;
    }

    /// The `elab.Funcs`: `<prefix>.f` of a plugin answers, every other name null.
    pub fn funcs(h: *Host) elab.Funcs {
        assert(h.root.len > 0);
        return .{ .ctx = h, .callFn = calls.callFn };
    }

    pub fn count(h: *const Host) usize {
        return h.plugins.items.len;
    }

    /// Plugin `i`'s package directory.
    pub fn dirOf(h: *const Host, i: usize) []const u8 {
        return h.plugins.items[i].dir;
    }

    pub fn nameOf(h: *const Host, i: usize) []const u8 {
        return h.plugins.items[i].name;
    }

    /// `addSlot` without the slot: why it is refused, or null.
    pub fn add(h: *Host, in: Add) Allocator.Error!?[]const u8 {
        const got = try h.addSlot(in);
        return if (got == .err) got.err else null;
    }

    /// Adds the plugin, its child started and greeted unless it is `lazy`: its slot (the package id
    /// its tool rows carry, stable for the host's life), or why it is refused (text in `msg`, valid
    /// until the next `add`).
    pub fn addSlot(h: *Host, in: Add) Allocator.Error!platform.Res(u32) {
        assert(in.argv.len > 0);
        // A stopped plugin of this name gives its slot back: it does not count.
        const again = for (h.plugins.items) |q| {
            if (q.dead and std.mem.eql(u8, q.name, in.name)) break true;
        } else false;
        if (h.plugins.items.len == PLUGINS_MAX and !again) return .{ .err = h.refuse("too many", .{}) };
        const program = std.fs.path.basename(in.argv[0]);
        if (!in.consented and !child.granted(in.grants, program)) return .{ .err = h.refuse(
            "{s}: its child runs `{s}`: grant spawn:{s} in its schemify.pack.add spec",
            .{ in.name, program, program },
        ) };
        for (h.plugins.items) |q| if (!q.dead and std.mem.eql(u8, q.prefix, in.prefix)) {
            return .{ .err = h.refuse("{s}: prefix `{s}` is already served by `{s}`", .{
                in.name, in.prefix, q.name,
            }) };
        };
        const p = try h.gpa.create(Plugin);
        p.* = try h.build(in);
        const why = if (in.lazy) null else starts.launch(h, p) catch |e| {
            h.free(p);
            return e;
        };
        if (why) |text| {
            // `launch` wrote the reason into `msg`; the prefix of the name goes in front.
            var buf: [256]u8 = undefined;
            const full = std.fmt.bufPrint(&buf, "{s}: {s}", .{ in.name, text }) catch text;
            // Too long to prefix: `full` is `text`, already in `msg`.
            if (full.ptr == &buf) @memcpy(h.msg[0..full.len], full);
            h.free(p);
            return .{ .err = h.msg[0..full.len] };
        }
        // A stopped plugin of the same name gives its slot (its package id) to the new one.
        h.lock.lockUncancelable(h.io);
        defer h.lock.unlock(h.io);
        const slot = for (h.plugins.items, 0..) |q, k| {
            if (q.dead and std.mem.eql(u8, q.name, in.name)) break k;
        } else null;
        if (slot) |k| {
            h.free(h.plugins.items[k]);
            h.plugins.items[k] = p;
            return .{ .ok = @intCast(k) };
        }
        h.plugins.append(h.gpa, p) catch |e| {
            h.free(p);
            return e;
        };
        return .{ .ok = @intCast(h.plugins.items.len - 1) };
    }

    /// Stops the plugin added as `name` (its `Add.name`): the child is killed, its cache and
    /// answers dropped and its running jobs fail. The slot stays in `plugins`, so every index
    /// (package id) stays valid; a stopped plugin answers functions "not loaded" and tools with an
    /// error, and its prefix is free for a later `add`, which reuses the slot of the same name.
    /// False when no running plugin has that name.
    pub fn stop(h: *Host, name: []const u8) bool {
        assert(name.len > 0);
        h.lock.lockUncancelable(h.io);
        defer h.lock.unlock(h.io);
        const p = for (h.plugins.items) |q| {
            if (!q.dead and std.mem.eql(u8, q.name, name)) break q;
        } else return false;
        p.worker.stop(h.io);
        h.orphan(p);
        h.clearCache(p);
        p.dead = true;
        h.epoch += 1; // what it answered is stale
        return true;
    }

    /// Whether plugin `i` was added and not stopped (its child may not have started yet, or be
    /// between restarts).
    pub fn isLive(h: *const Host, i: usize) bool {
        return !h.plugins.items[i].dead;
    }

    /// Re-reads nothing: drops every cached answer (a characterization landed). Called with the
    /// lock held (a result says `reload`).
    pub fn reload(h: *Host) void {
        for (h.plugins.items) |p| h.clearCache(p);
        h.epoch += 1;
    }

    // ---- a child's start (`starts.zig`) ----

    pub const start = starts.start;
    pub const ready = starts.ready;
    pub const isUp = starts.isUp;
    pub const want = starts.want;
    pub const starting = starts.starting;
    pub const tick = starts.tick;
    pub const helloOf = starts.helloOf;
    pub const takeFault = starts.takeFault;
    pub const faultOf = starts.faultOf;

    // ---- tools (`jobs.zig`) ----

    pub const startTool = jobs.startTool;
    pub const startToolFor = jobs.startToolFor;
    pub const startShort = jobs.startShort;
    pub const pollTool = jobs.pollTool;
    pub const stopTool = jobs.stopTool;
    pub const callTool = jobs.callTool;
    pub const progressOf = jobs.progressOf;
    pub const route = jobs.route;
    pub const orphan = jobs.orphan;

    /// The paths plugin `i` reported as read (`"reads"` on its answers) since the last call:
    /// absolute, deduplicated, at most `protocol.READS_MAX`, in `a`; the record is cleared. Same
    /// semantics as the wasm bridge's `takeReads`, for the kit-learn hook.
    pub fn takeReads(h: *Host, a: Allocator, i: usize) Allocator.Error![]const []const u8 {
        h.lock.lockUncancelable(h.io);
        defer h.lock.unlock(h.io);
        const p = h.plugins.items[i];
        var out: std.ArrayList([]const u8) = .empty;
        for (p.reads.items) |r| {
            defer h.gpa.free(r);
            const dup = for (out.items) |q| {
                if (std.mem.eql(u8, q, r)) break true;
            } else false;
            if (!dup and out.items.len < proto.READS_MAX) try out.append(a, try a.dupe(u8, r));
        }
        p.reads.clearRetainingCapacity();
        return out.items;
    }

    /// Keeps the paths of an answer (bounded: the oldest go first). Lock held.
    pub fn noteReads(h: *Host, p: *Plugin, paths: []const []const u8) void {
        for (paths) |path| {
            if (p.reads.items.len >= 4 * proto.READS_MAX) h.gpa.free(p.reads.orderedRemove(0));
            const copy = h.gpa.dupe(u8, path) catch return;
            p.reads.append(h.gpa, copy) catch return h.gpa.free(copy);
        }
    }

    // ---- internals ----

    pub fn refuse(h: *Host, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(&h.msg, fmt, args) catch h.msg[0..0];
    }

    /// The plugin as a row: texts in its own arena, the environment its child gets.
    fn build(h: *Host, in: Add) Allocator.Error!Plugin {
        assert(in.argv.len > 0);
        var arena: std.heap.ArenaAllocator = .init(h.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const cwd = try std.fs.path.join(a, &.{ h.root, ".schemify", "plugins", in.name });
        // tidy: allow(swallowed-error) a missing directory shows as the child failing to start
        std.Io.Dir.cwd().createDirPath(h.io, cwd) catch {};
        var env = try child.env(h.gpa, h.environ, cwd, in.pydir, in.grants);
        errdefer env.deinit();
        const search = h.environ.get("PATH");
        const words = try a.alloc([]const u8, in.argv.len);
        for (in.argv, words, 0..) |w, *o, k| o.* = try h.word(a, in.dir, w, k == 0, search);
        const dir = std.Io.Dir.cwd().realPathFileAlloc(h.io, in.dir, a) catch in.dir;
        const argv = if (platform.sandbox.available())
            try child.confined(h.io, a, h.environ, h.root, words, .{
                .dir = dir,
                .pydir = in.pydir,
                .grants = in.grants,
                .ro = in.ro,
                .trusted = in.consented,
                .cwd = cwd,
            })
        else
            words; // ponytail: no OS sandbox here (macOS, Windows, old kernels): it runs as is
        // Everything is allocated before `arena` is copied into the row.
        const name = try a.dupe(u8, in.name);
        const prefix = try a.dupe(u8, in.prefix);
        const hello = try proto.hello(a, h.root, cwd);
        return .{
            .arena = arena,
            .name = name,
            .prefix = prefix,
            .argv = argv,
            .program = words[0],
            .cwd = cwd,
            .dir = try a.dupe(u8, in.dir),
            .hello = hello,
            .decls = &.{},
            .env = env,
        };
    }

    /// One argv word: the program looked up, or a file of the package made absolute.
    fn word(
        h: *Host,
        a: Allocator,
        dir: []const u8,
        w: []const u8,
        program: bool,
        search: ?[]const u8,
    ) Allocator.Error![]const u8 {
        const own = try std.fs.path.join(a, &.{ dir, w });
        const there = if (std.Io.Dir.cwd().access(h.io, own, .{})) true else |_| false;
        if (!std.fs.path.isAbsolute(w) and there) {
            return std.Io.Dir.cwd().realPathFileAlloc(h.io, own, a) catch own;
        }
        if (!program) return try a.dupe(u8, w);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return try a.dupe(u8, platform.process.onPath(h.io, &buf, w, search));
    }

    pub fn clearCache(h: *Host, p: *Plugin) void {
        var it = p.cache.valueIterator();
        while (it.next()) |v| switch (v.*) {
            .str => |s| h.gpa.free(s),
            .fault => |f| h.gpa.free(f.msg),
            else => {},
        };
        p.cache.clearRetainingCapacity();
        p.slow.clearRetainingCapacity();
    }
};
