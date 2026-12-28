//! A plugin's `run` requests: each becomes one job (config, corner, `vary` overrides) of its
//! bench's run on the editor's frame-polled runner (`sim_cmd`), and the plugin hears `RunDone{job}`
//! when that job finished.
//!
//! A request joins the shown run of its bench; with no run of it, or another bench's run idle, a
//! fresh run with no jobs starts first; while another bench's run is in flight it waits in the
//! queue. Every refusal is a status line (`plugin run: …`). ponytail: only an open bench is found,
//! and the runner keeps one run (`sim_state.zig`), so a joined job is of the run the editor shows.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../commands/editor.zig");
const plugin = @import("../plugin.zig");
const run_entity = @import("../../../entity/run/run.zig");

const Editor = editor.Editor;
const DocHandle = doc.open.DocHandle;

/// Requests waiting for a run slot at once.
const QUEUE_MAX = 64;

/// A queued request: every string owned by the queue's `gpa`.
const Pending = struct {
    plugin: u32,
    bench: []u8,
    config: []u8,
    corner: []u8,
    vary: []plugin.requests.Vary,
};

/// A job a plugin asked for: it hears `RunDone` when `job` of the run of `bench` finished.
const Tracked = struct { plugin: u32, bench: DocHandle, job: u32 };

/// The requests waiting and the jobs running for plugins.
pub const Queue = struct {
    waiting: std.ArrayList(Pending) = .empty,
    jobs: std.ArrayList(Tracked) = .empty,

    /// Frees the lists.
    pub fn deinit(q: *Queue, gpa: Allocator) void {
        for (q.waiting.items) |p| free(gpa, p);
        q.waiting.deinit(gpa);
        q.jobs.deinit(gpa);
    }

    /// Whether anything waits or runs (the frame keeps polling).
    pub fn busy(q: *const Queue) bool {
        return q.waiting.items.len + q.jobs.items.len > 0;
    }

    /// Queues `r`; past `QUEUE_MAX` it is dropped and said.
    pub fn add(q: *Queue, gpa: Allocator, e: *Editor, r: plugin.requests.RunRequest) !void {
        assert(q.waiting.items.len <= QUEUE_MAX);
        // A guest writes these: over-long names are its fault, said and dropped.
        const longest = @max(r.bench.len, r.config.len, r.corner.len);
        if (longest > plugin.log_bytes_max) return e.say("plugin run: a name is too long");
        if (q.waiting.items.len >= QUEUE_MAX) {
            return e.say("run queue full: plugin request dropped");
        }
        const vary = try gpa.alloc(plugin.requests.Vary, r.vary.len);
        errdefer gpa.free(vary);
        for (vary, r.vary) |*v, src| v.* = .{
            .name = try gpa.dupe(u8, src.name),
            .value = try gpa.dupe(u8, src.value),
        };
        const p: Pending = .{
            .plugin = r.plugin,
            .bench = try gpa.dupe(u8, r.bench),
            .config = try gpa.dupe(u8, r.config),
            .corner = try gpa.dupe(u8, r.corner),
            .vary = vary,
        };
        try q.waiting.append(gpa, p);
    }

    /// Serves the waiting requests in order; one that must wait for another bench's run
    /// stays (and holds the ones behind it). Returns whether the editor's tables moved.
    pub fn serve(q: *Queue, gpa: Allocator, e: *Editor) Allocator.Error!bool {
        assert(q.waiting.items.len <= QUEUE_MAX);
        var moved = false;
        while (q.waiting.items.len > 0) {
            const p = q.waiting.items[0];
            const h = find(e, p.bench) orelse {
                try e.sayf("plugin run: no open bench {s}", .{p.bench});
                free(gpa, q.waiting.orderedRemove(0));
                continue;
            };
            const s = &e.sim;
            const joins = s.run != null and s.bench != null and s.bench.?.eql(h);
            if (s.running and !joins) break; // another bench's run is in flight
            if (!joins) {
                if (try editor.sim_cmd.beginEmpty(e, h)) |why| {
                    try e.sayf("plugin run: {s}", .{why});
                    free(gpa, q.waiting.orderedRemove(0));
                    continue;
                }
            }
            try push(q, gpa, e, h, p);
            free(gpa, q.waiting.orderedRemove(0));
            moved = true;
        }
        return moved;
    }

    /// `RunDone` for each tracked job that finished, or whose run is gone.
    pub fn poll(
        q: *Queue,
        gpa: Allocator,
        e: *const Editor,
        events: *plugin.PluginEvents,
    ) Allocator.Error!void {
        var i: usize = 0;
        while (i < q.jobs.items.len) {
            const t = q.jobs.items[i];
            if (live(e, t)) {
                i += 1;
                continue;
            }
            _ = q.jobs.swapRemove(i);
            const ev: abi.Event = .{ .run_done = .{ .job = t.job } };
            // refused (the plugin went away or the table is full): the plugin is not told
            _ = try events.offer(gpa, t.plugin, &ev);
        }
    }
};

/// Whether `t`'s job is still to finish: its run is the shown one and the job is not done.
fn live(e: *const Editor, t: Tracked) bool {
    const s = &e.sim;
    const r = if (s.run) |*x| x else return false;
    const same = s.bench != null and s.bench.?.eql(t.bench);
    if (!same or t.job >= r.jobs.len()) return false;
    return !r.jobs.state.items[t.job].finished();
}

/// The open bench named `name` (its file stem or project path), else the active one for "".
fn find(e: *Editor, name: []const u8) ?DocHandle {
    if (name.len == 0) return if (e.active()) |a| a[0] else null;
    var hs: std.ArrayList(DocHandle) = .empty;
    doc.open.handles(&e.project, e.frame.allocator(), &hs) catch return null;
    for (hs.items) |h| {
        const path = e.session.docs.pathOf(h) orelse continue;
        const rel = if (std.mem.startsWith(u8, path, e.session.root))
            std.mem.trimStart(u8, path[e.session.root.len..], "/")
        else
            path;
        if (std.mem.eql(u8, std.fs.path.stem(path), name) or std.mem.eql(u8, rel, name)) return h;
    }
    return null;
}

/// Pushes `p`'s job onto the shown run and sets the runner going.
fn push(q: *Queue, gpa: Allocator, e: *Editor, h: DocHandle, p: Pending) Allocator.Error!void {
    const s = &e.sim;
    assert(s.run != null);
    assert(s.ctx != null);
    const a = e.frame.allocator();
    const assigns = try a.alloc(doc.Assignment, p.vary.len);
    for (assigns, p.vary) |*x, v| x.* = .{ .name = v.name, .value = v.value };
    const row: run_entity.jobs.Row = .{
        .config = if (p.config.len > 0) p.config else null,
        .corner = if (p.corner.len > 0) p.corner else null,
        .assigns = assigns,
    };
    var perr: run_entity.PlanError = .{};
    const r = &s.run.?;
    const j = r.jobs.push(s.ctx.?.gpa, row, &perr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return e.sayf("plugin run: {s}: {s}", .{ perr.record, perr.detail }),
    };
    try q.jobs.append(gpa, .{ .plugin = p.plugin, .bench = h, .job = j });
    s.running = true;
    s.cancel = false;
    s.epoch +%= 1;
    e.flags.ui_stale = true;
}

fn free(gpa: Allocator, p: Pending) void {
    for (p.vary) |v| {
        gpa.free(v.name);
        gpa.free(v.value);
    }
    gpa.free(p.vary);
    gpa.free(p.bench);
    gpa.free(p.config);
    gpa.free(p.corner);
}
