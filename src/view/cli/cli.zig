//! `cli`: the headless mode of `schemify`: argv -> `--project` -> startup flags -> dev-verb gate ->
//! `edit`/`cmd` handed to the GUI mode -> user config and policy -> one verb's spine -> an exit
//! code (0 done, 1 the design was refused, 2 usage or I/O).
//!
//! One runtime branch picks the verb (`Verb`, a string map to an enum); every verb writes
//! its output to `Cli.out` and its diagnostics to `Cli.err`, which `main` flushes. Texts
//! live in `Cli.a`, the command's arena; the project and the config in `ctx.gpa`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const platform = @import("../../interactor/platform/platform.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");

pub const usage = @import("usage.zig");
pub const args = @import("args.zig");
pub const boot = @import("boot.zig");
pub const files = @import("files.zig");
pub const design = @import("design.zig");
pub const run_cmd = @import("run_cmd.zig");
pub const agent_stats = @import("agent_stats.zig");
pub const pack_cmd = @import("pack_cmd.zig");
pub const plugin_cmd = @import("plugin_cmd.zig");
pub const serve = @import("serve.zig");
const mcp_cmd = @import("mcp.zig");
const site_cmd = @import("site.zig");
const spines = @import("../../interactor/spines/spines.zig");
pub const headless = @import("headless.zig");

/// Exit code: done.
pub const OK: u8 = 0;
/// Exit code: the design was refused.
pub const DESIGN_ERROR: u8 = 1;
/// Exit code: bad arguments or an I/O failure.
pub const USAGE_ERROR: u8 = 2;

/// What every verb borrows: the process context, the command's arena, its working
/// directory, the two output streams and the startup flags.
pub const Cli = struct {
    /// Owns `project_override` once `--project` named one.
    ctx: platform.Context,
    a: Allocator,
    /// Absolute.
    cwd: []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    start: config.Startup = .user,
    /// The `dev-cli` feature: the dev verbs exist.
    dev: bool,
    /// This binary, which the `rpc` server runs for its CLI methods; null: none.
    exe: ?[]const u8 = null,
    /// The window's command line a verb ends in (`plugin preview`); null: it is done.
    window: ?[]const []const u8 = null,
    /// `schemify --version`'s number.
    version: []const u8,

    /// Prints `USAGE` (+ `DEV_USAGE` in a dev build) on stderr; returns `USAGE_ERROR`.
    pub fn usageError(c: *const Cli) !u8 {
        try c.err.writeAll(usage.USAGE);
        if (c.dev) try c.err.writeAll(usage.DEV_USAGE);
        return USAGE_ERROR;
    }

    /// `ctx` as the platform calls take it.
    pub fn context(c: *const Cli) *const platform.Context {
        assert(c.cwd.len > 0);
        return &c.ctx;
    }
};

/// What `run` decided: an exit code, or the GUI mode with its command line.
pub const Outcome = union(enum) {
    exit: u8,
    gui: Gui,
};

/// The editor's command line (`config.cli.GuiLaunch` words): the startup flags then the
/// words after `edit`.
const Gui = struct { argv: []const []const u8 };

/// The commands only a dev build has, refused by name in a release.
const DEV_COMMANDS = [_][]const u8{
    "netlist", "run", "tree", "annotate", "rpc", "agent-stats",
};

/// The headless spine over `argv` (without the program name). `gui`: the binary has a
/// window and `--headless` was not given, so no verb opens the editor.
pub fn run(c: *Cli, argv: []const []const u8, gui: bool) !Outcome {
    assert(c.cwd.len > 0);
    assert(c.cwd[0] == '/');
    var words = argv;
    if (words.len > 0 and std.mem.eql(u8, words[0], "--project")) {
        switch (try takeProject(c, words)) {
            .ok => |dir| c.ctx.project_override = dir,
            .err => |e| return .{ .exit = try refuse(c, e) },
        }
        words = words[2..];
    }
    const sp = switch (config.Startup.parse(words)) {
        .ok => |v| v,
        .err => |e| return .{ .exit = try refuse(c, e) },
    };
    c.start = sp[0];
    if (sp[1] == words.len) {
        if (gui) return .{ .gui = .{ .argv = words } };
        return .{ .exit = try c.usageError() };
    }
    const command = words[sp[1]];
    const rest = words[sp[1] + 1 ..];
    if (!c.dev and isDev(command)) {
        try c.err.print("schemify: `{s}` is not in this build (run it from the editor)\n", .{
            command,
        });
        return .{ .exit = USAGE_ERROR };
    }
    // The editor reads the config itself: it is not run twice.
    if (std.mem.eql(u8, command, "edit")) {
        return .{ .gui = .{ .argv = try guiArgv(c, rest) } };
    }
    // A project or a cell alone is one to edit.
    if (gui and VERBS.get(command) == null) {
        if (platform.fs.exists(c.ctx.io, try platform.paths.absolute(c.a, c.cwd, command))) {
            return .{ .gui = .{ .argv = try guiArgv(c, words[sp[1]..]) } };
        }
    }
    var cfg = try boot.load(c);
    defer cfg.deinit();
    if (try boot.impose(c, &cfg)) |e| {
        try c.err.print("schemify: {s}\n", .{e});
        return .{ .exit = USAGE_ERROR };
    }
    const code = try dispatch(c, &cfg, command, rest);
    assert(code <= USAGE_ERROR); // exit codes are 0, 1 or 2
    if (gui) if (c.window) |line| return .{ .gui = .{ .argv = line } };
    return .{ .exit = code };
}

// ---- private ----

const Verb = enum {
    fmt,
    merge_driver,
    diff,
    check,
    pack,
    plugin,
    netlist,
    tree,
    annotate,
    run,
    rpc,
    mcp,
    tools,
    site,
    agent_stats,
    panic_,
    help,
    version,
};

const VERBS = std.StaticStringMap(Verb).initComptime(.{
    .{ "fmt", .fmt },
    .{ "merge-driver", .merge_driver },
    .{ "diff", .diff },
    .{ "check", .check },
    .{ "pack", .pack },
    .{ "plugin", .plugin },
    .{ "netlist", .netlist },
    .{ "tree", .tree },
    .{ "annotate", .annotate },
    .{ "run", .run },
    .{ "rpc", .rpc },
    .{ "mcp", .mcp },
    .{ "-h", .help },
    .{ "--help", .help },
    .{ "help", .help },
    .{ "-V", .version },
    .{ "--version", .version },
    .{ "version", .version },
    .{ "tools", .tools },
    .{ "site", .site },
    .{ "__panic", .panic_ },
    .{ "agent-stats", .agent_stats },
});

/// Spine selection: the only branch on which work happens.
fn dispatch(c: *Cli, cfg: *config.Config, command: []const u8, rest: []const []const u8) !u8 {
    const verb = VERBS.get(command) orelse return unknown(c, command);
    assert(c.dev or !isDev(command));
    return switch (verb) {
        .fmt => files.fmt(c, rest),
        .merge_driver => files.mergeDriver(c, rest),
        .diff => files.diff(c, rest),
        .check => design.check(c, rest),
        .pack => if (rest.len > 0 and std.mem.eql(u8, rest[0], "mirror"))
            pack_cmd.mirror(c, cfg, rest[1..])
        else
            pack_cmd.pack(c, cfg, rest),
        .plugin => plugin_cmd.plugin(c, cfg, rest),
        .netlist => design.netlist(c, cfg, rest),
        .tree => design.tree(c, rest),
        .annotate => design.annotate(c, rest),
        .run => run_cmd.run(c, cfg, rest),
        .rpc => serve.rpc(c, rest),
        .mcp => mcp_cmd.mcp(c, rest),
        // Read-only: the rows and default verdicts, no rules file.
        .tools => toolcenter.listing.cli(c.a, rest, null, &.{}, c.out, c.err),
        .site => site_cmd.site(c, rest),
        .agent_stats => agent_stats.run(c, rest),
        // Dev only: proves the panic hook (a test-cli case); a release does not know the word.
        .panic_ => if (c.dev) {
            const msg = try std.mem.join(c.a, " ", rest);
            std.debug.panic("__panic: {s}", .{msg});
        } else unknown(c, command),
        .help => help(c),
        .version => {
            try c.out.print("schemify {s}\n", .{c.version});
            return OK;
        },
    };
}

fn unknown(c: *const Cli, command: []const u8) !u8 {
    try c.err.print("unknown command `{s}`\n{s}", .{ command, usage.USAGE });
    return USAGE_ERROR;
}

fn help(c: *const Cli) !u8 {
    try c.out.writeAll(usage.USAGE);
    if (c.dev) try c.out.writeAll(usage.DEV_USAGE);
    return OK;
}

fn isDev(command: []const u8) bool {
    for (DEV_COMMANDS) |d| if (std.mem.eql(u8, d, command)) return true;
    return false;
}

/// `--project <dir>`: the absolute directory, or the refusal.
fn takeProject(c: *const Cli, words: []const []const u8) !platform.Res([]const u8) {
    assert(std.mem.eql(u8, words[0], "--project"));
    if (words.len < 2) return .{ .err = "--project needs a directory" };
    const dir = try platform.paths.absolute(c.a, c.cwd, words[1]);
    if (try spines.project_file.find(c.ctx.io, c.a, dir) == null) {
        const why = "--project {s}: no schemify.lua";
        return .{ .err = try std.fmt.allocPrint(c.a, why, .{words[1]}) };
    }
    return .{ .ok = dir };
}

/// `schemify: <why>` and `USAGE` (no dev part), exit 2.
fn refuse(c: *const Cli, why: []const u8) !u8 {
    assert(why.len > 0);
    try c.err.print("schemify: {s}\n{s}", .{ why, usage.USAGE });
    return USAGE_ERROR;
}

/// The editor's argv: the startup flags, then `words`.
fn guiArgv(c: *const Cli, words: []const []const u8) ![]const []const u8 {
    var buf: [2][]const u8 = undefined;
    const flags = c.start.flags(&buf);
    const out = try c.a.alloc([]const u8, flags.len + words.len);
    @memcpy(out[0..flags.len], flags);
    @memcpy(out[flags.len..], words);
    assert(out.len >= words.len);
    return out;
}

test {
    std.testing.refAllDecls(@This());
    _ = args;
}
