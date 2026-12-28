//! What a model-written or package script runs inside: the clean environment, the resource limits,
//! and the OS sandbox where there is one. Shared helper: any child that runs code the person did
//! not write takes its environment and policy from here, so there is one list of what such code may
//! see.
//!
//! Linux only: Landlock (files; TCP from kernel 6.7) plus `PR_SET_NO_NEW_PRIVS`, applied by
//! `sandbox_launcher.py` inside the child, because `std.process.spawn` has no hook between
//! fork and exec and the app is not yet its own `--sandbox-exec` launcher. `available` asks
//! the kernel; where it says no (macOS, Windows, a kernel without Landlock) the caller runs
//! only on the person's explicit `ask-unsandboxed`.
//!
//! ponytail: no seccomp filter, so on a kernel before 6.7 the network is not denied, and UDP and
//! Unix sockets are not denied on any kernel; macOS `sandbox_init` and the Windows AppContainer are
//! not written. Upgrade path: the `--sandbox-exec` mode of tools.md

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

/// The launcher the child runs: `python3 -I <this file> request.json result.json`.
pub const LAUNCHER = @embedFile("sandbox_launcher.py");

/// What the script may read (and execute): the interpreter, its libraries and the nix store.
pub const READ_ONLY: []const []const u8 = &.{
    "/usr",           "/lib",         "/lib64",    "/bin", "/sbin", "/nix", "/etc/ld.so.cache",
    "/etc/localtime", "/dev/urandom", "/dev/zero",
};
/// What it may also write besides its operation directory.
pub const DEVICES: []const []const u8 = &.{"/dev/null"};

/// The limits `RLIMIT_*` carry into the child. The CPU limit is the call's timeout.
pub const Limits = struct {
    /// Address space.
    memory: u64 = 2 << 30,
    /// Largest file the script may write (its stdout and stderr files too).
    file: u64 = 64 << 20,
    open_files: u32 = 256,
};

/// The Landlock ABI version the kernel offers, 0 when there is none (or not Linux).
fn landlockAbi() u32 {
    if (builtin.os.tag != .linux) return 0;
    const rc = linux.syscall3(.landlock_create_ruleset, 0, 0, 1); // LANDLOCK_CREATE_RULESET_VERSION
    if (linux.errno(rc) != .SUCCESS) return 0;
    assert(rc < 64);
    return @intCast(rc);
}

/// Whether files can be confined (every ABI does that).
pub fn available() bool {
    return landlockAbi() >= 1;
}

/// Whether TCP is denied too (ABI 4, kernel 6.7).
pub fn tcpDenied() bool {
    return landlockAbi() >= 4;
}

/// The whole environment of such a child: a minimal `PATH`, `HOME` the operation directory,
/// `LANG`, a fixed hash seed, no bytecode files, and `PYTHONPATH` when `pythonpath` is set.
/// No proxy variables, no tokens, nothing inherited. Free it with `deinit`.
pub fn cleanEnv(
    gpa: Allocator,
    home: []const u8,
    pythonpath: []const u8,
) Allocator.Error!std.process.Environ.Map {
    assert(home.len > 0);
    var m: std.process.Environ.Map = .init(gpa);
    errdefer m.deinit();
    try m.put("PATH", "/usr/bin:/bin");
    try m.put("HOME", home);
    try m.put("LANG", "C.UTF-8");
    try m.put("PYTHONHASHSEED", "0");
    try m.put("PYTHONDONTWRITEBYTECODE", "1");
    if (pythonpath.len > 0) try m.put("PYTHONPATH", pythonpath);
    assert(m.count() >= 5);
    return m;
}

/// The limits of a warm package child (`plugin/process`): no CPU limit to speak of, since it
/// lives as long as the project, and room for a simulator's output files.
const CHILD_LIMITS: Limits = .{ .memory = 16 << 30, .file = 4 << 30, .open_files = 1024 };
const CHILD_CPU_S: u64 = 1 << 31;

/// What a warm package child may touch besides `READ_ONLY` and `DEVICES`: directories it may
/// read (and execute), directories it may also write, and whether TCP stays open (`network`).
/// A `rw` path is a real one: one with a symlink in it is left out.
pub const Policy = struct {
    ro: []const []const u8,
    rw: []const []const u8,
    net: bool = false,
};

/// What every warm child reads besides `READ_ONLY`: the memory and CPU facts a simulator asks
/// for (ngspice reads /proc/meminfo).
const CHILD_RO: []const []const u8 = &.{ "/proc/meminfo", "/proc/cpuinfo" };
/// Where every warm child makes temporary files (`tmpfile()` ignores `TMPDIR`). ponytail: its files
/// are readable by name (never listed), the other processes' of this user too; upgrade = a private
/// /tmp in a mount namespace.
const CHILD_TMP: []const []const u8 = &.{"/tmp"};

/// The argv that confines `argv` under `policy` and then executes it: `python -I -c
/// <LAUNCHER> <request>`, the launcher's exec mode (limits, Landlock required, `execvp`).
/// `python` is an absolute interpreter path. Texts in `a`.
pub fn execArgv(
    a: Allocator,
    python: []const u8,
    argv: []const []const u8,
    policy: Policy,
) Allocator.Error![]const []const u8 {
    assert(argv.len > 0);
    assert(python.len > 0);
    const lim = CHILD_LIMITS;
    const ro = try std.mem.concat(a, []const u8, &.{ READ_ONLY, CHILD_RO, policy.ro });
    const rw = try std.mem.concat(a, []const u8, &.{ DEVICES, policy.rw });
    const request = try std.json.Stringify.valueAlloc(a, .{
        .exec = argv,
        .sandbox = "require",
        .path = &[_][]const u8{},
        .ro = ro,
        .rw = rw,
        .tmp = CHILD_TMP,
        .net = policy.net,
        .strict = true,
        .as = lim.memory,
        .cpu_s = CHILD_CPU_S,
        .fsize = lim.file,
        .nofile = lim.open_files,
    }, .{});
    const out = try a.alloc([]const u8, 5);
    out[0..5].* = .{ python, "-I", "-c", LAUNCHER, request };
    return out;
}

test "the clean environment holds only what the runner names" {
    var m = try cleanEnv(std.testing.allocator, "/ops/1", "/opt/py");
    defer m.deinit();
    try std.testing.expectEqual(@as(u32, 6), m.count());
    try std.testing.expectEqualStrings("/ops/1", m.get("HOME").?);
    try std.testing.expectEqualStrings("/opt/py", m.get("PYTHONPATH").?);
    try std.testing.expect(m.get("HTTPS_PROXY") == null);
    var none = try cleanEnv(std.testing.allocator, "/ops/1", "");
    defer none.deinit();
    try std.testing.expectEqual(@as(u32, 5), none.count());
}

test "the sandbox probe agrees with itself" {
    try std.testing.expectEqual(landlockAbi() >= 1, available());
    try std.testing.expect(!tcpDenied() or available());
    try std.testing.expect(LAUNCHER.len > 0);
}

test "a warm child's argv execs it through the launcher with its paths" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const argv = try execArgv(arena.allocator(), "/py/python3", &.{ "python3", "plugin.py" }, .{
        .ro = &.{"/pkg"},
        .rw = &.{"/proj/.schemify/plugins/x"},
    });
    try std.testing.expectEqualStrings("-c", argv[2]);
    const req = argv[4];
    const exec = "\"exec\":[\"python3\",\"plugin.py\"]";
    try std.testing.expect(std.mem.indexOf(u8, req, exec) != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"/pkg\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"net\":false") != null);
}
