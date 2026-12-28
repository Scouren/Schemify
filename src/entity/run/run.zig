//! The run's pure tables: the checked bench `Plan`, sweep points, Monte Carlo draws, the `Jobs`
//! table and its expansion, the `Results` table, recording a raw file, the results file and yield
//! (Clopper-Pearson, Wilson) and the optimizer (Nelder-Mead, `OptRun`, centering). No I/O, no
//! clock, no threads; the interactor (`src/interactor/run`) prepares jobs, runs processes and calls
//! these owners' writes.

pub const limits = @import("limits.zig");
pub const plan = @import("plan.zig");
pub const sweep = @import("sweep.zig");
pub const mc = @import("mc.zig");
pub const jobs = @import("jobs.zig");
pub const results = @import("results.zig");
pub const record = @import("record.zig");
pub const results_file = @import("results_file.zig");
pub const num = @import("num.zig");
pub const simulator = @import("simulator.zig");
pub const yield = @import("yield.zig");
pub const nelder_mead = @import("nelder_mead.zig");
pub const optimizer = @import("optimizer.zig");
pub const centering = @import("centering.zig");
pub const spec_table = @import("spec_table.zig");
pub const opt_run = @import("opt_run.zig");
pub const opt_report = @import("opt_report.zig");

/// See `plan.Plan`.
pub const Plan = plan.Plan;
/// See `plan.PlanError`.
pub const PlanError = plan.PlanError;
/// See `jobs.Jobs`.
pub const Jobs = jobs.Jobs;
/// See `jobs.Select`.
pub const Select = jobs.Select;
/// See `jobs.State`.
pub const State = jobs.State;
/// See `results.Results`.
pub const Results = results.Results;
/// See `results.Pass`.
pub const Pass = results.Pass;
/// See `results.Digest`.
pub const Digest = results.Digest;
/// See `opt_run.OptRun`.
pub const OptRun = opt_run.OptRun;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("plan_optimize.zig");
    _ = @import("results_read.zig");
    _ = @import("test_run.zig");
    _ = @import("test_yield.zig");
    _ = @import("test_optimize.zig");
}
