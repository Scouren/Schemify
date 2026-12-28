//! The `jobs` table and job expansion: a `Plan` and a `Select` in, one row per (config × corner ×
//! sweep point × Monte Carlo sample) out, in that nesting order, each row a CSR list of var
//! assignments over one text arena. Append-only, at most `JOBS_MAX` rows; config and corner are
//! `u16` indices into the table's own name lists (`DEFAULT` = bench default). Every write bumps
//! `epoch` and logs the row. Owned by `gpa` (`deinit`); a refused push leaves the table unchanged.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const limits = @import("limits.zig");
const plan_mod = @import("plan.zig");
const mc = @import("mc.zig");

const Plan = plan_mod.Plan;
const PlanError = plan_mod.PlanError;
const Fail = plan_mod.Fail;
const Assignment = plan_mod.Assignment;
const JOBS_MAX = limits.JOBS_MAX;
const DEFAULT = limits.DEFAULT;
const NO_SAMPLE = limits.NO_SAMPLE;

/// A job's state; the discriminant order is the results table's sort order.
pub const State = enum(u8) {
    pending,
    queued,
    running,
    done,
    failed,
    cancelled,

    /// The state word.
    pub fn asStr(s: State) []const u8 {
        assert(@backingInt(s) <= @backingInt(State.cancelled));
        assert(@tagName(s).len >= 4);
        return @tagName(s);
    }

    /// The state of `word`, or null.
    pub fn parse(word: []const u8) ?State {
        assert(word.len < std.math.maxInt(u32));
        const s = std.meta.stringToEnum(State, word) orelse return null;
        assert(std.mem.eql(u8, s.asStr(), word));
        return s;
    }

    /// Done, failed or cancelled.
    pub fn finished(s: State) bool {
        assert(@backingInt(s) <= @backingInt(State.cancelled));
        assert(@backingInt(State.done) == 3);
        return s == .done or s == .failed or s == .cancelled;
    }
};

/// What a run expands: names of the bench's records, plus overrides applied last.
pub const Select = struct {
    configs: []const []const u8 = &.{},
    corners: []const []const u8 = &.{},
    sweeps: []const []const u8 = &.{},
    montecarlo: ?[]const u8 = null,
    overrides: []const Assignment = &.{},
};

/// One job row to push: config/corner null for the bench default, `seed` 0 for none.
pub const Row = struct {
    config: ?[]const u8 = null,
    corner: ?[]const u8 = null,
    sample: u32 = NO_SAMPLE,
    seed: u32 = 0,
    assigns: []const Assignment = &.{},
};

/// One row write: the epoch after it and the job.
pub const Change = struct { epoch: u32, job: u32 };

/// The jobs table (SoA). Read the columns; write through the methods.
pub const Jobs = struct {
    configs: std.ArrayList([]const u8) = .empty,
    corners: std.ArrayList([]const u8) = .empty,
    var_names: std.ArrayList([]const u8) = .empty,
    config: std.ArrayList(u16) = .empty,
    corner: std.ArrayList(u16) = .empty,
    sample: std.ArrayList(u32) = .empty,
    /// 0 = none, else `1..=2^30`.
    seed: std.ArrayList(u32) = .empty,
    state: std.ArrayList(State) = .empty,
    assign_end: std.ArrayList(u32) = .empty,
    assign_var: std.ArrayList(u16) = .empty,
    val_end: std.ArrayList(u32) = .empty,
    /// Assignment values and interned names, back to back.
    vals: std.ArrayList(u8) = .empty,
    names: std.heap.ArenaAllocator,
    epoch: u32 = 0,
    changes: std.ArrayList(Change) = .empty,

    /// An empty table over `gpa`.
    pub fn init(gpa: Allocator) Jobs {
        comptime assert(DEFAULT > limits.TABLE_MAX);
        comptime assert(JOBS_MAX < std.math.maxInt(u32));
        return .{ .names = .init(gpa) };
    }

    /// Frees every column.
    pub fn deinit(j: *Jobs, gpa: Allocator) void {
        assert(j.assign_end.items.len == j.config.items.len);
        assert(j.config.items.len == j.state.items.len);
        inline for (.{
            "configs",
            "corners",
            "var_names",
            "config",
            "corner",
            "sample",
            "seed",
            "state",
            "assign_end",
            "assign_var",
            "val_end",
            "vals",
            "changes",
        }) |f| @field(j, f).deinit(gpa);
        j.names.deinit();
        j.* = undefined;
    }

    /// Row count.
    pub fn len(j: *const Jobs) u32 {
        assert(j.config.items.len <= JOBS_MAX);
        assert(j.state.items.len == j.config.items.len);
        return @intCast(j.config.items.len);
    }

    /// Appends one job (no seed); refused past `JOBS_MAX` or with an empty name/value.
    pub fn push(j: *Jobs, gpa: Allocator, row: Row, err: *PlanError) Fail!u32 {
        assert(row.seed == 0);
        const k = try j.pushRow(gpa, row, err);
        assert(j.seed.items[k] == 0);
        assert(k + 1 == j.len());
        return k;
    }

    /// Job `k`'s config, null for the bench default.
    pub fn configOf(j: *const Jobs, k: u32) ?[]const u8 {
        assert(j.config.items.len == j.state.items.len);
        assert(k < j.len());
        return name(j.configs.items, j.config.items[k]);
    }

    /// Job `k`'s corner, null for the bench default.
    pub fn cornerOf(j: *const Jobs, k: u32) ?[]const u8 {
        assert(j.corner.items.len == j.state.items.len);
        assert(k < j.len());
        return name(j.corners.items, j.corner.items[k]);
    }

    /// Job `k`'s simulator seed, null for none.
    pub fn seedOf(j: *const Jobs, k: u32) ?u32 {
        assert(k < j.len());
        const s = j.seed.items[k];
        assert(s <= 1 << 30);
        return if (s == 0) null else s;
    }

    /// Job `k`'s assignments `[start, end)` into `assign_var`/`val_end`.
    pub fn assignRange(j: *const Jobs, k: u32) [2]u32 {
        assert(k < j.len());
        const start = if (k == 0) 0 else j.assign_end.items[k - 1];
        const end = j.assign_end.items[k];
        assert(start <= end);
        return .{ start, end };
    }

    /// Assignment `a`: (var name, value).
    pub fn assignment(j: *const Jobs, a: u32) Assignment {
        assert(j.val_end.items.len == j.assign_var.items.len);
        assert(a < j.assign_var.items.len);
        const start = if (a == 0) 0 else j.val_end.items[a - 1];
        return .{
            .name = j.var_names.items[j.assign_var.items[a]],
            .value = j.vals.items[start..j.val_end.items[a]],
        };
    }

    /// Job `k`'s last value of `v`, or null.
    pub fn assigned(j: *const Jobs, k: u32, v: []const u8) ?[]const u8 {
        assert(k < j.len());
        assert(v.len > 0);
        const r = j.assignRange(k);
        var a = r[1];
        while (a > r[0]) {
            a -= 1;
            const x = j.assignment(a);
            if (std.mem.eql(u8, x.name, v)) return x.value;
        }
        return null;
    }

    /// Cancels job `k` if pending; true when it was.
    pub fn cancelPending(j: *Jobs, gpa: Allocator, k: u32) Allocator.Error!bool {
        assert(k < j.len());
        const pending = j.state.items[k] == .pending;
        if (pending) try j.setState(gpa, k, .cancelled);
        assert(j.state.items[k] != .pending);
        return pending;
    }

    /// Appends `<config|-> <corner|-> <sample|-> name=value…`.
    pub fn writeKey(j: *const Jobs, gpa: Allocator, k: u32, out: *std.ArrayList(u8)) !void {
        assert(k < j.len());
        const before = out.items.len;
        try out.appendSlice(gpa, j.configOf(k) orelse "-");
        try out.append(gpa, ' ');
        try out.appendSlice(gpa, j.cornerOf(k) orelse "-");
        const s = j.sample.items[k];
        if (s == NO_SAMPLE) try out.appendSlice(gpa, " -") else try out.print(gpa, " {d}", .{s});
        const r = j.assignRange(k);
        for (r[0]..r[1]) |a| {
            const x = j.assignment(@intCast(a));
            try out.print(gpa, " {s}={s}", .{ x.name, x.value });
        }
        assert(out.items.len > before + 4);
    }

    /// Appends one row with every column given.
    pub fn pushRow(j: *Jobs, gpa: Allocator, row: Row, err: *PlanError) Fail!u32 {
        const a = j.names.allocator();
        const assigns = row.assigns;
        if (j.len() >= JOBS_MAX) return plan_mod.planErr(
            a,
            err,
            "select",
            "jobs",
            "more than 1048576 jobs",
        );
        for (assigns) |x| if (x.name.len == 0 or x.value.len == 0)
            return plan_mod.planErr(a, err, "select", x.name, "empty var name or value");
        try j.reserve(gpa, assigns);
        const ci = if (row.config) |c| try intern(a, &j.configs, gpa, c) else DEFAULT;
        const ki = if (row.corner) |c| try intern(a, &j.corners, gpa, c) else DEFAULT;
        for (assigns) |x| {
            j.assign_var.appendAssumeCapacity(try intern(a, &j.var_names, gpa, x.name));
            try j.vals.appendSlice(gpa, x.value);
            assert(j.vals.items.len < std.math.maxInt(u32));
            j.val_end.appendAssumeCapacity(@intCast(j.vals.items.len));
        }
        j.assign_end.appendAssumeCapacity(@intCast(j.assign_var.items.len));
        j.config.appendAssumeCapacity(ci);
        j.corner.appendAssumeCapacity(ki);
        j.sample.appendAssumeCapacity(row.sample);
        j.seed.appendAssumeCapacity(row.seed);
        j.state.appendAssumeCapacity(.pending);
        const k = j.len() - 1;
        try j.log(gpa, k);
        assert(j.assign_end.items.len == j.config.items.len);
        assert(j.val_end.items.len == j.assign_var.items.len);
        return k;
    }

    fn reserve(j: *Jobs, gpa: Allocator, assigns: []const Assignment) Allocator.Error!void {
        assert(assigns.len < std.math.maxInt(u32));
        try j.assign_var.ensureUnusedCapacity(gpa, assigns.len);
        try j.val_end.ensureUnusedCapacity(gpa, assigns.len);
        try j.changes.ensureUnusedCapacity(gpa, 1);
        inline for (.{ "assign_end", "config", "corner", "sample", "seed", "state" }) |f|
            try @field(j, f).ensureUnusedCapacity(gpa, 1);
        assert(j.config.capacity > j.config.items.len);
    }

    /// Sets job `k`'s state; a finished state never changes but to itself.
    pub fn setState(j: *Jobs, gpa: Allocator, k: u32, s: State) Allocator.Error!void {
        assert(k < j.len());
        const old = j.state.items[k];
        if (old.finished() and old != s) std.debug.panic(
            "job {d} already {s}",
            .{ k, old.asStr() },
        );
        j.state.items[k] = s;
        try j.log(gpa, k);
        assert(j.state.items[k] == s);
    }

    /// Bumps the epoch and logs job `k` (results writes call this too).
    pub fn log(j: *Jobs, gpa: Allocator, k: u32) Allocator.Error!void {
        assert(k < j.len());
        j.epoch +%= 1;
        try j.changes.append(gpa, .{ .epoch = j.epoch, .job = k });
        assert(j.changes.items.len > 0);
    }

    /// The rows changed after `epoch`, oldest first.
    pub fn changesSince(j: *const Jobs, epoch: u32) []const Change {
        const c = j.changes.items;
        assert(c.len == 0 or c[c.len - 1].epoch == j.epoch);
        var lo: usize = c.len;
        while (lo > 0 and c[lo - 1].epoch > epoch) lo -= 1;
        assert(lo <= c.len);
        return c[lo..];
    }
};

fn intern(a: Allocator, names: *std.ArrayList([]const u8), gpa: Allocator, n: []const u8) !u16 {
    assert(n.len > 0);
    assert(names.items.len <= DEFAULT);
    for (names.items, 0..) |x, i| if (std.mem.eql(u8, x, n)) return @intCast(i);
    if (names.items.len >= DEFAULT - 1) std.debug.panic("name table full", .{});
    try names.append(gpa, try a.dupe(u8, n));
    return @intCast(names.items.len - 1);
}

fn name(names: []const []const u8, i: u16) ?[]const u8 {
    assert(names.len < DEFAULT);
    assert(i == DEFAULT or i < names.len);
    return if (i == DEFAULT) null else names[i];
}

/// Expands `select` over `plan` into `out` (empty). `a` is the run arena (Monte Carlo texts,
/// errors).
pub fn expand(
    gpa: Allocator,
    a: Allocator,
    plan: *const Plan,
    select: Select,
    out: *Jobs,
    err: *PlanError,
) Fail!void {
    assert(out.len() == 0);
    for (select.configs) |c| if (!plan.hasConfig(c)) return unknown(a, err, "config", c);
    for (select.corners) |c| if (plan.corner(c) == null) return unknown(a, err, "corner", c);
    const sweeps = try a.alloc(*const plan_mod.Sweep, select.sweeps.len);
    for (select.sweeps, sweeps) |n, *s| s.* = for (plan.sweeps) |*x| {
        if (std.mem.eql(u8, x.name, n)) break x;
    } else return unknown(a, err, "sweep", n);
    const m: ?*const plan_mod.MonteCarlo = if (select.montecarlo) |n| for (plan.montecarlos) |*x| {
        if (std.mem.eql(u8, x.name, n)) break x;
    } else return unknown(a, err, "montecarlo", n) else null;
    const radix = try a.alloc(u32, sweeps.len + 3);
    radix[0] = @intCast(@max(select.configs.len, 1));
    radix[1] = @intCast(@max(select.corners.len, 1));
    for (sweeps, radix[2 .. radix.len - 1]) |s, *r| r.* = @intCast(s.values.len);
    radix[radix.len - 1] = if (m) |x| x.samples else 1;
    var total: u64 = 1;
    for (radix) |r| {
        assert(r >= 1);
        total = std.math.mul(u64, total, r) catch std.math.maxInt(u64);
    }
    if (total > JOBS_MAX) return plan_mod.planErr(a, err, "select", "jobs", try std.fmt.allocPrint(
        a,
        "{d} jobs exceed {d}",
        .{ total, JOBS_MAX },
    ));
    const dims: Dims = .{
        .plan = plan,
        .select = select,
        .sweeps = sweeps,
        .m = m,
        .radix = radix,
    };
    try odometer(gpa, a, dims, total, out, err);
    assert(out.len() == total);
    for (out.state.items) |s| assert(s == .pending);
}

/// The expansion's dimensions: configs, corners, the selected sweeps, the samples.
const Dims = struct {
    plan: *const Plan,
    select: Select,
    sweeps: []const *const plan_mod.Sweep,
    m: ?*const plan_mod.MonteCarlo,
    radix: []const u32,
};

fn odometer(
    gpa: Allocator,
    a: Allocator,
    dims: Dims,
    total: u64,
    out: *Jobs,
    err: *PlanError,
) Fail!void {
    const select = dims.select;
    const radix = dims.radix;
    assert(radix.len == dims.sweeps.len + 3);
    const digit = try a.alloc(u32, radix.len);
    @memset(digit, 0);
    const last = radix.len - 1;
    var list: std.ArrayList(Assignment) = .empty;
    assert(total <= JOBS_MAX); // fits usize on wasm32 too
    for (0..@as(usize, @intCast(total))) |_| {
        const config = if (select.configs.len == 0) null else select.configs[digit[0]];
        const corner = if (select.corners.len == 0) null else select.corners[digit[1]];
        const s = digit[last];
        list.clearRetainingCapacity();
        for (dims.sweeps, digit[2..last]) |sw, k| try list.append(
            a,
            .{ .name = sw.var_name, .value = sw.values[k] },
        );
        var seed: u32 = 0;
        if (dims.m) |x| {
            try mc.sample(a, dims.plan, corner orelse dims.plan.default_corner, x, s, &list);
            seed = mc.simSeed(x.seed, s);
        }
        try list.appendSlice(a, select.overrides);
        _ = try out.pushRow(gpa, .{
            .config = config,
            .corner = corner,
            .sample = if (dims.m != null) s else NO_SAMPLE,
            .seed = seed,
            .assigns = list.items,
        }, err);
        var d = last + 1;
        while (d > 0) {
            d -= 1;
            digit[d] += 1;
            if (digit[d] < radix[d]) break;
            digit[d] = 0;
        }
    }
    for (digit) |x| assert(x == 0);
}

fn unknown(a: Allocator, err: *PlanError, kind: []const u8, n: []const u8) Fail {
    assert(n.len > 0);
    assert(kind.len > 0);
    return plan_mod.planErr(
        a,
        err,
        "select",
        n,
        try std.fmt.allocPrint(a, "the bench has no {s} `{s}`", .{ kind, n }),
    );
}

test "state words round trip and reject others" {
    for (std.enums.values(State)) |s| try std.testing.expectEqual(s, State.parse(s.asStr()).?);
    try std.testing.expect(State.parse("Done") == null);
    try std.testing.expect(State.parse("") == null);
}

test "push keeps assignments and refuses empty text" {
    const gpa = std.testing.allocator;
    var j = Jobs.init(gpa);
    defer j.deinit(gpa);
    var err: PlanError = .{};
    const first = [_]Assignment{ .{ .name = "R", .value = "1k" }, .{ .name = "C", .value = "1p" } };
    const j0 = try j.push(gpa, .{ .corner = "ff", .assigns = &first }, &err);
    try std.testing.expectEqual(@as(u32, 0), j0);
    try std.testing.expectEqual(
        @as(u32, 1),
        try j.push(gpa, .{ .config = "a", .sample = 3, .assigns = &.{
            .{ .name = "R", .value = "2k" },
            .{ .name = "R", .value = "3k" },
        } }, &err),
    );
    try std.testing.expectError(
        error.Plan,
        j.push(gpa, .{ .assigns = &.{.{ .name = "R", .value = "" }} }, &err),
    );
    try std.testing.expectError(
        error.Plan,
        j.push(gpa, .{ .assigns = &.{.{ .name = "", .value = "1" }} }, &err),
    );
    try std.testing.expectEqual(@as(u32, 2), j.len());
    try std.testing.expectEqualStrings("3k", j.assigned(1, "R").?);
    try std.testing.expect(j.assigned(1, "C") == null);
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(gpa);
    try j.writeKey(gpa, 0, &key);
    try key.append(gpa, '|');
    try j.writeKey(gpa, 1, &key);
    try std.testing.expectEqualStrings("- ff - R=1k C=1p|a - 3 R=2k R=3k", key.items);
    try std.testing.expect(try j.cancelPending(gpa, 0));
    try std.testing.expect(!try j.cancelPending(gpa, 0));
    try std.testing.expectEqual(@as(usize, 1), j.changesSince(j.epoch - 1).len);
}
