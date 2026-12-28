//! `doc.list`, `project.info`, `pdk.devices` and `pdk.info`: what the project's manifest, library
//! index and tech map say, with no cell opened. Over `spines.load` (the CLI's loader) and the doc
//! model's cell rows and interface documents.
//!
//! A kit's files are never shown: a library inside a kit root answers names, pins and
//! ranges only (`Kits.isKit` hides its path). `pdk.info` is the tech map the project pins and
//! the kit's recipe, installs and decks (`reads_kit.zig`).
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, arena-backed, one call's rows

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const doc = @import("../../../entity/doc/doc.zig");
const spines = @import("../../spines/spines.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const design = @import("design.zig");
const reads = @import("reads.zig");
const kit = @import("reads_kit.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);

/// Devices one `pdk.devices` lists.
pub const DEVICES_MAX: usize = 256;

/// The project-relative form of absolute `abs` under `root`; null when it is elsewhere or a
/// kit's.
fn relOf(h: *const Harness, root: []const u8, abs: []const u8) ?[]const u8 {
    if (h.kits) |*k| if (k.isKit(abs)) return null;
    if (!std.mem.startsWith(u8, abs, root)) return null;
    if (abs.len == root.len) return "";
    if (abs[root.len] != '/') return null;
    return abs[root.len + 1 ..];
}

/// `doc.list`: the cells of the project's libraries: lib, name, kind, path and views.
pub fn docList(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(h.ports.root.len > 0);
    var l = switch (try design.loadProject(h, a, "doc.list")) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer design.dropProject(h, &l);
    const p = &l.project;
    const root = std.Io.Dir.cwd().realPathFileAlloc(h.ports.ctx.?.io, h.ports.root, a) catch
        h.ports.root;
    const limit: usize = @intCast(args.int("limit", 50));
    const offset: usize = @intCast(args.int("offset", 0));
    const cells = p.cells.rows.slice();
    var out: Out = .empty;
    try out.appendSlice(a, "{\"cells\":[");
    var shown: usize = 0;
    var total: usize = 0;
    for (0..cells.len) |r| {
        const lib = p.libs.rows.items(.name)[cells.items(.lib)[r]];
        const kind = @tagName(cells.items(.kind)[r]);
        const stem = p.strings.get(cells.items(.stem)[r]);
        const dir = p.strings.get(cells.items(.dir)[r]);
        if (args.optStr("lib")) |w| if (!std.mem.eql(u8, w, lib)) continue;
        if (args.optStr("kind")) |w| if (!std.mem.eql(u8, w, kind)) continue;
        if (args.optStr("query")) |w| if (!reads.hasWords(stem, w)) continue;
        total += 1;
        if (total <= offset or shown == limit) continue;
        if (shown > 0) try out.append(a, ',');
        shown += 1;
        try out.appendSlice(a, "{\"lib\":");
        try json.writeStr(lib, a, &out);
        try reply.field(a, &out, "name", try cellName(a, dir, stem));
        try reply.field(a, &out, "kind", kind);
        try out.appendSlice(a, ",\"path\":");
        const dirs = l.lib_dir[cells.items(.lib)[r]];
        const rel = try spines.load.cellRelpath(a, p, @intCast(r));
        const abs = if (dirs) |d| try spines.load.join(a, d, rel) else "";
        if (relOf(h, root, abs)) |x| {
            try json.writeStr(x, a, &out);
        } else try out.appendSlice(a, "null");
        try out.appendSlice(a, ",\"views\":");
        try reply.writeStrs(a, &out, try views(a, p, @intCast(r)));
        try out.append(a, '}');
    }
    try out.print(a, "],\"total\":{d}", .{total});
    try reads.more(a, &out, total, offset + shown, "cells");
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// The project-relative paths of the drawn cells (`shcomp`, `shbench`) of the project's own
/// libraries, kits left out.
pub fn cellFiles(h: *Harness, a: Allocator) Allocator.Error!platform.Res([]const []const u8) {
    assert(h.ports.root.len > 0);
    var l = switch (try design.loadProject(h, a, "doc.find")) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer design.dropProject(h, &l);
    const cells = try drawnCells(h, a, &l.project, l.lib_dir);
    const out = try a.alloc([]const u8, cells.len);
    for (out, cells) |*o, c| o.* = c.rel;
    return .{ .ok = out };
}

/// A drawn cell of the project: its row and project-relative path.
pub const CellFile = struct { row: u32, rel: []const u8 };

/// The drawn cells of a loaded project's own libraries, kits left out; `doc.find` without a path
/// searches each.
pub fn drawnCells(
    h: *const Harness,
    a: Allocator,
    p: *const doc.project.Project,
    lib_dir: []const ?[]const u8,
) Allocator.Error![]const CellFile {
    assert(h.ports.root.len > 0);
    const root = std.Io.Dir.cwd().realPathFileAlloc(h.ports.ctx.?.io, h.ports.root, a) catch
        h.ports.root;
    var out: std.ArrayList(CellFile) = .empty;
    const cells = p.cells.rows.slice();
    for (0..cells.len) |r| {
        if (cells.items(.kind)[r] == .shprim) continue;
        const dirs = lib_dir[cells.items(.lib)[r]] orelse continue;
        const rel = try spines.load.cellRelpath(a, p, @intCast(r));
        const abs = try spines.load.join(a, dirs, rel);
        if (relOf(h, root, abs)) |x| try out.append(a, .{ .row = @intCast(r), .rel = x });
    }
    return out.items;
}

fn cellName(a: Allocator, dir: []const u8, stem: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0) return stem;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ dir, stem });
}

/// The impl names of cell row `r`'s interface (its views); empty when it has none.
fn views(a: Allocator, p: *const doc.project.Project, r: u32) Allocator.Error![]const []const u8 {
    const d = p.interface(r) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (0..d.tableLen(.impls)) |i| {
        const rec = try d.record(a, .at(.impls, @intCast(i)));
        if (rec.fields.len > 0) try out.append(a, rec.fields[0]);
    }
    return out.items;
}

/// Whether manifest `set <name> true` is present.
fn setFlag(p: *const doc.project.Project, name: []const u8) bool {
    for (p.manifest.sets) |s| {
        if (std.mem.eql(u8, s.name, name) and std.mem.eql(u8, s.value, "true")) return true;
    }
    return false;
}

/// `project.info`: libraries, kit, lock and trust state, the `private` and `nda` flags.
pub fn projectInfo(h: *Harness, a: Allocator) Allocator.Error!Reply {
    assert(h.ports.root.len > 0);
    var l = switch (try design.loadProject(h, a, "project.info")) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer design.dropProject(h, &l);
    const p = &l.project;
    var out: Out = .empty;
    try out.appendSlice(a, "{\"libraries\":[");
    for (p.libs.rows.items(.name), p.libs.rows.items(.source), 0..) |n, src, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(n, a, &out);
        try reply.field(a, &out, "source", src.word());
        switch (src) {
            .path => |x| try reply.field(a, &out, "path", x),
            else => {},
        }
        try out.append(a, '}');
    }
    try out.appendSlice(a, "],\"kit\":");
    if (p.techMap()) |m| try json.writeStr(m.pdk, a, &out) else try out.appendSlice(a, "null");
    try out.print(a, ",\"lock_rows\":{d}", .{p.lock.rows.len});
    try reply.field(a, &out, "trust", try trustOf(h, a));
    try reply.flag(a, &out, "private", setFlag(p, "private"));
    try reply.flag(a, &out, "nda", p.nda());
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// `trusted`, `untrusted` or `no lockfile`: whether the project lockfile's digest is in the
/// state directory's `trusted-projects` (what `run --trust` records).
fn trustOf(h: *const Harness, a: Allocator) Allocator.Error![]const u8 {
    assert(h.ports.root.len > 0);
    const ctx = h.ports.ctx.?;
    const lock = try std.fs.path.join(a, &.{ h.ports.root, "schemify.lock" });
    const bytes = switch (try platform.fs.read(ctx.io, a, lock)) {
        .ok => |b| b,
        .err => return "no lockfile",
    };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const state = (try platform.env.stateDir(ctx, a)) orelse return "untrusted";
    const file = try std.fs.path.join(a, &.{ state, "trusted-projects" });
    const known = switch (try platform.fs.read(ctx.io, a, file)) {
        .ok => |b| b,
        .err => return "untrusted",
    };
    var lines = std.mem.tokenizeScalar(u8, known, '\n');
    while (lines.next()) |x| if (std.mem.eql(u8, x, &hex)) return "trusted";
    return "untrusted";
}

/// A coordinate or number as the file wrote it when it is a JSON number, else a string.
fn writeNum(a: Allocator, out: *Out, text: []const u8) Allocator.Error!void {
    const v = std.fmt.parseFloat(f64, text) catch return json.writeStr(text, a, out);
    if (!std.math.isFinite(v)) return json.writeStr(text, a, out);
    try out.print(a, "{d}", .{v});
}

/// One device's interface facts: its pins and parameters, never its body or model.
fn device(a: Allocator, out: *Out, name: []const u8, d: *const doc.Document) !void {
    assert(name.len > 0);
    try out.appendSlice(a, "{\"name\":");
    try json.writeStr(name, a, out);
    try out.appendSlice(a, ",\"pins\":[");
    var n: usize = 0;
    for (0..d.tableLen(.pins)) |i| {
        const f = (try d.record(a, .at(.pins, @intCast(i)))).fields;
        if (f.len < 4) continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(f[0], a, out);
        try reply.field(a, out, "dir", f[1]);
        try out.appendSlice(a, ",\"x\":");
        try writeNum(a, out, f[2]);
        try out.appendSlice(a, ",\"y\":");
        try writeNum(a, out, f[3]);
        try out.append(a, '}');
    }
    try out.appendSlice(a, "],\"params\":[");
    n = 0;
    for (0..d.tableLen(.params)) |i| {
        const rec = try d.record(a, .at(.params, @intCast(i)));
        if (rec.fields.len < 2) continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(rec.fields[0], a, out);
        try reply.field(a, out, "default", rec.fields[1]);
        for ([_][]const u8{ "min", "max", "step", "grid" }) |key| {
            try out.print(a, ",\"{s}\":", .{key});
            const v = for (rec.attrs) |at| {
                if (std.mem.eql(u8, at.key, key) and at.values.len > 0) break at.values[0];
            } else null;
            if (v) |x| try json.writeStr(x, a, out) else try out.appendSlice(a, "null");
        }
        try out.append(a, '}');
    }
    try out.appendSlice(a, "]}");
}

/// `pdk.devices`: the devices of library `lib` with pins at R0 and parameter ranges.
pub fn pdkDevices(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(h.ports.root.len > 0);
    var l = switch (try design.loadProject(h, a, "pdk.devices")) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer design.dropProject(h, &l);
    const p = &l.project;
    const lib = args.str("lib");
    const row = p.libs.find(lib) orelse {
        var names: Out = .empty;
        for (p.libs.rows.items(.name)) |n| if (n.len > 0) {
            if (names.items.len > 0) try names.appendSlice(a, ", ");
            try names.appendSlice(a, n);
        };
        return .{ .err = try std.fmt.allocPrint(a, "no library `{s}`; the project has {s}", .{
            lib, names.items,
        }) };
    };
    const cells = p.cells.rows.slice();
    var out: Out = .empty;
    try out.appendSlice(a, "{\"lib\":");
    try json.writeStr(lib, a, &out);
    try out.appendSlice(a, ",\"devices\":[");
    var n: usize = 0;
    var more: usize = 0;
    for (0..cells.len) |r| {
        if (cells.items(.lib)[r] != row) continue;
        if (cells.items(.kind)[r] == .shbench) continue;
        if (n == DEVICES_MAX) {
            more += 1;
            continue;
        }
        const d = p.interface(@intCast(r)) orelse continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try device(a, &out, p.strings.get(cells.items(.stem)[r]), d);
    }
    try out.append(a, ']');
    if (more > 0) try out.print(a, ",\"more\":\"{d} more devices\"", .{more});
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// `pdk.info`: the tech map the project pins (simulator, supply, classes) and the kit's
/// corners, models, devices, installs and decks; kit paths as `<kit>`.
pub fn pdkInfo(h: *Harness, a: Allocator) Allocator.Error!Reply {
    var l = switch (try design.loadProject(h, a, "pdk.info")) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer design.dropProject(h, &l);
    const m = l.project.techMap() orelse
        return .{ .done = "{\"active\":false,\"note\":\"the project has no tech map\"}" };
    assert(m.class.len == m.flavor.len);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"active\":true,\"pdk\":");
    try json.writeStr(m.pdk, a, &out);
    inline for (.{ "vdd", "simulator" }) |key| {
        try out.print(a, ",\"{s}\":", .{key});
        if (@field(m, key)) |v| try json.writeStr(v, a, &out) else try out.appendSlice(a, "null");
    }
    try reply.flag(a, &out, "remote", m.host != null);
    try out.appendSlice(a, ",\"models\":");
    try json.writeStr(if (m.models != null) "<kit>" else "", a, &out);
    try out.appendSlice(a, ",\"classes\":[");
    for (m.class, m.flavor, m.cell, 0..) |c, f, x, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"class\":");
        try json.writeStr(c, a, &out);
        try reply.field(a, &out, "flavor", f);
        try reply.field(a, &out, "cell", x);
        try out.append(a, '}');
    }
    try out.append(a, ']');
    try kit.append(h, a, &out, m.pdk);
    try out.append(a, '}');
    return .{ .done = out.items };
}
