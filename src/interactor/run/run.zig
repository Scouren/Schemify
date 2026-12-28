//! Running a bench: the gate and design hash, per-job `deck.py` (`prepare`), the simulator
//! descriptions (`tools`), the subprocess boundary (`process`) and the frame-polled worker queue
//! (`runner`). The tables are `src/entity/run`'s; this module is their only writer during a run.
//! Processes and files go through `std.Io` from `interactor/platform`'s `Context`.

pub const tools = @import("tools.zig");
pub const process = @import("process.zig");
pub const deck = @import("deck.zig");
pub const prepare = @import("prepare.zig");
pub const op_save = @import("op_save.zig");
pub const op_point = @import("op_point.zig");
pub const runner = @import("runner.zig");
pub const sources = @import("sources.zig");
pub const wrappers = @import("wrappers.zig");
pub const catalogue = @import("catalogue.zig");
pub const cache = @import("cache.zig");
pub const includes = @import("includes.zig");
pub const messages = @import("messages.zig");
pub const remote = @import("remote.zig");
pub const models = @import("models.zig");
pub const spine = @import("spine.zig");
pub const kept = @import("kept.zig");
pub const kept_script = @import("kept_script.zig");
pub const keeper = @import("keeper.zig");

/// See `runner.Runner`.
pub const Runner = runner.Runner;
/// See `spine.Run`.
pub const Run = spine.Run;
/// See `tools.SimDesc`.
pub const SimDesc = tools.SimDesc;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("runner_steps.zig");
    _ = @import("test_run.zig");
    _ = @import("test_wrappers.zig");
    _ = @import("test_runner.zig");
    _ = @import("test_remote.zig");
    _ = @import("test_remote_kit.zig");
    _ = @import("test_va.zig");
    _ = @import("test_kept.zig");
}
