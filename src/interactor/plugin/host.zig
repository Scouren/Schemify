//! The plugin table: modules, grants and fuel budgets in -> loaded plugins, their instances and
//! everything derived from them (contributions, composition, health) out; pure calls and unloads
//! run here, events run through `deliver`. One row per loaded plugin in load order, which is the
//! composition order; at most `plugins_max` rows; ids strictly increasing, never reused (a failed
//! load still uses one up). One event of one plugin runs at a time, on the caller's thread or on
//! that plugin's worker.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const engine = @import("engine.zig");
const imports = @import("imports.zig");
const runtime = @import("runtime.zig");
const worker = @import("worker.zig");
const deliver_ = @import("deliver.zig");
const health_ = @import("health.zig");
const grants_ = @import("grants.zig");
const compose_ = @import("compose.zig");
const contributions_ = @import("contributions.zig");
const requests = @import("requests.zig");

/// An event waiting for a delivery, for plugin `plugin`; `bytes` owned by the table.
pub const Pending = struct { plugin: u32, bytes: []u8, echo: worker.Echo };

/// Whether a row's events run on the caller's thread or on a worker thread.
pub const Mode = enum(u8) { sync, worker };

/// One plugin row; the table stores the fields as columns (`std.MultiArrayList`).
pub const Row = struct {
    id: u32,
    name: []u8,
    /// Fuel budget per event and per `call`.
    fuel: u64,
    /// Null while its event runs on a worker (the job holds it).
    instance: ?engine.Instance,
    has_call: bool,
    /// Heap context, the shim's `host` pointer.
    ctx: *imports.Context,
    /// Aborted calls in a row (quarantine at `quarantine_after`) and the last abort's code.
    strikes: u8 = 0,
    last_abort: abi.Code = .trap,
    mode: Mode = .sync,
    job: ?*worker.Job = null,
    /// Events handed to `deliver` and events finished (`finished <= given`).
    given: u64 = 0,
    finished: u64 = 0,
};

/// `(given, finished)` of one plugin.
pub const Counts = struct { given: u64, finished: u64 };

/// What `load` can fail with: the declared load codes, or host memory.
pub const LoadError = abi.Error || Allocator.Error;

/// The plugin table plus everything derived from plugins.
pub const Plugins = struct {
    gpa: Allocator,
    rows: std.MultiArrayList(Row) = .empty,
    /// Host events (`load`, `rejected`) for the next delivery, <= `pending_max` per plugin.
    pending: std.ArrayList(Pending) = .empty,
    /// Events waiting behind a worker event, <= `deferred_max` per plugin.
    deferred: std.ArrayList(Pending) = .empty,
    jobs_done: u32 = 0,
    next_id: u32 = 1,
    contribution_sets: contributions_.Contributions = .{},
    composition: compose_.Composed,
    composed_epoch: u32 = 0,
    report: health_.Health = .{},
    /// Output buffer reused by every synchronous event and call.
    scratch: std.ArrayList(u8) = .empty,

    /// An empty table; every allocation of the host comes from `gpa` (thread-safe when
    /// workers are used).
    pub fn init(gpa: Allocator) Plugins {
        const p: Plugins = .{ .gpa = gpa, .composition = .init(gpa) };
        assert(p.rows.len == 0);
        assert(p.composed_epoch == p.contribution_sets.epoch());
        return p;
    }

    /// Waits for running workers and frees everything.
    pub fn deinit(p: *Plugins) void {
        assert(p.rows.len <= plugin.plugins_max);
        while (p.rows.len > 0) p.dropRow(p.rows.len - 1);
        for (p.pending.items) |e| p.gpa.free(e.bytes);
        for (p.deferred.items) |e| p.gpa.free(e.bytes);
        p.pending.deinit(p.gpa);
        p.deferred.deinit(p.gpa);
        p.rows.deinit(p.gpa);
        p.contribution_sets.deinit(p.gpa);
        p.composition.deinit();
        p.report.deinit(p.gpa);
        p.scratch.deinit(p.gpa);
    }

    /// Validates, links and starts a module, checks its ABI version (only 1 loads), and queues
    /// `Event.load` for the next `deliver`; the plugin composes after every plugin loaded.
    /// Each failure is also a health fault `load <name>: <detail>`: `Space` (table full),
    /// `Parse` (bad grant), `Module`, `Fuel`, `Trap`, `Version`. Asserts `fuel > 0`.
    pub fn load(
        p: *Plugins,
        plugin_name: []const u8,
        wasm: []const u8,
        grant_list: []const []const u8,
        fuel: u64,
    ) LoadError!u32 {
        assert(fuel > 0);
        assert(p.next_id < plugin.broadcast);
        const id = p.next_id;
        p.next_id += 1;
        if (p.rows.len >= plugin.plugins_max) {
            try p.report.fault(p.gpa, id, .space, "load {s}: plugin table full", .{plugin_name});
            return error.Space;
        }
        const granted = grants_.Grants.parse(p.gpa, grant_list) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => return p.badGrant(id, plugin_name, grant_list),
        };
        const ctx = imports.Context.create(p.gpa, id, granted) catch |e| {
            var g = granted;
            g.deinit(p.gpa);
            return e;
        };
        errdefer ctx.destroy();
        const loaded = switch (try runtime.instantiate(p.gpa, wasm, ctx, fuel)) {
            .ok => |ok| ok,
            .failed => |f| {
                defer p.gpa.free(f.detail);
                try p.report.fault(p.gpa, id, f.code, "load {s}: {s}", .{ plugin_name, f.detail });
                return abi.errorOf(f.code); // errdefer frees the context
            },
        };
        errdefer engine.free(loaded.instance);
        try p.queueLoad(id);
        const owned = try p.gpa.dupe(u8, plugin_name);
        errdefer p.gpa.free(owned);
        try p.rows.append(p.gpa, .{
            .id = id,
            .name = owned,
            .fuel = fuel,
            .instance = loaded.instance,
            .has_call = loaded.has_call,
            .ctx = ctx,
        });
        p.assertRows();
        return id;
    }

    fn badGrant(
        p: *Plugins,
        id: u32,
        plugin_name: []const u8,
        grant_list: []const []const u8,
    ) LoadError {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(p.gpa);
        try abi.debugStrings(&text, p.gpa, grant_list);
        try p.report.fault(
            p.gpa,
            id,
            .parse,
            "load {s}: bad grant in {s}",
            .{ plugin_name, text.items },
        );
        assert(text.items.len >= 2);
        return error.Parse;
    }

    fn queueLoad(p: *Plugins, id: u32) Allocator.Error!void {
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(p.gpa);
        const load_event: abi.Event = .load;
        load_event.encode(&bytes, p.gpa) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => unreachable, // `load` has no fields
        };
        const owned = try bytes.toOwnedSlice(p.gpa);
        errdefer p.gpa.free(owned);
        try p.pending.append(p.gpa, .{ .plugin = id, .bytes = owned, .echo = .rejections });
        assert(owned.len > 0);
    }

    /// Delivers `Event.unload` (its requests are kept, its contributions are not), then drops
    /// the plugin and recomposes. A worker event of it is waited for first. Asserts
    /// `snap.check() == null`.
    pub fn unload(
        p: *Plugins,
        id: u32,
        snap: *const abi.Snapshots,
        q: *requests.RequestQueues,
    ) (error{Gone} || Allocator.Error)!void {
        assert(snap.check() == null);
        const r = p.row(id) orelse return error.Gone;
        try deliver_.pollJob(p, r, .wait, snap, q);
        assert(p.rows.items(.job)[r] == null);
        p.rows.items(.mode)[r] = .sync;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(p.gpa);
        const unload_event: abi.Event = .unload;
        unload_event.encode(&bytes, p.gpa) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => unreachable, // `unload` has no fields
        };
        p.rows.items(.given)[r] += 1;
        try deliver_.deliverOne(p, r, bytes.items, .silent, snap, q);
        try p.removeRow(r);
        assert(p.row(id) == null);
    }

    /// Runs `id`'s events on a worker thread from its next event on.
    pub fn setWorker(p: *Plugins, id: u32, on: bool) error{Gone}!void {
        const r = p.row(id) orelse return error.Gone;
        p.rows.items(.mode)[r] = if (on) .worker else .sync;
    }

    /// How many plugins have an event running on a worker.
    pub fn running(p: *const Plugins) usize {
        var n: usize = 0;
        for (p.rows.items(.job)) |j| n += @intFromBool(j != null);
        assert(n <= p.rows.len);
        return n;
    }

    /// Whether `id` has an event running on a worker (its pure functions are unavailable).
    pub fn busy(p: *const Plugins, id: u32) bool {
        const r = p.row(id) orelse return false;
        const is_busy = p.rows.items(.job)[r] != null;
        assert(!is_busy or p.rows.items(.instance)[r] == null);
        return is_busy;
    }

    /// `(given, finished)` for `id`, or null when not loaded.
    pub fn eventCounts(p: *const Plugins, id: u32) ?Counts {
        const r = p.row(id) orelse return null;
        const c: Counts = .{
            .given = p.rows.items(.given)[r],
            .finished = p.rows.items(.finished)[r],
        };
        assert(c.finished <= c.given);
        return c;
    }

    /// A counter that advances (wrapping) whenever a worker event is taken in.
    pub fn jobsDone(p: *const Plugins) u32 {
        assert(p.rows.len <= plugin.plugins_max);
        return p.jobs_done;
    }

    /// Calls pure function `fn_id` of `id` with `args` (values text) and writes the result text
    /// into `result` (allocated with `result_gpa`; untouched on error). Every import is denied.
    /// `Gone`, `Denied` (busy), `Space` (args over 64 KiB), the function's own code, or a guest
    /// fault (`Fuel`/`Trap`/`Range`/`Space`, also a health fault and a strike: the plugin may be
    /// quarantined), `Parse` for a non-UTF-8 result.
    pub fn call(
        p: *Plugins,
        id: u32,
        fn_id: u32,
        args: []const u8,
        result: *std.ArrayList(u8),
        result_gpa: Allocator,
    ) (abi.Error || Allocator.Error)!void {
        const r = p.row(id) orelse return error.Gone;
        if (p.rows.items(.job)[r] != null) return error.Denied;
        if (args.len > plugin.call_args_bytes_max) return error.Space;
        const ctx = p.rows.items(.ctx)[r];
        const loaded: runtime.Loaded = .{
            .instance = p.rows.items(.instance)[r].?,
            .has_call = p.rows.items(.has_call)[r],
        };
        const fuel = p.rows.items(.fuel)[r];
        const spec: runtime.Call = .{ .fn_id = fn_id, .args = args, .fuel = fuel };
        const outcome = runtime.runCall(p.gpa, loaded, ctx, spec, &p.scratch);
        try p.drainFaults(r);
        const answer = outcome catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const code = abi.codeOf(@errorCast(e));
            const who = p.rows.items(.name)[r];
            if (code == .fuel) {
                try p.report.fault(
                    p.gpa,
                    id,
                    code,
                    "{s}: call {d}: out of fuel (budget {d})",
                    .{ who, fn_id, fuel },
                );
            } else {
                try p.report.fault(
                    p.gpa,
                    id,
                    code,
                    "{s}: call {d} aborted ({s})",
                    .{ who, fn_id, code.debugName() },
                );
            }
            p.strike(r, code);
            try p.quarantine();
            return @errorCast(e);
        };
        p.rows.items(.strikes)[r] = 0;
        switch (answer) {
            .code => |c| return abi.errorOf(c),
            .ok => {},
        }
        if (!std.unicode.utf8ValidateSlice(p.scratch.items)) return error.Parse;
        result.clearRetainingCapacity();
        try result.appendSlice(result_gpa, p.scratch.items);
        assert(result.items.len == p.scratch.items.len);
    }

    /// Loaded plugin ids in composition order.
    pub fn ids(p: *const Plugins) []const u32 {
        assert(p.rows.len <= plugin.plugins_max);
        return p.rows.items(.id);
    }

    /// The name a plugin was loaded under.
    pub fn name(p: *const Plugins, id: u32) ?[]const u8 {
        const r = p.row(id) orelse return null;
        assert(p.rows.items(.name)[r].len >= 0);
        return p.rows.items(.name)[r];
    }

    /// What a plugin was granted, as manifest words in `a`; null when it is not loaded.
    pub fn grantWords(p: *const Plugins, a: Allocator, id: u32) Allocator.Error!?[]const []const u8 {
        const r = p.row(id) orelse return null;
        return try p.rows.items(.ctx)[r].grants.words(a);
    }

    /// Every plugin's current contribution sets.
    pub fn contributions(p: *const Plugins) *const contributions_.Contributions {
        assert(p.contribution_sets.len() <= plugin.contributions_max);
        return &p.contribution_sets;
    }

    /// The composition of all contributions, recomputed by `deliver` and `unload`.
    pub fn composed(p: *const Plugins) *const compose_.Composed {
        assert(p.composed_epoch == p.contribution_sets.epoch() or p.rows.len > 0);
        return &p.composition;
    }

    /// A value that changes whenever `composed` changes.
    pub fn composedEpoch(p: *const Plugins) u32 {
        assert(p.rows.len <= plugin.plugins_max);
        return p.composed_epoch;
    }

    /// The health report.
    pub fn health(p: *const Plugins) *const health_.Health {
        assert(p.report.len() <= plugin.faults_max);
        return &p.report;
    }

    /// Whether host events or events deferred behind a worker wait for the next `deliver`.
    pub fn hasPending(p: *const Plugins) bool {
        assert(p.pending.items.len <= plugin.pending_max * plugin.plugins_max + plugin.plugins_max);
        return p.pending.items.len + p.deferred.items.len > 0;
    }

    /// The fuel `id` has left after its last event or call (the oracle of fuel totals);
    /// null when not loaded or while its event runs on a worker.
    pub fn fuelLeft(p: *const Plugins, id: u32) ?u64 {
        const r = p.row(id) orelse return null;
        const instance = p.rows.items(.instance)[r] orelse return null;
        const left = engine.getFuel(instance);
        assert(left <= std.math.maxInt(u64));
        return left;
    }

    /// The row of `id`.
    pub fn row(p: *const Plugins, id: u32) ?usize {
        assert(id != 0 or p.next_id >= 1);
        return std.mem.indexOfScalar(u32, p.rows.items(.id), id);
    }

    /// Moves row `r`'s import faults into the health report.
    pub fn drainFaults(p: *Plugins, r: usize) Allocator.Error!void {
        const ctx = p.rows.items(.ctx)[r];
        assert(!ctx.live);
        defer ctx.faults.clearRetainingCapacity();
        for (ctx.faults.items, 0..) |f, i| {
            p.report.faultOwned(p.gpa, p.rows.items(.id)[r], f.code, f.detail) catch |e| {
                for (ctx.faults.items[i + 1 ..]) |rest| p.gpa.free(rest.detail);
                return e;
            };
        }
    }

    /// Every row column has one entry per row and ids strictly increase.
    pub fn assertRows(p: *const Plugins) void {
        assert(p.rows.len <= plugin.plugins_max);
        const all = p.rows.items(.id);
        for (1..@max(all.len, 1)) |i| assert(all[i - 1] < all[i]);
        if (all.len > 0) assert(all[all.len - 1] < p.next_id);
    }

    /// Counts one aborted call of row `r`.
    pub fn strike(p: *Plugins, r: usize, code: abi.Code) void {
        assert(code == .fuel or code == .trap or code == .range or code == .space);
        const s = &p.rows.items(.strikes)[r];
        s.* +|= 1;
        p.rows.items(.last_abort)[r] = code;
        assert(s.* > 0);
    }

    /// Drops every plugin with `quarantine_after` aborted calls in a row, recording why.
    pub fn quarantine(p: *Plugins) Allocator.Error!void {
        var r = p.rows.len;
        while (r > 0) {
            r -= 1;
            const count = p.rows.items(.strikes)[r];
            if (count < plugin.quarantine_after) continue;
            const code = p.rows.items(.last_abort)[r];
            try p.report.fault(p.gpa, p.rows.items(
                .id,
            )[r], .gone, "{s} quarantined: {d} aborted calls in a row, the last {s}", .{
                p.rows.items(.name)[r], count, code.debugName(),
            });
            try p.removeRow(r);
        }
        for (p.rows.items(.strikes)) |s| assert(s < plugin.quarantine_after);
    }

    /// Recomposes when the contribution sets changed since the last composition.
    pub fn recompose(p: *Plugins) Allocator.Error!void {
        if (p.contribution_sets.epoch() == p.composed_epoch) return;
        const fresh = try compose_.compose(p.gpa, &p.contribution_sets, p.rows.items(.id));
        p.composition.deinit();
        p.composition = fresh;
        p.composed_epoch = p.contribution_sets.epoch();
        for (p.composition.records) |rec| assert(p.row(rec.owner) != null);
    }

    /// Drops row `r`, its waiting events and its contributions, and recomposes.
    fn removeRow(p: *Plugins, r: usize) Allocator.Error!void {
        assert(r < p.rows.len);
        const id = p.rows.items(.id)[r];
        p.dropRow(r);
        p.contribution_sets.removePlugin(p.gpa, id);
        try p.recompose();
        assert(p.row(id) == null);
        p.assertRows();
    }

    /// Frees row `r` (joining blocks the frame for that one event).
    fn dropRow(p: *Plugins, r: usize) void {
        assert(r < p.rows.len);
        const id = p.rows.items(.id)[r];
        if (p.rows.items(.job)[r]) |job| {
            job.join();
            p.rows.items(.instance)[r] = job.instance;
            job.ctx.staged.reset();
            job.destroy();
        }
        if (p.rows.items(.instance)[r]) |inst| engine.free(inst);
        p.rows.items(.ctx)[r].destroy();
        p.gpa.free(p.rows.items(.name)[r]);
        dropEvents(p.gpa, &p.pending, id);
        dropEvents(p.gpa, &p.deferred, id);
        p.rows.orderedRemove(r);
    }
};

fn dropEvents(gpa: Allocator, list: *std.ArrayList(Pending), id: u32) void {
    var kept: usize = 0;
    for (list.items) |e| {
        if (e.plugin == id) {
            gpa.free(e.bytes);
        } else {
            list.items[kept] = e;
            kept += 1;
        }
    }
    list.shrinkRetainingCapacity(kept);
    assert(kept <= list.capacity);
}
