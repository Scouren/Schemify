//! Plugin I/O requests: the authorized `io` rows a delivery drained, executed on the frame thread
//! through `platform`, each answered by an `IoDone{handle, status, bytes}` to its plugin.
//!
//! `fs_read`/`fs_list` take a project path or `${NAME}/…` (the `read:NAME` grant), `fs_write` and
//! `fs_remove` a project path; every path is held inside the project (or the variable's directory)
//! once links are resolved. `spawn` starts a child (at most `CHILDREN_MAX`) that the next frames
//! poll; argv[0] goes through the program table, and the child runs in the sandbox its plugin's
//! grants make (`process/spawned.zig`). `fetch` and the clipboard answer "denied: not supported
//! yet". ponytail: reads and writes block the frame; a worker if a plugin moves megabytes. A link
//! swapped in between the check and the use is not defended. Allocation failure is the only error;
//! a refusal is the answer's status and text.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const config = @import("../../../entity/config/config.zig");
const plugin = @import("../plugin.zig");
const platform = @import("../../platform/platform.zig");
const editor = @import("../../commands/editor.zig");
const process = @import("../process/process.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");

const Editor = editor.Editor;
const Cwd = std.Io.Dir;

/// Children running at once.
pub const CHILDREN_MAX = 256;

/// A spawned child and who waits for it.
pub const Child = struct { plugin: u32, handle: u32, proc: platform.process.Spawned };

/// A module's call of its own warm child: the child's slot, the job's ticket (0, which no job has:
/// it attaches, and is told the hello), the line's bytes.
const Ask = struct { plugin: u32, handle: u32, slot: u32, ticket: u32, bytes: usize };

/// Calls one module may have waiting.
pub const ASKS_MAX = 8;
/// Bytes of the calls waiting: less than a pipe holds (64 KiB on Linux), so a child that is busy
/// and does not read never holds the frame. One call alone may be as long as a line.
const ASK_BYTES = 48 << 10;

/// Paths a plugin may have read kept until taken (`Host.takeReads`).
pub const READS_MAX = 256;

/// An answer: a status (0, or a negated code) and its bytes (in the caller's arena).
pub const Done = struct { status: i32, bytes: []const u8 };

/// The I/O side of the host: the process's context (lent by the app) and the children.
pub const Host = struct {
    ctx: ?*const platform.Context = null,
    children: std.ArrayList(Child) = .empty,
    asks: std.ArrayList(Ask) = .empty,
    /// The absolute paths `fs_read` and `fs_list` opened, with the plugin that asked.
    reads: std.ArrayList(Read) = .empty,
    /// The warm package children (the bridge's), which a keep-alive `spawn` attaches to.
    procs: ?*process.Host = null,
    /// The modules, whose grants confine what they start.
    plugins: ?*const plugin.Plugins = null,

    const Read = struct { plugin: u32, path: []u8 };

    /// Waits for the children and frees the lists.
    pub fn deinit(h: *Host, gpa: Allocator) void {
        for (h.children.items) |*c| c.proc.deinit();
        h.children.deinit(gpa);
        h.asks.deinit(gpa);
        for (h.reads.items) |r| gpa.free(r.path);
        h.reads.deinit(gpa);
    }

    /// The paths plugin `id` read since the last call, deduplicated and capped at
    /// `READS_MAX`, in `a`; the record of them is cleared (take semantics).
    pub fn takeReads(
        h: *Host,
        gpa: Allocator,
        a: Allocator,
        id: u32,
    ) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < h.reads.items.len) {
            const r = h.reads.items[i];
            if (r.plugin != id) {
                i += 1;
                continue;
            }
            _ = h.reads.orderedRemove(i);
            defer gpa.free(r.path);
            const dup = for (out.items) |p| {
                if (std.mem.eql(u8, p, r.path)) break true;
            } else false;
            if (!dup and out.items.len < READS_MAX) try out.append(a, try a.dupe(u8, r.path));
        }
        assert(out.items.len <= READS_MAX);
        return out.items;
    }

    /// Notes that `r` reads `path` (bounded: the oldest records go first).
    fn noteRead(h: *Host, gpa: Allocator, id: u32, path: []const u8) Allocator.Error!void {
        if (h.reads.items.len >= 4 * READS_MAX) gpa.free(h.reads.orderedRemove(0).path);
        const copy = try gpa.dupe(u8, path);
        errdefer gpa.free(copy);
        try h.reads.append(gpa, .{ .plugin = id, .path = copy });
    }

    /// Executes `r`; the answer is pushed to its plugin and its status returned, unless a
    /// child was started (null: the answer comes when the child exits).
    pub fn request(
        h: *Host,
        gpa: Allocator,
        a: Allocator,
        e: *Editor,
        events: *plugin.PluginEvents,
        r: plugin.requests.IoRequest,
    ) Allocator.Error!?i32 {
        const ctx = h.ctx orelse {
            return try reply(gpa, events, r, gone("I/O is not available here"));
        };
        assert(r.args.len > 0 or r.op == .clipboard_get or r.op == .clipboard_set);
        if (r.op == .spawn) {
            const why = (try h.start(gpa, a, ctx, e, r)) orelse return null;
            return try reply(gpa, events, r, why);
        }
        if (r.op == .fs_read or r.op == .fs_list) {
            switch (try resolve(ctx, a, e, r.args[0], true)) {
                .ok => |p| try h.noteRead(gpa, r.plugin, p),
                .err => {},
            }
        }
        return try reply(gpa, events, r, try run(ctx, a, e, r.op, r.args, r.data));
    }

    /// Calls the warm child in `slot` (null: the module's package has none) with `r.data`, as the
    /// app calls a tool of it: the answer is polled (`pollAsks`). `long`: the tools whose rows say
    /// so run as long as an agent's job may; any other has a short tool's time.
    pub fn ask(
        h: *Host,
        gpa: Allocator,
        a: Allocator,
        events: *plugin.PluginEvents,
        r: plugin.requests.IoRequest,
        slot: ?u32,
        dyn: *const toolcenter.Dynamic,
    ) Allocator.Error!void {
        assert(r.child == .ask);
        const done: Done = blk: {
            const i = slot orelse break :blk gone("this package has no child");
            const procs = h.procs orelse break :blk gone("this package has no child");
            const name, const args = try process.protocol.askOf(a, r.data) orelse
                break :blk fail(.parse, "a call of the child is `<tool> <JSON object>`, one line");
            var waiting: usize = 0;
            var bytes: usize = r.data.len;
            for (h.asks.items) |x| if (x.slot == i) {
                waiting += 1;
                bytes += x.bytes;
            };
            if (waiting >= ASKS_MAX or (waiting > 0 and bytes > ASK_BYTES)) {
                break :blk fail(.space, "too many calls wait for the child");
            }
            const row = dyn.find(name);
            const long = row != null and row.?.long and row.?.source.package == i;
            const ms = if (long) procs.job_ms else procs.tool_ms;
            switch (try procs.startToolFor(i, name, args, ms)) {
                .ok => |ticket| return h.asks.append(gpa, .{
                    .plugin = r.plugin,
                    .handle = r.handle,
                    .slot = i,
                    .ticket = ticket,
                    .bytes = r.data.len,
                }),
                .err => |why| break :blk gone(why),
            }
        };
        _ = try reply(gpa, events, r, done);
    }

    /// Forgets the calls of the child in `slot` (it was stopped).
    pub fn dropAsks(h: *Host, slot: u32) void {
        var n: usize = 0;
        for (h.asks.items) |x| if (x.slot != slot) {
            h.asks.items[n] = x;
            n += 1;
        };
        h.asks.shrinkRetainingCapacity(n);
        assert(h.asks.items.len == n);
    }

    /// Answers the calls whose child did: status 0 and the result's JSON, or `E_GONE` and why (the
    /// child's own refusal, its end, its silence). Whether any.
    fn pollAsks(h: *Host, gpa: Allocator, events: *plugin.PluginEvents) Allocator.Error!bool {
        assert(h.asks.items.len == 0 or h.procs != null);
        var any = false;
        var i: usize = 0;
        while (i < h.asks.items.len) {
            const x = h.asks.items[i];
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const got = (if (x.ticket == 0)
                try h.procs.?.helloOf(arena.allocator(), x.slot)
            else
                try h.procs.?.pollTool(arena.allocator(), x.slot, x.ticket)) orelse {
                i += 1;
                continue;
            };
            _ = h.asks.orderedRemove(i);
            const ev: abi.Event = .{ .io_done = .{
                .handle = x.handle,
                .status = if (got == .ok) 0 else abi.Code.gone.neg(),
                .bytes = switch (got) {
                    inline else => |text| text,
                },
            } };
            // refused (the plugin went away or the table is full): the answer is lost
            _ = try events.offer(gpa, x.plugin, &ev);
            any = true;
        }
        return any;
    }

    /// Answers a keep-alive `spawn`: the module asks for its warm child, in `slot` (null: its
    /// package has none). That is a use of it: the child is started when it does not run, and its
    /// hello line is the answer (`pollAsks`), or `E_GONE` and why it does not run.
    pub fn attach(
        h: *Host,
        gpa: Allocator,
        events: *plugin.PluginEvents,
        r: plugin.requests.IoRequest,
        slot: ?u32,
    ) Allocator.Error!void {
        assert(r.op == .spawn);
        assert(r.child == .attach);
        const none = "no warm child: the package declares no `child`";
        const why = if (slot) |i| if (h.procs) |p| p.start(i) else none else none;
        if (why) |text| {
            _ = try reply(gpa, events, r, gone(text));
            return;
        }
        try h.asks.append(gpa, .{
            .plugin = r.plugin,
            .handle = r.handle,
            .slot = slot.?,
            .ticket = 0,
            .bytes = 0,
        });
    }

    /// Answers the children that exited (`IoDone`: status, stdout then stderr). Whether any.
    pub fn poll(h: *Host, gpa: Allocator, events: *plugin.PluginEvents) Allocator.Error!bool {
        assert(h.children.items.len <= CHILDREN_MAX);
        var any = try h.pollAsks(gpa, events);
        var i: usize = 0;
        while (i < h.children.items.len) {
            var out = (try h.children.items[i].proc.tryFinish()) orelse {
                i += 1;
                continue;
            };
            defer out.deinit(gpa);
            var c = h.children.orderedRemove(i);
            defer c.proc.deinit();
            const ev: abi.Event = .{ .io_done = .{
                .handle = c.handle,
                .status = out.status,
                .bytes = out.bytes,
            } };
            // refused (the plugin went away or the table is full): the answer is lost
            _ = try events.offer(gpa, c.plugin, &ev);
            any = true;
        }
        return any;
    }

    /// Starts the child of `r`; null when it runs, else the answer that refuses it.
    fn start(
        h: *Host,
        gpa: Allocator,
        a: Allocator,
        ctx: *const platform.Context,
        e: *Editor,
        r: plugin.requests.IoRequest,
    ) Allocator.Error!?Done {
        assert(r.op == .spawn);
        assert(h.children.items.len <= CHILDREN_MAX);
        if (h.children.items.len >= CHILDREN_MAX) return fail(.space, "too many child processes");
        if (r.args.len > platform.process.ARGV_MAX) return fail(.space, "too many arguments");
        const argv = try a.dupe([]const u8, r.args);
        const plugins = h.plugins orelse return gone("no plugin table");
        const grants = (try plugins.grantWords(a, r.plugin)) orelse
            return gone("the plugin is not loaded");
        if (e.cfg) |c| {
            const Buf = [config.table.SimKind.COUNT]config.programs.Local;
            var buf: Buf = undefined;
            _ = config.programs.resolve(argv, config.programs.localPrograms(&c.table, &buf));
        }
        // Confined to the plugin's grants, as a package's warm child is (`process/spawned.zig`).
        var run_as = switch (try process.spawned.start(ctx, gpa, a, .{
            .name = plugins.name(r.plugin).?,
            .grants = grants,
            .root = e.session.root,
            .program = r.args[0],
            .argv = argv,
        })) {
            .ok => |s| s,
            .err => |why| return gone(why),
        };
        const proc = platform.process.spawnStart(
            ctx,
            e.session.root,
            run_as.argv,
            r.data,
            run_as.env,
        ) catch |err| {
            run_as.env.deinit();
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return fail(.gone, @errorName(err)),
            }
        };
        try h.children.append(gpa, .{ .plugin = r.plugin, .handle = r.handle, .proc = proc });
        return null;
    }
};

/// Executes one file operation (`fetch` and the clipboard are refused).
pub fn run(
    ctx: *const platform.Context,
    a: Allocator,
    e: *Editor,
    op: plugin.IoOp,
    args: []const []const u8,
    data: []const u8,
) Allocator.Error!Done {
    switch (op) {
        .fetch, .clipboard_get, .clipboard_set => return fail(.denied, "not supported yet"),
        .spawn => unreachable, // `Host.request` starts children
        .fs_read, .fs_list, .fs_write, .fs_remove => {},
    }
    assert(args.len > 0);
    const path = args[0];
    const read_side = op == .fs_read or op == .fs_list;
    const target = switch (try resolve(ctx, a, e, path, read_side)) {
        .ok => |p| p,
        .err => |why| return if (read_side) gone(why) else fail(.denied, why),
    };
    const io = ctx.io;
    switch (op) {
        .fs_read => return switch (try platform.fs.read(io, a, target)) {
            .ok => |b| .{ .status = 0, .bytes = b },
            .err => |why| gone(try named(a, why, target, path)),
        },
        .fs_list => return list(io, a, target, path),
        .fs_write => {
            const why = try platform.fs.writeAtomic(io, a, target, data) orelse
                return .{ .status = 0, .bytes = "" };
            return fail(.denied, try named(a, why, target, path));
        },
        .fs_remove => {
            if (!platform.fs.exists(io, target)) {
                return gone(try std.fmt.allocPrint(a, "{s}: nothing to remove", .{path}));
            }
            const why = try platform.fs.removeTree(io, a, target) orelse
                return .{ .status = 0, .bytes = "" };
            return fail(.denied, try named(a, why, target, path));
        },
        else => unreachable,
    }
}

/// `why` with the place it names said as the guest said it: a guest learns no host path.
fn named(a: Allocator, why: []const u8, target: []const u8, path: []const u8) Allocator.Error![]const u8 {
    assert(target.len > 0);
    assert(path.len > 0);
    return std.mem.replaceOwned(u8, a, why, target, path);
}

fn list(io: std.Io, a: Allocator, dir: []const u8, shown: []const u8) Allocator.Error!Done {
    if (!platform.fs.isDir(io, dir)) {
        return gone(try std.fmt.allocPrint(a, "{s}: not a directory", .{shown}));
    }
    var files: std.ArrayList([]const u8) = .empty;
    try platform.fs.listFiles(io, a, dir, &.{}, &files);
    var text: std.ArrayList(u8) = .empty;
    for (files.items) |f| {
        assert(std.mem.startsWith(u8, f, dir));
        try text.appendSlice(a, std.mem.trimStart(u8, f[dir.len..], "/"));
        try text.append(a, '\n');
    }
    return .{ .status = 0, .bytes = text.items };
}

const Resolved = union(enum) { ok: []const u8, err: []const u8 };

/// Where project path `p` lives, held inside the project (or, for a read of `${NAME}/…`,
/// inside that variable's directory) once links are resolved.
fn resolve(
    ctx: *const platform.Context,
    a: Allocator,
    e: *Editor,
    p: []const u8,
    read_side: bool,
) Allocator.Error!Resolved {
    if (read_side) if (plugin.envPath(p)) |v| {
        const dir = platform.env.envVar(ctx, v.name) orelse "";
        if (dir.len == 0) {
            return .{ .err = try std.fmt.allocPrint(a, "${{{s}}}: not set", .{v.name}) };
        }
        const full = if (v.rel.len == 0) dir else try std.fs.path.join(a, &.{ dir, v.rel });
        return held(ctx, a, full, &.{dir}, p);
    };
    const root = e.session.root;
    const placed = try e.project.place(a, p);
    const full = try std.fs.path.join(a, &.{ root, placed });
    return held(ctx, a, full, &.{root}, p);
}

/// `path` when its nearest existing ancestor, links resolved, lies inside one of `bases`.
fn held(
    ctx: *const platform.Context,
    a: Allocator,
    path: []const u8,
    bases: []const []const u8,
    shown: []const u8,
) Allocator.Error!Resolved {
    assert(path.len > 0);
    assert(bases.len > 0);
    const cwd = Cwd.cwd();
    var probe = path;
    var real: []const u8 = "";
    // Bounded by the path's components: each pass drops one.
    while (true) {
        if (cwd.realPathFileAlloc(ctx.io, probe, a)) |r| {
            real = r;
            break;
        } else |_| {}
        const parent = std.fs.path.dirname(probe) orelse
            return .{ .err = try std.fmt.allocPrint(a, "{s}: no such directory", .{shown}) };
        probe = parent;
    }
    for (bases) |b| {
        const base = cwd.realPathFileAlloc(ctx.io, b, a) catch continue;
        const inside = std.mem.startsWith(u8, real, base) and
            (real.len == base.len or real[base.len] == '/' or base[base.len - 1] == '/');
        if (inside) return .{ .ok = path };
    }
    const fmt = "{s}: a link leads outside the allowed directory";
    const why = try std.fmt.allocPrint(a, fmt, .{shown});
    return .{ .err = why };
}

fn fail(code: abi.Code, why: []const u8) Done {
    return .{ .status = code.neg(), .bytes = why };
}

fn gone(why: []const u8) Done {
    return fail(.gone, why);
}

fn reply(
    gpa: Allocator,
    events: *plugin.PluginEvents,
    r: plugin.requests.IoRequest,
    d: Done,
) Allocator.Error!i32 {
    const ev: abi.Event = .{ .io_done = .{
        .handle = r.handle,
        .status = d.status,
        .bytes = d.bytes,
    } };
    _ = try events.offer(gpa, r.plugin, &ev); // refused: the answer is lost
    return d.status;
}
