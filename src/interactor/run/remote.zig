//! A job on another machine: a job directory and its simulator command line in; out, the `ssh`
//! child that runs them on the host, fed the ustar stream of the directory on its stdin. The runner
//! polls, times out and reaps it like a local simulator.
//!
//! On the host the job is one `sh -c` line (so a csh login shell runs it too): a fresh
//! `mktemp -d` directory, the stream unpacked there, the simulator run with stdout joined to
//! stderr (both back into `stderr.log`), the raw file (else every waveform file) written to
//! ssh's stdout (`out.raw`) after an exit 0 only, the directory removed, and the exit status
//! returned (255 as 254: ssh keeps 255 for its own failures). The host needs `sh`, `mktemp`,
//! `tar`, `cat`, `rm` and the simulator. Text in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const process = @import("process.zig");

const L = run_entity.limits;
const Res = platform.Res;

/// The job directory's tar stream, removed when the job ends.
const UPLOAD = "upload.tar";
/// Never prompt, no tty, no X11/agent/port forwarding, a dead link noticed within a minute.
pub const SSH_OPTS = [_][]const u8{
    "-T",
    "-x",
    "-a",
    "-o",
    "BatchMode=yes",
    "-o",
    "ConnectTimeout=10",
    "-o",
    "ServerAliveInterval=15",
    "-o",
    "ServerAliveCountMax=4",
    "-o",
    "ClearAllForwardings=yes",
};
/// Most files and directories one job directory uploads.
const FILES_MAX = 4096;
const BLOCK = 512;
/// The ustar name field, and the prefix field a longer name continues in.
pub const NAME_MAX = 100;
const PREFIX_MAX = 155;

/// One remote simulator start: `argv` (with the `sim` row's `env`) of job directory `dir`
/// on `host` through the ssh client `ssh`.
pub const Call = struct {
    ssh: []const u8,
    host: []const u8,
    dir: []const u8,
    argv: []const []const u8,
    env: []const [2][]const u8,
    timeout_ms: u64,
    /// The job has compiled Verilog-A (`.osdi`, each beside its `.va`), built on this machine.
    osdi: bool = false,
};

/// Starts call `c`: the directory minus the runner's files goes up as `upload.tar` on
/// stdin, the raw file comes back on stdout into `out.raw`, the whole output into `err`
/// (`stderr.log`, closed here). The failure text when the upload or a file cannot be made
/// or ssh does not start.
pub fn spawn(io: Io, a: Allocator, c: Call, err: Io.File) !Res(process.Process) {
    const dir = c.dir;
    assert(c.argv.len > 0);
    assert(dir.len > 0);
    const cwd = Io.Dir.cwd();
    var closed = false;
    defer if (!closed) err.close(io);
    const skip = [_][]const u8{ L.STDOUT, L.STDERR, L.COMMAND, L.RAW, UPLOAD };
    const tar = switch (try ustar(io, a, dir, &skip)) {
        .ok => |b| b,
        .err => |m| return .{ .err = m },
    };
    const upload = try std.fs.path.join(a, &.{ dir, UPLOAD });
    cwd.writeFile(io, .{ .sub_path = upload, .data = tar }) catch |e|
        return .{ .err = try platform.fail(a, "cannot create " ++ UPLOAD, e) };
    const in = cwd.openFile(io, upload, .{}) catch |e|
        return .{ .err = try platform.fail(a, "cannot read " ++ UPLOAD, e) };
    const raw = cwd.createFile(io, try std.fs.path.join(a, &.{ dir, L.RAW }), .{}) catch |e| {
        in.close(io);
        return .{ .err = try platform.fail(a, "cannot create " ++ L.RAW, e) };
    };
    closed = true;
    const built = if (c.osdi) try machine(a) else null;
    const words = try command(a, c.ssh, c.host, c.argv, c.env, built);
    const p = process.Process.start(io, .{
        .argv = words,
        .cwd = dir,
        .in = in,
        .out = raw,
        .err = err,
        .timeout_ms = c.timeout_ms,
    }) catch |e| return .{ .err = try std.fmt.allocPrint(
        a,
        "cannot start `{s}` for {s}: {s}",
        .{ c.ssh, c.host, platform.osText(e) },
    ) };
    assert(p.pid > 0);
    return .{ .ok = p };
}

/// Removes the upload and an empty `out.raw` (the host sends a raw file only after an exit
/// 0). Missing files are fine.
pub fn tidy(io: Io, a: Allocator, dir: []const u8) Allocator.Error!void {
    assert(dir.len > 0);
    const cwd = Io.Dir.cwd();
    // tidy: allow(swallowed-error) tidying: a missing upload is fine
    cwd.deleteFile(io, try std.fs.path.join(a, &.{ dir, UPLOAD })) catch {};
    const raw = try std.fs.path.join(a, &.{ dir, L.RAW });
    if (cwd.statFile(io, raw, .{})) |st| {
        // tidy: allow(swallowed-error) tidying: a raw file gone already is fine
        if (st.size == 0) cwd.deleteFile(io, raw) catch {};
    } else |_| {}
}

/// A failed remote job's message: ssh's own failures exit 255 and name ssh; any other
/// names the simulator `sim` on `host`. `why` is the last line of `stderr.log`.
pub fn failure(
    a: Allocator,
    host: []const u8,
    sim: []const u8,
    status: process.Status,
    why: []const u8,
    dir: []const u8,
) Allocator.Error![]const u8 {
    assert(!status.success());
    assert(host.len > 0);
    if (status == .exited and status.exited == 255) return std.fmt.allocPrint(
        a,
        "ssh to `{s}` failed ({f}): {s} (see {s})",
        .{ host, status, why, dir },
    );
    return std.fmt.allocPrint(
        a,
        "`{s}` on `{s}` exited with {f}: {s} (see {s})",
        .{ sim, host, status, why, dir },
    );
}

/// What `uname -sm` prints here: a compiled model runs only on a host that prints the same.
fn machine(a: Allocator) Allocator.Error![]const u8 {
    const u = std.posix.uname();
    const system = std.mem.sliceTo(&u.sysname, 0);
    return std.fmt.allocPrint(a, "{s} {s}", .{ system, std.mem.sliceTo(&u.machine, 0) });
}

/// `ssh <options> -- <host> "sh -c '<script>'"`.
pub fn command(
    a: Allocator,
    ssh: []const u8,
    host: []const u8,
    argv: []const []const u8,
    env: []const [2][]const u8,
    built: ?[]const u8,
) Allocator.Error![]const []const u8 {
    assert(host.len > 0);
    assert(host[0] != '-');
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, ssh);
    try out.appendSlice(a, &SSH_OPTS);
    try out.appendSlice(a, &.{ "--", host });
    const q = try singleQuoted(a, try script(a, argv, env, built));
    try out.append(a, try std.fmt.allocPrint(a, "sh -c {s}", .{q}));
    assert(out.items.len == SSH_OPTS.len + 4);
    return out.items;
}

/// The one-line POSIX `sh` script a remote job runs; every word double-quoted. `built`: the job's
/// `.osdi` files were compiled on a machine of that `uname -sm`; a host of another compiles them
/// again from the `.va` beside each, with its own OpenVAF (which needs a linker there, and exits
/// 0 without one: the file it wrote says whether it worked).
// ponytail: once a job, in the job's directory; keep them on the host if a long sweep there waits
// on the compiler.
pub fn script(
    a: Allocator,
    argv: []const []const u8,
    env: []const [2][]const u8,
    built: ?[]const u8,
) Allocator.Error![]const u8 {
    assert(argv.len > 0);
    var cmd: std.ArrayList(u8) = .empty;
    if (built) |m| {
        try cmd.appendSlice(a, "( [ \"$(uname -sm)\" = ");
        try doubleQuoted(a, &cmd, m);
        try cmd.appendSlice(a, " ] && exit 0; v=$(command -v openvaf || command -v openvaf-r) " ++
            "|| { echo \"the Verilog-A models are compiled for ");
        try cmd.appendSlice(a, m);
        try cmd.appendSlice(a, ", this host is $(uname -sm) and has no openvaf\"; exit 126; }; " ++
            "for f in *.osdi; do rm -f \"$f\"; " ++
            "\"$v\" \"${f%.osdi}.va\" -o \"$f\" && [ -s \"$f\" ] || exit 126; done " ++
            ") </dev/null 1>&2 && ");
    }
    if (env.len > 0) {
        try cmd.appendSlice(a, "env ");
        for (env) |kv| {
            try doubleQuoted(a, &cmd, try std.fmt.allocPrint(a, "{s}={s}", .{ kv[0], kv[1] }));
            try cmd.append(a, ' ');
        }
    }
    const prog = argv[0];
    const start = std.mem.indexOfScalar(u8, prog, '/') != null and
        prog[0] != '/' and prog[0] != '~';
    if (std.mem.startsWith(u8, prog, "~/")) {
        try cmd.appendSlice(a, "\"$HOME\"/");
        try doubleQuoted(a, &cmd, prog[2..]);
    } else if (start) {
        try cmd.appendSlice(a, "\"$h\"/");
        try doubleQuoted(a, &cmd, prog);
    } else try doubleQuoted(a, &cmd, prog);
    try cmd.append(a, ' ');
    for (argv[1..]) |w| {
        try doubleQuoted(a, &cmd, w);
        try cmd.append(a, ' ');
    }
    const s = try std.fmt.allocPrint(a, "{s}umask 077; d=$(mktemp -d \"${{TMPDIR:-/tmp}}/" ++
        "schemify.XXXXXX\") || exit 125; cd \"$d\" && tar -xf - && {s}</dev/null 1>&2; " ++
        "s=$?; [ $s -ne 255 ] || s=254; if [ $s -eq 0 ]; then if [ -f \"$d/" ++ L.RAW ++
        "\" ]; then cat \"$d/" ++ L.RAW ++ "\"; else for f in \"$d\"/*.raw \"$d\"/*.ac0 " ++
        "\"$d\"/*.sw0 \"$d\"/*.tr0; do if [ -f \"$f\" ]; then cat \"$f\"; fi; done; fi; fi; " ++
        "cd / && rm -rf \"$d\"; exit $s", .{ if (start) "h=$PWD; " else "", cmd.items });
    assert(std.mem.indexOfAny(u8, s, "\r\n") == null);
    return s;
}

/// `"w"` for sh, with `"`, `\`, `$` and backtick escaped.
pub fn doubleQuoted(a: Allocator, out: *std.ArrayList(u8), w: []const u8) !void {
    const before = out.items.len;
    try out.append(a, '"');
    for (w) |c| {
        assert(!std.ascii.isControl(c));
        if (std.mem.indexOfScalar(u8, "\"\\$`", c) != null) try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
    assert(out.items.len >= before + w.len + 2);
}

/// `'s'` for sh or csh: `'` → `'\''`, `!` → `'\!'` (csh expands history in quotes).
pub fn singleQuoted(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '\'');
    for (s) |c| switch (c) {
        '\'' => try out.appendSlice(a, "'\\''"),
        '!' => try out.appendSlice(a, "'\\!'"),
        else => try out.append(a, c),
    };
    try out.append(a, '\'');
    assert(out.items.len >= s.len + 2);
    return out.items;
}

/// The regular files under `dir`, recursively, sorted by path, as a ustar stream (mode
/// 0644, owner 0, each file's mtime), minus the top-level names in `skip`.
pub fn ustar(io: Io, a: Allocator, dir: []const u8, skip: []const []const u8) !Res([]u8) {
    assert(dir.len > 0);
    const File = struct { rel: []const u8, path: []const u8 };
    var files: std.ArrayList(File) = .empty;
    var dirs: std.ArrayList(File) = .empty;
    try dirs.append(a, .{ .rel = "", .path = dir });
    // Bounded by FILES_MAX entries.
    while (dirs.pop()) |d| {
        var h = Io.Dir.cwd().openDir(io, d.path, .{ .iterate = true }) catch |e|
            return .{ .err = try platform.fail(a, d.path, e) };
        defer h.close(io);
        var it = h.iterate();
        while (it.next(io) catch |e| return .{ .err = try platform.fail(a, d.path, e) }) |e| {
            const rel = if (d.rel.len == 0)
                try a.dupe(u8, e.name)
            else
                try std.fmt.allocPrint(a, "{s}/{s}", .{ d.rel, e.name });
            const path = try std.fs.path.join(a, &.{ d.path, e.name });
            switch (e.kind) {
                .directory => try dirs.append(a, .{ .rel = rel, .path = path }),
                .file => if (!inList(skip, rel)) try files.append(a, .{ .rel = rel, .path = path }),
                else => {},
            }
            const held = files.items.len + dirs.items.len;
            if (held > FILES_MAX) return .{ .err = try std.fmt.allocPrint(
                a,
                "{s}: more than {d} files to send",
                .{ dir, FILES_MAX },
            ) };
        }
    }
    std.sort.block(File, files.items, {}, struct {
        fn lt(_: void, x: File, y: File) bool {
            return std.mem.order(u8, x.rel, y.rel) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (files.items) |f| {
        const data = Io.Dir.cwd().readFileAlloc(io, f.path, a, .limited(@min(1 << 33, std.math.maxInt(usize)))) catch |e|
            return .{ .err = try platform.fail(a, f.path, e) };
        const st = Io.Dir.cwd().statFile(io, f.path, .{}) catch null;
        const ns = if (st) |s| s.mtime.nanoseconds else 0;
        const mtime: u64 = if (ns > 0) @intCast(@divFloor(ns, std.time.ns_per_s)) else 0;
        const hdr = switch (try header(a, f.rel, data.len, mtime)) {
            .ok => |b| b,
            .err => |m| return .{ .err = m },
        };
        try out.appendSlice(a, &hdr);
        try out.appendSlice(a, data);
        const pad = std.mem.alignForward(usize, out.items.len, BLOCK) - out.items.len;
        try out.appendNTimes(a, 0, pad);
    }
    try out.appendNTimes(a, 0, 2 * BLOCK);
    assert(out.items.len % BLOCK == 0);
    assert(out.items.len >= (files.items.len + 2) * BLOCK);
    return .{ .ok = out.items };
}

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Where a ustar name longer than 100 bytes splits into prefix (≤ 155) and name (≤ 100) at a
/// `/`: the index of that `/`; 0 when it fits whole (no prefix); null when it cannot.
pub fn splitName(name: []const u8) ?usize {
    assert(name.len > 0);
    if (name.len <= NAME_MAX) return 0;
    // The last `/` the prefix can end at leaves the shortest name.
    const i = std.mem.lastIndexOfScalar(u8, name[0..@min(name.len, PREFIX_MAX + 1)], '/') orelse
        return null;
    return if (i > 0 and name.len - i - 1 <= NAME_MAX) i else null;
}

/// One ustar header block: name (a long one split into prefix and name), octal fields,
/// checksum, type `0`.
fn header(a: Allocator, name: []const u8, size: u64, mtime: u64) !Res([BLOCK]u8) {
    const split = splitName(name) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: longer than a tar name (a part over {d} bytes, or a directory part over {d})",
        .{ name, NAME_MAX, PREFIX_MAX },
    ) };
    const eleven: u64 = 1 << 33; // 8^11
    assert(size < eleven);
    assert(mtime < eleven);
    var h: [BLOCK]u8 = @splat(0);
    if (split == 0) {
        @memcpy(h[0..name.len], name);
    } else {
        @memcpy(h[0 .. name.len - split - 1], name[split + 1 ..]);
        @memcpy(h[345 .. 345 + split], name[0..split]);
    }
    const Field = struct { at: usize, width: usize, value: u64 };
    for ([_]Field{
        .{ .at = 100, .width = 7, .value = 0o644 },
        .{ .at = 108, .width = 7, .value = 0 },
        .{ .at = 116, .width = 7, .value = 0 },
        .{ .at = 124, .width = 11, .value = size },
        .{ .at = 136, .width = 11, .value = mtime },
    }) |f| octal(h[f.at .. f.at + f.width], f.value);
    @memset(h[148..156], ' ');
    h[156] = '0';
    @memcpy(h[257..263], "ustar\x00");
    @memcpy(h[263..265], "00");
    var sum: u32 = 0;
    for (h) |b| sum += b;
    assert(sum < 1 << 18);
    octal(h[148..154], sum);
    h[154] = 0;
    h[155] = ' ';
    return .{ .ok = h };
}

/// `v` as zero-padded octal filling `out` (the value fits).
fn octal(out: []u8, v: u64) void {
    assert(out.len > 0);
    var x = v;
    var i = out.len;
    while (i > 0) : (x >>= 3) {
        i -= 1;
        out[i] = '0' + @as(u8, @intCast(x & 7));
    }
    assert(x == 0);
}
