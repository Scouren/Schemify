//! Which text of the project a read or a run answers for (harness plan T1). `staged`, the default:
//! each document as the person has it open, unsaved edits included, with the agent's pending
//! stages applied in order (`Ports.Stage.overlay`), so a change is read and simulated before the
//! person accepts it. `saved`: the files on disk, which is all a gate takes as evidence.
//!
//! The view is a project of its own, opened with `spines.load.Ctx.extra`: each cell file is read
//! and parsed as often as without it, and no document and no file is touched.
//!
//! Contents: View, of, files, seen, digest, fields.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, one call's documents

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doc = @import("../../../entity/doc/doc.zig");
const elab = @import("../../../entity/elab/elab.zig");
const spines = @import("../../spines/spines.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const reads = @import("reads.zig");
const reply = @import("reply.zig");
const Harness = call_mod.Harness;
const Sha256 = std.crypto.hash.sha2.Sha256;
const NONE = elab.names.NONE;

/// See the module header.
pub const View = enum { staged, saved };

/// The view a call asks for; a row without the field answers for the staged one.
pub fn of(args: toolcenter.Args) View {
    for (args.tool.fields) |f| {
        if (std.mem.eql(u8, f.name, "view")) break;
    } else return .staged;
    const word = args.optStr("view") orelse return .staged;
    return std.meta.stringToEnum(View, word) orelse .staged;
}

/// The cell files of view `v` that are not what the disk has, absolute under the real project
/// directory, in `a`; or why the view cannot be made. `rel` is the cell the call is about: a
/// stage port that knows one cell at a time is asked for it.
pub fn files(
    h: *Harness,
    a: Allocator,
    v: View,
    rel: []const u8,
) Allocator.Error!platform.Res([]const spines.load.Extra) {
    assert(rel.len > 0);
    if (v == .saved) return .{ .ok = &.{} };
    const port = h.ports.stage orelse return .{ .ok = &.{} };
    const ctx = h.ports.ctx orelse return .{ .ok = &.{} };
    const root = Io.Dir.cwd().realPathFileAlloc(ctx.io, h.ports.root, a) catch h.ports.root;
    var out: std.ArrayList(spines.load.Extra) = .empty;
    if (port.overlay) |overlay| {
        const cells = switch (try overlay(port.ctx, a)) {
            .ok => |x| x,
            .err => |why| return .{ .err = why },
        };
        for (cells) |c| {
            const path = try platform.paths.absolute(a, root, c.path);
            try out.append(a, .{ .path = path, .bytes = c.bytes });
        }
    } else {
        const name = try reads.tidy(a, rel);
        if (try port.text(port.ctx, a, name)) |bytes| {
            const path = try platform.paths.absolute(a, root, name);
            try out.append(a, .{ .path = path, .bytes = bytes });
        }
    }
    return .{ .ok = out.items };
}

/// Which view the elaborated design of `o` really is: `staged` when a cell it reaches (its top
/// too) is one of the view's files, else the files on disk.
pub fn seen(a: Allocator, o: *const spines.open.Opened, e: *const elab.Elab) Allocator.Error!View {
    if (o.extra.len == 0) return .saved;
    const top = o.project.openRef(o.top).?;
    for (o.extra) |x| if (std.mem.eql(u8, x.bytes, top.disk)) return .staged;
    const lib = o.project.cells.rows.items(.lib);
    for (e.cells.items) |cell| {
        if (cell.row == NONE) continue;
        const row = o.project.techSource(cell.row) orelse cell.row;
        const dir = o.lib_dir[lib[row]] orelse continue;
        const rel = try spines.load.cellRelpath(a, &o.project, row);
        const path = try spines.load.join(a, dir, rel);
        for (o.extra) |x| if (platform.paths.order(x.path, path) == .eq) return .staged;
    }
    return .saved;
}

/// What names the text of the elaborated design of `o`: the hash of its top and of every cell it
/// reaches. Two equal digests are the same design, whichever view it came from.
pub fn digest(
    a: Allocator,
    o: *const spines.open.Opened,
    e: *const elab.Elab,
) Allocator.Error![16]u8 {
    var hs = Sha256.init(.{});
    const top = o.project.doc(o.top).?;
    hs.update(&doc.index.sha256(try top.canonical(a)));
    for (e.cells.items) |cell| {
        if (cell.row == NONE) continue;
        hs.update(e.names.get(cell.cell));
        hs.update("\x00");
        const d = o.project.interface(cell.row) orelse continue;
        hs.update(&doc.index.sha256(try d.canonical(a)));
    }
    const full = std.fmt.bytesToHex(hs.finalResult(), .lower);
    return full[0..16].*;
}

/// `,"view":"…","digest":"…"` of the elaborated design of `o`.
pub fn fields(
    a: Allocator,
    out: *std.ArrayList(u8),
    o: *const spines.open.Opened,
    e: *const elab.Elab,
) Allocator.Error!void {
    assert(out.items.len > 0);
    try reply.field(a, out, "view", @tagName(try seen(a, o, e)));
    try reply.field(a, out, "digest", &try digest(a, o, e));
}
