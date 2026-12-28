//! The `results` table: per job one value per output (NaN = none), one verdict per spec, the
//! numeric var values, error rows, and the `op(…)` device vector each job resolved. Dense columns
//! grow to cover job `j` with `ensure`; reads past the covered rows return none. Writers: the run's
//! prepare step (`setVar`, `setOpVector`), `record.zig`, `fail`, the results-file reader. Owned by
//! `gpa` (`deinit`); names and messages in its own arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const limits = @import("limits.zig");
const plan_mod = @import("plan.zig");
const jobs_mod = @import("jobs.zig");

const Plan = plan_mod.Plan;
const Jobs = jobs_mod.Jobs;
const JOB_LEVEL = limits.JOB_LEVEL;

/// A design hash (sha256).
pub const Digest = [32]u8;

/// A spec verdict.
pub const Pass = enum(u8) { unknown, pass, fail };

/// An `op(…)` signal's device vector for one job, or why it has none.
pub const OpVec = union(enum) {
    vector: []const u8,
    missing: struct { code: expr.Code, why: []const u8 },
};

/// What an op vector holds until its job is netlisted.
const not_netlisted: OpVec = .{ .missing = .{ .code = .X006, .why = "the job was not netlisted" } };

/// The results of one run.
pub const Results = struct {
    design: Digest,
    outputs: [][]const u8,
    /// Per output, the unit its expression has on the plots it was measured on.
    units: []expr.unit.Unit,
    /// Output index per spec.
    specs: []u16,
    vars: [][]const u8,
    /// Every `op(…)` signal of every output, sorted, distinct.
    ops: []const []const u8,
    rows: u32 = 0,
    value: std.ArrayList(f64) = .empty,
    pass: std.ArrayList(Pass) = .empty,
    var_value: std.ArrayList(f64) = .empty,
    op_vector: std.ArrayList(OpVec) = .empty,
    error_job: std.ArrayList(u32) = .empty,
    error_output: std.ArrayList(u16) = .empty,
    error_message: std.ArrayList([]const u8) = .empty,
    arena: std.heap.ArenaAllocator,

    /// An empty table for `plan`'s outputs, specs, vars and op signals.
    pub fn init(gpa: Allocator, plan: *const Plan, design: Digest) Allocator.Error!Results {
        assert(plan.outputs.len <= limits.TABLE_MAX);
        var r = try fromColumns(gpa, design, plan.outputs.len, plan.specs.len, plan.vars.len);
        errdefer r.deinit(gpa);
        const a = r.arena.allocator();
        for (plan.outputs, r.outputs) |o, *n| n.* = try a.dupe(u8, o.name);
        for (plan.specs, r.specs) |s, *o| o.* = s.output;
        for (plan.vars, r.vars) |v, *n| n.* = try a.dupe(u8, v.name);
        try r.setOps(gpa, plan);
        assert(r.rows == 0);
        return r;
    }

    /// The `op()` signals of `plan`'s outputs, sorted and unique, each job's vector not yet
    /// known: a table read back from a results file has none until this.
    pub fn setOps(r: *Results, gpa: Allocator, plan: *const Plan) Allocator.Error!void {
        assert(r.ops.len == 0);
        assert(plan.outputs.len <= limits.TABLE_MAX);
        const a = r.arena.allocator();
        var ops: std.ArrayList([]const u8) = .empty;
        for (plan.outputs) |o| for (0..o.prog.signalCount()) |k| {
            const s = o.prog.signal(k);
            if (s.kind == .op) try ops.append(a, try a.dupe(u8, s.name));
        };
        std.sort.block([]const u8, ops.items, {}, plan_mod.lessText);
        var w: usize = 0;
        for (ops.items) |x| {
            if (w > 0 and std.mem.eql(u8, ops.items[w - 1], x)) continue;
            ops.items[w] = x;
            w += 1;
        }
        r.ops = ops.items[0..w];
        try r.op_vector.appendNTimes(gpa, not_netlisted, r.rows * r.ops.len);
        assert(r.op_vector.items.len == r.rows * r.ops.len);
    }

    /// An empty table with `n_out` outputs, `n_spec` specs, `n_var` vars (names set by the
    /// caller in the arena) and no op signals.
    pub fn fromColumns(
        gpa: Allocator,
        design: Digest,
        n_out: usize,
        n_spec: usize,
        n_var: usize,
    ) Allocator.Error!Results {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const r: Results = .{
            .design = design,
            .outputs = try a.alloc([]const u8, n_out),
            .units = try a.alloc(expr.unit.Unit, n_out),
            .specs = try a.alloc(u16, n_spec),
            .vars = try a.alloc([]const u8, n_var),
            .ops = &.{},
            .arena = arena,
        };
        @memset(r.units, .unknown);
        assert(r.rows == 0);
        assert(r.outputs.len == n_out);
        return r;
    }

    /// Frees every column.
    pub fn deinit(r: *Results, gpa: Allocator) void {
        assert(r.error_job.items.len == r.error_output.items.len);
        assert(r.error_job.items.len == r.error_message.items.len);
        inline for (.{
            "value",
            "pass",
            "var_value",
            "op_vector",
            "error_job",
            "error_output",
            "error_message",
        }) |f| @field(r, f).deinit(gpa);
        r.arena.deinit();
        r.* = undefined;
    }

    /// True when `current` is another design than the one these results measured.
    pub fn stale(r: *const Results, current: *const Digest) bool {
        assert(r.specs.len <= limits.TABLE_MAX);
        assert(r.outputs.len <= limits.TABLE_MAX);
        return !std.mem.eql(u8, &r.design, current);
    }

    /// Job `j`'s value of output `o`; null when none or past the covered rows.
    pub fn valueOf(r: *const Results, j: u32, o: u16) ?f64 {
        assert(r.value.items.len == r.rows * r.outputs.len);
        assert(o < r.outputs.len);
        if (j >= r.rows) return null;
        const x = r.value.items[j * r.outputs.len + o];
        return if (std.math.isNan(x)) null else x;
    }

    /// Job `j`'s verdict on spec `s`.
    pub fn passOf(r: *const Results, j: u32, s: u16) Pass {
        assert(r.pass.items.len == r.rows * r.specs.len);
        assert(s < r.specs.len);
        if (j >= r.rows) return .unknown;
        return r.pass.items[j * r.specs.len + s];
    }

    /// Job `j`'s numeric value of var `v`.
    pub fn varValue(r: *const Results, j: u32, v: u16) ?f64 {
        assert(r.var_value.items.len == r.rows * r.vars.len);
        assert(v < r.vars.len);
        if (j >= r.rows) return null;
        const x = r.var_value.items[j * r.vars.len + v];
        return if (std.math.isNan(x)) null else x;
    }

    /// Records `msg` as job `j`'s failure and marks it failed.
    pub fn fail(
        r: *Results,
        gpa: Allocator,
        jobs: *Jobs,
        j: u32,
        msg: []const u8,
    ) Allocator.Error!void {
        assert(j < jobs.len());
        try r.ensure(gpa, j);
        try r.addError(gpa, j, JOB_LEVEL, msg);
        try jobs.setState(gpa, j, .failed);
        assert(r.error_job.items[r.error_job.items.len - 1] == j);
    }

    /// Grows the dense columns to cover job `j`.
    pub fn ensure(r: *Results, gpa: Allocator, j: u32) Allocator.Error!void {
        if (j < r.rows) return;
        assert(j < limits.JOBS_MAX);
        const n: usize = j + 1;
        try r.value.appendNTimes(gpa, std.math.nan(f64), n * r.outputs.len - r.value.items.len);
        try r.pass.appendNTimes(gpa, .unknown, n * r.specs.len - r.pass.items.len);
        try r.var_value.appendNTimes(
            gpa,
            std.math.nan(f64),
            n * r.vars.len - r.var_value.items.len,
        );
        try r.op_vector.appendNTimes(gpa, not_netlisted, n * r.ops.len - r.op_vector.items.len);
        r.rows = j + 1;
        assert(r.value.items.len == n * r.outputs.len);
        assert(r.pass.items.len == n * r.specs.len);
    }

    /// Sets job `j`'s value of output `o` (not NaN).
    pub fn setValue(r: *Results, j: u32, o: usize, x: f64) void {
        assert(!std.math.isNan(x));
        assert(j < r.rows);
        assert(o < r.outputs.len);
        r.value.items[j * r.outputs.len + o] = x;
    }

    /// Sets job `j`'s numeric value of var `v` (not NaN).
    pub fn setVar(r: *Results, j: u32, v: usize, x: f64) void {
        assert(!std.math.isNan(x));
        assert(j < r.rows);
        assert(v < r.vars.len);
        r.var_value.items[j * r.vars.len + v] = x;
    }

    /// Sets job `j`'s verdict on spec `s`.
    pub fn setPass(r: *Results, j: u32, s: usize, p: Pass) void {
        assert(j < r.rows);
        assert(s < r.specs.len);
        r.pass.items[j * r.specs.len + s] = p;
        assert(r.passOf(j, @intCast(s)) == p);
    }

    /// Sets job `j`'s vector of op signal `k` (text copied).
    pub fn setOpVector(r: *Results, j: u32, k: usize, v: OpVec) Allocator.Error!void {
        assert(j < r.rows);
        assert(k < r.ops.len);
        const a = r.arena.allocator();
        r.op_vector.items[j * r.ops.len + k] = switch (v) {
            .vector => |t| .{ .vector = try a.dupe(u8, t) },
            .missing => |m| .{ .missing = .{ .code = m.code, .why = try a.dupe(u8, m.why) } },
        };
        assert(r.op_vector.items.len == r.rows * r.ops.len);
    }

    /// Appends an error row (`output` = `JOB_LEVEL` for the whole job; text copied).
    pub fn addError(
        r: *Results,
        gpa: Allocator,
        j: u32,
        output: u16,
        msg: []const u8,
    ) Allocator.Error!void {
        assert(output == JOB_LEVEL or output < r.outputs.len);
        assert(j < r.rows);
        const m = try r.arena.allocator().dupe(u8, msg);
        try r.error_job.append(gpa, j);
        try r.error_output.append(gpa, output);
        try r.error_message.append(gpa, m);
        assert(r.error_job.items.len == r.error_message.items.len);
    }

    /// The index of `name` in `names`.
    pub fn find(names: []const []const u8, name: []const u8) ?usize {
        assert(name.len < 1 << 32);
        assert(names.len <= limits.TABLE_MAX);
        for (names, 0..) |x, i| if (std.mem.eql(u8, x, name)) return i;
        return null;
    }
};
