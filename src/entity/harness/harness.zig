//! The pure records of the agent's tools: a gate's evidence, tasks, transcript rows, kit text,
//! skills' files and what a device is to the circuit. Bytes in, bytes out: nothing here opens a
//! file, starts a process, reads a clock or spawns a thread; `src/interactor/harness/` does.

const std = @import("std");

/// Identities of jobs and claims.
pub const ids = @import("core/ids.zig");
/// Content digests and design revisions.
pub const artifacts = @import("core/artifacts.zig");
/// Whether what was checked is what is there now.
pub const evidence = @import("core/evidence.zig");
/// The stage machine and gate state, with revision-bound evidence.
pub const flow = @import("agent/flow.zig");
/// The kit-text scrub: model cards, learned kit lines and kit root spellings.
pub const kits = @import("agent/kits.zig");
/// What each device is to the circuit: a mirror's reference, a tail, a load.
pub const roles = @import("roles.zig");
/// A skill's file: its front matter, its name and the arguments a person gives it.
pub const skill_file = @import("agent/skill_file.zig");
/// The session's long tasks (`task.*`).
pub const tasks = @import("agent/tasks.zig");
/// A turn's checkpoint and Restore: the reverts of the agent's work, never the person's.
pub const checkpoint = @import("agent/checkpoint.zig");
/// A conversation's transcript rows, with an epoch for the chat presenter.
pub const transcript = @import("agent/transcript.zig");

test {
    std.testing.refAllDecls(@This());
}
