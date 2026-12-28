//! End to end through SPRack: the RC bench's corners ff tt × sweep rsw on ngspice give the results
//! file (tests/fixtures/run/rc_ngspice.results) byte for byte but the design line, the keys and
//! design hashes equal the (rc.keys), and a failing deck names its error. Needs `$SCHEMIFY_SPRACK`
//! and `ngspice` (the dev shell); skipped otherwise unless `SCHEMIFY_REQUIRE_SIMULATORS` is set.
//! Run from the repo root.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const run = @import("run.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

pub const Proj = struct {
    p: doc.project.Project,
    top: doc.open.DocHandle = undefined,

    fn init(a: std.mem.Allocator) !Proj {
        return initFrom(a, "rc", &.{ "res.shprim", "cap.shprim", "tb.shbench" });
    }

    /// The cells `names` of fixture folder `dir`, indexed and opened; the bench is the top.
    pub fn initFrom(a: std.mem.Allocator, dir: []const u8, names: []const []const u8) !Proj {
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        var pr: Proj = .{ .p = try doc.project.Project.init(gpa, null, null, 7, &diags) };
        errdefer pr.p.deinit(gpa);
        const listing = try a.alloc(doc.index.File, names.len);
        for (names, listing) |n, *f| f.* = .{
            .path = n,
            .bytes = try fixture(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, n })),
        };
        var pd: std.ArrayList(doc.index.PathDiag) = .empty;
        defer pd.deinit(gpa);
        _ = try pr.p.indexLibrary(gpa, "", "", listing, &pd);
        for (listing) |f| {
            const o = try pr.p.open(gpa, "", f.path, f.bytes, null, &diags);
            gpa.free(o.diags);
            if (std.mem.endsWith(u8, f.path, ".shbench")) pr.top = o.handle;
        }
        return pr;
    }
};

fn fixture(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(a, "tests/fixtures/run/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
}

/// The RC plan and its 6 jobs (corners ff tt × sweep rsw).
fn rcJobs(a: std.mem.Allocator, pr: *const Proj, jobs: *run_entity.Jobs) !run_entity.Plan {
    var err: run_entity.PlanError = .{};
    const plan = try run_entity.plan.read(a, pr.p.doc(pr.top).?, &err);
    try run_entity.jobs.expand(
        gpa,
        a,
        &plan,
        .{ .corners = &.{ "ff", "tt" }, .sweeps = &.{"rsw"} },
        jobs,
        &err,
    );
    return plan;
}

test "keys and design hashes equal the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var pr = try Proj.init(a);
    defer pr.p.deinit(gpa);
    var jobs = run_entity.Jobs.init(gpa);
    defer jobs.deinit(gpa);
    _ = try rcJobs(a, &pr, &jobs);
    const golden = try fixture(a, "rc.keys");
    var lines = std.mem.splitScalar(u8, golden, '\n');
    _ = lines.next();
    var key: std.ArrayList(u8) = .empty;
    for (0..jobs.len()) |j| {
        key.clearRetainingCapacity();
        try jobs.writeKey(a, @intCast(j), &key);
        try std.testing.expectEqualStrings(lines.next().?, key.items);
    }
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, "# design")) break;
    const d = try run.prepare.design(gpa, a, .{ .project = &pr.p, .top = pr.top }, &jobs, .ngspice);
    try std.testing.expectEqualStrings(lines.next().?, &std.fmt.bytesToHex(d.ok, .lower));
}

pub fn have(env: *const std.process.Environ.Map, a: std.mem.Allocator) !?[]const u8 {
    const require = env.get("SCHEMIFY_REQUIRE_SIMULATORS") != null;
    const sprack = env.get("SCHEMIFY_SPRACK") orelse {
        if (require) return error.SprackMissing;
        std.debug.print("SCHEMIFY_SPRACK unset: skipping\n", .{});
        return null;
    };
    var ctxmap = try env.clone(a);
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &ctxmap };
    var out = try platform.process.spawn(&ctx, ".", &.{ "ngspice", "--version" }, "", &.{});
    defer out.deinit(gpa);
    if (out.status != 0) {
        if (require) return error.NgspiceMissing;
        std.debug.print("ngspice not on PATH: skipping\n", .{});
        return null;
    }
    return sprack;
}

test "rc sweep and corners on ngspice through SPRack give the recorded results" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try std.testing.environ.createMap(a);
    const sprack = (try have(&env, a)) orelse return;
    var pr = try Proj.init(a);
    defer pr.p.deinit(gpa);
    var jobs = run_entity.Jobs.init(gpa);
    defer jobs.deinit(gpa);
    const plan = try rcJobs(a, &pr, &jobs);
    const sim = run.tools.builtin("ngspice").?;
    const in: run.prepare.Design = .{ .project = &pr.p, .top = pr.top };
    const digest = (try run.prepare.design(gpa, a, in, &jobs, run.prepare.emitDialect(sim))).ok;
    var results = try run_entity.Results.init(gpa, &plan, digest);
    defer results.deinit(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    const dir = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}/run", .{ cwd, tmp.sub_path });
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    var r = run.Runner.init(
        &ctx,
        .{ .sim = sim, .python_path = &.{sprack}, .dir = dir, .workers = 4 },
    );
    defer r.deinit();
    for (0..jobs.len()) |jj| {
        const j: u32 = @intCast(jj);
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const t: run.prepare.Tables = .{ .jobs = &jobs, .results = &results };
        const p = (try run.prepare.prepare(gpa, &scratch, in, t, j, sim)) orelse continue;
        defer gpa.free(p.deck);
        try r.submit(&jobs, &results, j, p.deck, p.sources);
    }
    var finished: std.ArrayList(u32) = .empty;
    defer finished.deinit(gpa);
    try r.wait(&plan, &jobs, &results, &finished);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try run_entity.results_file.write(gpa, &jobs, &results, &text);
    const want = try fixture(a, "rc_ngspice.results");
    // The design line hashes the text netlist inputs; compare everything after it.
    const body = text.items[std.mem.indexOfScalar(u8, text.items, '\n').? + 76 ..];
    try std.testing.expectEqualStrings(want[std.mem.indexOfScalar(u8, want, '\n').? + 76 ..], body);
    for (0..jobs.len()) |j| try std.testing.expectEqual(run_entity.State.done, jobs.state.items[j]);
    // The file reads back and writes the same bytes.
    const back = (try run_entity.results_file.read(gpa, a, text.items)).ok;
    var jb = back.jobs;
    var rb = back.results;
    defer jb.deinit(gpa);
    defer rb.deinit(gpa);
    var again: std.ArrayList(u8) = .empty;
    defer again.deinit(gpa);
    try run_entity.results_file.write(gpa, &jb, &rb, &again);
    try std.testing.expectEqualStrings(text.items, again.items);
    const saved = try r.save(a, &jobs, &results);
    try std.testing.expect(saved == .ok);
}

pub fn tmpPath(a: std.mem.Allocator, t: *const std.testing.TmpDir) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(io, a);
    return std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ cwd, t.sub_path });
}

fn rcStart(pr: *const Proj, root: []const u8) run.spine.Start {
    return .{
        .design = .{ .project = &pr.p, .top = pr.top },
        .select = .{ .corners = &.{ "ff", "tt" }, .sweeps = &.{"rsw"} },
        .cfg = .{
            .sim = run.tools.builtin("ngspice").?,
            .python_path = &.{},
            .dir = "",
            .workers = 4,
        },
        .root = root,
    };
}

test "spine: the RC bench runs through run as recorded and saves its bench sidecar" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try std.testing.environ.createMap(a);
    const sprack = (try have(&env, a)) orelse return;
    var pr = try Proj.init(a);
    defer pr.p.deinit(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    var s = rcStart(&pr, try tmpPath(a, &tmp));
    s.cfg.python_path = try a.dupe([]const u8, &.{sprack});
    var r = (try run.Run.start(&ctx, a, s)).ok;
    defer r.deinit(gpa);
    // Bounded: two jobs per call, then the children exit or time out.
    while (!r.idle()) {
        _ = try r.submitNext(gpa, s.design, 2);
        try r.poll();
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqual(6, r.finished.items.len);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try run_entity.results_file.write(gpa, &r.jobs, &r.results, &text);
    const want = try fixture(a, "rc_ngspice.results");
    const body = text.items[std.mem.indexOfScalar(u8, text.items, '\n').? + 76 ..];
    try std.testing.expectEqualStrings(want[std.mem.indexOfScalar(u8, want, '\n').? + 76 ..], body);
    const dir = (try r.save(io, a, "tb")).ok;
    const side_path = try std.fs.path.join(a, &.{ dir, "bench" });
    const side = try std.Io.Dir.cwd().readFileAlloc(io, side_path, a, .limited(64));
    try std.testing.expectEqualStrings("tb\n", side);
    try std.testing.expect(std.mem.endsWith(u8, std.fs.path.dirname(dir).?, ".schemify/runs"));
}

test "spine: cancel drops unsubmitted jobs; a refused selection names the plan error" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try std.testing.environ.createMap(a);
    var pr = try Proj.init(a);
    defer pr.p.deinit(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    var s = rcStart(&pr, try tmpPath(a, &tmp));
    var r = (try run.Run.start(&ctx, a, s)).ok;
    defer r.deinit(gpa);
    try std.testing.expectEqual(1, try r.submitNext(gpa, s.design, 1));
    try std.testing.expectEqual(run_entity.State.queued, r.jobs.state.items[0]);
    try r.cancel(gpa);
    try std.testing.expect(r.idle());
    for (0..6) |j| try std.testing.expectEqual(run_entity.State.cancelled, r.jobs.state.items[j]);
    s.select = .{ .corners = &.{"nope"} };
    const refused = (try run.Run.start(&ctx, a, s)).err;
    try std.testing.expect(std.mem.startsWith(u8, refused, "bench: PlanError { record: \""));
}

// The square law: a level-1 NMOS in saturation (vgs 0.9, vt
// 0.5, kp 200µ, W/L 1) gives id = 16 µA and gm = 80 µS through the saved `@dev[param]` vectors,
// also inside a schematic subcircuit and a PDK device's own model subcircuit; the unresolvable
// signals fail only their outputs.
test "op() outputs on ngspice match the square law" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try std.testing.environ.createMap(a);
    const sprack = (try have(&env, a)) orelse return;
    const names = [_][]const u8{ "nmos.shprim", "xfet.shprim", "amp.shcomp", "tb.shbench" };
    var pr = try Proj.initFrom(a, "op", &names);
    defer pr.p.deinit(gpa);
    var perr: run_entity.PlanError = .{};
    const plan = try run_entity.plan.read(a, pr.p.doc(pr.top).?, &perr);
    var jobs = run_entity.Jobs.init(gpa);
    defer jobs.deinit(gpa);
    _ = try jobs.push(gpa, .{}, &perr);
    const sim = run.tools.builtin("ngspice").?;
    const in: run.prepare.Design = .{ .project = &pr.p, .top = pr.top };
    const digest = (try run.prepare.design(gpa, a, in, &jobs, run.prepare.emitDialect(sim))).ok;
    var results = try run_entity.Results.init(gpa, &plan, digest);
    defer results.deinit(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    const cfg: run.tools.Config = .{
        .sim = sim,
        .python_path = try a.dupe([]const u8, &.{sprack}),
        .dir = try std.fs.path.join(a, &.{ try tmpPath(a, &tmp), "run" }),
    };
    var r = run.Runner.init(&ctx, cfg);
    defer r.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const t: run.prepare.Tables = .{ .jobs = &jobs, .results = &results };
    const p = (try run.prepare.prepare(gpa, &scratch, in, t, 0, sim)) orelse {
        std.debug.print("prepare: {s}\n", .{results.error_message.items[0]});
        return error.TestUnexpectedResult;
    };
    defer gpa.free(p.deck);
    try r.submit(&jobs, &results, 0, p.deck, p.sources);
    var finished: std.ArrayList(u32) = .empty;
    defer finished.deinit(gpa);
    try r.wait(&plan, &jobs, &results, &finished);
    // The nodev/nopar/subckt ops fail by design (X004 rows): print only when the job failed.
    if (jobs.state.items[0] != .done) {
        for (results.error_message.items) |m| std.debug.print("op error: {s}\n", .{m});
    }
    try std.testing.expectEqual(run_entity.State.done, jobs.state.items[0]);
    const want = [_]struct { []const u8, f64 }{
        .{ "gm1", 80e-6 }, .{ "id1", 16e-6 }, .{ "gmid", 5.0 },
        .{ "id2", 16e-6 }, .{ "gm3", 80e-6 },
    };
    for (want) |w| {
        const v = results.valueOf(0, plan.output(w[0]).?) orelse {
            std.debug.print("no value for {s}\n", .{w[0]});
            return error.TestExpectedValue;
        };
        try std.testing.expectApproxEqRel(w[1], v, 1e-5);
    }
    for ([_][]const u8{ "nodev", "nopar", "subckt" }) |o|
        try std.testing.expect(results.valueOf(0, plan.output(o).?) == null);
    // ngspice writes the unknown `foo` as `v(@mm1[foo])`: still the X004 on that output.
    var nopar = false;
    for (results.error_message.items) |m| {
        if (std.mem.indexOf(u8, m, "no vector `@mm1[foo]` in the operating point") != null and
            std.mem.startsWith(u8, m, "X004")) nopar = true;
    }
    try std.testing.expect(nopar);
}

test "opVectors resolves the same op() vectors as prepare, with no simulator" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{ "nmos.shprim", "xfet.shprim", "amp.shcomp", "tb.shbench" };
    var pr = try Proj.initFrom(a, "op", &names);
    defer pr.p.deinit(gpa);
    var perr: run_entity.PlanError = .{};
    const plan = try run_entity.plan.read(a, pr.p.doc(pr.top).?, &perr);
    var jobs = run_entity.Jobs.init(gpa);
    defer jobs.deinit(gpa);
    _ = try jobs.push(gpa, .{}, &perr);
    const sim = run.tools.builtin("ngspice").?;
    const in: run.prepare.Design = .{ .project = &pr.p, .top = pr.top };
    const digest = (try run.prepare.design(gpa, a, in, &jobs, run.prepare.emitDialect(sim))).ok;
    var full = try run_entity.Results.init(gpa, &plan, digest);
    defer full.deinit(gpa);
    var only = try run_entity.Results.init(gpa, &plan, digest);
    defer only.deinit(gpa);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const t_full: run.prepare.Tables = .{ .jobs = &jobs, .results = &full };
    const p = (try run.prepare.prepare(gpa, &scratch, in, t_full, 0, sim)).?;
    defer gpa.free(p.deck);
    var scratch2: std.heap.ArenaAllocator = .init(gpa);
    defer scratch2.deinit();
    const t_only: run.prepare.Tables = .{ .jobs = &jobs, .results = &only };
    const none = try run.prepare.opVectors(gpa, &scratch2, in, t_only, 0, sim);
    try std.testing.expectEqual(@as(?[]const u8, null), none);
    // Anchored: the vector of M1's gm is the saved device parameter, not just equal on both sides.
    var found = false;
    for (full.op_vector.items) |v| switch (v) {
        .vector => |t| found = found or std.mem.eql(u8, t, "@mm1[gm]"),
        .missing => {},
    };
    try std.testing.expect(found);
    try std.testing.expectEqual(full.op_vector.items.len, only.op_vector.items.len);
    for (full.op_vector.items, only.op_vector.items) |x, y| switch (x) {
        .vector => |v| try std.testing.expectEqualStrings(v, y.vector),
        .missing => |m| {
            try std.testing.expectEqual(m.code, y.missing.code);
            try std.testing.expectEqualStrings(m.why, y.missing.why);
        },
    };
}
