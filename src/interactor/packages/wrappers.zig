//! The wrapper packages a run or a layout step may use (plan decisions 9–11): the user's
//! installed `simulator` or `layout` packages with the names the user consented to (their
//! grant, `run_python` or `run_tools`), and a trusted project's wrappers pinned by hash in
//! its lockfile. `run.wrappers.discover` and `layout.wrapper.discover` take the result.
//!
//! Texts in the caller's arena. A project wrapper whose records file no longer hashes to its
//! lock row is refused by name, never run.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pk = @import("packages.zig");

/// One installed wrapper: its package name and absolute directory.
pub const Wrapper = struct { name: []const u8, dir: []const u8 };

/// What `wrappers` found: every installed wrapper of the kind, the names consented to, and
/// `<name>: <why>` for each that cannot be used (not installed, a hash that moved).
const Wrappers = struct {
    installed: []const Wrapper,
    consented: []const []const u8,
    notes: []const []const u8,
};

/// Where a trusted project keeps its packages; null when the project is not trusted.
pub const Project = struct { paths: pk.Paths };

/// The `kind` wrappers of the user's `specs` (consented: granted their request) and, when
/// `project` is given (trusted), of the project's lockfile (consented by the trust).
pub fn wrappers(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const pk.PackSpec,
    paths: ?*const pk.Paths,
    project: ?Project,
    kind: pk.Kind,
) Allocator.Error!Wrappers {
    assert(kind != .plugin);
    assert(specs.len <= pk.PACKS_MAX);
    var installed: std.ArrayList(Wrapper) = .empty;
    var consented: std.ArrayList([]const u8) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    if (paths) |p| for (specs) |*spec| {
        if (pk.isBuiltin(spec)) continue;
        const i = switch (try pk.locate(ctx, a, spec, p)) {
            .ok => |i| i,
            .err => continue, // `pack status` reports it; not a wrapper we can see
        };
        if (i.kind != kind) continue;
        const dir = std.fs.path.dirname(i.module.file).?;
        try installed.append(a, .{ .name = spec.name, .dir = dir });
        if (i.denied.len == 0) try consented.append(a, spec.name);
    };
    if (project) |pr| try projectWrappers(ctx, a, &pr.paths, kind, &installed, &consented, &notes);
    assert(consented.items.len <= installed.items.len);
    return .{ .installed = installed.items, .consented = consented.items, .notes = notes.items };
}

// ---- private ----

/// The trusted project's lock rows of `kind`: each installed under `<pack>/<name>` whose
/// records file hashes to its row.
// tidy: allow(too-many-parameters) the context, arena, paths, kind and the three lists
fn projectWrappers(
    ctx: *const pk.Context,
    a: Allocator,
    paths: *const pk.Paths,
    kind: pk.Kind,
    installed: *std.ArrayList(Wrapper),
    consented: *std.ArrayList([]const u8),
    notes: *std.ArrayList([]const u8),
) Allocator.Error!void {
    assert(paths.lock.len > 0);
    const l = switch (try pk.lock.read(ctx, a, paths.lock)) {
        .ok => |l| l,
        .err => |e| {
            return notes.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ paths.lock, e }));
        },
    };
    const s = l.rows.slice();
    for (s.items(.ty), s.items(.name), s.items(.hash)) |ty, name, hash| {
        if (!std.mem.eql(u8, ty, kind.word())) continue;
        const dir = try std.fs.path.join(a, &.{ paths.pack, name });
        const m = switch (try pk.locate_mod.locateIn(ctx, a, dir, name)) {
            .ok => |m| m,
            .err => |e| {
                try notes.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ name, e }));
                continue;
            },
        };
        const bytes = switch (try pk.platform.fs.read(ctx.io, a, m.wasm)) {
            .ok => |b| b,
            .err => |e| {
                const why = try std.fmt.allocPrint(a, "{s}: not installed ({s})", .{ name, e });
                try notes.append(a, why);
                continue;
            },
        };
        const got = pk.sha256Hex(bytes);
        if (m.kind != kind or !std.mem.eql(u8, &got, hash)) {
            try notes.append(a, try std.fmt.allocPrint(
                a,
                "{s}: content {s} differs from the project lock {s}",
                .{ name, got[0..12], pk.short(hash) },
            ));
            continue;
        }
        try installed.append(a, .{ .name = name, .dir = dir });
        try consented.append(a, name);
    }
    assert(consented.items.len <= installed.items.len);
}
