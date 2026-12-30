//! The gm/Id plugin that ships with the app (GmIdW's `schemify/`), behind the process
//! ABI) through the bridge: the goldens of tests/fixtures/gmid (GmIdW's own numbers over the two
//! sky130 sample tables) answer through `<prefix>.f(...)` calls, a cell's `var` row evaluates
//! through elab, the tools answer through the package rows, and a plugin that has no consent
//! does not start. Skips without the Python bundle (`SCHEMIFY_SPRACK`, `zig build python`).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures
// tidy: allow-file(function-too-long) one fixture and its checks per test

const std = @import("std");
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const packages = @import("../../packages/packages.zig");
const platform = @import("../../platform/platform.zig");
const bridge = @import("bridge.zig");

const t = std.testing;
const gpa = t.allocator;
const Bridge = bridge.Bridge;
const FIX = "tests/fixtures/gmid";

/// The project, the process context and the bridge with the built-in plugin on.
const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,
    notes: std.ArrayList([]const u8) = .empty,
    b: *Bridge,

    fn init(w: *World, spec: packages.PackSpec) !void {
        const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
        w.arena = .init(gpa);
        errdefer w.arena.deinit();
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        errdefer w.tmp.cleanup();
        for ([_][]const u8{ "gmid.chars", "nfet_01v8.glut", "pfet_01v8.glut" }) |name| {
            const from = try std.fs.path.join(a, &.{ FIX, name });
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        w.env = try t.environ.createMap(a);
        w.ctx = .{ .io = t.io, .gpa = gpa, .environ = &w.env };
        w.notes = .empty;
        w.b = try Bridge.create(gpa);
        errdefer w.b.destroy();
        const n = try w.b.enableProcesses(&w.ctx, a, w.root, .{
            .specs = &.{spec},
            .pydirs = &.{py},
            .notes = &w.notes,
        });
        if (n == 0) {
            for (w.notes.items) |note| std.debug.print("{s}\n", .{note});
            return error.PluginNotStarted;
        }
        @import("test_host.zig").upAll(w.b);
    }

    fn deinit(w: *World) void {
        w.b.destroy();
        w.tmp.cleanup();
        w.arena.deinit();
    }
};

const BUILTIN: packages.PackSpec = .{ .name = "gmid", .source = .{ .builtin = "gmid" } };

fn num(x: f64) expr.Value {
    return .{ .num = x };
}

fn near(a: f64, b: f64) bool {
    return a == b or @abs(a - b) <= 1e-9 * @abs(b) or @abs(a - b) < 1e-300;
}

fn value(r: ?elab.values.FuncResult) !f64 {
    return switch (r.?) {
        .value => |v| v.num,
        .err => |e| {
            std.debug.print("error {t}: {s}\n", .{ e.code, e.msg });
            return error.FuncError;
        },
    };
}

test "calls.tsv: GmIdW's numbers through the plugin" {
    var w: World = undefined;
    try w.init(BUILTIN);
    defer w.deinit();
    const f = w.b.registry();
    const text = try read("calls.tsv");
    defer gpa.free(text);
    var n: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var c = std.mem.splitScalar(u8, line, '\t');
        const name = c.next().?;
        var args: [5]expr.Value = undefined;
        args[0] = .{ .str = c.next().? };
        var len: usize = 1;
        for (0..2) |_| {
            args[len] = num(try std.fmt.parseFloat(f64, c.next().?));
            len += 1;
        }
        for (0..2) |_| { // extra, vds
            const word = c.next().?;
            if (word[0] == '-') continue;
            args[len] = num(try std.fmt.parseFloat(f64, word));
            len += 1;
        }
        const want = try std.fmt.parseFloat(f64, c.next().?);
        try t.expect(near(try value(f.call(name, args[0..len])), want));
        n += 1;
    }
    try t.expectEqual(@as(u32, 90), n);
}

/// The fixture file `name`, in `gpa`.
fn read(name: []const u8) ![]u8 {
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, FIX ++ "/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(1 << 22));
}

fn suffixOf(key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "jd")) return "_jd";
    return if (std.mem.eql(u8, key, "gm_w")) "_gmw" else "";
}

/// The function that answers the column the key does not fix.
fn otherOf(key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "jd")) return "gm_id_jd";
    return if (std.mem.eql(u8, key, "gm_w")) "jd_gmw" else "jd";
}

test "points.tsv: every operating point and every miss through the plugin" {
    var w: World = undefined;
    try w.init(BUILTIN);
    defer w.deinit();
    const f = w.b.registry();
    const text = try read("points.tsv");
    defer gpa.free(text);
    var oks: u32 = 0;
    var misses: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var c = std.mem.splitScalar(u8, line, '\t');
        const dev = c.next().?;
        const key = c.next().?;
        const x = try std.fmt.parseFloat(f64, c.next().?);
        const l = try std.fmt.parseFloat(f64, c.next().?);
        const v = c.next().?;
        const status = c.next().?;
        const suffix = suffixOf(key);
        const at = if (std.mem.eql(u8, v, "nom")) "" else "_at";
        var buf: [64]u8 = undefined;
        var args: [4]expr.Value = .{ .{ .str = dev }, num(x), num(l), undefined };
        const argc: usize = if (at.len == 0) 3 else 4;
        if (at.len > 0) args[3] = num(try std.fmt.parseFloat(f64, v));
        const vgs_name = try std.fmt.bufPrint(&buf, "gmid.vgs{s}{s}", .{ suffix, at });
        if (std.mem.eql(u8, status, "miss")) {
            const r = f.call(vgs_name, args[0..argc]).?;
            try t.expectEqual(expr.Code.X010, r.err.code);
            misses += 1;
            continue;
        }
        var got: [6]f64 = undefined;
        for (&got) |*g| g.* = try std.fmt.parseFloat(f64, c.next().?);
        try t.expect(near(try value(f.call(vgs_name, args[0..argc])), got[0]));
        const gain_name = try std.fmt.bufPrint(&buf, "gmid.gain{s}{s}", .{ suffix, at });
        try t.expect(near(try value(f.call(gain_name, args[0..argc])), got[3] / got[4]));
        const ft_name = try std.fmt.bufPrint(&buf, "gmid.ft{s}{s}", .{ suffix, at });
        const ft = got[3] / (2.0 * std.math.pi * got[5]);
        try t.expect(near(try value(f.call(ft_name, args[0..argc])), ft));
        // The column the key does not fix: jd for gm/Id and gm/W keys, gm/Id for the jd key.
        const other = otherOf(key);
        const other_name = try std.fmt.bufPrint(&buf, "gmid.{s}{s}", .{ other, at });
        const want = if (std.mem.eql(u8, key, "jd")) got[1] else got[2];
        try t.expect(near(try value(f.call(other_name, args[0..argc])), want));
        oks += 1;
    }
    try t.expectEqual(@as(u32, 1320), oks);
    try t.expectEqual(@as(u32, 1656), misses);
}

/// A project of one cell opened (as the elab tests do).
fn openCell(text: []const u8) !struct { p: doc.project.Project, h: doc.open.DocHandle } {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 11, &diags);
    errdefer p.deinit(gpa);
    var listing: std.ArrayList(doc.index.File) = .empty;
    defer listing.deinit(gpa);
    try listing.append(gpa, .{ .path = "cell.shcomp", .bytes = text });
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(gpa, "", "", listing.items, &pd);
    const o = try p.open(gpa, "", "cell.shcomp", text, null, &diags);
    gpa.free(o.diags);
    return .{ .p = p, .h = o.handle };
}

test "gmid.w in a cell expression, through elab and the plugin" {
    var w: World = undefined;
    try w.init(BUILTIN);
    defer w.deinit();
    const cell = "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
        "var W \"gmid.w(\\\"nfet_01v8\\\", 15, 0.5u, 10u)\"\n" ++
        "var Far \"gmid.w(\\\"nfet_01v8\\\", 15, 5e-9, 10u)\"\n" ++
        "var Twice \"2 * W\"\n";
    var o = try openCell(cell);
    defer o.p.deinit(gpa);
    var passes: elab.Passes = .{};
    var st = (try elab.CellState.build(gpa, .{
        .project = &o.p,
        .h = o.h,
        .funcs = w.b.registry(),
        .passes = &passes,
    })).?;
    defer st.deinit(gpa);
    const vals = st.graph.vals.items;
    const k = st.graph.params;
    try t.expect(near(vals[k].num, 3.8813910462992726e-6));
    try t.expect(near(vals[k + 2].num, 2 * 3.8813910462992726e-6));
    try t.expect(vals[k + 1].isErr());
    try t.expect(!st.graph.unverified.items[k]);
    var x010 = false;
    for (st.violations.rows.items) |v| {
        if (v.code == .E008 and std.mem.startsWith(u8, st.names.get(v.detail), "X010")) x010 = true;
    }
    try t.expect(x010);
}

test "the package tools: lookup, size and an unknown device, through the package rows" {
    var w: World = undefined;
    try w.init(BUILTIN);
    defer w.deinit();
    const a = w.arena.allocator();
    const dyn = w.b.dyn();
    try t.expect(dyn.find("gmid.lookup") != null);
    try t.expect(dyn.find("gmid.characterize").?.long);
    const look = "{\"device\":\"nfet_01v8\",\"gm_id\":15,\"l\":5e-7,\"vds\":null}";
    const got = (try w.b.toolCall(a, 0, "gmid.lookup", look)).ok;
    try t.expect(std.mem.indexOf(u8, got, "\"vgs\":0.71842342793") != null);
    try t.expect(std.mem.indexOf(u8, got, "\"gain\":112.2060599") != null);
    const size_args = "{\"device\":\"nfet_01v8\",\"gm_id\":15,\"l\":5e-7,\"id\":1e-5}";
    const sized = (try w.b.toolCall(a, 0, "gmid.size", size_args)).ok;
    try t.expect(std.mem.indexOf(u8, sized, "\"w\":3.8813910") != null);
    const nch = "{\"device\":\"nch\",\"gm_id\":15,\"l\":5e-7}";
    const unknown = (try w.b.toolCall(a, 0, "gmid.lookup", nch)).err;
    try t.expect(std.mem.indexOf(u8, unknown, "no table for device `nch`") != null);
    try t.expect(std.mem.indexOf(u8, unknown, "devices are nfet_01v8, pfet_01v8") != null);
    const zero = "{\"device\":\"nfet_01v8\",\"gm_id\":0,\"l\":5e-7}";
    const bad = (try w.b.toolCall(a, 0, "gmid.lookup", zero)).err;
    const why = "gm_id and l are positive (gm/Id in 1/V, L in metres, e.g. 5e-7)";
    try t.expectEqualStrings(why, bad);
}

test "a long tool: gmid.characterize answers as a job and says what is missing" {
    var w: World = undefined;
    try w.init(BUILTIN);
    defer w.deinit();
    const a = w.arena.allocator();
    // The chars file names no kit: the plugin answers a failure, not a crash.
    const ticket = (try w.b.toolStart(0, "gmid.characterize", "{}")).ok;
    var answer: ?platform.Res([]const u8) = null;
    for (0..2000) |_| {
        answer = try w.b.toolPoll(a, 0, ticket);
        if (answer != null) break;
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try t.expect(std.mem.indexOf(u8, answer.?.err, "names a `pdk` and a `cell`") != null);
}

test "an installed package whose child's program is not granted does not start" {
    var w: World = undefined;
    const spec: packages.PackSpec = .{
        .name = "mysize",
        .source = .{ .path = "tests/fixtures/plugins/py-example" },
    };
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    _ = py;
    // The built-in is not in the way: only the installed one is asked for.
    w.arena = .init(gpa);
    defer w.arena.deinit();
    const a = w.arena.allocator();
    w.tmp = t.tmpDir(.{});
    defer w.tmp.cleanup();
    w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
    w.env = try t.environ.createMap(a);
    w.ctx = .{ .io = t.io, .gpa = gpa, .environ = &w.env };
    var notes: std.ArrayList([]const u8) = .empty;
    const paths: packages.Paths = .{ .pack = "/nonexistent", .lock = "/nonexistent", .git = "git" };
    const b = try Bridge.create(gpa);
    defer b.destroy();
    var s = spec;
    const off: Bridge.Sources = .{ .specs = &.{s}, .paths = &paths, .notes = &notes };
    const refused = try b.enableProcesses(&w.ctx, a, w.root, off);
    try t.expectEqual(@as(u32, 0), refused);
    try t.expect(std.mem.indexOf(u8, notes.items[0], "spawn:python3") != null);
    // Granted, its function answers: the first one asked for starts it.
    s.grant = &.{"spawn:python3"};
    notes = .empty;
    const granted: Bridge.Sources = .{ .specs = &.{s}, .paths = &paths, .notes = &notes };
    const on = try b.enableProcesses(&w.ctx, a, w.root, granted);
    try t.expectEqual(@as(u32, 1), on);
    try t.expect(b.registry().call("mysize.scale", &.{ num(2), num(3) }) == null);
    try t.expect(b.procs.?.starting());
    @import("test_host.zig").upAll(b);
    const r = b.registry().call("mysize.scale", &.{ num(2), num(3) }).?;
    try t.expectEqual(@as(f64, 6), r.value.num);
    try t.expect(b.dyn().find("mysize.echo") != null);
}

/// A number of a JSON object answer.
fn field(text: []const u8, name: []const u8) !f64 {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    const v = parsed.value.object.get(name) orelse return error.NoSuchField;
    return switch (v) {
        .float => |x| x,
        .integer => |n| @floatFromInt(n),
        else => error.NotANumber,
    };
}

/// The tool `name` with the JSON `args` (an object of `key: value` pairs in `fmt`'s order).
fn tool(
    w: *World,
    name: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) !platform.Res([]const u8) {
    const a = w.arena.allocator();
    const text = try std.fmt.allocPrint(a, fmt, args);
    return w.b.toolCall(a, 0, name, text);
}

test "gmid.lookup, idw.lookup and gmw.lookup agree: each key finds the same operating point" {
    var w: World = undefined;
    try w.init(BUILTIN);
    defer w.deinit();
    const dev = "\"device\":\"nfet_01v8\"";
    const gmid = "{{" ++ dev ++ ",\"gm_id\":15,\"l\":5e-7}}";
    const by_gmid = (try tool(&w, "gmid.lookup", gmid, .{})).ok;
    const jd = try field(by_gmid, "jd");
    const vgs = try field(by_gmid, "vgs");
    const idw = "{{" ++ dev ++ ",\"jd\":{d},\"l\":5e-7}}";
    const by_jd = (try tool(&w, "idw.lookup", idw, .{jd})).ok;
    try t.expect(near(try field(by_jd, "vgs"), vgs));
    try t.expectApproxEqRel(15.0, try field(by_jd, "gm_id"), 1e-9);
    try t.expectApproxEqRel(try field(by_gmid, "gain"), try field(by_jd, "gain"), 1e-9);
    const gmw = "{{" ++ dev ++ ",\"gm_w\":{d},\"l\":5e-7}}";
    const by_gmw = (try tool(&w, "gmw.lookup", gmw, .{15.0 * jd})).ok;
    // gm/W = gm/Id * Id/W only to the interpolation inside a VGS cell (GmIdW's README).
    try t.expectApproxEqRel(vgs, try field(by_gmw, "vgs"), 1e-3);
    try t.expectApproxEqRel(jd, try field(by_gmw, "jd"), 1e-2);
    // VDS is an argument of all three; an unreachable target names its key.
    const at = "{{" ++ dev ++ ",\"jd\":2.5,\"l\":5e-7,\"vds\":0.6}}";
    const at_gain = try field((try tool(&w, "idw.lookup", at, .{})).ok, "gain");
    try t.expect(at_gain != try field(by_jd, "gain"));
    const far = "{{" ++ dev ++ ",\"gm_w\":1e9,\"l\":5e-7}}";
    const miss = (try tool(&w, "gmw.lookup", far, .{})).err;
    try t.expect(std.mem.indexOf(u8, miss, "gm/W is not reachable") != null);
    const nch = "{{\"device\":\"nch\",\"jd\":2.5,\"l\":5e-7}}";
    const none = (try tool(&w, "idw.lookup", nch, .{})).err;
    try t.expect(std.mem.indexOf(u8, none, "devices are nfet_01v8, pfet_01v8") != null);
}
