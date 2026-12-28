//! The Python runner through the tool door: `python.run` is off unless option `agent_python` allows
//! it and asks on every call with the script shown; the script runs with an empty environment, a
//! timeout that kills it, capped output and the files it writes returned as artifacts; a package's
//! `runs python` tool runs through the same runner. Needs `python3` on `PATH`; the sandbox cases
//! skip where Landlock is absent.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const layout = @import("../../layout/layout.zig");
const t = std.testing;
const fakes = @import("../eval/fakes.zig");
const session = @import("../eval/session.zig");
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const config = @import("../../../entity/config/config.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call = @import("call.zig");
const Sprack = @import("test_sprack_plugin.zig").Sprack;

const Row = @import("../../../entity/harness/harness.zig").tasks.Task;

const OFF = 0;
const ASK = 1;
const BARE = 2;

const PKG =
    \\schemify 1 tools
    \\tool pkg.hello
    \\  effect read
    \\  runs python scripts/hello.py
    \\  field who str required "Whom."
    \\  field inputs str_list "Project files copied in."
    \\  doc
    \\    | Says hello from a package script.
    \\  example
    \\    | {"who":"x","inputs":null}
    \\
;

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    cfg: config.Config,
    dyn: toolcenter.Dynamic,
    pkg_dir: []const u8,
    root: []const u8,
    h: call.Harness,

    fn init(fx: *Fx, option: u2) !void {
        fx.arena = .init(t.allocator);
        const a = fx.arena.allocator();
        fx.tmp = t.tmpDir(.{});
        try fx.tmp.dir.createDirPath(t.io, "data");
        try fx.tmp.dir.createDirPath(t.io, "pkg/scripts");
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "data/x.csv", .data = "1,2\n3,4\n" });
        const root = try fx.tmp.dir.realPathFileAlloc(t.io, ".", a);
        fx.root = root;
        fx.pkg_dir = try std.fs.path.join(a, &.{ root, "pkg" });
        fx.env = try t.environ.createMap(a);
        try fx.env.put("SENTINEL_SECRET", "hunter2");
        fx.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &fx.env };
        var reqs: std.ArrayList(config.Request) = .empty;
        fx.cfg = try config.Config.load(t.allocator, .clean, &.{}, .{}, a, &reqs);
        fx.cfg.table.opts.agent_python = option;
        fx.dyn = .empty;
        fx.h = call.Harness.init(t.allocator, .{
            .root = root,
            .ctx = &fx.ctx,
            .config = &fx.cfg,
            .dyn = &fx.dyn,
            .package_dir = .{ .ctx = fx, .dir = packageDir },
        }, .{});
    }

    fn deinit(fx: *Fx) void {
        fx.h.deinit();
        fx.dyn.deinit(t.allocator);
        fx.cfg.deinit();
        fx.tmp.cleanup();
        fx.arena.deinit();
    }

    fn packageDir(ctx: *anyopaque, package: u32) ?[]const u8 {
        const fx: *Fx = @ptrCast(@alignCast(ctx));
        return if (package == 7) fx.pkg_dir else null;
    }

    fn go(fx: *Fx, tool: []const u8, json_args: []const u8) !call.Reply {
        return fx.h.call(fx.arena.allocator(), tool, json_args);
    }

    /// The `python.run` arguments of `source`, with `extra` members (`,"timeout_s":1`).
    fn body(fx: *Fx, source: []const u8, extra: []const u8) ![]const u8 {
        const a = fx.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "{\"script\":");
        try json.writeStr(source, a, &out);
        try out.appendSlice(a, extra);
        try out.append(a, '}');
        return out.items;
    }

    /// Asks, answers yes: the `{task, state: running}` reply.
    fn start(fx: *Fx, source: []const u8, extra: []const u8) !call.Reply {
        const q = try fx.go("python.run", try fx.body(source, extra));
        return fx.h.answer(fx.arena.allocator(), q.ask.id, true);
    }

    /// Ticks until task `id` is not running; the task row.
    fn wait(fx: *Fx, id: []const u8) !Row {
        for (0..6000) |_| {
            try fx.h.tick();
            const row = fx.h.tasks.named(id).?;
            if (row.state != .running) return row.*;
            t.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
        return error.NeverEnded;
    }

    /// Runs `source` to its end after the person's yes.
    fn finish(fx: *Fx, source: []const u8, extra: []const u8) !Row {
        const r = try fx.start(source, extra);
        return fx.wait(taskOf(r));
    }
};

fn taskOf(r: call.Reply) []const u8 {
    const d = r.done;
    const at = std.mem.indexOf(u8, d, "\"task\":\"").? + 8;
    return d[at .. at + std.mem.indexOfScalar(u8, d[at..], '"').?];
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn sandboxOrSkip() !void {
    if (!platform.sandbox.available()) return error.SkipZigTest;
}

test "off: python.run answers off with no ask, whatever the mode of the call" {
    var fx: Fx = undefined;
    try fx.init(OFF);
    defer fx.deinit();
    const r = try fx.go("python.run", try fx.body("print(1)", ""));
    try t.expect(has(r.err, "off: python.run is off"));
    try t.expectEqual(@as(usize, 0), fx.h.waiting());
    // An unattended run that answers yes to every ask still gets the refusal.
    fx.h.ports.unattended = .yes;
    try t.expect(has((try fx.go("python.run", try fx.body("print(1)", ""))).err, "off:"));
    try t.expectEqual(@as(usize, 0), fx.h.tasks.rows.items.len);
}

test "Ask mode refuses python.run even when the option allows it" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    fx.h.ports.ask_mode = true;
    const r = try fx.go("python.run", try fx.body("print(1)", ""));
    try t.expect(has(r.err, "denied in Ask mode"));
}

test "every call asks with the script shown; no starts nothing, yes runs it" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const src = "print('hello from the card')";
    const q = try fx.go("python.run", try fx.body(src, ""));
    try t.expect(has(q.ask.why, src));
    const no = try fx.h.answer(fx.arena.allocator(), q.ask.id, false);
    try t.expect(has(no.err, "denied by you"));
    try t.expectEqual(@as(usize, 0), fx.h.tasks.rows.items.len);
    const row = try fx.finish(src, "");
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"stdout\":\"hello from the card\\n\""));
    try t.expect(has(row.out, "\"exit\":0"));
    // A yes once is never a rule: the next call asks again.
    try t.expect((try fx.go("python.run", try fx.body(src, ""))) == .ask);
}

test "the script sees an empty environment and its own folder as HOME" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const src = "import os\nprint(sorted(k for k in os.environ if k.startswith(('SENTINEL', " ++
        "'HTTP', 'ANTHROPIC', 'USER', 'SSH'))))\nprint(os.environ['HOME'] == os.getcwd())\n";
    const row = try fx.finish(src, "");
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"stdout\":\"[]\\nTrue\\n\""));
}

test "a script past its timeout is killed and the row says so" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const started = std.Io.Timestamp.now(t.io, .awake);
    const row = try fx.finish("import time\ntime.sleep(60)\n", ",\"timeout_s\":1");
    try t.expectEqual(.failed, row.state);
    try t.expect(has(row.out, "timed out after 1 s"));
    const took = started.durationTo(std.Io.Timestamp.now(t.io, .awake)).toMilliseconds();
    try t.expect(took < 20_000);
}

test "output past the cap is cut to its last 4 KiB, after the files, and says so" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const row = try fx.finish("print('y' * 2_000_000)\nprint('end')\n", "");
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"stdout_cut\":true"));
    try t.expect(row.out.len < 8 << 10);
    const files = std.mem.indexOf(u8, row.out, "\"artifacts\":").?;
    try t.expect(files < std.mem.indexOf(u8, row.out, "\"stdout\":").?);
    try t.expect(has(row.out, "end\\n\""));
}

test "files the script writes come back as artifacts; inputs are copied in" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const src = "rows = open('in/data/x.csv').read().split()\n" ++
        "open('out/sum.txt', 'w').write(str(len(rows)))\n";
    const row = try fx.finish(src, ",\"inputs\":[\"data/x.csv\"]");
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"file\":\"out/sum.txt\",\"bytes\":1,\"artifact\":\""));
    const at = std.mem.indexOf(u8, row.out, "\"artifact\":\"").? + 12;
    const id = row.out[at .. at + 16];
    const ask = try std.fmt.allocPrint(fx.arena.allocator(), "{{\"id\":\"{s}\"}}", .{id});
    const read = try fx.go("artifact.read", ask);
    try t.expect(has(read.done, "\"text\":\"2\""));
    // The project itself is untouched: nothing of `out/` was merged.
    try t.expectError(error.FileNotFound, fx.tmp.dir.access(t.io, "out/sum.txt", .{}));
}

test "stage: an out/ file is staged into the project, written only on Accept" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const src = "import os\nos.makedirs('out/layout', exist_ok=True)\n" ++
        "open('out/layout/pair.gds', 'wb').write(bytes([0, 6, 0, 2, 0x80, 0xff]))\n";
    const row = try fx.finish(src, ",\"stage\":[\"layout/pair.gds\",\"layout/none.gds\"]");
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"staged\":[{\"path\":\"layout/pair.gds\",\"bytes\":6}"));
    try t.expect(has(row.out, "{\"path\":\"layout/none.gds\",\"not_staged\":" ++
        "\"not a file the script wrote under out/ (at most 8 MiB): out/layout/none.gds"));
    try t.expectEqual(@as(usize, 1), fx.h.files.items.len);
    try t.expectError(error.FileNotFound, fx.tmp.dir.access(t.io, "layout/pair.gds", .{}));
    var said: std.ArrayList(u8) = .empty;
    try @import("test_call.zig").acceptShown(&fx.h, fx.arena.allocator(), &said);
    const a = fx.arena.allocator();
    const got = try fx.tmp.dir.readFileAlloc(t.io, "layout/pair.gds", a, .limited(64));
    try t.expectEqualSlices(u8, &.{ 0, 6, 0, 2, 0x80, 0xff }, got);
    // Refused before anything runs: out of the project, Schemify's state, a design document.
    for ([_][2][]const u8{
        .{ "../x.gds", "with no .." },
        .{ ".schemify/x", "Schemify's own state" },
        .{ ".schemify/tools/layout/a/b/c.gds", "Schemify's own state" },
        .{ "a.shcomp", "a design document" },
    }) |c| {
        const extra = try std.fmt.allocPrint(a, ",\"stage\":[\"{s}\"]", .{c[0]});
        try t.expect(has((try fx.start("print(1)", extra)).err, c[1]));
    }
    try t.expectEqual(@as(usize, 1), fx.h.tasks.rows.items.len);
    // A block's GDS may go where the layout checks read it.
    const gds = "import os\nos.makedirs('out/.schemify/tools/layout/dp', exist_ok=True)\n" ++
        "open('out/.schemify/tools/layout/dp/dp.gds', 'wb').write(b'g')\n";
    const at = try fx.finish(gds, ",\"stage\":[\".schemify/tools/layout/dp/dp.gds\"]");
    try t.expect(has(at.out, "{\"path\":\".schemify/tools/layout/dp/dp.gds\",\"bytes\":1}"));
}

test "links and FIFOs a script leaves are neither read, staged nor waited for" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const src = "import os\nos.symlink('../../../../../data', 'out/d')\n" ++
        "assert os.path.isdir('out/d')\n" ++
        "os.symlink('/etc/passwd', 'out/l')\nos.mkfifo('out/p')\n" ++
        "open('out/ok', 'w').write('x')\nos.remove('stderr.txt')\nos.mkfifo('stderr.txt')\n";
    const row = try fx.finish(src, ",\"stage\":[\"l\",\"p\",\"d/x.csv\"]");
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"artifacts\":[{\"file\":\"out/ok\",\"bytes\":1,"));
    try t.expect(!has(row.out, "\"file\":\"out/d/") and !has(row.out, "1,2"));
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, row.out, "\"not_staged\""));
    try t.expectEqual(@as(usize, 0), fx.h.files.items.len);
}

test "no more files are listed than the session keeps" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const row = try fx.finish("for i in range(20): open('out/%02d' % i, 'w').write(str(i))\n", "");
    try t.expectEqual(@as(usize, 16), std.mem.count(u8, row.out, "\"artifact\":"));
    try t.expect(has(row.out, "{\"skipped\":\"4 more files: write at most 16\"}"));
    const at = std.mem.indexOf(u8, row.out, "\"artifact\":\"").? + 12;
    const id = row.out[at..][0..16];
    const ask = try std.fmt.allocPrint(fx.arena.allocator(), "{{\"id\":\"{s}\"}}", .{id});
    try t.expect((try fx.go("artifact.read", ask)) == .done);
}

test "a provider's row is not the model's to call: it names the core tool" {
    var fx: Fx = undefined;
    try fx.init(OFF);
    defer fx.deinit();
    const pkg = "schemify 1 tools\ntool e.draw\n  effect read\n  runs plugin\n  provides draw\n" ++
        "  doc \"d\"\n  example \"{}\"\n";
    try t.expect((try fx.dyn.add(t.allocator, 7, pkg, .read)) == .ok);
    const r = try fx.go("e.draw", "{}");
    try t.expectEqualStrings("e.draw: call netlist.draw instead", r.err);
}

test "the script gets the active kit's PDK_ROOT; it reads the kit and cannot write it" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(t.io, "pdks/sky130A");
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "pdks/sky130A/rules", .data = "kit" });
    const manifest = "schemify 1 project\n\nset PDK sky130A\nset PDK_ROOT pdks\n";
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "schemify.project", .data = manifest });
    const src = "import os\nr = os.environ['PDK_ROOT']\nprint(r.endswith('/pdks'), " ++
        "open(r + '/sky130A/rules').read())\n" ++
        "try:\n    open(r + '/x', 'w'); print('wrote')\nexcept OSError: print('read-only')\n";
    const bare = try fx.finish(src, "");
    try t.expectEqual(.done, bare.state);
    try t.expect(has(bare.out, "\"stdout\":\"True kit\\n"));
    if (!platform.sandbox.available()) return;
    fx.cfg.table.opts.agent_python = ASK;
    const boxed = try fx.finish(src, "");
    try t.expectEqual(.done, boxed.state);
    try t.expect(has(boxed.out, "\"stdout\":\"True kit\\nread-only\\n\""));
}

test "kit text a plugin's project script answers is scrubbed: the kit is learned before it runs" {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    const secret = "vth0 = 0.4523456 tox = 4.1e-9 u0 = 0.03";
    try w.write("pdks/sky130A/libs.tech/ngspice/m.spice", secret ++ "\n");
    try w.write("schemify.project", "schemify 1 project\n\nset PDK sky130A\nset PDK_ROOT pdks\n");
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(t.allocator);
    const src = "schemify 1 tools\ntool p.script\n  effect read\n  runs plugin\n  provides " ++
        "script.run\n  doc \"d\"\n  example \"{}\"\n";
    _ = (try d.add(t.allocator, 7, src, .read)).ok;
    var plugin: fakes.Plugin = .{ .reply = "{\"why\":\"" ++ secret ++ "\"}" };
    var h = w.harness(.{ .root = "", .dyn = &d, .plugin = plugin.port() });
    defer h.deinit();
    const r = try h.call(a, "tools.call", "{\"name\":\"p.script\",\"args\":{}}");
    try t.expectEqual(@as(u32, 1), plugin.calls);
    try t.expect(!has(r.done, "0.4523456"));
}

test "kit text a script prints is scrubbed from what the agent reads (models, includes, decks)" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const files = [_][2][]const u8{
        .{ "pdks/sky130A/libs.tech/ngspice/models.spice", ".include \"corner.spice\"\n" ++
            ".param secret_vth_offset = 0.4321\n.model nfet nmos level=54 toxe=4.1e-9\n" },
        .{ "pdks/sky130A/libs.tech/ngspice/corner.spice", ".param secret_mobility = 1.2345\n" },
        .{ "pdks/sky130A/libs.tech/klayout/drc/sky130A.drc", "secret_rule_space = 0.1234\n" },
        .{ "schemify.project", "schemify 1 project\n\nset PDK sky130A\nset PDK_ROOT pdks\n" },
    };
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |d| try fx.tmp.dir.createDirPath(t.io, d);
        try fx.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
    }
    const src = "import os\nr = os.environ['PDK_ROOT'] + '/sky130A/libs.tech/'\n" ++
        "for f in ('ngspice/models.spice', 'ngspice/corner.spice', 'klayout/drc/sky130A.drc'):\n" ++
        "    print(open(r + f).read())\nprint('plain output stays visible')\n";
    const r = try fx.start(src, "");
    const id = taskOf(r);
    _ = try fx.wait(id);
    const q = try std.fmt.allocPrint(fx.arena.allocator(), "{{\"task\":\"{s}\"}}", .{id});
    const seen = (try fx.go("task.status", q)).done;
    try t.expect(has(seen, "plain output stays visible"));
    for ([_][]const u8{ "secret_vth_offset", "secret_mobility", "secret_rule_space", "toxe" }) |m| {
        if (has(seen, m)) std.debug.print("kit text leaked: {s}\n{s}\n", .{ m, seen });
        try t.expect(!has(seen, m));
    }
}

test "rla is importable from python.run, and its GDS can be staged" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const src = "import os, rla\nos.makedirs('out/layout', exist_ok=True)\n" ++
        "open('out/layout/r.gds', 'wb').write(rla.__name__.encode())\n" ++
        "print(callable(rla.gds_bytes))\n";
    const row = try fx.finish(src, ",\"stage\":[\"layout/r.gds\"]");
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"stdout\":\"True\\n\""));
    try t.expect(has(row.out, "{\"path\":\"layout/r.gds\",\"bytes\":3}"));
    try t.expectEqual(@as(usize, 1), fx.h.files.items.len);
}

test "an input outside the project is refused before anything starts" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const r = try fx.start("print(1)", ",\"inputs\":[\"../secret\"]");
    try t.expect(has(r.err, "outside the project"));
    try t.expectEqual(@as(usize, 0), fx.h.tasks.rows.items.len);
}

test "a failing script's row carries its exit status and stderr" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const src = "import sys\nopen('out/half.txt', 'w').write('x')\n" ++
        "sys.stderr.write('boom\\n')\nsys.exit(3)\n";
    const row = try fx.finish(src, "");
    try t.expectEqual(.failed, row.state);
    try t.expect(has(row.out, "artifacts: [{\"file\":\"out/half.txt\",\"bytes\":1,"));
    try t.expect(has(row.out, "exit status: 3"));
    try t.expect(has(row.out, "stderr: boom"));
}

test "a script that ends the interpreter without returning is a failure" {
    var fx: Fx = undefined;
    try fx.init(BARE);
    defer fx.deinit();
    const row = try fx.finish("import os\nos._exit(0)\n", "");
    try t.expectEqual(.failed, row.state);
    try t.expect(has(row.out, "without returning"));
}

test "ask needs the sandbox: it confines files and the network, or refuses" {
    var fx: Fx = undefined;
    try fx.init(ASK);
    defer fx.deinit();
    if (!platform.sandbox.available()) {
        const q = try fx.go("python.run", try fx.body("print(1)", ""));
        const r = try fx.h.answer(fx.arena.allocator(), q.ask.id, true);
        try t.expect(has(r.err, "needs the OS sandbox"));
        return;
    }
    const src = "import os, socket\n" ++
        "try:\n    open('/etc/passwd').read(1); print('read')\nexcept OSError: print('denied')\n" ++
        "try:\n    s = socket.socket(); s.connect(('127.0.0.1', 9)); print('connected')\n" ++
        "except OSError as e: print('net', e.errno)\n" ++
        "open('out/ok.txt', 'w').write('x')\n";
    const row = try fx.finish(src, "");
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"sandboxed\":true"));
    try t.expect(has(row.out, "denied\\n"));
    if (platform.sandbox.tcpDenied()) try t.expect(has(row.out, "net 13"));
    try t.expect(has(row.out, "out/ok.txt"));
}

test "a link where the operation directory belongs: nothing runs and nothing is written there" {
    try sandboxOrSkip();
    for ([_][]const u8{ ".schemify/tools/python", ".schemify/tools" }) |link| {
        var fx: Fx = undefined;
        try fx.init(ASK);
        defer fx.deinit();
        const a = fx.arena.allocator();
        const cwd = std.Io.Dir.cwd();
        const out = ".zig-cache/python-link-target";
        try cwd.deleteTree(t.io, out);
        try cwd.createDirPath(t.io, out ++ "/python");
        defer cwd.deleteTree(t.io, out) catch {};
        const real = try cwd.realPathFileAlloc(t.io, out, a);
        const root = fx.h.ports.root;
        const at = try std.fs.path.join(a, &.{ root, link });
        try cwd.deleteTree(t.io, at);
        try cwd.createDirPath(t.io, std.fs.path.dirname(at).?);
        try cwd.symLink(t.io, real, at, .{ .is_directory = true });
        const r = try fx.start("open('out/pwn.txt', 'w').write('x')\n", "");
        try t.expect(r == .err);
        try t.expect(has(r.err, "link"));
        var d = try cwd.openDir(t.io, out, .{ .iterate = true });
        defer d.close(t.io);
        var walk = try d.walk(a);
        while (try walk.next(t.io)) |e| try t.expect(e.kind == .directory);
    }
}

test "a package's python tool runs through the runner with its arguments" {
    var fx: Fx = undefined;
    try fx.init(OFF);
    defer fx.deinit();
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/scripts/hello.py", .data = "import json\n" ++
        "a = json.load(open('in/args.json'))\nprint('hello', a['who'])\n" });
    try t.expect((try fx.dyn.add(t.allocator, 7, PKG, .read)) == .ok);
    const r = try fx.go("pkg.hello", "{\"who\":\"ada\",\"inputs\":null}");
    if (!platform.sandbox.available()) {
        // Untrusted code is never run bare: the person must choose ask-unsandboxed.
        try t.expect(has(r.err, "only where the OS sandbox exists"));
        fx.cfg.table.opts.agent_python = BARE;
        const again = try fx.go("pkg.hello", "{\"who\":\"ada\",\"inputs\":null}");
        const row = try fx.wait(taskOf(again));
        try t.expect(has(row.out, "hello ada"));
        return;
    }
    const row = try fx.wait(taskOf(r));
    try t.expectEqual(.done, row.state);
    try t.expect(has(row.out, "\"stdout\":\"hello ada\\n\""));
    try t.expect(has(row.out, "\"sandboxed\":true"));
}

test "a package row's script must stay inside its package" {
    var fx: Fx = undefined;
    try fx.init(OFF);
    defer fx.deinit();
    const a = fx.arena.allocator();
    const bad = try std.mem.replaceOwned(u8, a, PKG, "scripts/hello.py", "../x.py");
    switch (try fx.dyn.add(t.allocator, 7, bad, .read)) {
        .ok => return error.Accepted,
        .rejected => |e| try t.expect(has(e.why, "script path inside the package")),
    }
}

fn sprackOrSkip() !void {
    if (t.environ.getPosix("SCHEMIFY_SPRACK") == null) return error.SkipZigTest;
}

/// Starts the netlist plugin for the fixture's project and lends its rows and door to `fx`.
fn withSprack(fx: *Fx) !Sprack {
    const a = fx.arena.allocator();
    var plug = (try Sprack.start(t.allocator, a, t.io, fx.root, &fx.env)).?;
    errdefer plug.deinit();
    const added = try fx.dyn.add(t.allocator, 0, plug.tools, .read);
    try t.expect(added == .ok);
    fx.h.ports.plugin = plug.door();
    return plug;
}

const DECK = "* t\nR1 a b 1k\n.end\n";

/// The answer of a long host-written tool: starts it, ticks until its task settles.
fn finishLong(fx: *Fx, tool: []const u8, args: []const u8) !Row {
    const r = try fx.go(tool, args);
    return fx.wait(taskOf(r));
}

test "netlist.translate and netlist.to_script are jobs; the frame never waits for SPRack" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init(OFF);
    defer fx.deinit();
    var plug = try withSprack(&fx);
    defer plug.deinit();
    try fx.tmp.dir.createDirPath(t.io, "models");
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "models/a.sp", .data = DECK });
    const args = "{\"path\":\"models/a.sp\",\"from\":\"ngspice\",\"to\":\"xyce\",\"strict\":null}";
    // The call answers {task, state: running} at once, with no ask.
    const r = try fx.go("netlist.translate", args);
    try t.expect(has(r.done, "\"state\":\"running\""));
    const tr = try fx.wait(taskOf(r));
    try t.expectEqual(.done, tr.state);
    try t.expect(has(tr.out, "\"deck\":\"* t\\nR1 a b 1k\\n.end\\n\""));
    try t.expect(has(tr.out, "\"report\":["));
    const script_args = "{\"path\":\"models/a.sp\",\"from\":\"ngspice\"}";
    const sc = try finishLong(&fx, "netlist.to_script", script_args);
    try t.expectEqual(.done, sc.state);
    try t.expect(has(sc.out, "sprack.Circuit"));
    // The operation directories are removed once the answer is read.
    var left: std.ArrayList([]const u8) = .empty;
    const dir = try std.fs.path.join(fx.arena.allocator(), &.{ fx.root, ".schemify/tools/python" });
    try platform.fs.listFiles(t.io, fx.arena.allocator(), dir, &.{}, &left);
    try t.expectEqual(@as(usize, 0), left.items.len);
}

test "the host-written launchers report SPRack's errors and refuse paths outside the project" {
    try sprackOrSkip();
    var fx: Fx = undefined;
    try fx.init(OFF);
    defer fx.deinit();
    var plug = try withSprack(&fx);
    defer plug.deinit();
    try fx.tmp.dir.writeFile(t.io, .{ .sub_path = "data/a.sp", .data = DECK });
    const bad = try finishLong(&fx, "netlist.translate", "{\"path\":\"data/a.sp\"," ++
        "\"from\":\"nope\",\"to\":\"xyce\",\"strict\":null}");
    try t.expectEqual(.failed, bad.state);
    try t.expect(has(bad.out, "unknown dialect 'nope'"));
    // A path outside the project, or a missing file, is refused before any child starts.
    const out = try fx.go("netlist.to_script", "{\"path\":\"../a.sp\",\"from\":\"ngspice\"}");
    try t.expect(has(out.err, "outside the project"));
    const gone = try fx.go("netlist.to_script", "{\"path\":\"data/none.sp\",\"from\":\"ngspice\"}");
    try t.expect(has(gone.err, "none.sp"));
}
