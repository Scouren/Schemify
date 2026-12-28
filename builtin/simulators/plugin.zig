//! The Simulators page of the marketplace (`rack.zig`) and the chooser in the Simulation menu: what
//! can simulate, how to get it, which one runs. The netlists are the app's own work.
const schemify = @import("schemify");
const rack = @import("rack");

comptime {
    schemify.exportPlugin(@This());
}

const page = rack.Page(.{
    .records = @embedFile("programs.records"),
    .title = "Simulators",
    .about = "Draw once, simulate anywhere: the netlist is written for the one you pick.",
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
});

pub fn onEvent(ev: schemify.Event, out: *schemify.Out) void {
    switch (ev) {
        .load => page.load(),
        .command => |c| if (rack.is(c.name, "pick")) page.pick(c.args) else return,
        .rejected => |r| return out.log(.warn, r.record),
        else => return,
    }
    page.draw(out);
}
