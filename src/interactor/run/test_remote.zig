//! Remote jobs through a local ssh double (never the network): the stand-in `ssh` skips its options
//! and runs the one-word remote command with `sh -c`, as a login shell would. Remote results equal
//! local ones byte for byte; failures name the host and the command; a simulator exiting 255
//! reports 254; a local kit's models travel under `models/` and the netlist names them; the upload
//! is a ustar stream the system `tar` unpacks; the host script is one exact line.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const run = @import("run.zig");
const remote = @import("remote.zig");
const models = @import("models.zig");
const Bed = @import("test_runner.zig").Bed;
const fakeSim = @import("test_runner.zig").fakeSim;

const gpa = std.testing.allocator;
const io = std.testing.io;

const SSH =
    \\for last; do :; done
    \\while [ "$1" != "--" ]; do shift; done
    \\shift
    \\[ "$1" = unreachable ] &&
    \\  { echo 'ssh: connect to host unreachable: No route to host' >&2; exit 255; }
    \\XDG_STATE_HOME=$PWD/../../host exec sh -c "$last"
    \\
;
/// The same, but the first two connections break while the job runs, and ssh speaks between the
/// job's lines: the host's banner, and what became of the connection.
const FLAKY =
    \\for last; do :; done
    \\export XDG_STATE_HOME=$PWD/../../host
    \\case $last in *tar*) ;; *) exec sh -c "$last" ;; esac
    \\echo call >> ../../calls
    \\[ $(wc -l < ../../calls) -le 2 ] || exec sh -c "$last"
    \\echo 'This is the lab. Authorised use only.' >&2
    \\timeout 0.7 sh -c "$last"
    \\echo 'Connection to h closed by remote host.' >&2
    \\exit 255
    \\
;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn libLine(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, ".lib {s} tt\n.end\n", .{path});
}

fn results(b: *Bed) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try run_entity.results_file.write(gpa, &b.jobs, &b.results, &out);
    defer out.deinit(gpa);
    return b.arena.allocator().dupe(u8, out.items);
}

test "remote jobs equal local jobs" {
    var texts: [2][]const u8 = undefined;
    var keep: std.heap.ArenaAllocator = .init(gpa);
    defer keep.deinit();
    for (0..2) |k| {
        var b: Bed = undefined;
        try b.init(6);
        defer b.deinit();
        const sim = try fakeSim(b.arena.allocator());
        var c = try b.cfg(&sim, 3);
        if (k == 1) {
            c.ssh = try b.exe("fake-ssh", SSH);
            c.host = "pdk@h";
        }
        var r = run.Runner.init(&b.ctx, c);
        defer r.deinit();
        try b.runAll(&r, &.{});
        for (0..6) |j| try std.testing.expectEqual(run_entity.State.done, b.state(@intCast(j)));
        texts[k] = try keep.allocator().dupe(u8, try results(&b));
        if (k == 1) {
            const cmd = try b.read("run/0/command.log");
            try std.testing.expect(std.mem.startsWith(u8, cmd, "ssh pdk@h sh "));
            const gone = std.Io.Dir.cwd().access(io, try b.path("run/0/upload.tar"), .{});
            try std.testing.expectError(error.FileNotFound, gone);
        }
    }
    try std.testing.expectEqualStrings(texts[0], texts[1]);
}

test "failures name the host and the command; 255 from the simulator reads 254" {
    for ([_][3][]const u8{
        .{
            "pdk@h",
            "echo boom >&2; exit 3",
            "`sh` on `pdk@h` exited with exit status: 3: boom (see ",
        },
        .{
            "unreachable",
            "exit 0",
            "ssh to `unreachable` failed (exit status: 255): ssh: connect " ++
                "to host unreachable: No route to host (see ",
        },
        .{
            "pdk@h",
            "echo aborted >&2; exit 255",
            "`sh` on `pdk@h` exited with exit status: 254: aborted (see ",
        },
    }) |c| {
        var b: Bed = undefined;
        try b.init(1);
        defer b.deinit();
        const sim: run.SimDesc = .{
            .name = "x",
            .grammar = "ngspice",
            .program = "sh",
            .args = &.{ "-c", c[1] },
            .raw = &.{"out.raw"},
        };
        var cf = try b.cfg(&sim, 1);
        cf.ssh = try b.exe("fake-ssh", SSH);
        cf.host = c[0];
        var r = run.Runner.init(&b.ctx, cf);
        defer r.deinit();
        try b.runAll(&r, &.{});
        try std.testing.expectEqual(run_entity.State.failed, b.state(0));
        const m = b.message(0);
        std.testing.expect(std.mem.startsWith(u8, m, c[2])) catch |e| {
            std.debug.print("got: {s}\n", .{m});
            return e;
        };
    }
}

test "compiled Verilog-A runs on a host of this kind; another kind compiles its own, or says so" {
    // What the host's `uname -sm` prints ("" as here), its OpenVAF ("" none), and the job's end.
    const Case = struct {
        uname: []const u8,
        compiler: []const u8,
        model: []const u8,
        why: []const u8,
    };
    const works = "echo built there > \"$3\"\n";
    for ([_]Case{
        .{ .uname = "", .compiler = works, .model = "built here", .why = "" },
        .{ .uname = "Plan9 mips", .compiler = works, .model = "built there", .why = "" },
        .{
            .uname = "Plan9 mips",
            .compiler = "",
            .model = "",
            .why = "this host is Plan9 mips and has no openvaf",
        },
        // OpenVAF-Reloaded with no linker on the host: exit 0, no file.
        .{
            .uname = "Plan9 mips",
            .compiler = "echo 'error: linker not found' >&2\n",
            .model = "",
            .why = "126: error: linker not found",
        },
    }) |c| {
        var b: Bed = undefined;
        try b.init(1);
        defer b.deinit();
        const a = b.arena.allocator();
        try b.put("vres.va", "`include \"sub/k.va\"\nmodule vres; endmodule\n");
        try b.put("sub/k.va", "// k\n");
        // The host's programs, first on its PATH; a stand-in compiler needs the source it is given.
        const need = "[ -f sub/k.va ] && grep -q vres \"$1\" || exit 9\n";
        if (c.uname.len > 0) {
            _ = try b.exe("host/uname", try std.fmt.allocPrint(a, "echo '{s}'\n", .{c.uname}));
        }
        if (c.compiler.len > 0) {
            _ = try b.exe("host/openvaf-r", try std.mem.concat(a, u8, &.{ need, c.compiler }));
        }
        const fake = try fakeSim(a);
        const sim: run.SimDesc = .{
            .name = "x",
            .grammar = "ngspice",
            .program = "sh",
            .args = try a.dupe([]const u8, &.{
                "-c", "cat vres.osdi; exec sh \"$0\" netlist.cir out.raw", fake.args[0],
            }),
            .raw = &.{"out.raw"},
            .veriloga = .osdi,
        };
        var cf = try b.cfg(&sim, 1);
        cf.openvaf = try b.exe("fake-openvaf", "echo built here > \"$3\"\n");
        const tools = try b.path("tools");
        try b.put("tools/x", "");
        // Only what the script and the stand-in simulator use: no OpenVAF of this machine.
        for ([_][]const u8{
            "sh",     "tar",  "mktemp", "uname", "cat", "rm", "grep", "sed", "awk",
            "printf", "head", "od",     "tr",    "cut", "dd", "wc",   "env", "mkdir",
            "mv",     "tail", "sleep",  "nohup",
        }) |x| {
            var found: [std.fs.max_path_bytes]u8 = undefined;
            const at = platform.process.onPath(io, &found, x, b.ctx.environ.get("PATH"));
            if (std.mem.eql(u8, at, x)) continue;
            const link = try std.fs.path.join(a, &.{ tools, x });
            try std.Io.Dir.cwd().symLink(io, at, link, .{});
        }
        const ssh = try std.fmt.allocPrint(a, "PATH={s}:{s}; export PATH\n{s}", .{
            try b.path("host"), tools, SSH,
        });
        cf.ssh = try b.exe("fake-ssh", ssh);
        cf.host = "pdk@h";
        var r = run.Runner.init(&b.ctx, cf);
        defer r.deinit();
        try b.runAll(&r, &.{.{
            .tool = .openvaf,
            .origin = .{ .file = .{ .lib = 0, .path = "vres.va" } },
            .out = "vres.osdi",
        }});
        errdefer std.debug.print("{s} | {s}\n", .{ c.uname, b.message(0) });
        if (c.why.len > 0) {
            try std.testing.expect(has(b.message(0), c.why));
            continue;
        }
        try std.testing.expectEqual(run_entity.State.done, b.state(0));
        try std.testing.expect(has(try b.read("run/0/stderr.log"), c.model));
    }
}

test "a local kit's models travel with the job" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    try b.put("kit/m.lib", ".include 'sub/x.inc'\n");
    try b.put("kit/sub/x.inc", "* x\n");
    const fake = try fakeSim(a);
    const check = "grep -qx '.include models/0/m.lib' netlist.cir || exit 7; " ++
        "[ -f models/0/sub/x.inc ] || exit 8; exec sh \"$0\" netlist.cir out.raw";
    const sim: run.SimDesc = .{
        .name = "x",
        .grammar = "ngspice",
        .program = "sh",
        .args = try a.dupe([]const u8, &.{ "-c", check, fake.args[0] }),
        .raw = &.{"out.raw"},
    };
    var cf = try b.cfg(&sim, 1);
    cf.ssh = try b.exe("fake-ssh", SSH);
    cf.host = "pdk@h";
    cf.send_models = true;
    var r = run.Runner.init(&b.ctx, cf);
    defer r.deinit();
    const deck = try std.fmt.allocPrint(
        a,
        "printf '.include {s}\\n.param R=1\\n.end\\n' > netlist.cir\n",
        .{try b.path("kit/m.lib")},
    );
    try r.submit(&b.jobs, &b.results, 0, deck, &.{});
    try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    try std.testing.expectEqualStrings("", b.message(0));
    try std.testing.expectEqual(run_entity.State.done, b.state(0));
}

test "pack refuses a relative model path and an absolute include" {
    var b: Bed = undefined;
    try b.init(0);
    defer b.deinit();
    const a = b.arena.allocator();
    try b.put("job/netlist.cir", ".include lost.inc\n.end\n");
    const e1 = (try models.pack(io, a, try b.path("job"), models.MODELS_BYTES_MAX)).err;
    try std.testing.expect(std.mem.startsWith(u8, e1, "netlist.cir names model file `lost.inc`"));
    try b.put("k/a.lib", ".include /etc/hosts\n");
    try b.put("job/netlist.cir", try libLine(a, try b.path("k/a.lib")));
    const e2 = (try models.pack(io, a, try b.path("job"), models.MODELS_BYTES_MAX)).err;
    const abs = "includes /etc/hosts, an absolute path the host would not resolve";
    try std.testing.expect(std.mem.endsWith(u8, e2, abs));
    try b.put("k/b.lib", "* big\n");
    try b.put("job/netlist.cir", try libLine(a, try b.path("k/b.lib")));
    const e3 = (try models.pack(io, a, try b.path("job"), 1)).err;
    const big = "the model files to send exceed 0 MiB or 2048 files";
    try std.testing.expect(std.mem.startsWith(u8, e3, big));
}

test "ustar unpacks with the system tar" {
    var b: Bed = undefined;
    try b.init(0);
    defer b.deinit();
    const a = b.arena.allocator();
    var binary: [1300]u8 = undefined;
    for (&binary, 0..) |*x, i| x.* = @truncate(i);
    try b.put("src/netlist.cir", "* x\n.end\n");
    try b.put("src/sub/deeper/k.inc", "`define K 1\n");
    try b.put("src/m.osdi", &binary);
    try b.put("src/empty", "");
    try b.put("src/stdout.log", "the runner's own");
    try b.put("dst/.keep", "");
    const skip = [_][]const u8{"stdout.log"};
    const bytes = (try remote.ustar(io, a, try b.path("src"), &skip)).ok;
    const again = (try remote.ustar(io, a, try b.path("src"), &skip)).ok;
    try std.testing.expectEqualSlices(u8, bytes, again);
    try b.put("x.tar", bytes);
    const tar = [_][]const u8{ "tar", "-xf", try b.path("x.tar"), "-C", try b.path("dst") };
    var out = try platform.process.spawn(&b.ctx, ".", &tar, "", &.{});
    defer out.deinit(gpa);
    try std.testing.expectEqual(0, out.status);
    const cwd = std.Io.Dir.cwd();
    try std.testing.expectEqualSlices(u8, &binary, try b.read("dst/m.osdi"));
    try std.testing.expectEqualStrings("`define K 1\n", try b.read("dst/sub/deeper/k.inc"));
    try std.testing.expectEqualStrings("", try b.read("dst/empty"));
    const skipped = cwd.access(io, try b.path("dst/stdout.log"), .{});
    try std.testing.expectError(error.FileNotFound, skipped);
    const long: [101]u8 = @splat('n');
    try b.put("src/" ++ long, "x");
    const e = (try remote.ustar(io, a, try b.path("src"), &.{})).err;
    try std.testing.expect(has(e, &long));
    try std.testing.expect(has(e, "100 bytes"));
}

test "a connection that breaks loses no line, repeats none, and starts nothing twice" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    const root = try b.path("");
    // Two seconds of output, a line every 100 ms, over three connections.
    const text = try std.fmt.allocPrint(a, "echo start >> {s}/starts; i=0; " ++
        "while [ $i -lt 20 ]; do echo line $i; i=$((i+1)); sleep 0.1; done; " ++
        "sh \"$0\" netlist.cir out.raw", .{root});
    const fake = try fakeSim(a);
    const sim: run.SimDesc = .{
        .name = "x",
        .grammar = "ngspice",
        .program = "sh",
        .args = try a.dupe([]const u8, &.{ "-c", text, fake.args[0] }),
        .raw = &.{"out.raw"},
    };
    var c = try b.cfg(&sim, 1);
    c.ssh = try b.exe("fake-ssh", FLAKY);
    c.host = "pdk@h";
    var r = run.Runner.init(&b.ctx, c);
    defer r.deinit();
    try b.runAll(&r, &.{});
    try std.testing.expectEqualStrings("", b.message(0));
    try std.testing.expectEqual(run_entity.State.done, b.state(0));
    try std.testing.expectEqualStrings("start\n", try b.read("starts"));
    try std.testing.expectEqualStrings("call\ncall\ncall\n", try b.read("calls"));
    const log = try b.read("run/0/stderr.log");
    var want: std.ArrayList(u8) = .empty;
    for (0..20) |i| try want.print(a, "line {d}\n", .{i});
    try std.testing.expectEqualStrings(want.items, log[0..@min(log.len, want.items.len)]);
    try std.testing.expect(!has(log, "schemify job ")); // its name went with it
    try std.testing.expectEqual(0, try left(&b));
}

/// A job on the host that does `text`, its number in `pid`, started.
fn started(b: *Bed, text: []const u8) !struct { run.Runner, i32 } {
    const a = b.arena.allocator();
    const sim = try a.create(run.SimDesc);
    sim.* = .{
        .name = "x",
        .grammar = "ngspice",
        .program = "sh",
        .args = try a.dupe([]const u8, &.{
            "-c", try std.fmt.allocPrint(a, "echo $$ > {s}/pid; {s}", .{ try b.path(""), text }),
        }),
        .raw = &.{"out.raw"},
    };
    var c = try b.cfg(sim, 1);
    c.ssh = try b.exe("fake-ssh", SSH);
    c.host = "pdk@h";
    var r = run.Runner.init(&b.ctx, c);
    errdefer r.deinit();
    try r.submit(&b.jobs, &b.results, 0, "echo .end > netlist.cir\n", &.{});
    for (0..1000) |_| {
        try r.poll(&b.plan, &b.jobs, &b.results, &b.finished);
        const said: []const u8 = b.read("pid") catch "";
        if (said.len > 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NeverStarted;
    try io.sleep(.fromMilliseconds(100), .awake);
    return .{ r, try std.fmt.parseInt(i32, std.mem.trim(u8, try b.read("pid"), "\n"), 10) };
}

fn lives(pid: i32) bool {
    const linux = std.os.linux;
    return linux.errno(linux.kill(pid, @fromBackingInt(@as(u32, 0)))) != .SRCH;
}

test "Stop ends the job on the host, waits for it to go, and removes it there" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    // It takes its time to go, as a simulator that writes its files does.
    const slow = "trap 'sleep 0.5; exit 1' TERM; while :; do sleep 0.05; done";
    var r, const pid = try started(&b, slow);
    defer r.deinit();
    try r.cancelAll(&b.jobs);
    try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    try std.testing.expect(!lives(pid));
    try std.testing.expectEqual(run_entity.State.cancelled, b.state(0));
    try std.testing.expectEqual(0, try left(&b));
}

/// Waits until the job `pid` is gone, and what it had on the host.
fn goes(b: *Bed, pid: i32) !void {
    for (0..1000) |_| {
        if (!lives(pid) and try left(b) == 0) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.StillThere;
}

test "a run nobody keeps takes its job on the host with it" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    var r, const pid = try started(&b, "exec sleep 60");
    r.deinit(); // the agent's session, or an optimizer's window, ended
    try goes(&b, pid);
}

test "a job over its time ends on the host too" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    var r, const pid = try started(&b, "exec sleep 60");
    defer r.deinit();
    r.running.items[0].step.sim.timeout_ms = 1;
    try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    try std.testing.expectEqual(run_entity.State.failed, b.state(0));
    try goes(&b, pid);
}

test "a killed `schemify run` takes its job on the host with it" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const a = b.arena.allocator();
    const id = "0123456789abcdef";
    const text = try std.fmt.allocPrint(a, "echo $$ > {s}/pid; exec sleep 60", .{try b.path("")});
    try b.put("run/0/job.sh", try remote.script(a, &.{ "sh", "-c", text }, &.{}, null));
    const dir = try b.path("run/0");
    try b.put("run/0/upload.tar", (try remote.ustar(io, a, dir, &.{})).ok);
    try b.put("run/0/stderr.log", "");
    // A shell stands for the program that started the loop, and is killed.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "sh", "-c", "setsid \"$@\" & wait", "sh" });
    try argv.appendSlice(a, try remote.command(a, try b.exe("fake-ssh", SSH), "pdk@h", id, true));
    const out = try std.Io.Dir.cwd().createFile(io, try b.path("run/0/stdout.log"), .{});
    var p = try platform.child.Child.start(io, .{
        .argv = argv.items,
        .cwd = dir,
        .out = out,
        .timeout_ms = 60_000,
    });
    defer p.deinit();
    for (0..1000) |_| {
        const said: []const u8 = b.read("pid") catch "";
        if (said.len > 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NeverStarted;
    const pid = try std.fmt.parseInt(i32, std.mem.trim(u8, try b.read("pid"), "\n"), 10);
    p.kill();
    try goes(&b, pid);
}

test "a number from before the host started again is another process's: it is left alone" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    var r, const pid = try started(&b, "exec sleep 60");
    defer r.deinit();
    defer _ = std.os.linux.kill(pid, .KILL);
    const jobs = try b.path("host/schemify/jobs");
    const id = (try platform.fs.children(io, b.arena.allocator(), jobs))[0];
    var name: [64]u8 = undefined;
    try b.put(try std.fmt.bufPrint(&name, "host/schemify/jobs/{s}/boot", .{id}), "another\n");
    try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    try std.testing.expectEqual(run_entity.State.failed, b.state(0));
    try std.testing.expect(has(b.message(0), "the job was ended on the host before it was done"));
    try std.testing.expect(lives(pid));
    try std.testing.expectEqual(0, try left(&b));
}

/// How many jobs the stand-in host still holds.
fn left(b: *Bed) !usize {
    const jobs = try b.path("host/schemify/jobs");
    return (try platform.fs.children(io, b.arena.allocator(), jobs)).len;
}

test "a job's script and the ssh call: one word each, whatever is in them" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = [_][]const u8{ "espice", "-b", "netlist.cir" };
    const env = [_][2][]const u8{.{ "ZIG", "/opt/zig 0.17/zig" }};
    const job = try remote.script(a, &argv, &env, null);
    try std.testing.expect(std.mem.startsWith(u8, job, "( exec env \"ZIG=/opt/zig 0.17/zig\" " ++
        "\"espice\" \"-b\" \"netlist.cir\" ) & c=$!\n"));
    const rel = try remote.script(a, &.{"bin/spectre"}, &.{}, null);
    try std.testing.expect(has(rel, "exec \"$h\"/\"bin/spectre\" )"));
    const tilde = try remote.script(a, &.{ "~/w/spectre", "-V" }, &.{}, null);
    try std.testing.expect(has(tilde, "exec \"$HOME\"/\"w/spectre\" \"-V\" )"));
    var w: std.ArrayList(u8) = .empty;
    try remote.doubleQuoted(a, &w, "a\"b\\c$d`e'f");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\$d\\`e'f\"", w.items);
    try std.testing.expectEqualStrings("'it'\\''s'", try remote.singleQuoted(a, "it's"));
    try std.testing.expectEqualStrings("'a'\\!'b'", try remote.singleQuoted(a, "a!b"));
    const c = try remote.command(a, "ssh", "pdk@h", "0123456789abcdef", false);
    const n = remote.SSH_OPTS.len;
    try std.testing.expectEqual(n + 7, c.len);
    try std.testing.expect(std.mem.startsWith(u8, c[3], "sh -c 'umask 077; "));
    try std.testing.expect(std.mem.endsWith(u8, c[3], "' sh")); // the log's byte comes behind it
    try std.testing.expectEqualStrings("ssh", c[4]);
    for (remote.SSH_OPTS, c[5 .. n + 5]) |x, y| try std.testing.expectEqualStrings(x, y);
    try std.testing.expectEqualStrings("--", c[n + 5]);
    try std.testing.expectEqualStrings("pdk@h", c[n + 6]);
}

test "ustar bytes equal the golden (tests/fixtures/run/ustar.golden)" {
    var b: Bed = undefined;
    try b.init(0);
    defer b.deinit();
    const a = b.arena.allocator();
    var binary: [1300]u8 = undefined;
    for (&binary, 0..) |*x, i| x.* = @truncate(i);
    const files = [_][2][]const u8{
        .{ "d/netlist.cir", "* x\n.end\n" },
        .{ "d/sub/deeper/k.inc", "`define K 1\n" },
        .{ "d/m.osdi", &binary },
        .{ "d/empty", "" },
    };
    for (files) |f| {
        try b.put(f[0], f[1]);
        const h = try std.Io.Dir.cwd().openFile(io, try b.path(f[0]), .{ .mode = .read_write });
        defer h.close(io);
        const t: std.Io.Timestamp = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s };
        try h.setTimestamps(io, .{ .modify_timestamp = .{ .new = t } });
    }
    try b.put("d/stdout.log", "own\n");
    const got = (try remote.ustar(io, a, try b.path("d"), &.{"stdout.log"})).ok;
    const golden = "tests/fixtures/run/ustar.golden";
    const want = try std.Io.Dir.cwd().readFileAlloc(io, golden, a, .limited(1 << 16));
    try std.testing.expectEqualSlices(u8, want, got);
}

test "a tar name over 100 bytes splits into the ustar prefix at a slash" {
    const dir = "models/0/libs.ref/sky130_fd_pr/spice/";
    const file = "sky130_fd_pr__cap_vpp_08p6x07p8_l1m1m2_shieldpo_floatm3.model.spice";
    const name = dir ++ file;
    try std.testing.expect(name.len > 100);
    try std.testing.expectEqual(@as(?usize, dir.len - 1), remote.splitName(name));
    try std.testing.expectEqual(@as(?usize, 0), remote.splitName("models/0/a.inc"));
    const solid: [101]u8 = @splat('n');
    try std.testing.expectEqual(@as(?usize, null), remote.splitName(&solid));
    const dd: [156]u8 = @splat('d');
    const nn: [100]u8 = @splat('n');
    const deep = dd ++ "/x" ++ nn;
    try std.testing.expectEqual(@as(?usize, null), remote.splitName(deep));
}
