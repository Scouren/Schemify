//! User and project packages: the `schemify.pack.add` specs become packages under `<pack>/<name>`,
//! pinned in `schemify-pack.lock`, and for the plugin host where each module is and which grants it
//! gets (`locate`).
//!
//! Fetching runs `git` and `curl` as child processes (`git.zig`, `platform.http`), each with a
//! timeout; packages are prebuilt wasm, so nothing here builds or runs package code. The seven
//! embedded built-ins are ordinary packages here: their table stays (`builtin.zig`) as a redirect
//! and a pin, and none is on by default.
//!
//! Memory: every call takes `a`, an arena for one command; every text, row and report line lives in
//! it and nothing is freed here. Failure: an expected failure is a text; only `error.OutOfMemory`
//! is a Zig error. Data: ≤ `PACKS_MAX` specs per call, processed in spec order.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
pub const platform = @import("../platform/platform.zig");
pub const config = @import("../../entity/config/config.zig");

pub const Context = platform.Context;
pub const Res = platform.Res;
pub const PackSpec = config.table.PackSpec;
pub const Source = config.table.Source;

pub const builtin = @import("builtin.zig");
pub const locate_mod = @import("locate.zig");
pub const file = @import("file.zig");
pub const packDir = @import("file_pack.zig").packDir;
pub const git = @import("git.zig");
pub const lock = @import("lock.zig");
pub const install = @import("install.zig");
pub const commands = @import("commands.zig");
pub const outdated_mod = @import("outdated.zig");
pub const probe = @import("probe.zig");
pub const bundle = @import("bundle.zig");
pub const skills = @import("skills.zig");

pub const Builtin = builtin.Builtin;
pub const builtins = builtin.TABLE;
pub const builtinOf = builtin.builtinOf;
pub const Installed = locate_mod.Installed;
pub const locate = locate_mod.locate;
pub const installed = locate_mod.installed;
pub const manifest = locate_mod.manifest;
pub const sync = install.sync;
pub const update = install.update;
pub const restore = install.restore;
pub const clean = commands.clean;
pub const status = commands.status;
pub const list = commands.list;
pub const Outdated = outdated_mod.Outdated;
pub const outdated = outdated_mod.outdated;
pub const Probe = probe.Probe;
pub const probeGit = probe.probeGit;
pub const probeFile = probe.probeFile;

/// A package's kind: its lockfile type word. A theme locks as `plugin`; a directory holding
/// `simulator.records` or `layout.records` is a wrapper.
pub const Kind = enum {
    plugin,
    simulator,
    layout,

    /// The lockfile type word.
    pub fn word(k: Kind) []const u8 {
        return @tagName(k);
    }
};
/// The grant a simulator wrapper requests: it runs Python for the deck.
pub const RUN_PYTHON = "run_python";
/// The grant a layout wrapper requests: it runs the tools its records name.
pub const RUN_TOOLS = "run_tools";
pub const sheets = @import("sheets.zig");
const wrappers_mod = @import("wrappers.zig");
pub const wrappers = wrappers_mod.wrappers;

/// The lockfile name, next to the init file or at the project root.
pub const LOCKFILE = "schemify-pack.lock";
/// The package manifest inside a package directory (one `plugin` or `theme` record), where it has
/// no `config/plugin.lua` (`sheets.zig`).
pub const MANIFEST = sheets.PROJECT;
/// Most specs one call takes (the config refuses more).
pub const PACKS_MAX = 128;

/// Where packages and their lockfile live. Texts borrowed from the caller.
pub const Paths = struct {
    /// One directory per `git`/`url`/`file` package.
    pack: []const u8,
    /// The lockfile.
    lock: []const u8,
    /// The git that fetches `git` packages (the program table's row).
    git: []const u8,

    /// The project's packages: `<root>/.schemify/pack`, pinned in `<root>/schemify-pack.lock`
    /// (committed with the project).
    pub fn project(a: Allocator, root: []const u8, git_prog: []const u8) Allocator.Error!Paths {
        assert(root.len > 0);
        assert(git_prog.len > 0);
        const p: Paths = .{
            .pack = try std.fs.path.join(a, &.{ root, ".schemify", "pack" }),
            .lock = try std.fs.path.join(a, &.{ root, LOCKFILE }),
            .git = git_prog,
        };
        assert(std.mem.startsWith(u8, p.pack, root));
        assert(std.mem.startsWith(u8, p.lock, root));
        return p;
    }

    /// The user's packages: `<data>/pack`, pinned in `<config root>/schemify-pack.lock`. No config
    /// root (`--clean`) is the refusal text.
    pub fn user(
        a: Allocator,
        config_root: ?[]const u8,
        data: []const u8,
        git_prog: []const u8,
    ) Allocator.Error!Res(Paths) {
        assert(data.len > 0);
        assert(git_prog.len > 0);
        const root = config_root orelse
            return .{ .err = "no user config (--clean, or no config directory)" };
        return .{ .ok = .{
            .pack = try std.fs.path.join(a, &.{ data, "pack" }),
            .lock = try std.fs.path.join(a, &.{ root, LOCKFILE }),
            .git = git_prog,
        } };
    }
};

/// What a command did: `<name>: <what>` or `<name>: error: <what>` lines in spec order,
/// and how many failed (exit 1 when > 0). Invariant: `failed <= lines.len`.
pub const Report = struct {
    lines: std.ArrayList([]const u8) = .empty,
    failed: u32 = 0,

    /// Adds `<name>: <what>`.
    pub fn ok(r: *Report, a: Allocator, name: []const u8, what: []const u8) Allocator.Error!void {
        try r.lines.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ name, what }));
        assert(r.failed <= r.lines.items.len);
    }

    /// Adds `<name>: error: <what>` and counts the failure.
    pub fn fail(r: *Report, a: Allocator, name: []const u8, what: []const u8) Allocator.Error!void {
        assert(name.len > 0);
        try r.lines.append(a, try std.fmt.allocPrint(a, "{s}: error: {s}", .{ name, what }));
        r.failed += 1;
        assert(r.failed <= r.lines.items.len);
    }
};

/// The lowercase hex sha256 of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    const h = std.fmt.bytesToHex(d, .lower);
    assert(h.len == 64);
    return h;
}

/// The first 12 characters of a commit or content hash, for report lines.
pub fn short(hash: []const u8) []const u8 {
    const s = hash[0..@min(hash.len, 12)];
    assert(s.len <= 12);
    assert(std.mem.startsWith(u8, hash, s));
    return s;
}

/// A spec the package manager answers from the built-in table: a `builtin` source (known
/// or not), or a first-party `src` with no rev. Nothing to fetch, lock or clean.
pub fn isBuiltin(spec: *const PackSpec) bool {
    assert(spec.name.len > 0);
    const yes = spec.source == .builtin or builtinOf(spec) != null;
    assert(!yes or spec.source == .builtin or spec.source == .git);
    return yes;
}

/// `git` → `git`, … : the lockfile `kind` word of a source.
pub fn word(s: Source) []const u8 {
    const w = s.word();
    assert(w.len >= 3);
    return w;
}

test {
    // Importing `config` links its C Lua, whose callbacks live in `Config.load`'s files.
    _ = &config.Config.load;
    _ = @import("test_pack.zig");
    _ = @import("test_builtin.zig");
    _ = @import("test_private.zig");
    _ = @import("test_edges.zig");
    _ = @import("test_wrappers.zig");
}
