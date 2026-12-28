//! The plugin host: wasm modules, events and snapshots in -> request queues, contribution
//! composition and a health report out. No OS I/O: file, process, network and clipboard requests
//! become `IoRequest` rows the caller executes; completions come back as `Event.io_done`. Only
//! `code` packages reach this host. Invariants: every capacity below bounds its table; a guest can
//! never make the host panic (every guest fault is a `Fault` in `Health`).
//!
//! Frame spine: `deliver(plugins, events, snapshots, queues)`; the caller drains `queues`.
const std = @import("std");
const assert = std.debug.assert;

/// The plugin ABI this host speaks (src/abi).
pub const abi = @import("../../abi/abi.zig");

/// Loaded plugins at once; `maxInt(u32)` is never an id (it is the broadcast target).
pub const plugins_max: usize = 255;
/// Events per `PluginEvents` table (one delivery).
pub const events_max: usize = 1 << 12;
/// Bytes of one encoded event, payload included.
pub const event_bytes_max: usize = 64 << 20;
/// Bytes of one event's output buffer; larger outputs abort the event with `E_SPACE`.
pub const output_bytes_max: usize = 16 << 20;
/// Bytes of one contribution set.
pub const contribution_bytes_max: usize = 1 << 20;
/// Rows of `Contributions` across all plugins.
pub const contributions_max: usize = 1 << 12;
/// Host-originated events (`load`, `rejected`) queued per plugin between deliveries.
pub const pending_max: usize = 64;
/// Faults kept in `Health`; older ones are dropped and counted.
pub const faults_max: usize = 1 << 10;
/// Edit requests per frame; a record past it is refused with `E_SPACE` (as every queue).
pub const edits_max: usize = 1 << 10;
/// Run requests per frame.
pub const runs_max: usize = 1 << 8;
/// Timer requests per frame.
pub const timers_max: usize = 1 << 8;
/// Log entries per frame.
pub const logs_max: usize = 1 << 10;
/// I/O requests per frame.
pub const io_max: usize = 1 << 8;
/// Eval requests per frame.
pub const evals_max: usize = 1 << 8;
/// State projections per frame (the editor keeps only each plugin's last one).
pub const states_max: usize = 1 << 10;
/// Command requests per frame (bounds how many commands plugins run per frame).
pub const commands_max: usize = 1 << 6;
/// Compare requests per frame.
pub const compares_max: usize = 1 << 6;
/// Bytes of a `compare` record's old text; past it the record is `E_SPACE` and logged.
pub const compare_bytes_max: usize = 16 << 20;
/// Text-tab requests per frame.
pub const texts_max: usize = 1 << 4;
/// Bytes of one `text` record's body.
pub const text_bytes_max: usize = 1 << 20;
/// Bytes of one log message (also a `command` arg and a `compare` label); longer ones are
/// cut at a character boundary.
pub const log_bytes_max: usize = 4 << 10;
/// Bytes of the data argument of one I/O request.
pub const io_bytes_max: usize = 64 << 20;
/// Longest timer delay: one day.
pub const timer_ms_max: u32 = 86_400_000;
/// Bytes of the args of one `call`.
pub const call_args_bytes_max: usize = 64 << 10;
/// Bytes of a rejected record echoed in `Rejection` and `Event.rejected`.
pub const reject_echo_bytes: usize = 256;
/// Aborted calls in a row after which a plugin is quarantined (dropped without `unload`).
pub const quarantine_after: u8 = 8;
/// Events waiting, per plugin, behind its event running on a worker.
pub const deferred_max: usize = 1 << 10;
/// The `PluginEvents` target meaning "every plugin"; never an id.
pub const broadcast: u32 = std.math.maxInt(u32);

comptime {
    assert(plugins_max < broadcast);
    assert(output_bytes_max <= std.math.maxInt(u32));
    assert(io_bytes_max <= std.math.maxInt(u32));
    assert(call_args_bytes_max <= std.math.maxInt(u32));
    assert(pending_max > 0);
    assert(quarantine_after > 0);
    assert(@typeInfo(abi.Cap).@"enum".field_names.len <= 8);
}

pub const PluginEvents = @import("events.zig").PluginEvents;
pub const requests = @import("requests.zig");
pub const RequestQueues = requests.RequestQueues;
pub const IoOp = requests.IoOp;
pub const grants = @import("grants.zig");
pub const Grants = grants.Grants;
pub const authorize = grants.authorize;
pub const envPath = grants.envPath;
pub const health = @import("health.zig");
pub const Fault = health.Fault;
pub const contributions = @import("contributions.zig");
pub const Contributions = contributions.Contributions;
pub const options = @import("options.zig");
pub const parseOption = options.parseOption;
pub const compose_ = @import("compose.zig");
pub const Composed = compose_.Composed;
pub const compose = compose_.compose;
pub const intake_ = @import("intake.zig");
pub const Rejection = intake_.Rejection;
pub const intake = intake_.intake;
pub const Plugins = @import("host.zig").Plugins;
pub const deliver = @import("deliver.zig").deliver;

test {
    std.testing.refAllDecls(@This());
    _ = @import("engine.zig");
    _ = @import("imports.zig");
    _ = @import("runtime.zig");
    _ = @import("worker.zig");
    _ = @import("test_codec.zig");
    _ = @import("test_modules.zig");
    _ = @import("test_guests.zig");
    _ = @import("test_sdk.zig");
    _ = @import("test_templates.zig");
    _ = @import("test_props.zig");
    _ = @import("test_props_model.zig");
    _ = @import("test_grants.zig");
}
