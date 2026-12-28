//! A module of its own beside a Python child: each `zc.ask.<tool>` command (and `load`) calls the
//! child with the empty-argv `spawn`, and logs what came back.
const std = @import("std");
const schemify = @import("schemify");

comptime {
    schemify.exportPlugin(@This());
}

/// Calls the child: `<tool> <JSON object>` as the payload of a `spawn` with no argv.
fn ask(out: *schemify.Out, call: []const u8) void {
    _ = schemify.spawn("", call) catch |e| out.log(.warn, switch (e) {
        error.Denied => "the call was denied",
        else => "the call was refused",
    });
}

pub fn onEvent(ev: schemify.Event, out: *schemify.Out) void {
    switch (ev) {
        .load => {
            out.contribute(.commands, "command zc.ask \"Ask the child\"\n");
            ask(out, "zc.echo {\"text\":\"hi\"}");
        },
        // `zc.ask.<word>`: the word is the tool, or a malformed call of it.
        .command => |c| {
            var buf: [64]u8 = undefined;
            const word = std.mem.trim(u8, c.args, "\" ");
            const call = if (std.mem.eql(u8, word, "broken"))
                "zc.echo {\"text\":"
            else if (std.mem.eql(u8, word, "foreign"))
                "other.secret {}"
            else
                std.fmt.bufPrint(&buf, "zc.{s} {{}}", .{word}) catch return;
            ask(out, call);
        },
        .io_done => |d| {
            var buf: [1024]u8 = undefined;
            const text = d.bytes[0..@min(d.bytes.len, 900)];
            out.log(.info, std.fmt.bufPrint(&buf, "{d} {s}", .{ d.status, text }) catch return);
        },
        else => {},
    }
}
