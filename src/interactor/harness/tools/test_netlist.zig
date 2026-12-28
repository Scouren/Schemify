//! `netlist.read` and `netlist.stage` through the tool door, on a copy of
//! tests/fixtures/draw/proj (a common-source stage of core cells) in a temporary directory.
//! A parameter-only change stages ops and runs no process; a topology change redraws through
//! SPRack's `c.place` and cktImg (needs `SCHEMIFY_SPRACK` and `CKTIMG_JSON`; skips without
//! them), keeps every existing device where it was, and elaborates to the requested netlist
//! before it is staged. End to end over an editor: the agent's edit, the redraw, the stage,
//! the person's accept (one undo entry), and undo.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per case

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const editor = @import("../../commands/editor.zig");
const call = @import("call.zig");
const editor_stage = @import("editor_stage.zig");
const test_draw = @import("test_draw_plugin.zig");

/// A stage port that records what it is given.
const Captured = struct {
    ops: std.ArrayList(u8) = .empty,
    label: std.ArrayList(u8) = .empty,
    a: Allocator,

    fn port(c: *Captured) @import("ports.zig").Stage {
        return .{ .ctx = c, .run = run, .text = none };
    }

    fn run(
        ctx: *anyopaque,
        _: []const u8,
        ops: []const u8,
        label: []const u8,
    ) Allocator.Error!?[]const u8 {
        const c: *Captured = @ptrCast(@alignCast(ctx));
        c.ops.clearRetainingCapacity();
        c.label.clearRetainingCapacity();
        try c.ops.appendSlice(c.a, ops);
        try c.label.appendSlice(c.a, label);
        return null;
    }

    fn none(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error!?[]const u8 {
        return null;
    }
};

/// The fixture project copied into `tmp`; its absolute root.
fn project(a: Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
        const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
    }
    return tmp.dir.realPathFileAlloc(t.io, ".", a);
}

fn engine() bool {
    const e = t.environ;
    // cktImg draws in process from the bundle SCHEMIFY_SPRACK names; CKTIMG_JSON is optional.
    return e.getPosix("SCHEMIFY_SPRACK") != null;
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    cap: Captured,
    root: []const u8,
    /// The built-in drawing plugin, when the Python bundle is there.
    draw: ?test_draw.Draw = null,

    fn init(f: *Fixture) !void {
        f.arena = .init(t.allocator);
        const a = f.arena.allocator();
        f.tmp = t.tmpDir(.{});
        f.root = try project(a, &f.tmp);
        f.env = try t.environ.createMap(a);
        f.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &f.env };
        f.cap = .{ .a = a };
        f.draw = null;
    }

    /// Starts the drawing plugin when the Python bundle is there (it makes `.schemify/plugins`,
    /// so a test of a parameter-only change leaves it off).
    fn up(f: *Fixture) !void {
        if (engine()) f.draw = try test_draw.Draw.start(t.allocator, f.arena.allocator(), t.io, f.root, &f.env);
    }

    fn harness(f: *Fixture, ports: call.Ports) call.Harness {
        var p = ports;
        p.root = f.root;
        p.ctx = &f.ctx;
        p.draw_program = t.environ.getPosix("CKTIMG_JSON") orelse "";
        if (f.draw) |*d| {
            p.plugin = d.door();
            p.dyn = &d.dyn;
        }
        return call.Harness.init(t.allocator, p, .{});
    }

    fn deinit(f: *Fixture) void {
        if (f.draw) |*d| d.deinit();
        f.tmp.cleanup();
        f.arena.deinit();
    }
};

fn ms(from: std.Io.Timestamp) f64 {
    const d = from.durationTo(std.Io.Timestamp.now(t.io, .awake));
    return @as(f64, @floatFromInt(d.nanoseconds)) / 1e6;
}

test "netlist.read: the cell as ports and connectivity lines" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var h = f.harness(.{ .root = "" });
    defer h.deinit();
    const r = try h.call(f.arena.allocator(), "netlist.read", "{\"cell\":\"amp.shcomp\"}");
    const head = "{\"cell\":\"amp.shcomp\",\"view\":\"saved\",\"digest\":\"";
    try t.expectEqualStrings(head, r.done[0..head.len]);
    try t.expectEqualStrings("\",\"ports\":[\"IN:in\",\"OUT:out\"," ++
        "\"VDD:inout\"],\"lines\":[\"M1 core:nmos4 d=OUT g=IN s=0 b=0 / w=1u\"," ++
        "\"R1 core:res p=VDD n=OUT / value=10k\"],\"hints\":[]}", r.done[head.len + 16 ..]);
}

test "netlist.stage: a parameter-only change stages set_attr ops and draws nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() });
    defer h.deinit();
    const r = try h.call(f.arena.allocator(), "netlist.stage", "{\"cell\":\"amp.shcomp\"," ++
        "\"set\":[\"M1 core:nmos4 d=OUT g=IN s=0 b=0 / w=2u l=0.5u\"],\"label\":\"size M1\"}");
    try t.expectEqualStrings("{\"staged\":true,\"cell\":\"amp.shcomp\"," ++
        "\"change\":\"parameters only; no redraw\"}", r.done);
    const want = "set_attr inst m00001 w 2u\nset_attr inst m00001 l 0.5u\n";
    try t.expectEqualStrings(want, f.cap.ops.items);
    try t.expectEqualStrings("size M1 (agent)", f.cap.label.items);
    try t.expect(!(try exists(f.root, ".schemify")));
}

fn exists(root: []const u8, sub: []const u8) !bool {
    var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{});
    defer dir.close(t.io);
    dir.access(t.io, sub, .{}) catch return false;
    return true;
}

test "netlist.stage: a wrong line names the fix" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() });
    defer h.deinit();
    const r = try h.call(f.arena.allocator(), "netlist.stage", "{\"cell\":\"amp.shcomp\"," ++
        "\"set\":[\"C1 core:cap p=OUT / value=1p\"],\"label\":\"load\"}");
    try t.expectEqualStrings("netlist.stage: C1: pin n of core:cap is not connected; " ++
        "give n=<net>", r.err);
    try t.expectEqual(@as(usize, 0), f.cap.ops.items.len);
}

const ADD_C1 = "{\"cell\":\"amp.shcomp\",\"set\":[\"C1 core:cap p=OUT n=0 / value=1p\"]," ++
    "\"label\":\"load\"}";

test "netlist.stage: an added device redraws, keeps every device, the cache answers again" {
    if (!engine()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.up();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() });
    defer h.deinit();
    const a = f.arena.allocator();
    const r = try h.call(a, "netlist.stage", ADD_C1);
    if (r == .err) std.debug.print("{s}\n", .{r.err});
    const kept = "1 added, 0 removed, 0 existing devices moved, 0 pinned places not kept";
    try t.expect(std.mem.indexOf(u8, r.done, kept) != null);
    try t.expect(std.mem.indexOf(u8, f.cap.ops.items, "insert inst - core:cap") != null);
    try t.expect(std.mem.indexOf(u8, f.cap.ops.items, "set_attr inst") == null);
    const first = try a.dupe(u8, f.cap.ops.items);
    const again = try h.call(a, "netlist.stage", ADD_C1);
    try t.expect(std.mem.indexOf(u8, again.done, "from the drawing cache") != null);
    try t.expectEqualStrings(first, f.cap.ops.items);
}

/// A kit primitive: its header's class (`prefix`, `category`), its pins, its card. The model
/// names are made up, so nothing but the class says what each device is.
fn prim(
    comptime head: []const u8,
    comptime pins: []const u8,
    comptime impl: []const u8,
) []const u8 {
    return "schemify 1 shprim\n" ++ head ++ "\n" ++ pins ++ "\nparam model zz\n  kind string\n\n" ++
        impl ++ "\n\nline -10 -10 10 -10\nline -10 10 10 10\n";
}

const FET_PINS = "pin d inout 20 -30\npin g in -20 0\npin s inout 20 30\npin b in 20 0\n";
/// Verilog-A through OSDI, as the PDK store writes ASAP7's FinFETs: an `N` card.
const VA_FET = "impl osdi veriloga\n  format spice \"N{name} {d} {g} {s} {b} {model}\"\n  file m.va";

test "netlist.stage: kit primitives draw by their class, whatever backs their model" {
    if (!engine()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    for ([_][2][]const u8{
        .{ "nfin.shprim", prim("  prefix M\n  category nmos", FET_PINS, VA_FET) },
        .{ "pfin.shprim", prim("  prefix M\n  category pmos", FET_PINS, VA_FET) },
        // A subcircuit, as sky130's are imported: an `X` card of the kit's wrapper.
        .{ "sfet.shprim", prim("  prefix M\n  category nmos", FET_PINS, "impl spice spice\n" ++
            "  format spice \"X{name} {pins} kit__{model}\"") },
        .{ "vres.shprim", prim("  prefix R", "pin p inout 0 -30\npin n inout 0 30\n", "impl osdi " ++
            "veriloga\n  format spice \"N{name} {p} {n} {model}\"\n  file r.va") },
        .{ "qbjt.shprim", prim("  prefix Q\n  category npn", "pin b in -20 0\npin c inout 20 -30\n" ++
            "pin e inout 20 30\n", "impl spice spice\n  format spice \"X{name} {c} {b} {e} {model}\"") },
    }) |c| try f.tmp.dir.writeFile(t.io, .{ .sub_path = c[0], .data = c[1] });
    try f.up();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() });
    defer h.deinit();
    const r = try h.call(a, "netlist.stage", "{\"cell\":\"ota.shcomp\"," ++
        "\"ports\":[\"INP:in\",\"INN:in\",\"OUT:out\",\"VB:in\",\"VDD:inout\",\"VSS:inout\"]," ++
        "\"set\":[\"M1 ./nfin d=mir g=INP s=tail b=VSS\",\"M2 ./nfin d=OUT g=INN s=tail b=VSS\"," ++
        "\"M3 ./pfin d=mir g=mir s=VDD b=VDD\",\"M4 ./pfin d=OUT g=mir s=VDD b=VDD\"," ++
        "\"M5 ./sfet d=tail g=VB s=VSS b=VSS\",\"R1 ./vres p=VDD n=VB\"," ++
        "\"Q1 ./qbjt c=VB b=VB e=VSS\"],\"label\":\"ota\"}");
    if (r == .err) std.debug.print("{s}\n", .{r.err});
    try t.expect(r == .done);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, f.cap.ops.items, "insert inst - ./nfin"));
    // What the engine drew each device as.
    const path = try std.fs.path.join(a, &.{ f.root, ".schemify", "draw", "placement.json" });
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(64 << 20));
    const placed = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var kinds: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (placed.object.get("devices").?.array.items) |d| {
        try kinds.put(a, d.object.get("name").?.string, d.object.get("type").?.string);
    }
    for ([_][2][]const u8{
        .{ "NM1", "nmos" }, .{ "NM3", "pmos" }, .{ "XM5", "nmos" }, .{ "NR1", "resistor" }, .{ "XQ1", "npn" },
    }) |want| try t.expectEqualStrings(want[1], kinds.get(want[0]) orelse want[0]);
}

test "netlist.stage: with no plugin providing draw a redraw says so and stages nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() }); // no plugin host in this run
    defer h.deinit();
    const r = try h.call(f.arena.allocator(), "netlist.stage", ADD_C1);
    try t.expect(r == .err);
    try t.expect(std.mem.indexOf(u8, r.err, "no plugin host is running") != null);
    try t.expectEqual(@as(usize, 0), f.cap.ops.items.len);
}

test "netlist.draw: a cell and a SPICE file are drawn to an SVG with the engine's report" {
    if (!engine()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.up();
    var h = f.harness(.{ .root = "" });
    defer h.deinit();
    const a = f.arena.allocator();
    const r = try h.call(a, "netlist.draw", "{\"cell\":\"amp.shcomp\",\"hints\":[\"*@ role IN input\"]}");
    if (r == .err) std.debug.print("{s}\n", .{r.err});
    try t.expect(std.mem.startsWith(u8, r.done, "{\"svg\":\".schemify/draw/drawing.svg\",\"report\":{"));
    const svg = try f.tmp.dir.readFileAlloc(t.io, ".schemify/draw/drawing.svg", a, .limited(1 << 22));
    try t.expect(std.mem.indexOf(u8, svg, "<svg") != null);
    const sp = "* rc\nR1 in out 1k\nC1 out 0 1p\n.end\n";
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "rc.sp", .data = sp });
    const s = try h.call(a, "netlist.draw", "{\"path\":\"rc.sp\"}");
    if (s == .err) std.debug.print("{s}\n", .{s.err});
    try t.expect(std.mem.indexOf(u8, s.done, "\"report\"") != null);
    const both = try h.call(a, "netlist.draw", "{\"cell\":\"amp.shcomp\",\"path\":\"rc.sp\"}");
    try t.expect(std.mem.indexOf(u8, both.err, "not both") != null);
}

test "netlist.stage: a new port rebuilds the cell's symbol in the same stage" {
    if (!engine()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.up();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() });
    defer h.deinit();
    const a = f.arena.allocator();
    const r = try h.call(a, "netlist.stage", "{\"cell\":\"amp.shcomp\"," ++
        "\"ports\":[\"IN:in\",\"OUT:out\",\"VDD:inout\",\"EN:in\"]," ++
        "\"set\":[\"C2 core:cap p=EN n=0 / value=2p\"],\"label\":\"enable\"}");
    if (r == .err) std.debug.print("{s}\n", .{r.err});
    try t.expect(r == .done);
    const ops = f.cap.ops.items;
    try t.expect(std.mem.indexOf(u8, ops, "delete pin IN\n") != null);
    try t.expect(std.mem.indexOf(u8, ops, "insert pin EN in -70 10\n") != null);
    try t.expect(std.mem.indexOf(u8, ops, "insert port - ") != null); // EN drawn as a port
    const bad = try h.call(a, "netlist.stage", "{\"cell\":\"amp.shcomp\"," ++
        "\"ports\":[\"IN:up\"],\"label\":\"x\"}");
    try t.expectEqualStrings("netlist.stage: port IN: dir is in, out or inout", bad.err);
}

fn parent(vdd: bool) []const u8 {
    const head = "schemify 1 shcomp\n\nimpl sch schematic\n\ninst x00001 ./amp\n  at 0 0 R0\n" ++
        "  name X1\n\nlabel n00001 -40 0 R0 in\n";
    return if (vdd) head ++ "label n00002 0 -40 R0 vdd\n" else head;
}

test "netlist.stage: a port a parent still connects is not removed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() });
    defer h.deinit();
    const a = f.arena.allocator();
    const drop_vdd = "{\"cell\":\"amp.shcomp\",\"ports\":[\"IN:in\",\"OUT:out\"]," ++
        "\"label\":\"no vdd pin\"}";
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "tb.shcomp", .data = parent(true) });
    const r = try h.call(a, "netlist.stage", drop_vdd);
    try t.expectEqualStrings("netlist.stage: port VDD is still connected in tb (X1): " ++
        "disconnect it there first", r.err);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "tb.shcomp", .data = parent(false) });
    const ok = try h.call(a, "netlist.stage", drop_vdd);
    if (ok == .err) try t.expect(std.mem.indexOf(u8, ok.err, "still connected") == null);
}

test "netlist.stage: hints go into the cell's code and through SPRack into the deck" {
    if (!engine()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.up();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() });
    defer h.deinit();
    const a = f.arena.allocator();
    const r = try h.call(a, "netlist.stage", "{\"cell\":\"amp.shcomp\"," ++
        "\"hints\":[\"*@ role IN input\"],\"label\":\"roles\"}");
    if (r == .err) std.debug.print("{s}\n", .{r.err});
    try t.expect(r == .done);
    const code = "insert code hints spice\n  | *@ role IN input\n";
    try t.expect(std.mem.indexOf(u8, f.cap.ops.items, code) != null);
    const py = try f.tmp.dir.readFileAlloc(t.io, ".schemify/draw/draw.py", a, .limited(1 << 20));
    try t.expect(std.mem.indexOf(u8, py, "c.hint(\"role\", \"IN\", \"input\")") != null);
    const bad = try h.call(a, "netlist.stage", "{\"cell\":\"amp.shcomp\"," ++
        "\"hints\":[\"role IN input\"],\"label\":\"x\"}");
    const want = "netlist.stage: hint `role IN input`: write `*@ <verb> <arg>…`";
    try t.expectEqualStrings(want, bad.err);
}

test "netlist.stage: one plugin process serves every redraw of a session" {
    if (!engine()) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.up();
    var h = f.harness(.{ .root = "", .stage = f.cap.port() });
    defer h.deinit();
    const a = f.arena.allocator();
    const worker = &f.draw.?.host.plugins.items[0].worker;
    const pid = worker.child.?.id;
    for ([_][]const u8{ ADD_C1, "{\"cell\":\"amp.shcomp\",\"set\":[\"C2 core:cap p=IN n=0 / " ++
        "value=2p\"],\"label\":\"in\"}" }) |req|
    {
        const r = try h.call(a, "netlist.stage", req);
        if (r == .err) std.debug.print("{s}\n", .{r.err});
        try t.expect(r == .done);
    }
    try t.expectEqual(pid, worker.child.?.id); // the same warm process answered both
}

/// An editor with cell `file` of the project at `root` open.
fn openEditor(a: Allocator, root: []const u8, file: []const u8) !editor.Editor {
    const gpa = t.allocator;
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const path = try std.fs.path.join(a, &.{ root, file });
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
    const o = try p.open(gpa, "", file, text, null, &diags);
    gpa.free(o.diags);
    var s = try session_mod.Session.init(gpa, root, &.{root});
    errdefer s.deinit(gpa);
    var e: editor.Editor = .init(gpa, p, s);
    errdefer e.deinit();
    const journal = try std.fs.path.join(a, &.{ root, ".schemify/journal/amp.journal" });
    try e.session.docs.add(gpa, o.handle, path, journal);
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, .schematic, false);
    return e;
}

/// Applies one request to the editor's only document.
fn request(e: *editor.Editor, reqs: *editor.apply.Reqs, edit: doc.requests.Edit) !void {
    const h = e.session.docs.handle.items[0];
    try editor.apply.pushReq(e, reqs, h, edit);
    _ = try editor.apply.applyReqs(e, reqs);
}

test "end to end: the open cell is read, the redraw staged, accepted as one undo entry, undone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.up();
    const a = f.arena.allocator();
    var e = try openEditor(a, f.root, "amp.shcomp");
    defer e.deinit();
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    var port: editor_stage.EditorStage(editor) =
        .{ .e = &e, .reqs = &reqs, .root = f.root, .io = t.io };
    var h = f.harness(.{ .root = "", .stage = port.port() });
    defer h.deinit();
    const hd = e.session.docs.handle.items[0];
    // An unsaved edit in the editor is what netlist.read sees.
    const ops = (try doc.optext.opsFromText(a, "set_attr inst m00001 w 3u\n", .shcomp)).ok;
    try request(&e, &reqs, .{ .tx = .{ .label = "w", .ops = ops } });
    const r = try h.call(a, "netlist.read", "{\"cell\":\"amp.shcomp\"}");
    try t.expect(std.mem.indexOf(u8, r.done, "/ w=3u") != null);
    if (!engine()) return;
    const before = try e.project.doc(hd).?.canonical(a);
    const s = try h.call(a, "netlist.stage", ADD_C1);
    if (s == .err) std.debug.print("{s}\n", .{s.err});
    try t.expect(s == .done);
    const stages = doc.requests.stages(&e.project, hd);
    try t.expectEqual(@as(usize, 1), stages.len);
    try t.expectEqualStrings(before, try e.project.doc(hd).?.canonical(a)); // staged, not applied
    try request(&e, &reqs, .{ .accept = stages[0].id });
    const accepted = try e.project.doc(hd).?.canonical(a);
    try t.expect(std.mem.indexOf(u8, accepted, "core:cap") != null);
    try t.expect(std.mem.indexOf(u8, accepted, "w 3u") != null); // the person's edit kept
    try request(&e, &reqs, .undo); // one entry takes the whole redraw back
    try t.expectEqualStrings(before, try e.project.doc(hd).?.canonical(a));
}

/// A cell of `n` core MOS devices in a ladder, joined by labels (no wires), in `dir`.
fn ladder(a: Allocator, dir: std.Io.Dir, n: u32) !void {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "schemify 1 shcomp\n\npin B in -40 0\n\nimpl sch schematic\n\n");
    for (0..n) |k| {
        const inst = "inst m{d:0>5} core:nmos4\n  at {d} 0 R0\n  name M{d}\n";
        try s.print(a, inst, .{ k, 200 * k, k });
    }
    try s.append(a, '\n');
    var id: u32 = 0;
    for (0..n) |k| {
        const x: i64 = @intCast(200 * k);
        const marks = [_]struct { i64, i64, []const u8, u64 }{
            .{ x + 20, -30, "n", k + 1 }, .{ x - 20, 0, "B", 0 }, .{ x + 20, 30, "n", k },
            .{ x + 20, 0, "0", 0 },
        };
        for (marks) |m| {
            id += 1;
            const name = if (m[2][0] == 'n') try std.fmt.allocPrint(a, "n{d}", .{m[3]}) else m[2];
            try s.print(a, "label n{d:0>5} {d} {d} R0 {s}\n", .{ id, m[0], m[1], name });
        }
    }
    const proj = "schemify 1 project\n\nlib cells path .\n";
    try dir.writeFile(t.io, .{ .sub_path = "schemify.project", .data = proj });
    try dir.writeFile(t.io, .{ .sub_path = "big.shcomp", .data = s.items });
}

test "budgets (SCHEMIFY_BUDGET=1, ReleaseFast): parameters only, pinned redraw at 40 and 120" {
    if (t.environ.getPosix("SCHEMIFY_BUDGET") == null or !engine()) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    for ([_]u32{ 39, 119 }) |n| { // the redraw draws n + 1
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try ladder(a, tmp.dir, n);
        var cap: Captured = .{ .a = a };
        const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
        var plug = (try test_draw.Draw.start(t.allocator, a, t.io, root, &env)).?;
        defer plug.deinit();
        var h = call.Harness.init(t.allocator, .{
            .root = root,
            .ctx = &ctx,
            .stage = cap.port(),
            .draw_program = t.environ.getPosix("CKTIMG_JSON") orelse "",
            .plugin = plug.door(),
            .dyn = &plug.dyn,
        }, .{});
        defer h.deinit();
        const p0 = std.Io.Timestamp.now(t.io, .awake);
        const pr = try h.call(a, "netlist.stage", "{\"cell\":\"big.shcomp\",\"set\":[\"M0 " ++
            "core:nmos4 d=n1 g=B s=n0 b=0 / w=2u\"],\"label\":\"w\"}");
        const param_ms = ms(p0);
        try t.expect(pr == .done);
        var times: [3]f64 = undefined;
        for (&times, 0..) |*tm, k| { // cold worker, then warm twice (a new device each)
            const req = try std.fmt.allocPrint(a, "{{\"cell\":\"big.shcomp\",\"set\":[\"C{d} " ++
                "core:cap p=n1 n=0 / value=1p\"],\"label\":\"c\"}}", .{k});
            const r0 = std.Io.Timestamp.now(t.io, .awake);
            const rr = try h.call(a, "netlist.stage", req);
            tm.* = ms(r0);
            if (rr == .err) std.debug.print("{s}\n", .{rr.err});
            try t.expect(rr == .done);
        }
        const budget: f64 = if (n < 40) 150 else 400;
        std.debug.print("budget {d} devices drawn: parameters only {d:.1} ms (16); pinned " ++
            "redraw {d:.1} ms cold worker, {d:.1} and {d:.1} ms warm ({d})\n", .{
            n + 1, param_ms, times[0], times[1], times[2], budget,
        });
        try t.expect(param_ms < 16);
        try t.expect(times[2] < budget);
    }
}

test "end to end: a cell the editor has not open is opened in a tab, then staged" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "tb.shcomp", .data = parent(false) });
    var e = try openEditor(a, f.root, "tb.shcomp");
    defer e.deinit();
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    var port: editor_stage.EditorStage(editor) =
        .{ .e = &e, .reqs = &reqs, .root = f.root, .io = t.io };
    var h = f.harness(.{ .root = "", .stage = port.port() });
    defer h.deinit();
    const r = try h.call(a, "netlist.stage", "{\"cell\":\"amp.shcomp\"," ++
        "\"set\":[\"M1 core:nmos4 d=OUT g=IN s=0 b=0 / w=2u\"],\"label\":\"w\"}");
    if (r == .err) std.debug.print("{s}\n", .{r.err});
    try t.expect(r == .done);
    try t.expectEqual(@as(usize, 2), e.session.tabs.tabs.items.len);
    const path = try std.fs.path.join(a, &.{ f.root, "amp.shcomp" });
    const hd = e.session.docs.handleOf(&e.project, path).?;
    const stages = doc.requests.stages(&e.project, hd);
    try t.expectEqual(@as(usize, 1), stages.len);
    try t.expect(stages[0].atomic);
    // Atomic: neither half of the stage can be taken.
    var outs: std.ArrayList(doc.requests.Outcome) = .empty;
    defer outs.deinit(t.allocator);
    const part: doc.requests.EditRequest = .{
        .doc = hd,
        .edit = .{ .accept_part = .{ .id = stages[0].id, .picked = &.{} } },
    };
    try e.project.applyEdits(t.allocator, a, &.{part}, &outs);
    try t.expectEqual(doc.Code.E043, outs.items[0].refused);
}

/// A stage port that keeps every cell staged: its path and its ops.
const Many = struct {
    cells: std.ArrayList([]const u8) = .empty,
    ops: std.ArrayList([]const u8) = .empty,
    a: Allocator,

    fn port(m: *Many) @import("ports.zig").Stage {
        return .{ .ctx = m, .run = run, .text = Captured.none };
    }

    fn run(ctx: *anyopaque, cell: []const u8, ops: []const u8, _: []const u8) Allocator.Error!?[]const u8 {
        const m: *Many = @ptrCast(@alignCast(ctx));
        try m.cells.append(m.a, try m.a.dupe(u8, cell));
        try m.ops.append(m.a, try m.a.dupe(u8, ops));
        return null;
    }

    fn opsOf(m: *const Many, cell: []const u8) []const u8 {
        for (m.cells.items, m.ops.items) |c, o| if (std.mem.eql(u8, c, cell)) return o;
        return "";
    }
};

test "netlist.import: two subcircuits and a top level are staged, hierarchy and hints kept" {
    if (!engine()) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "schemify.project", "amps.sp" }) |name| {
        const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/import/{s}", .{name});
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
    }
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    var plug = (try test_draw.Draw.start(t.allocator, a, t.io, root, &env)).?;
    defer plug.deinit();
    try plug.startSprack(a, t.io, &env);
    var many: Many = .{ .a = a };
    var h = call.Harness.init(t.allocator, .{
        .root = root,
        .ctx = &ctx,
        .stage = many.port(),
        .draw_program = t.environ.getPosix("CKTIMG_JSON") orelse "",
        .plugin = plug.door(),
        .dyn = &plug.dyn,
    }, .{});
    defer h.deinit();
    const r = try h.call(a, "netlist.import", "{\"path\":\"amps.sp\"}");
    if (r == .err) std.debug.print("{s}\n", .{r.err});
    // It stages (every file waits for the Accept), so it runs without asking.
    try t.expect(r == .done);
    try t.expect(std.mem.startsWith(u8, r.done, "{\"staged\":[\"rc.shcomp\",\"inv.shcomp\"],\"bench\":\"amps.shbench\""));
    const rc = many.opsOf("rc.shcomp");
    try t.expect(std.mem.indexOf(u8, rc, "insert inst - core:res") != null);
    try t.expect(std.mem.indexOf(u8, rc, "insert inst - core:cap") != null);
    const inv = many.opsOf("inv.shcomp");
    try t.expect(std.mem.indexOf(u8, inv, "core:pmos4") != null);
    try t.expect(std.mem.indexOf(u8, inv, "core:nmos4") != null);
    try t.expect(std.mem.indexOf(u8, inv, "insert inst - ./rc") != null); // the sibling, instantiated
    try t.expect(std.mem.indexOf(u8, inv, "*@ left in") != null); // the hint reached the cell
    const bench = many.opsOf("amps.shbench");
    try t.expect(std.mem.indexOf(u8, bench, "| V1 vdd 0 1.8") != null);
    try t.expect(std.mem.indexOf(u8, bench, "| .tran 1n 1u") != null);
    try t.expect(std.mem.indexOf(u8, bench, "| X2 a b vdd 0 inv") != null);
    try t.expect(std.mem.indexOf(u8, bench, ".subckt") == null);
    // An existing output refuses the whole import: nothing more is staged.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "rc.shcomp", .data = "schemify 1 shcomp\n" });
    const before = many.cells.items.len;
    const again = try h.call(a, "netlist.import", "{\"path\":\"amps.sp\"}");
    try t.expect(std.mem.indexOf(u8, again.err, "rc.shcomp exists") != null);
    try t.expectEqual(before, many.cells.items.len);
}
