//! `select.get`, `select.set`, `ui.state`, `edit.show` and `waves.show`: what the editor shows and
//! holds. The tables are the editor's, so each row asks `Ports.ui` and passes its JSON through (the
//! harness's last pass scrubs and caps it). A run with no editor answers that, never an empty
//! reply. `waves.show` reads the bench's newest saved run like `waves.read` and hands the job's raw
//! file to the editor, which charts the vectors in its Results pane.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const netlist = @import("netlist.zig");
const ports = @import("ports.zig");
const store = @import("reads_store.zig");
const runs = @import("recompute/runs.zig");
const recompute = @import("recompute/recompute.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;

/// The refusal of an editor row the run has no editor for.
pub fn unwired(a: Allocator, name: []const u8) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, "{s}: needs the editor, which this harness " ++
        "run has not", .{name}) };
}

/// `select.get`.
pub fn selectGet(h: *Harness, a: Allocator) Allocator.Error!Reply {
    const u = h.ports.ui orelse return unwired(a, "select.get");
    return store.answer(a, "select.get", try u.select_get(u.ctx, a));
}

/// `select.set`: by id, by net, optionally grown to what connects and zoomed to.
pub fn selectSet(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const u = h.ports.ui orelse return unwired(a, "select.set");
    const ids = try netlist.strs(a, args, "ids");
    const pick: ports.Ui.Pick = .{
        .path = args.optStr("path") orelse "",
        .ids = ids,
        .net = args.optStr("net") orelse "",
        .connected = args.optStr("connected") orelse "",
        .mode = args.optStr("mode") orelse "replace",
        .zoom = std.mem.eql(u8, args.optStr("zoom") orelse "no", "yes"),
    };
    assert(pick.mode.len > 0);
    return store.answer(a, "select.set", try u.select_set(u.ctx, a, pick));
}

/// `ui.state`.
pub fn state(h: *Harness, a: Allocator) Allocator.Error!Reply {
    const u = h.ports.ui orelse return unwired(a, "ui.state");
    return store.answer(a, "ui.state", try u.state(u.ctx, a));
}

/// `edit.show`.
pub fn editShow(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const u = h.ports.ui orelse return unwired(a, "edit.show");
    const path = args.str("path");
    assert(path.len > 0); // a required field
    return store.answer(a, "edit.show", try u.edit_show(u.ctx, a, path));
}

/// Vectors one `waves.show` charts (as `waves.read`'s).
const VECTORS_MAX = 8;

/// `waves.show`: the vectors of the bench's newest saved run, job `job` (0 when null), are
/// charted in the person's Results pane. The editor reads the raw file this hands it and
/// names a vector that is not in it.
pub fn wavesShow(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const u = h.ports.ui orelse return unwired(a, "waves.show");
    if (h.ports.ctx == null) return unwired(a, "waves.show");
    const rel = args.str("bench");
    assert(rel.len > 0); // a required field
    const items = args.list("vectors");
    if (items.len == 0 or items.len > VECTORS_MAX) return .{ .err = try std.fmt.allocPrint(
        a,
        "waves.show: name 1 to {d} vectors (waves.list lists them)",
        .{VECTORS_MAX},
    ) };
    const names = try netlist.strs(a, args, "vectors");
    const rc = recompute.ofBench(h, a, rel);
    const dirs = try runs.runDirs(&rc, rel);
    if (dirs.len == 0) return .{ .err = try runs.noSavedRun(a, rel) };
    const job: u32 = @intCast(args.int("job", 0));
    const raw = try runs.rawBytes(&rc, dirs[0], job) orelse return .{
        .err = try std.fmt.allocPrint(a, "{s}: job {d} has no readable raw file", .{ rel, job }),
    };
    return store.answer(a, "waves.show", try u.waves_show(u.ctx, a, .{
        .bench = rel,
        .job = job,
        .raw = raw,
        .vectors = names,
    }));
}
