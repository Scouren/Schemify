//! The package commands that are not the store overlay's own: `tools.package_status` shows the user
//! packages' state (`schemify pack status`) in a text tab; `pkg.pick` opens the store overlay on a
//! Layout pane tool's page, `pkg.way` sets the install-mode card, `pkg.lua` hands the file the
//! page's Lua shows to the person's editor. The pack status reads the lockfile and each package's
//! module through the platform context the app lends (`sim_cmd.attach`), as the changelog reads
//! file times; without one it says so. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const commands = @import("../../entity/commands/cmd.zig");
const packages = @import("../packages/packages.zig");
const platform = @import("../platform/platform.zig");
const store = @import("../../entity/store/store.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const text_tab = @import("text_tab.zig");
const store_cmd = @import("store_cmd.zig");
const project_file = @import("../spines/project_file.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// One `pkg.*` command (the family `packages`, bar `pkg.check`, which is the store's);
/// `node` is the clicked node's id, else a script names it in `arg`.
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(cmd != .pkg_check);
    const at = if (node.len == 0) std.mem.trim(u8, arg, " \t\r\n") else node;
    return switch (cmd) {
        .pkg_pick => pick(e, at),
        .pkg_way => way(e, at),
        .pkg_lua => editLua(e),
        else => unreachable, // `pkg.use_sim` is `use_sim`'s
    };
}

/// `layout.tool.<kind>`: the store overlay on that program's page (Layout and sign-off
/// programs on the Layout tab, the rest on Simulators).
fn pick(e: *Editor, at: []const u8) Allocator.Error!bool {
    const word = std.mem.cutPrefix(u8, at, "layout.tool.") orelse return false;
    const kind = config.table.SimKind.parse(word) orelse return false;
    const tab: store.view.Tab = switch (config.programs.program(kind).group) {
        .layout, .signoff => .layout,
        else => .sim,
    };
    const arg = try std.fmt.allocPrint(e.frame.allocator(), "{s}:{s}", .{ tab.word(), word });
    return store_cmd.run(e, .store, arg, "");
}

/// `store.mode.<dl|local|ssh|root>`: the install mode Save and Probe use.
fn way(e: *Editor, at: []const u8) Allocator.Error!bool {
    const rest = std.mem.cutPrefix(u8, at, "store.mode.") orelse return false;
    const word = rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse rest.len];
    const w: store.view.Way = if (std.mem.eql(u8, word, "dl"))
        .download
    else if (std.mem.eql(u8, word, "local") or std.mem.eql(u8, word, "root"))
        .existing
    else if (std.mem.eql(u8, word, "ssh"))
        .remote
    else
        return false;
    if (e.dialogs.open != .store) return false;
    e.store.view.way = w;
    e.flags.ui_stale = true;
    return true;
}

/// Edit Lua: the file the page's Lua shows (the project file or `pdks.remote` of the
/// project on a PDK page, the plugin's own on a plugin or theme page, else `lua/tools.lua`),
/// handed to the system's opener. A missing tools file is written first.
fn editLua(e: *Editor) Allocator.Error!bool {
    if (e.dialogs.open != .store) return false;
    assert(e.dialogs.open == .store);
    const a = e.frame.allocator();
    const v = e.store.view;
    const root: ?[]const u8 = if (e.cfg) |c| c.root else null;
    const file: ?[]const u8 = switch (v.tab) {
        .pdk => switch (v.way) {
            .download => if (e.sim.ctx) |c|
                try project_file.find(c.io, a, e.session.root) orelse
                    try std.fs.path.join(a, &.{ e.session.root, project_file.FILE })
            else
                null,
            .remote => try std.fs.path.join(a, &.{ e.session.root, "pdks.remote" }),
            .existing => null,
        },
        .plugin, .theme, .pack => blk: {
            const it = e.store.picked() orelse break :blk try inRoot(a, root, config.store.DIR);
            const said = if (e.cfg) |c| c.store.fileOf(it.name) else null;
            break :blk try inRoot(a, root, said orelse config.store.DIR);
        },
        .sim, .layout => try inRoot(a, root, config.tools.FILE),
    };
    const path = file orelse return say(e, "Edit Lua: no config directory");
    const ctx = e.sim.ctx orelse return say(e, "Edit Lua: no platform context");
    var present = platform.fs.exists(ctx.io, path);
    if (!present and std.mem.endsWith(u8, path, config.tools.FILE)) {
        try writeTools(e, a, path);
        present = true;
    }
    if (!present) return sayf(e, "Edit Lua: {s} does not exist yet: Save writes it", .{path});
    try e.out.urls.append(e.gpa, try std.fmt.allocPrint(e.gpa, "file://{s}", .{path}));
    return sayf(e, "opened {s}", .{path});
}

fn inRoot(a: Allocator, root: ?[]const u8, file: []const u8) Allocator.Error!?[]const u8 {
    const r = root orelse return null;
    return try std.fs.path.join(a, &.{ r, file });
}

/// The user's tools file as the config holds it, queued for the writer.
// ponytail: the opener may start before the writer lands the file; Edit Lua again then.
fn writeTools(e: *Editor, a: Allocator, path: []const u8) Allocator.Error!void {
    var text: std.ArrayList(u8) = .empty;
    const cfg = e.cfg orelse return;
    cfg.tools.write(a, &text) catch return error.OutOfMemory;
    try saving.write(e, path, text.items);
}

fn say(e: *Editor, msg: []const u8) Allocator.Error!bool {
    try e.say(msg);
    return true;
}

fn sayf(e: *Editor, comptime fmt: []const u8, args: anytype) Allocator.Error!bool {
    try e.sayf(fmt, args);
    return true;
}

/// `config.programs.onPath`'s probe over the process's `PATH`.
const PathProbe = struct {
    ctx: *const platform.Context,

    /// Whether program `name` is on `PATH`.
    pub fn found(p: PathProbe, name: []const u8) bool {
        assert(name.len > 0);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const hit = platform.process.onPath(p.ctx.io, &buf, name, p.ctx.environ.get("PATH"));
        return hit.ptr != name.ptr;
    }
};

/// Tools → Package status: one line per `schemify.pack.add` spec in a text tab titled
/// `packages`, and how many are missing or broken.
pub fn status(e: *Editor) Allocator.Error!bool {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try statusText(e, a);
    assert(std.mem.endsWith(u8, body, "\n"));
    try text_tab.show(e, "packages", "packages", body);
    return true;
}

fn statusText(e: *Editor, a: Allocator) Allocator.Error![]const u8 {
    const cfg = e.cfg orelse return refused(a, "no user config (--clean, or no config directory)");
    const ctx = e.sim.ctx orelse return refused(a, "no platform context");
    const env = platform.env.dirEnv(ctx);
    const data = switch (try config.dirs.stdpath(a, .data, platform.env.os, env)) {
        .ok => |d| d,
        .err => |m| return refused(a, m),
    };
    const git = config.programs.here(&cfg.table, .git, PathProbe{ .ctx = ctx });
    const paths = switch (try packages.Paths.user(a, cfg.root, data, git)) {
        .ok => |p| p,
        .err => |m| return refused(a, m),
    };
    const specs = cfg.table.packs.items;
    if (specs.len == 0) return "no user packages (`schemify.pack.add` in init.lua)\n";
    const report = try packages.status(ctx, a, specs, &paths);
    var out: std.ArrayList(u8) = .empty;
    for (report.lines.items) |l| try out.print(a, "{s}\n", .{l});
    if (report.failed > 0) try out.print(
        a,
        "\n{d} package(s) missing or broken: run `schemify pack sync`\n",
        .{report.failed},
    );
    assert(out.items.len > 0);
    return out.items;
}

fn refused(a: Allocator, why: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "user packages: {s}\n", .{why});
}
