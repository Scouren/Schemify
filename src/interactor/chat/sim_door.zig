//! The simulator the agent's runs start is the one the window's Simulate would start now: the
//! person's choice, its command and host, their Verilog-A compiler (`commands/sim_pick.zig`).
//! Picked before each call, so a change in Settings or the Simulation menu holds at once.

const std = @import("std");
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const Chat = @import("chat.zig").Chat;
const Ok = editor.sim_pick.Ok;

/// `Ports.pick_sim` over chat `p`.
pub fn pick(p: *anyopaque) Allocator.Error!void {
    const c: *Chat = @ptrCast(@alignCast(p));
    const e = c.door.e;
    const rig = &e.sim.rig;
    c.h.ports.env = rig.env;
    c.h.ports.python_path = rig.sprack;
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const word = editor.DIALECTS[e.dialect];
    const got = try editor.sim_pick.pick(c.ctx, a, rig, &e.project, word);
    const key = keyOf(switch (got) {
        .ok => |*x| x,
        .err => |why| return refused(c, &arena, why),
    });
    if (c.sims.items.len > 0 and key == c.sim_key) return arena.deinit();
    const x = got.ok;
    // Each choice's texts stay: a run started with an earlier one may still go.
    try c.sims.append(c.gpa, arena);
    c.sim_key = key;
    c.h.ports.sim_why = "";
    c.h.ports.sim = .{
        .desc = x.desc,
        .command = x.command,
        .python_path = x.python_path,
        .deck = rig.deck,
        .workers = rig.workers,
        .env = rig.env,
        .openvaf = rig.openvaf,
        .ssh = rig.ssh,
        .host = if (x.remote) |r| r.host else null,
        .send_models = if (x.remote) |r| r.send_models else false,
    };
}

fn refused(c: *Chat, arena: *std.heap.ArenaAllocator, why: []const u8) Allocator.Error!void {
    const key = std.hash.Wyhash.hash(1, why);
    if (c.sims.items.len > 0 and key == c.sim_key) return arena.deinit();
    try c.sims.append(c.gpa, arena.*);
    c.sim_key = key;
    c.h.ports.sim = null;
    c.h.ports.sim_why = why;
}

/// What tells one choice from another.
fn keyOf(x: *const Ok) u64 {
    var h: std.hash.Wyhash = .init(0);
    std.hash.autoHashStrat(&h, .{ x.desc.name, x.desc.program }, .DeepRecursive);
    std.hash.autoHashStrat(&h, x.command, .DeepRecursive);
    std.hash.autoHashStrat(&h, x.remote, .DeepRecursive);
    return h.final();
}
