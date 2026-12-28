//! SpiceRack: the Simulators tab of the marketplace (`rack.zig`) and the chooser in the Simulation
//! menu. Its library is its Python child (`plugin.py`, SPRack), which it asks what netlists it can
//! write; the page needs no Python, only that line does.
const std = @import("std");
const schemify = @import("schemify");
const rack = @import("rack");
const is = rack.is;

comptime {
    schemify.exportPlugin(@This());
}

const page = rack.Page(.{
    .records = @embedFile("programs.records"),
    .title = "Simulators",
    .about = "Draw once, simulate anywhere: SpiceRack writes your netlist for the one you pick.",
    .choose = "slot menu choose simulator\n  parent menu.simulation\nslot default choose simulator\n",
    .groups = &.{
        .{ "simulator", "SIMULATORS" }, .{ "compiler", "VERILOG-A AND VERILOG COMPILERS" },
    },
    .own = .{
        .row = "Your simulators",
        .title = "Your own simulators",
        .about = "Any program that reads a netlist and writes waveforms: a company's own build, a " ++
            "newer version, or one on a server. Say how it starts and what it reads, then " ++
            "**Check** it on a small circuit.",
        .slot = "slot p.own add simulator\n  parent page\n",
    },
    .foot_of = "simulator",
});

var writes_buf: [1024]u8 = undefined;
/// The call the child has not answered.
var asked: ?u32 = null;

pub fn onEvent(ev: schemify.Event, out: *schemify.Out) void {
    switch (ev) {
        .load => page.load(),
        .command => |c| {
            if (is(c.name, "pick")) {
                page.pick(c.args);
            } else if (is(c.name, "tab.open")) {
                if (page.foot.len == 0 and asked == null) ask();
            } else return;
        },
        .io_done => |d| {
            if (asked == null or d.handle != asked.?) return;
            asked = null;
            answer(d.status, d.bytes);
        },
        .rejected => |r| return out.log(.warn, r.record),
        else => return,
    }
    page.draw(out);
}

/// Asks the library which netlists it writes.
fn ask() void {
    asked = schemify.spawn("", "sprack.catalogue {}") catch return;
}

/// The names of `{"dialects":["ngspice",...` as a sentence, or that the library did not answer.
fn answer(status: i32, bytes: []const u8) void {
    var w: std.Io.Writer = .fixed(&writes_buf);
    const key = "\"dialects\":[";
    const at = std.mem.indexOf(u8, bytes, key);
    if (status < 0 or at == null) {
        page.foot = "Netlists are written by its Python library, which did not answer: " ++
            "Simulate needs Python 3 on this computer.";
        return;
    }
    const rest = bytes[at.? + key.len ..];
    w.writeAll("Writes netlists for ") catch return;
    var it = std.mem.splitScalar(u8, rest[0 .. std.mem.indexOfScalar(u8, rest, ']') orelse 0], ',');
    var n: usize = 0;
    while (it.next()) |quoted| {
        const name = std.mem.trim(u8, quoted, "\" ");
        if (is(name, "cktimg")) continue; // the drawings' own, nothing a person simulates
        w.print("{s}{s}", .{ if (n == 0) "" else ", ", name }) catch return;
        n += 1;
    }
    w.writeAll(", and for a grammar file of yours.") catch return;
    page.foot = w.buffered();
}
