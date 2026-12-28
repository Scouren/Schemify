//! A job on another machine: a job directory and its simulator command line in; out, the local
//! child that has it run on the host over `ssh`. The runner polls, times out and reaps that child
//! like a local simulator.
//!
//! The job is the host's own: it runs detached there, in
//! `${XDG_STATE_HOME:-~/.local/state}/schemify/jobs/<id>/`, with its whole output in `log` and its
//! end in `exit`. A connection only brings it (the first) and sends the log from the byte that is
//! still missing here (`stderr.log`); after an exit 0 another brings the raw file (`out.raw`). One
//! that drops is made again (`LOOP`), so a closed laptop or a changed network costs nothing but
//! time; the id stands in `remote.id`, so even a new process finds the job again. When everything
//! is here the host's directory is removed.
//!
//! Each command on the host is one `sh -c` line (so a csh login shell runs it too). The exit status
//! is the simulator's (255 as 254: ssh keeps 255 for its own failures). The host needs `sh`,
//! `setsid` or `nohup`, `tar`, `wc`, `head`, `tail`, `cat`, `rm` and the simulator. Text in the
//! caller's arena.
// ponytail: a host that ends a person's processes at logout (systemd's `KillUserProcesses=yes`)
// ends the job too: `loginctl enable-linger` there.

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
/// What the host runs: the simulator, and its end written to `exit`.
const JOB = "job.sh";
/// The job's name on the host, kept as long as its directory here: starting it again finds it.
pub const ID = "remote.id";
/// ssh's own words and the host's banner, apart from the job's log.
const SSH_LOG = "ssh.log";
/// The log's first line starts so: the job is there, whatever happens to the connection.
const HEADER = "schemify job ";
/// Files of a job directory that are not sent.
const STAYS = [_][]const u8{ L.STDOUT, L.STDERR, L.COMMAND, L.RAW, UPLOAD, ID, SSH_LOG };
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
    /// The job goes on when this process ends: a keeper's (`kept.zig`), which another follows.
    stays: bool = false,
};

/// Starts call `c`: the directory minus the runner's files goes up as `upload.tar`, the raw file
/// comes back into `out.raw`, the job's output into `stderr.log`. `own` (closed here) takes what
/// the local loop itself says. The failure text when the upload or a file cannot be made or the
/// loop does not start.
pub fn spawn(io: Io, a: Allocator, c: Call, own: Io.File) !Res(process.Process) {
    const dir = c.dir;
    assert(c.argv.len > 0);
    assert(dir.len > 0);
    const cwd = Io.Dir.cwd();
    var closed = false;
    defer if (!closed) own.close(io);
    const built = if (c.osdi) try machine(a) else null;
    const job = try std.fs.path.join(a, &.{ dir, JOB });
    const text = try script(a, c.argv, c.env, built);
    cwd.writeFile(io, .{ .sub_path = job, .data = text }) catch |e|
        return .{ .err = try platform.fail(a, "cannot create " ++ JOB, e) };
    const tar = switch (try ustar(io, a, dir, &STAYS)) {
        .ok => |b| b,
        .err => |m| return .{ .err = m },
    };
    const upload = try std.fs.path.join(a, &.{ dir, UPLOAD });
    cwd.writeFile(io, .{ .sub_path = upload, .data = tar }) catch |e|
        return .{ .err = try platform.fail(a, "cannot create " ++ UPLOAD, e) };
    const id = switch (try idOf(io, a, dir)) {
        .ok => |x| x,
        .err => |m| return .{ .err = m },
    };
    closed = true;
    const p = process.Process.start(io, .{
        .argv = try command(a, c.ssh, c.host, id, !c.stays),
        .cwd = dir,
        .out = own,
        .timeout_ms = c.timeout_ms,
        .group = true, // the loop and its ssh
    }) catch |e| return .{ .err = try std.fmt.allocPrint(
        a,
        "cannot start `{s}` for {s}: {s}",
        .{ c.ssh, c.host, platform.osText(e) },
    ) };
    assert(p.pid > 0);
    return .{ .ok = p };
}

/// The job's name on the host: `remote.id`'s, whose log so far stands in `stderr.log`, else a new
/// one written there, with no log yet.
fn idOf(io: Io, a: Allocator, dir: []const u8) !Res([]const u8) {
    const path = try std.fs.path.join(a, &.{ dir, ID });
    const cwd = Io.Dir.cwd();
    if (cwd.readFileAlloc(io, path, a, .limited(64))) |old| {
        if (validId(old)) return .{ .ok = old };
    } else |_| {}
    var random: [8]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    const id = try a.dupe(u8, &hex);
    cwd.writeFile(io, .{ .sub_path = path, .data = id }) catch |e|
        return .{ .err = try platform.fail(a, "cannot create " ++ ID, e) };
    const log = try std.fs.path.join(a, &.{ dir, L.STDERR });
    cwd.writeFile(io, .{ .sub_path = log, .data = "" }) catch |e|
        return .{ .err = try platform.fail(a, "cannot create " ++ L.STDERR, e) };
    assert(validId(id));
    return .{ .ok = id };
}

fn validId(id: []const u8) bool {
    if (id.len != 16) return false;
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// Starts the ssh call that ends the job of directory `dir` on `host`, if it still runs, and
/// removes what it has there; null when it never got there or ssh does not start. Its name goes
/// here at once: the directory's next job is another one.
pub fn stop(
    io: Io,
    a: Allocator,
    ssh: []const u8,
    host: []const u8,
    dir: []const u8,
) !?process.Process {
    const cwd = Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ dir, ID });
    const id = cwd.readFileAlloc(io, path, a, .limited(64)) catch return null;
    if (!validId(id)) return null;
    // tidy: allow(swallowed-error) the name was just read
    cwd.deleteFile(io, path) catch {};
    const out = cwd.createFile(io, try std.fs.path.join(a, &.{ dir, L.STDOUT }), .{}) catch
        return null;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, try call(a, ssh, host));
    try argv.append(a, try line(a, try std.fmt.allocPrint(a, DROP, .{id})));
    return process.Process.start(io, .{
        .argv = argv.items,
        .cwd = dir,
        .out = out,
        .timeout_ms = 60 * 1000,
        .group = true, // Ctrl-C in a terminal ends the job, not the call that says so
    }) catch null;
}

/// Removes the upload, the job's name and an empty `out.raw` (the host sends a raw file only after
/// an exit 0), and the log's own first line. Missing files are fine.
pub fn tidy(io: Io, a: Allocator, dir: []const u8) Allocator.Error!void {
    assert(dir.len > 0);
    const cwd = Io.Dir.cwd();
    for ([_][]const u8{ UPLOAD, ID, JOB, SSH_LOG }) |f| {
        // tidy: allow(swallowed-error) tidying: a missing file is fine
        cwd.deleteFile(io, try std.fs.path.join(a, &.{ dir, f })) catch {};
    }
    const log = try std.fs.path.join(a, &.{ dir, L.STDERR });
    if (cwd.readFileAlloc(io, log, a, .limited(1 << 30))) |text| {
        if (std.mem.startsWith(u8, text, HEADER)) {
            const at = if (std.mem.indexOfScalar(u8, text, '\n')) |i| i + 1 else text.len;
            // tidy: allow(swallowed-error) tidying: the line may stay
            cwd.writeFile(io, .{ .sub_path = log, .data = text[at..] }) catch {};
        }
    } else |_| {}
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

/// The local loop: `$0` is the host's command, `$@` the ssh call. The job's log comes on ssh's
/// stdout and nothing else does: the words of ssh, and a host's login banner, go to `ssh.log`.
/// Until the job is on the host a failed connection is the answer; from then on (a loop started
/// later finds the log it left) it is made again, first soon, then every minute. The raw file comes
/// the same way, from the byte that is missing. The loop ends with the process that started it: the
/// next one follows the job with a loop of its own. A job that is that process's `OWN` ends too.
const LOOP =
    \\w=1; p=$PPID; : > ssh.log
    \\( while kill -0 $p 2>/dev/null; do sleep 2; done; trap '' TERM; kill -s TERM -- -$$
    \\  [ -z "$OWN" ] || "$@" "$DROP" < /dev/null > /dev/null 2>&1 ) & k=$!
    \\trap 'kill $k 2>/dev/null' EXIT
    \\on() { head -c 13 stderr.log | grep -q '^schemify job '; }
    \\size() { wc -c < "$1" | tr -d ' '; }
    \\nap() { sleep $w; w=$((w * 2)); [ $w -le 60 ] || w=60; }
    \\while :; do
    \\  if on; then "$@" "$0 $(size stderr.log)" < /dev/null >> stderr.log 2>> ssh.log; s=$?
    \\  else "$@" "$0 0" < upload.tar > stderr.log 2>> ssh.log; s=$?; fi
    \\  if [ $s -ne 255 ] || ! on; then break; fi
    \\  nap
    \\done
    \\if ! on; then
    \\  cat ssh.log >> stderr.log
    \\  if [ $s -eq 0 ]; then
    \\    echo 'the login files of the host print text before a command runs' >> stderr.log; s=125
    \\  fi
    \\fi
    \\if [ $s -eq 0 ]; then
    \\  : > out.raw; w=1
    \\  while :; do
    \\    "$@" "$RAW $(size out.raw)" < /dev/null >> out.raw 2>> ssh.log; s=$?
    \\    [ $s -eq 255 ] || break
    \\    nap
    \\  done
    \\  [ $s -eq 0 ] || cat ssh.log >> stderr.log
    \\fi
    \\[ $s -eq 255 ] || "$@" "$DROP" < /dev/null > /dev/null 2>&1
    \\exit $s
;

/// Where a job is on the host (`$d`), what names the host's boot (`b`; nothing where there is no
/// `/proc`), and whether the job runs (`up`): after a reboot its number may be another process's.
const PLACE = "d=\"${{XDG_STATE_HOME:-$HOME/.local/state}}/schemify/jobs/{s}\"; " ++
    "b() {{ cat /proc/sys/kernel/random/boot_id 2>/dev/null; }}; " ++
    "up() {{ [ \"$(cat \"$d/boot\" 2>/dev/null)\" = \"$(b)\" ] && " ++
    "kill -0 \"$(cat \"$d/pid\")\" 2>/dev/null; }}; ";
/// Ends the job if it runs, and removes it once it is gone (it writes its end as it goes); one that
/// does not go within some seconds is killed, with its session.
const DROP = PLACE ++ "if [ -f \"$d/pid\" ] && up; then " ++
    "p=$(cat \"$d/pid\"); kill $p; n=0; while up && [ $n -lt 20 ]; do " ++
    "sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done; " ++
    "if up; then kill -s KILL -- -$p; kill -s KILL $p; fi 2>/dev/null; fi; rm -rf \"$d\"";
/// Brings the job when it is not there yet (in a session of its own: nothing that ends the
/// connection ends it), then sends its log from byte `$1` on until it ended. The end is looked at
/// before the log, so no last line is missed.
const FOLLOW = "umask 077; h=$PWD; export h; " ++ PLACE ++ "n=$1; i=0; " ++
    "if [ ! -f \"$d/pid\" ]; then rm -rf \"$d\"; mkdir -p \"$d\" && cd \"$d\" && tar -xf - && " ++
    "echo \"" ++ HEADER ++ "{s} on $(uname -n)\" > log && " ++
    "{{ b > boot || :; }} && x=$(command -v setsid || command -v nohup) && {{ $x sh " ++ JOB ++
    " >> log 2>&1 </dev/null & echo $! > pid; }} || exit 125; fi; cd \"$d\" || exit 125; " ++
    "while :; do e=; [ ! -f exit ] || e=1; s=$(($(wc -c < log))); " ++
    "if [ $s -gt $n ]; then tail -c +$((n + 1)) log | head -c $((s - n)); n=$s; fi; " ++
    "[ -z \"$e\" ] || break; " ++
    "if ! up; then sleep 1; if [ ! -f exit ]; then " ++
    "echo \"the job was ended on the host before it was done\"; exit 125; fi; fi; " ++
    "i=$((i + 1)); if [ $i -gt 30 ] || ! sleep 0.1 2>/dev/null; then sleep 1; fi; done; " ++
    "exit $(cat exit)";
/// Sends the raw file of a job that ended well, from byte `$1` on.
const RAW = PLACE ++ "cd \"$d\" || exit 125; if [ -f " ++ L.RAW ++ " ]; then cat " ++ L.RAW ++
    "; else for f in *.raw *.ac0 *.sw0 *.tr0; do if [ -f \"$f\" ]; then cat \"$f\"; fi; done; " ++
    "fi | tail -c +$(($1 + 1))";

/// The local loop's command line for job `id` on `host`; `own`: the job ends with the process that
/// starts the loop.
pub fn command(
    a: Allocator,
    ssh: []const u8,
    host: []const u8,
    id: []const u8,
    own: bool,
) Allocator.Error![]const []const u8 {
    assert(validId(id));
    const follow = try line(a, try std.fmt.allocPrint(a, FOLLOW, .{ id, id }));
    const drop = try line(a, try std.fmt.allocPrint(a, DROP, .{id}));
    const send = try line(a, try std.fmt.allocPrint(a, RAW, .{id}));
    const raw = try std.fmt.allocPrint(a, "{s} sh", .{send});
    // Variables of the loop's own shell: their texts have quotes of both kinds.
    const loop = try std.fmt.allocPrint(a, "OWN={s}; DROP={s}; RAW={s}; {s}", .{
        if (own) "1" else "", try singleQuoted(a, drop), try singleQuoted(a, raw), LOOP,
    });
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &.{ "sh", "-c", loop, try std.fmt.allocPrint(a, "{s} sh", .{follow}) });
    try out.appendSlice(a, try call(a, ssh, host));
    return out.items;
}

/// `ssh <options> -- <host>`: what comes before a command.
fn call(a: Allocator, ssh: []const u8, host: []const u8) Allocator.Error![]const []const u8 {
    assert(ssh.len > 0);
    assert(host.len > 0);
    assert(host[0] != '-');
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, ssh);
    try out.appendSlice(a, &SSH_OPTS);
    try out.appendSlice(a, &.{ "--", host });
    return out.items;
}

/// `sh -c '<text>'` for the host's login shell, of any kind.
fn line(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    assert(std.mem.indexOfAny(u8, text, "\r\n") == null);
    return std.fmt.allocPrint(a, "sh -c {s}", .{try singleQuoted(a, text)});
}

/// `job.sh`: the simulator, every word double-quoted, in the job's directory on the host, and its
/// end in `exit`. `built`: the job's `.osdi` files were compiled on a machine of that
/// `uname -sm`; a host of another compiles them again from the `.va` beside each, with its own
/// OpenVAF (which needs a linker there, and exits 0 without one: the file it wrote says whether it
/// worked). `$h` is the login directory: a relative program with a `/` is under it.
// ponytail: models are compiled once a job, in the job's directory; keep them on the host if a
// long sweep there waits on the compiler.
pub fn script(
    a: Allocator,
    argv: []const []const u8,
    env: []const [2][]const u8,
    built: ?[]const u8,
) Allocator.Error![]const u8 {
    assert(argv.len > 0);
    var cmd: std.ArrayList(u8) = .empty;
    try cmd.appendSlice(a, "( ");
    if (built) |m| {
        try cmd.appendSlice(a, "if [ \"$(uname -sm)\" != ");
        try doubleQuoted(a, &cmd, m);
        try cmd.appendSlice(a, " ]; then v=$(command -v openvaf || command -v openvaf-r) " ++
            "|| { echo \"the Verilog-A models are compiled for ");
        try cmd.appendSlice(a, m);
        try cmd.appendSlice(a, ", this host is $(uname -sm) and has no openvaf\"; exit 126; }; " ++
            "for f in *.osdi; do rm -f \"$f\"; " ++
            "\"$v\" \"${f%.osdi}.va\" -o \"$f\" && [ -s \"$f\" ] || exit 126; done; fi; ");
    }
    try cmd.appendSlice(a, "exec ");
    if (env.len > 0) {
        try cmd.appendSlice(a, "env ");
        for (env) |kv| {
            try doubleQuoted(a, &cmd, try std.fmt.allocPrint(a, "{s}={s}", .{ kv[0], kv[1] }));
            try cmd.append(a, ' ');
        }
    }
    const prog = argv[0];
    const under = std.mem.indexOfScalar(u8, prog, '/') != null and
        prog[0] != '/' and prog[0] != '~';
    if (std.mem.startsWith(u8, prog, "~/")) {
        try cmd.appendSlice(a, "\"$HOME\"/");
        try doubleQuoted(a, &cmd, prog[2..]);
    } else if (under) {
        try cmd.appendSlice(a, "\"$h\"/");
        try doubleQuoted(a, &cmd, prog);
    } else try doubleQuoted(a, &cmd, prog);
    for (argv[1..]) |w| {
        try cmd.append(a, ' ');
        try doubleQuoted(a, &cmd, w);
    }
    try cmd.appendSlice(a, " ) & c=$!\ntrap 'kill $c 2>/dev/null; wait $c' TERM\nwait $c; s=$?\n" ++
        "[ $s -ne 255 ] || s=254\necho $s > exit.new; mv exit.new exit\n");
    return cmd.items;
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
