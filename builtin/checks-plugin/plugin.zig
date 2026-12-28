//! The Layout tab of the marketplace (`rack.zig`): what runs each layout check, the programs that can,
//! and the person's own. The checks themselves are its Python child's (`plugin.py`).
const schemify = @import("schemify");
const rack = @import("rack");

comptime {
    schemify.exportPlugin(@This());
}

const page = rack.Page(.{
    .records = @embedFile("programs.records"),
    .title = "Layout",
    .about = "What checks a layout: its rules, its match with the schematic, and its parasitics.",
    .choose = "slot checks choose layout\n",
    .groups = &.{ .{ "layout", "OPEN" }, .{ "signoff", "SIGN-OFF, YOUR LICENCE" } },
    .own = .{
        .row = "Your layout tools",
        .title = "Your own layout tools",
        .about = "Any program that checks a GDS file: a company's own script, another checker, or " ++
            "one on a server. Give the arguments of each check it can run; `{gds}`, `{cell}`, " ++
            "`{netlist}`, `{deck}` and `{report}` stand for the files of the run. Schemify reads " ++
            "a report that is KLayout's (`.lyrdb`), a summary with `TOTAL Result Count` lines, " ++
            "or JSON such as `{\"clean\": false, \"by_rule\": {\"m1.w\": 3}}`. Without one it " ++
            "claims nothing.",
        .slot = "slot p.own add layout\n  parent page\n",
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
