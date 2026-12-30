//! The store overlay's listing: the session's catalogue, init.lua's specs, the store file and the
//! installed programs → the rows the editor lists (`items`, `note`, `preview`), rebuilt whole. Free
//! functions over the session.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const store_ops = @import("store_ops.zig");
const packages = @import("../packages/packages.zig");
const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const overlay = @import("overlay.zig");
const installs = @import("installs.zig");
const page_jobs = @import("page_jobs.zig");
const private = @import("private.zig");

const Session = overlay.Session;
const Editor = editor.Editor;
const PackSpec = config.table.PackSpec;
const StoreFile = config.store.StoreFile;
const items = store.items;

/// Rebuilds the items from the catalogue, init.lua's specs and the store file.
pub fn rebuild(s: *Session, e: *Editor) Allocator.Error!void {
    _ = s.items_arena.reset(.retain_capacity);
    const a = s.items_arena.allocator();
    var packs: std.ArrayList(items.Pack) = .empty;
    for ([_][]const PackSpec{ s.setup.hand, s.file.specs.items }, 0..) |list, from_file| {
        for (list) |*p| {
            if (from_file == 1 and handHas(s.setup.hand, p.name)) continue; // init.lua wins
            var pack = try packOf(a, p);
            if (from_file == 1) if (try private.fromLine(a, p)) |line| {
                pack.have = .{ .store = store_ops.shownVersion(p) orelse "-" };
                pack.private = line;
                pack.from = if (p.source == .git) p.source.git.url else "";
                pack.bundle = p.bundle;
            };
            try packs.append(a, pack);
        }
    }
    try programPacks(s, a, &packs);
    var off: std.ArrayList([]const u8) = .empty;
    try off.appendSlice(a, s.setup.off);
    try off.appendSlice(a, s.file.off.items);
    const builtins = try a.alloc(items.Builtin, s.pages.len);
    for (builtins, s.pages) |*b, *x| b.* = .{
        .name = x.name,
        .summary = x.summary,
        .version = x.version,
        .icon = x.icon,
        .categories = x.categories,
        .asks = x.asks,
    };
    if (s.shown_icons == null) e.store.icons = s.page_icons;
    var bundles: std.ArrayList(items.Bundle) = .empty;
    for (s.file.bundles.items) |b| try bundles.append(a, try bundleOf(a, &s.file, b));
    e.store.items = try items.items(a, .{
        .bundles = bundles.items,
        .updates = if (s.shown_tags) |j| j.out else &.{},
        .index = s.catalogue(),
        .packs = packs.items,
        .bundled = &.{ "modern", "xschem" },
        .off = off.items,
        .builtins = builtins,
    });
    const index = s.liveIndex() != null;
    e.store.list = if (s.preview != null) .preview else if (index) .index else .here;
    e.store.note = s.note.items;
    if (s.catalogue()) |x| if (x != s.icons_of) try page_jobs.startIcons(s, x);
    e.flags.ui_stale = true;
    assert(e.store.items.len <= items.ITEMS_MAX);
}

// ---- private ----

/// The installed programs the index lists, as store installs (their version).
fn programPacks(s: *Session, a: Allocator, packs: *std.ArrayList(items.Pack)) Allocator.Error!void {
    const x = s.catalogue() orelse return;
    const root = (try platform.toolpath.root(&s.ctx, a)) orelse return;
    for (try platform.toolpath.installed(&s.ctx, a, root)) |t| {
        const en = x.entry(t.name) orelse continue;
        if (!installs.isProgram(en)) continue;
        try packs.append(a, .{ .name = t.name, .have = .{ .store = t.version } });
    }
}

fn handHas(hand: []const PackSpec, name: []const u8) bool {
    for (hand) |p| if (std.mem.eql(u8, p.name, name)) return true;
    return false;
}

/// How a spec shows in the listing.
fn packOf(a: Allocator, p: *const PackSpec) Allocator.Error!items.Pack {
    const b = packages.builtinOf(p);
    const have: items.Have = if (store_ops.versionOf(p)) |v|
        .{ .store = v }
    else if (b != null) .{ .builtin = true } else .{ .hand = @tagName(p.source) };
    return .{
        .name = p.name,
        .have = have,
        .builtin = if (b) |x| x.name else null,
        .granted = if (b) |x| try x.granted(a, p) else p.grant,
        .project = p.project,
    };
}

/// Bundle `b`'s row of the listing: its members, each with its version, source and grants.
fn bundleOf(
    a: Allocator,
    file: *const StoreFile,
    b: config.store.Bundled,
) Allocator.Error!items.Bundle {
    assert(file.bundles.items.len > 0);
    var n: usize = 0;
    var note: std.ArrayList(u8) = .empty;
    try note.print(a, "Bundle {s} {s} from {s}", .{ b.name, b.version, b.from });
    for (file.specs.items) |*p| {
        if (p.bundle == null or !std.mem.eql(u8, p.bundle.?, b.name)) continue;
        n += 1;
        const shown = store_ops.shownVersion(p) orelse "-";
        try note.print(a, "\n{s} {s} ({s}): ", .{ p.name, shown, p.source.word() });
        if (p.grant.len == 0) try note.appendSlice(a, "no permissions");
        for (p.grant, 0..) |g, i| try note.print(a, "{s}{s}", .{ if (i > 0) ", " else "", g });
    }
    return .{
        .name = b.name,
        .version = b.version,
        .from = b.from,
        .summary = try std.fmt.allocPrint(a, "Bundle of {d} plugins from {s}", .{ n, b.from }),
        .note = note.items,
    };
}
