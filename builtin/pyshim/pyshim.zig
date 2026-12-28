//! pyshim.wasm: the one wasm module every Python plugin ships,
//! next to its `plugin.py`. The package's manifest names it as the module and the Python entry
//! as its child:
//!
//!     plugin <name> path pyshim.wasm
//!       prefix <p>
//!       tools tools.records
//!       child python3 plugin.py
//!       grant spawn:python3
//!
//! At `load` it asks for its warm child through the keep-alive `spawn` (empty argv, payload
//! `keep-alive`). The host started that child once, from the `child` line, under the package's
//! grants and sandbox, and keeps it; the answer is the child's hello line. Tool and function
//! calls travel host to child over the child's pipe in the child protocol (hello, fn, tool,
//! progress, result, err, reads, reload, events; plugin/process/protocol.zig), so this module
//! has nothing else to do on the desktop. A child that is missing or refused is logged as an
//! error, which the host shows as the plugin's fault.
//!
//! Build: wasm32-freestanding, `entry = .disabled`, `rdynamic = true` (build.zig, `pyshim`).
const std = @import("std");
const schemify = @import("schemify");

comptime {
    schemify.exportPlugin(@This());
}

/// The input buffer: a hello line is at most the protocol's 64 KiB line.
pub const schemify_input_max = 72 << 10;
/// The output buffer: one error log at most.
pub const schemify_output_max = 4 << 10;

/// The handle of the keep-alive request, 0 before `load`.
var child: u32 = 0;

/// `load`: ask for the warm child; its answer: log a refusal.
pub fn onEvent(ev: schemify.Event, out: *schemify.Out) void {
    switch (ev) {
        .load => child = schemify.spawn("", "keep-alive") catch |e| {
            out.log(.@"error", switch (e) {
                error.Denied => "pyshim: no spawn grant for the package's child",
                else => "pyshim: the keep-alive spawn was refused",
            });
            return;
        },
        .io_done => |d| if (d.handle == child and d.status < 0) {
            var buf: [512]u8 = undefined;
            const n = @min(d.bytes.len, buf.len - 14);
            @memcpy(buf[0..14], "pyshim: child ");
            @memcpy(buf[14..][0..n], d.bytes[0..n]);
            out.log(.@"error", buf[0 .. 14 + n]);
        },
        else => {},
    }
}
