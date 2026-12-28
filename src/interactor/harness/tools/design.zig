//! What the design reads share (the CLI's `openDesign`, `elaborateAll` and `report`,
//! `view/cli/design.zig`): open a project cell through the kit refusal (`reads.resolve`) in the
//! view asked for (`view.zig`), elaborate it, split the violations into errors and warnings, and
//! write the small JSON pieces every reply uses.
//!
//! Memory: the opened design and its elaboration live in the harness's `gpa` until the
//! caller's `deinit`; every text is in the call's arena `a`. Failure is a refusal text the
//! model reads, never a panic.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const elab = @import("../../../entity/elab/elab.zig");
const spines = @import("../../spines/spines.zig");
const platform = @import("../../platform/platform.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const reads = @import("reads.zig");
const view = @import("view.zig");
const Harness = call_mod.Harness;

/// A design opened, or why not.
pub const Open = platform.Res(spines.open.Opened);

/// An elaboration, or why not.
pub const Elaborated = platform.Res(elab.Elab);

/// A loaded project (no cell open), or why not.
pub const Project = platform.Res(spines.load.Loaded);

/// Violations as the model reads them: `E…` lines, then everything else.
const Findings = struct { errors: []const []const u8, warnings: []const []const u8 };

/// The project at the harness root, loaded with no cell open. `tool` names the caller in
/// the "not available" answer of a run with no context.
pub fn loadProject(h: *Harness, a: Allocator, tool: []const u8) Allocator.Error!Project {
    assert(tool.len > 0);
    const ctx = h.ports.ctx orelse return .{ .err = (try reply.notYet(a, tool)).err };
    const root = Io.Dir.cwd().realPathFileAlloc(ctx.io, h.ports.root, a) catch h.ports.root;
    assert(root.len > 0);
    const c: spines.load.Ctx = .{ .io = ctx.io, .gpa = h.gpa, .a = a };
    return switch (try spines.load.load(c, root, 1, null)) {
        .ok => |l| .{ .ok = l },
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ tool, e }) },
    };
}

/// What the project on disk says about keeping its words: `open`, `private` (`set private` or
/// `set nda`), or `unknown` (no manifest here, or one that does not load).
pub const Privacy = enum { open, private, unknown };

/// The project's privacy, read now: a manifest edited mid-conversation counts. All of them are
/// private under the person's `privacy_mode`.
// ponytail: loads the manifest and its listings once a turn; read the two flags alone if a
// large project's turns start late.
pub fn privacy(h: *Harness, a: Allocator) Allocator.Error!Privacy {
    if (h.policy.all_private) return .private;
    var l = switch (try loadProject(h, a, "privacy")) {
        .ok => |l| l,
        .err => return .unknown,
    };
    defer dropProject(h, &l);
    for (l.project.manifest.sets) |s| {
        const named = std.mem.eql(u8, s.name, "private") or std.mem.eql(u8, s.name, "nda");
        // Any value but an explicit false: a typo must not open an NDA project.
        if (named and !std.mem.eql(u8, s.value, "false")) return .private;
    }
    // A folder with no manifest loads as an implicit project, which says nothing either way.
    const ctx = h.ports.ctx orelse return .unknown;
    const path = try std.fs.path.join(a, &.{ h.ports.root, "schemify.project" });
    Io.Dir.cwd().access(ctx.io, path, .{}) catch return .unknown;
    return .open;
}

/// Frees a loaded project's tables.
pub fn dropProject(h: *Harness, l: *spines.load.Loaded) void {
    if (l.kept) |k| h.gpa.free(k);
    l.project.deinit(h.gpa);
}

/// The project in the staged view with no cell open (`openRow` opens one, and the caller names it
/// `top`): what a call that reads many cells loads once.
pub fn openProject(h: *Harness, a: Allocator, tool: []const u8) Allocator.Error!Open {
    assert(tool.len > 0);
    const ctx = h.ports.ctx orelse return .{ .err = (try reply.notYet(a, tool)).err };
    const extra = switch (try view.files(h, a, .staged, ".")) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    const root = Io.Dir.cwd().realPathFileAlloc(ctx.io, h.ports.root, a) catch h.ports.root;
    const c: spines.load.Ctx = .{ .io = ctx.io, .gpa = h.gpa, .a = a, .extra = extra };
    const l = switch (try spines.load.load(c, root, 1, null)) {
        .ok => |l| l,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ tool, e }) },
    };
    assert(l.kept == null);
    return .{ .ok = .{
        .io = c.io,
        .gpa = c.gpa,
        .a = a,
        .project = l.project,
        .lib_dir = l.lib_dir,
        .notes = l.notes,
        .top = .{ .index = std.math.maxInt(u32), .generation = 0 },
        .extra = extra,
    } };
}

/// `openView` of the staged view.
pub fn open(h: *Harness, a: Allocator, tool: []const u8, rel: []const u8) Allocator.Error!Open {
    return openView(h, a, tool, rel, .staged);
}

/// Project-relative cell `rel`, opened as the CLI's `openDesign` does, in view `v` of the project.
pub fn openView(
    h: *Harness,
    a: Allocator,
    tool: []const u8,
    rel: []const u8,
    v: view.View,
) Allocator.Error!Open {
    assert(tool.len > 0);
    const ctx = h.ports.ctx orelse return .{ .err = (try reply.notYet(a, tool)).err };
    const path = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const extra = switch (try view.files(h, a, v, rel)) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    const root = Io.Dir.cwd().realPathFileAlloc(ctx.io, h.ports.root, a) catch h.ports.root;
    const c: spines.load.Ctx = .{ .io = ctx.io, .gpa = h.gpa, .a = a, .extra = extra };
    return switch (try spines.open.openIn(c, root, root, path, 1)) {
        .ok => |o| .{ .ok = o },
        .io, .design => |e| .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, e }) },
    };
}

/// The process environment as `${NAME}` expansion reads it (the run's, when one is set up).
pub fn envOf(h: *const Harness, a: Allocator) Allocator.Error![]const @import("../../../entity/doc/doc.zig").Assignment {
    if (h.ports.sim) |s| return s.env;
    if (h.ports.env.len > 0) return h.ports.env;
    const ctx = h.ports.ctx.?;
    return spines.envPairs(a, ctx.environ);
}

/// Elaborates the opened top under `req`, opening every cell it asks for.
pub fn elaborate(
    h: *Harness,
    a: Allocator,
    rel: []const u8,
    o: *spines.open.Opened,
    req: elab.Request,
) Allocator.Error!Elaborated {
    assert(rel.len > 0);
    return switch (try spines.open.elaborateAll(h.gpa, o, o.top, req, h.ports.funcs orelse elab.no_funcs)) {
        .ok => |e| .{ .ok = e },
        .err => |why| .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, why }) },
    };
}

/// Every violation of `e`, of documents of `p`, as the CLI prints it, split by the code's letter.
pub fn findings(
    a: Allocator,
    p: *const @FieldType(spines.open.Opened, "project"),
    e: *const elab.Elab,
) Allocator.Error!Findings {
    var errs: std.ArrayList([]const u8) = .empty;
    var warns: std.ArrayList([]const u8) = .empty;
    try errs.ensureTotalCapacity(a, e.violations.rows.items.len);
    try warns.ensureTotalCapacity(a, e.violations.rows.items.len);
    for (e.violations.rows.items) |*v| {
        const line = try spines.violationLine(a, p, &e.names, v);
        const list = if (v.code.severity() == .err) &errs else &warns;
        list.appendAssumeCapacity(line);
    }
    assert(errs.items.len + warns.items.len == e.violations.rows.items.len);
    return .{ .errors = errs.items, .warnings = warns.items };
}
