//! Warm package children: the keep-alive mode of a wasm package's `spawn` (a Python plugin's
//! `child python3 plugin.py` beside `pyshim.wasm`). `host.zig` owns the children and answers
//! expression functions and tool jobs, `protocol.zig` is the line format, `worker.zig` the pipe,
//! `child.zig` the child's environment and sandbox.

pub const protocol = @import("protocol.zig");
pub const worker = @import("worker.zig");
pub const host = @import("host.zig");
pub const child = @import("child.zig");
pub const spawned = @import("spawned.zig");

pub const Host = host.Host;
pub const Add = host.Add;
