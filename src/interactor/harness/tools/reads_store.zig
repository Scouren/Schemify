//! `store.list`, `store.info`, `packages.list` and `pdk.list`: what the store offers, a package's
//! page, what is installed, the installed kits. The data lives in the app's store (the `store`,
//! `packages` and `pdk` modules, which the harness module does not import), so each row asks
//! `Ports.store`'s read door and passes its JSON through; the harness's last pass scrubs and caps
//! it like any reply. A run whose store is not wired answers that, never an empty list.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const ports = @import("ports.zig");
const jobs = @import("jobs.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Listed = @import("ports.zig").Listed;

/// The store door's answer to `name` as the reply, or why there is none.
pub fn answer(a: Allocator, name: []const u8, got: anytype) Allocator.Error!Reply {
    return switch (got) {
        .ok => |d| .{ .done = d },
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, e }) },
    };
}

/// The refusal of a store row the run has no store door for.
pub fn unwired(a: Allocator, name: []const u8) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, "{s}: the store is not reachable from this run", .{
        name,
    }) };
}

/// Whether the index is not in yet and the door can fetch it on its worker: the read then
/// answers as a task (`task.status`), never by fetching on the frame.
fn cold(s: ports.Store) bool {
    const loaded = s.loaded orelse return false;
    return s.start != null and !loaded(s.ctx);
}

/// `store.list`.
pub fn list(h: *Harness, a: Allocator) Allocator.Error!Reply {
    const s = h.ports.store orelse return unwired(a, "store.list");
    const f = s.list orelse return unwired(a, "store.list");
    if (cold(s)) return jobs.startStore(h, a, .{ .tool = "store.list", .verb = .list });
    return answer(a, "store.list", try f(s.ctx, a));
}

/// `store.info`.
pub fn info(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const s = h.ports.store orelse return unwired(a, "store.info");
    const f = s.info orelse return unwired(a, "store.info");
    const kind, const name = .{ args.str("kind"), args.str("name") };
    if (cold(s)) {
        return jobs.startStore(h, a, .{
            .tool = "store.info",
            .verb = .info,
            .kind = kind,
            .name = name,
        });
    }
    return answer(a, "store.info", try f(s.ctx, a, kind, name));
}

/// The packages this run has loaded, for a run with no store door: their names and versions, or,
/// where no list of them is wired, the names their tools carry. Null when it knows of none of
/// `kind`: an empty list would say there are none.
fn inRun(h: *Harness, a: Allocator, kind: []const u8) Allocator.Error!?Reply {
    if (kind.len > 0 and !std.mem.eql(u8, kind, "plugin")) return null;
    // tidy: allow(missing-reserve) a few packages, in the call's arena
    var all: std.ArrayList(Listed) = .empty;
    if (h.ports.plugins) |p| {
        try all.appendSlice(a, try p.list(p.ctx, a));
    } else if (h.ports.dyn) |d| for (d.rows.items(.name)) |name| {
        const word = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
        for (all.items) |x| {
            if (std.mem.eql(u8, x.name, word)) break;
        } else try all.append(a, .{ .name = word });
    };
    if (all.items.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    for (all.items, 0..) |x, i| {
        const head = "{\"packages\":[{\"kind\":\"plugin\",\"name\":";
        try out.appendSlice(a, if (i == 0) head else ",{\"kind\":\"plugin\",\"name\":");
        try json.writeStr(x.name, a, &out);
        try out.appendSlice(a, ",\"version\":");
        if (x.version.len > 0) try json.writeStr(x.version, a, &out) else {
            try out.appendSlice(a, "null");
        }
        try out.appendSlice(a, ",\"on\":true}");
    }
    try out.appendSlice(a, "],\"note\":\"the store is not connected in this run: these are the " ++
        "packages it has loaded\"}");
    assert(out.items.len > all.items.len);
    return .{ .done = out.items };
}

/// `packages.list`: with no index yet, what is installed and `next`, the call that loads it; with
/// no store door, what this run has loaded.
pub fn installed(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const kind = args.optStr("kind") orelse "";
    const s = h.ports.store orelse
        return try inRun(h, a, kind) orelse unwired(a, "packages.list");
    const f = s.installed orelse
        return try inRun(h, a, kind) orelse unwired(a, "packages.list");
    const got = try f(s.ctx, a, kind);
    if (got == .ok and cold(s) and std.mem.endsWith(u8, got.ok, "}")) {
        const next = ",\"next\":\"the store index is not loaded: call store.list, which " ++
            "loads it, then this again\"}";
        return .{ .done = try std.mem.concat(a, u8, &.{ got.ok[0 .. got.ok.len - 1], next }) };
    }
    return answer(a, "packages.list", got);
}

/// `pdk.list`.
pub fn kits(h: *Harness, a: Allocator) Allocator.Error!Reply {
    const s = h.ports.store orelse return unwired(a, "pdk.list");
    const f = s.kits orelse return unwired(a, "pdk.list");
    return answer(a, "pdk.list", try f(s.ctx, a));
}
