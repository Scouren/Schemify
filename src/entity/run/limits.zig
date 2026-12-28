//! The run's limits and job-directory file names. Constants only.

const std = @import("std");

/// Most jobs in one run, and per optimizer candidate.
pub const JOBS_MAX: u32 = 1 << 20;
/// Most rows of one bench table.
pub const TABLE_MAX: usize = 1 << 12;
/// Most points one sweep expands to.
pub const SWEEP_POINTS_MAX: u32 = 1 << 16;
/// Most samples one Monte Carlo record asks for.
pub const SAMPLES_MAX: u32 = 1 << 20;
/// Most evaluations one optimize record allows.
pub const BUDGET_MAX: u32 = 1 << 16;
/// A config or corner index meaning the bench default.
pub const DEFAULT: u16 = std.math.maxInt(u16);
/// A job's sample outside Monte Carlo.
pub const NO_SAMPLE: u32 = std.math.maxInt(u32);
/// An error row's output meaning the whole job.
pub const JOB_LEVEL: u16 = std.math.maxInt(u16);
/// Most local workers.
pub const WORKERS_MAX: u16 = 1024;
/// Most jobs in flight on one remote host.
pub const REMOTE_WORKERS_MAX: u16 = 8;

/// Job-directory file names.
pub const NETLIST = "netlist.cir";
pub const DECK = "deck.py";
pub const DECK_LOG = "deck.log";
pub const RAW = "out.raw";
pub const STDOUT = "stdout.log";
pub const STDERR = "stderr.log";
pub const COMMAND = "command.log";
pub const RESULTS = "results";
/// What the name of a run's directory ends with when it simulated edits nobody has accepted or
/// saved: it is not the project's, so it is never published.
pub const STAGED_DIR = "-staged";

comptime {
    std.debug.assert(DEFAULT > TABLE_MAX);
    std.debug.assert(JOB_LEVEL > TABLE_MAX);
    std.debug.assert(JOBS_MAX < NO_SAMPLE);
    std.debug.assert(SWEEP_POINTS_MAX <= JOBS_MAX);
    std.debug.assert(SAMPLES_MAX <= JOBS_MAX);
}
