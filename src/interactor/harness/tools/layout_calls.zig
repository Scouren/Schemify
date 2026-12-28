//! `layout.open`, the core row that asks the provider of capability `layout.view` and adds what
//! only the core knows: the block's GDS. No plugin is named here.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const layout = @import("../../layout/layout.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const recompute = @import("recompute/recompute.zig");
const provider = @import("provider.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;

const fail = reply.fail;

/// One call of capability `cap`'s provider with JSON `body`: its answer text, or a refusal.
fn ask(h: *Harness, a: Allocator, tool: []const u8, cap: []const u8, body: []const u8) Allocator.Error!Reply {
    assert(toolcenter.row.isCapability(cap));
    const found = provider.find(h, cap) orelse
        return fail(a, "{s}: no package provides {s}: install one from the store " ++
            "(store.install) and reopen the project", .{ tool, cap });
    const door = h.ports.plugin orelse return fail(a, "{s}: the plugin host is not running", .{tool});
    return switch (try provider.call(h, a, door, found.package, found.tool.name, body)) {
        .ok => |d| .{ .done = d },
        .err => |e| fail(a, "{s}: {s}", .{ tool, e }),
    };
}

/// `layout.open {block, net?}`: the viewer on the block's GDS with the labels of `net` marked,
/// or of the nets the last LVS run mismatched or left open: `nets`, and `markers` (a marker
/// database) when a label is found.
pub fn open(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(h.ports.ctx != null);
    const b = switch (try recompute.load(h, a, args.str("block"), "G4")) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const gds = try layout.runs.gdsRel(a, b.name, b.stem);
    if (!platform.fs.exists(h.ports.ctx.?.io, try std.fs.path.join(a, &.{ h.ports.root, gds }))) {
        return fail(a, "no layout of {s} yet: draw its GDS at {s} first", .{ b.name, gds });
    }
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "{\"layout\":");
    try json.writeStr(gds, a, &body);
    try body.appendSlice(a, ",\"top\":");
    try json.writeStr(b.stem, a, &body);
    const nets: []const []const u8 = if (args.optStr("net")) |net|
        try a.dupe([]const u8, &.{net})
    else
        try lvsNets(&b);
    if (nets.len > 0) {
        try body.appendSlice(a, ",\"nets\":[");
        for (nets, 0..) |n, i| {
            if (i > 0) try body.append(a, ',');
            try json.writeStr(n, a, &body);
        }
        try body.append(a, ']');
        const bytes = switch (try b.read(gds)) {
            .ok => |x| x,
            .err => |e| return fail(a, "layout.open: {s}", .{e}),
        };
        const at = ".schemify/tools/layout/{s}/markers.lyrdb";
        const rel = try std.fmt.allocPrint(a, at, .{b.name});
        const path = try std.fs.path.join(a, &.{ h.ports.root, rel });
        switch (try layout.runs.mark(h.ports.ctx.?.io, a, .{ bytes, b.stem }, nets, path)) {
            .ok => |marked| if (marked > 0) {
                try body.appendSlice(a, ",\"markers\":");
                try json.writeStr(rel, a, &body);
            },
            .err => |e| return fail(a, "layout.open: {s}", .{e}),
        }
    }
    try @import("layout_check.zig").kitFields(h, a, &body);
    try body.append(a, '}');
    return ask(h, a, "layout.open", "layout.view", body.items);
}

/// The nets the block's last LVS result mismatched or left open; none when it has none.
fn lvsNets(b: *const recompute.Rc) Allocator.Error![]const []const u8 {
    const a = b.a;
    const text = try b.text(try layout.evidence.rel(a, .lvs, b.name));
    const r = try layout.evidence.parse(a, text) orelse return &.{};
    const lines = try std.mem.join(a, "\n", r.mismatches);
    const nets = try layout.report.mismatched(a, lines);
    return std.mem.concat(a, []const u8, &.{ nets, r.opens orelse &.{} });
}
