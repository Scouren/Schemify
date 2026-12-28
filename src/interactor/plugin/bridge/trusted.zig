//! A trusted project's packages: once the user trusted the project's init file (`Editor.trust`, the
//! trust dialog), its `schemify.pack.add` specs load like the user's, under the project's own
//! package directory; when the project is no longer trusted (Skip, another project, a changed file)
//! the plugins it loaded unload. Looked at each delivery: the specs' names and the project root are
//! the key, so nothing is read from disk while they stay the same. A package that cannot load yet
//! (its download is under way) is tried again at the next change of the key only. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const packages = @import("../../packages/packages.zig");
const editor = @import("../../commands/editor.zig");
const Bridge = @import("bridge.zig").Bridge;
const hot = @import("hot.zig");
const lazy = @import("lazy.zig");
const load = @import("load.zig");

const Editor = editor.Editor;

/// What the project's packages are: the key they were last reconciled for, and the wasm
/// plugins they loaded (`gpa`-owned names).
pub const Project = struct {
    key: u64 = 0,
    loaded: std.ArrayList([]u8) = .empty,
    /// The process plugins it started.
    procs: std.ArrayList([]u8) = .empty,

    /// Frees the names.
    pub fn deinit(p: *Project, gpa: Allocator) void {
        for (p.loaded.items) |n| gpa.free(n);
        p.loaded.deinit(gpa);
        for (p.procs.items) |n| gpa.free(n);
        p.procs.deinit(gpa);
    }
};

/// Loads the trusted project's packages and unloads those of a project that is no longer.
/// Returns whether the plugin table changed.
pub fn tick(b: *Bridge, e: *Editor) Allocator.Error!bool {
    const wanted = e.trust.projectSpecs();
    const key = keyOf(e.session.root, wanted);
    const p = &b.project;
    if (key == p.key) return false;
    p.key = key;
    const ctx = b.io.ctx orelse return false;
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var changed = false;
    var i: usize = 0;
    while (i < p.loaded.items.len) {
        const name = p.loaded.items[i];
        if (has(wanted, name)) {
            i += 1;
            continue;
        }
        changed = try hot.unloadName(b, e, name) or changed;
        b.gpa.free(p.loaded.orderedRemove(i));
    }
    i = 0;
    while (i < p.procs.items.len) {
        const name = p.procs.items[i];
        if (has(wanted, name)) {
            i += 1;
            continue;
        }
        changed = try b.stopProcess(name) or changed;
        try e.sayf("{s}: stopped (project)", .{name});
        b.gpa.free(p.procs.orderedRemove(i));
    }
    const git = if (b.hot) |h| h.paths.git else "git";
    const paths = try packages.Paths.project(a, e.session.root, git);
    var mine: std.ArrayList(packages.PackSpec) = .empty;
    for (wanted) |s| {
        if (hot.idOf(b, s.name) != null) continue; // the user's own of that name wins
        var copy = s;
        copy.project = false; // trusted: the user's rules apply
        try mine.append(a, copy);
    }
    var notes: std.ArrayList([]const u8) = .empty;
    const n = try load.user(&b.plugins, ctx, a, mine.items, &paths, &notes);
    for (mine.items) |s| if (hot.idOf(b, s.name) != null) {
        try p.loaded.append(b.gpa, try b.gpa.dupe(u8, s.name));
        try e.sayf("{s}: loaded (project)", .{s.name});
    };
    lazy.keepOnly(b, mine.items, true);
    const src: Bridge.Sources = .{
        .specs = mine.items,
        .paths = &paths,
        .pydirs = if (b.hot) |h| h.pydirs else &.{},
        .notes = &notes,
    };
    const was = b.procs != null;
    _ = try b.enableProcesses(ctx, a, e.session.root, src);
    try lazy.hold(b, mine.items, &paths, true);
    for (mine.items) |s| {
        if (!b.runsProcess(s.name)) continue; // (its module, if any, unloads with it)
        const known = for (p.procs.items) |pn| {
            if (std.mem.eql(u8, pn, s.name)) break true;
        } else false;
        if (!known) try p.procs.append(b.gpa, try b.gpa.dupe(u8, s.name));
    }
    changed = changed or (!was and b.procs != null);
    if (notes.items.len > 0) try e.say(notes.items[0]);
    return changed or n > 0;
}

fn keyOf(root: []const u8, specs: []const packages.PackSpec) u64 {
    var w: std.hash.Wyhash = .init(7);
    w.update(root);
    for (specs) |s| w.update(s.name);
    w.update(&.{@intCast(specs.len & 0xff)});
    return w.final() | 1;
}

fn has(list: []const packages.PackSpec, name: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s.name, name)) return true;
    return false;
}
