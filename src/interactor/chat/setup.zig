//! What the chat reads from disk once, at the editor's start: the user config, the organisation's
//! policy, the person's tool rules, and in a new config directory the store file it starts with.
//!
//! I/O lives here, not in the chat's spine, so tests hand `chat.Chat` a `Setup` directly.
//! Texts live in the caller's arena.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const platform = @import("../platform/platform.zig");
const harness = @import("../harness/harness.zig");
const run = @import("../run/run.zig");
const packages = @import("../packages/packages.zig");
const plugin_files = @import("../store/plugin_files.zig");
const store_ops = @import("../store/store_ops.zig");

/// What the chat starts from.
// tidy: allow-fn(bool-heavy-struct) one row per app, never a table
pub const Setup = struct {
    /// The project directory, absolute.
    root: []const u8,
    /// This program's own path: the agent's program starts it for the tools.
    exe: []const u8 = "schemify",
    /// The organisation's policy allows the assistant.
    org_allows: bool = true,
    /// The loaded user config, if any (`Ports.config`).
    config: ?*config.Config = null,
    /// What it was loaded as, to load it again (`app/config_watch.zig`).
    start: config.Startup = .clean,
    build: config.options.Build = .release,
    /// What it asked for as it was read: words for the person, commands.
    asked: []const config.Request = &.{},
    config_dirs: [2][]const u8 = .{ "", "" },
    /// `Ports.skills_root`: the person's config directory, whatever file `-u` names.
    skills_root: []const u8 = "",
    /// The plugin host's function registry (`Ports.funcs`: `<prefix>.f(...)` of the plugins); null
    /// until the app runs a plugin host.
    funcs: @FieldType(harness.Ports, "funcs") = null,
    /// The package tool rows and the door to the plugins that run them (`Ports.dyn`,
    /// `Ports.plugin`), set with `funcs`.
    dyn: @FieldType(harness.Ports, "dyn") = null,
    plugin: @FieldType(harness.Ports, "plugin") = null,
    /// The loaded packages (`Ports.plugins`: name, version, skill for the agent's tools
    /// block); the app sets it with `pluginsOf`.
    plugins: @FieldType(harness.Ports, "plugins") = null,
    /// Where a package's files are (`Ports.package_dir`: a `runs python` tool's script).
    package_dir: @FieldType(harness.Ports, "package_dir") = null,
    /// The installed simulator wrappers (`Ports.sims`), set by the app.
    sims: @FieldType(harness.Ports, "sims") = &.{},
    /// The state directory ("" = none).
    state: []const u8 = "",
    /// The person's tool rules (`allow`/`ask`/`deny` lines) over the built-in gate.
    policy: @FieldType(harness.Harness, "policy") = .{},
    /// Dev builds: `SCHEMIFY_DEV_PROMPT`, sent as the person's first message once the chat
    /// opens, and `SCHEMIFY_DEV_LOG`, a file the shown transcript is rewritten to on every
    /// change, so a developer's agent starts and follows a GUI session ("" = off).
    dev_prompt: []const u8 = "",
    dev_log: []const u8 = "",
};

/// The door to `host`'s loaded packages (`Ports.plugins`): any host whose `packageList()`
/// answers rows with `name`, `version`, `skill`, `dir` and `tools` (the plugin host's `Bridge`).
pub fn pluginsOf(comptime Host: type, host: *Host) @FieldType(harness.Ports, "plugins") {
    const S = struct {
        fn list(ctx: *anyopaque, a: Allocator) Allocator.Error![]const harness.ports.Listed {
            const h: *Host = @ptrCast(@alignCast(ctx));
            const rows = h.packageList();
            const out = try a.alloc(harness.ports.Listed, rows.len);
            // The texts borrow the host's: the session open reads them before the next frame.
            for (out, rows) |*o, r| {
                o.* = .{
                    .name = r.name,
                    .version = r.version,
                    .skill = r.skill,
                    .dir = r.dir,
                    .tools = r.tools,
                };
            }
            assert(out.len == rows.len);
            return out;
        }
    };
    return .{ .ctx = host, .list = S.list };
}

/// The setup for the project at `root` from the user's files, the config being the one the
/// command line's startup flag names (`start`: `--clean`, `-u <file>`, else the user's
/// `init.lua`).
pub fn load(
    ctx: *const platform.Context,
    a: Allocator,
    root: []const u8,
    build: config.options.Build,
    start: config.Startup,
) !Setup {
    assert(std.fs.path.isAbsolute(root));
    const dev = build == .dev;
    var s: Setup = .{ .root = root, .start = start, .build = build };
    if (dev) {
        s.dev_prompt = ctx.environ.get("SCHEMIFY_DEV_PROMPT") orelse "";
        s.dev_log = ctx.environ.get("SCHEMIFY_DEV_LOG") orelse "";
    }
    const cfg = try a.create(config.Config);
    var asked: std.ArrayList(config.Request) = .empty;
    cfg.* = try loadConfig(ctx, a, build, start, &asked);
    s.asked = asked.items;
    try imposePolicy(ctx, a, build, cfg, POLICY_PATH);
    s.config = cfg;
    s.config_dirs = .{ cfg.root orelse "", root };
    if (start != .clean) switch (try config.dirs.stdpath(a, .config, platform.env.os, platform.env.dirEnv(ctx))) {
        .ok => |d| s.skills_root = d,
        .err => {},
    };
    const state_dir = try platform.env.stateDir(ctx, a);
    try loadPolicy(ctx, a, &s, state_dir orelse "");
    s.state = state_dir orelse "";
    return s;
}

/// The org, project and person rules files into `s.policy`, and the org's `agent off` into
/// `s.org_allows`; a bad line is a warning and inert.
fn loadPolicy(ctx: *const platform.Context, a: Allocator, s: *Setup, state: []const u8) !void {
    var notes: std.ArrayList([]const u8) = .empty;
    s.policy = try harness.rules.load(ctx.io, a, s.root, state, POLICY_PATH, &notes);
    s.org_allows = harness.rules.orgAllows(&s.policy);
    for (notes.items) |n| std.log.warn("tool rules: {s}", .{n});
}

/// The organisation's policy file of this system.
pub const POLICY_PATH = switch (builtin.os.tag) {
    .macos => config.policy.PATH_MACOS,
    .windows => config.policy.PATH_WINDOWS,
    else => config.policy.PATH_UNIX,
};

/// Lays the organisation's policy file at `path` over `cfg`; no file: nothing. A file that does not
/// read or parse stops the app: the line it could not read may be the one that denies. The policy's
/// strings live in `a`.
pub fn imposePolicy(
    ctx: *const platform.Context,
    a: Allocator,
    build: config.options.Build,
    cfg: *config.Config,
    path: []const u8,
) !void {
    assert(path.len > 0);
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .limited(1 << 20)) catch |e|
        switch (e) {
            error.FileNotFound => return,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.warn("{s}: {s}", .{ path, platform.osText(e) });
                return error.BadPolicy;
            },
        };
    const p = switch (try config.policy.Policy.parse(a, text, build)) {
        .ok => |p| p,
        .err => |why| {
            std.log.warn("{s}: {s}", .{ path, why });
            return error.BadPolicy;
        },
    };
    var notes: std.ArrayList([]const u8) = .empty;
    try cfg.impose(p, a, &notes);
    for (notes.items) |n| std.log.warn("{s}", .{n});
}

/// The config `start` names, run: nothing for `--clean`; the `-u` file with its directory as the
/// root; else the user's `init.lua`. Its `lua/` modules are not read yet, but the root's
/// `lua/settings.lua`, `lua/tools.lua`, plugin files and `lua/layouts.lua` are (as the CLI's
/// boot reads them).
// ponytail: the init file only; the CLI's boot reads `<root>/lua/` too (move it to the
// config interactor when the GUI needs `require`).
pub fn loadConfig(
    ctx: *const platform.Context,
    a: Allocator,
    build: config.options.Build,
    start: config.Startup,
    reqs: *std.ArrayList(config.Request),
) !config.Config {
    assert(ctx.environ.count() < 1 << 20);
    const env: config.Env = .{
        .home = ctx.environ.get("HOME"),
        .userprofile = ctx.environ.get("USERPROFILE"),
        .build = build,
    };
    const where = platform.env.dirEnv(ctx);
    const dir, const init = switch (start) {
        .clean => return config.Config.load(ctx.gpa, .clean, &.{}, env, a, reqs),
        .file => |f| .{ std.fs.path.dirname(f) orelse ".", f },
        .user => switch (try config.dirs.stdpath(a, .config, platform.env.os, where)) {
            .ok => |d| .{ d, try std.fs.path.join(a, &.{ d, "init.lua" }) },
            .err => return config.Config.load(ctx.gpa, .clean, &.{}, env, a, reqs),
        },
    };
    try firstRun(ctx, a, dir);
    const named = if (start == .file) init else null;
    const src = try platform.config_files.sources(ctx.io, a, dir, init, named);
    return config.Config.load(ctx.gpa, start, &src, env, a, reqs);
}

/// Built-ins a config directory starts with.
const FIRST_RUN = [_][]const u8{ "gmid", "secular" };

/// Writes the plugin files of a config directory that has none, for the `FIRST_RUN` built-ins and
/// the grants their manifests ask for. In files, not in the loader: the Marketplace, hot reload and
/// the CLI read them too, and a built-in the person turns off, or takes out, stays so.
/// An organisation's policy still drops what it does not allow. A directory that cannot be
/// written starts without them.
fn firstRun(ctx: *const platform.Context, a: Allocator, dir: []const u8) !void {
    assert(dir.len > 0);
    const path = try std.fs.path.join(a, &.{ dir, config.store.DIR });
    const before = try std.fs.path.join(a, &.{ dir, config.store.FILE });
    if (platform.fs.isDir(ctx.io, path) or platform.fs.exists(ctx.io, before)) return;
    var file: config.store.StoreFile = .{};
    for (FIRST_RUN) |name| {
        const b = packages.builtin.byName(name).?;
        try file.specs.append(a, .{
            .name = name,
            .source = .{ .builtin = name },
            .grant = b.requested,
            .fuel = b.fuel,
        });
    }
    if (try plugin_files.save(ctx, a, dir, &file)) |why| {
        std.log.warn("{s}: {s}", .{ path, why });
    }
}
