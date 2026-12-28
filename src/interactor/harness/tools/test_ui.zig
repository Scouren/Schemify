//! `select.get`, `select.set`, `ui.state`, `edit.show` and `waves.show` through the tool door
//! over a real editor (`editor_ui`, `editor.ui_port`), on a copy of tests/fixtures/draw/proj
//! (a resistor and a MOS device, a wire, labels and ports) in a temporary directory. Also the
//! stage port's new file: the agent's first stage on a cell with no file marks it for the
//! frame's step 13.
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
const editor_ui = @import("editor_ui.zig");

const OPS = "set_attr inst m00001 w 3u\n";

/// The fixture project in a temp directory, an editor with `amp.shcomp` open, and the
/// harness over its doors.
pub const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,
    e: editor.Editor,
    reqs: editor.apply.Reqs = .empty,
    stage: editor_stage.EditorStage(editor),
    ui: editor_ui.EditorUi(editor),
    h: call.Harness,

    pub fn init(f: *Fx) !void {
        f.arena = .init(t.allocator);
        const a = f.arena.allocator();
        f.tmp = t.tmpDir(.{});
        for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
            const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try f.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        f.root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.env = try t.environ.createMap(a);
        f.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &f.env };
        f.e = try openEditor(a, f.root);
        f.reqs = .empty;
        f.stage = .{ .e = &f.e, .reqs = &f.reqs, .root = f.root, .io = t.io };
        f.ui = .{ .e = &f.e };
        f.h = call.Harness.init(t.allocator, .{
            .root = f.root,
            .ctx = &f.ctx,
            .stage = f.stage.port(),
            .ui = f.ui.port(),
        }, .{});
    }

    pub fn deinit(f: *Fx) void {
        f.h.deinit();
        f.reqs.deinit(t.allocator);
        f.e.deinit();
        f.tmp.cleanup();
        f.arena.deinit();
    }

    pub fn ok(f: *Fx, name: []const u8, args: []const u8) ![]const u8 {
        const r = try f.h.call(f.arena.allocator(), name, args);
        if (r == .done) return r.done;
        std.debug.print("{s} failed: {s}\n", .{ name, if (r == .err) r.err else "not done" });
        return error.TestUnexpectedResult;
    }

    pub fn bad(f: *Fx, name: []const u8, args: []const u8) ![]const u8 {
        const r = try f.h.call(f.arena.allocator(), name, args);
        try t.expect(r == .err);
        return r.err;
    }

    fn holds(f: *Fx, part: []const u8, name: []const u8, args: []const u8) !void {
        const got = try f.ok(name, args);
        if (std.mem.indexOf(u8, got, part) == null) {
            std.debug.print("`{s}` not in {s}\n", .{ part, got });
            return error.TestUnexpectedResult;
        }
    }
};

fn openEditor(a: Allocator, root: []const u8) !editor.Editor {
    const gpa = t.allocator;
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    errdefer p.deinit(gpa);
    const path = try std.fs.path.join(a, &.{ root, "amp.shcomp" });
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
    const o = try p.open(gpa, "", "amp.shcomp", text, null, &diags);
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

test "select.get and select.set read and write the editor's selection" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.holds("\"path\":\"amp.shcomp\",\"view\":\"schematic\",\"level\":0", "select.get", "{}");
    try f.holds("\"count\":0", "select.get", "{}");
    try t.expectEqualStrings(
        "{\"selected\":1,\"mode\":\"replace\",\"zoomed\":false}",
        try f.ok("select.set", "{\"ids\":[\"m00001\"]}"),
    );
    try t.expectEqual(@as(usize, 1), f.e.selected().len);
    try f.holds("\"id\":\"m00001\",\"row\":null,\"name\":\"M1\"", "select.get", "{}");
    // add keeps what is selected; remove takes the named objects out.
    _ = try f.ok("select.set", "{\"ids\":[\"r00001\"],\"mode\":\"add\"}");
    try t.expectEqual(@as(usize, 2), f.e.selected().len);
    _ = try f.ok("select.set", "{\"ids\":[\"m00001\"],\"mode\":\"remove\"}");
    try f.holds("\"name\":\"R1\"", "select.get", "{}");
    try t.expectEqual(@as(usize, 1), f.e.selected().len);
    // A net selects its labels (and what is wired to them).
    _ = try f.ok("select.set", "{\"net\":\"0\"}");
    try t.expect(f.e.selected().len >= 2);
    try t.expect(f.e.flags.sel_moved);
}

test "select.set refuses what it cannot name, and changes nothing then" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.ok("select.set", "{\"ids\":[\"m00001\"]}");
    try t.expectEqualStrings(
        "select.set: no object `zzzzzz` in the document (doc.find answers ids)",
        try f.bad("select.set", "{\"ids\":[\"zzzzzz\"]}"),
    );
    try t.expectEqualStrings(
        "select.set: no net `nope` on the sheet (elab.nets lists them)",
        try f.bad("select.set", "{\"net\":\"nope\"}"),
    );
    try t.expectEqualStrings(
        "select.set: give ids or a net",
        try f.bad("select.set", "{}"),
    );
    try t.expectEqualStrings(
        "select.set: other.shcomp is not the active document: open it in a tab first",
        try f.bad("select.set", "{\"path\":\"other.shcomp\",\"ids\":[\"m00001\"]}"),
    );
    try t.expectEqual(@as(usize, 1), f.e.selected().len);
}

test "ui.state lists the tabs, docks, dialog and status line" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.e.say("hello");
    const got = try f.ok("ui.state", "{}");
    for ([_][]const u8{
        "\"tabs\":[{\"path\":\"amp.shcomp\",\"view\":\"schematic\",\"depth\":1,\"active\":true}]",
        "\"docks\":{\"left\":null,\"right\":null,\"bottom\":null}",
        "\"dialog\":null",
        "\"status\":\"hello\"",
    }) |part| try t.expect(std.mem.indexOf(u8, got, part) != null);
}

test "edit.show lists the open stages of a document, op text and label" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try t.expectEqualStrings(
        "{\"path\":\"amp.shcomp\",\"staged\":[]}",
        try f.ok("edit.show", "{\"path\":\"amp.shcomp\"}"),
    );
    const port = f.stage.port();
    try t.expect(try port.run(port.ctx, "amp.shcomp", OPS, "w (agent)") == null);
    try f.holds("\"label\":\"w (agent)\"", "edit.show", "{\"path\":\"amp.shcomp\"}");
    try f.holds("set_attr inst m00001 w 3u", "edit.show", "{\"path\":\"amp.shcomp\"}");
    try t.expectEqualStrings(
        "{\"path\":\"nope.shcomp\",\"staged\":[]}",
        try f.ok("edit.show", "{\"path\":\"nope.shcomp\"}"),
    );
}

const RAW = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
    "No. Variables: 3\nNo. Points: 3\nVariables:\n\t0\ttime\ttime\n" ++
    "\t1\tv(out)\tvoltage\n\t2\tv(in)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n\t1.0\n" ++
    " 1\t1.0e-3\n\t0.5\n\t1.0\n 2\t2.0e-3\n\t1.0\n\t1.0\n";

test "waves.show charts the named vectors of a saved run in the Results pane" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    editor.sim_cmd.attach(&f.e, &f.ctx, .{});
    const bad = "{\"bench\":\"tb.shbench\",\"vectors\":[\"v(out)\"]}";
    try t.expect(std.mem.indexOf(u8, try f.bad("waves.show", bad), "no saved run") != null);
    const run = ".schemify/runs/r1";
    try f.tmp.dir.createDirPath(t.io, run ++ "/0");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = run ++ "/bench", .data = "tb\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = run ++ "/results", .data = "x\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = run ++ "/0/out.raw", .data = RAW });
    try t.expectEqualStrings(
        "{\"bench\":\"tb.shbench\",\"job\":0,\"plot\":\"Transient Analysis\"," ++
            "\"vectors\":[\"v(out)\",\"v(in)\"],\"pane\":\"results\"}",
        try f.ok("waves.show", "{\"bench\":\"tb.shbench\",\"vectors\":[\"v(out)\",\"V(IN)\"]}"),
    );
    try t.expectEqual(@as(?u32, 0), f.e.sim.waves_job);
    try t.expectEqualSlices(u32, &.{ 1, 2 }, f.e.sim.shown.items);
    try t.expect(std.mem.startsWith(u8, f.e.status(), "waves: job 0, 2 vector(s)"));
    const x = "{\"bench\":\"tb.shbench\",\"vectors\":[\"v(out)\",\"v(x)\"]}";
    try t.expect(std.mem.indexOf(u8, try f.bad("waves.show", x), "no vector `v(x)`") != null);
    const sc = "{\"bench\":\"tb.shbench\",\"vectors\":[\"time\"]}";
    try t.expect(std.mem.indexOf(u8, try f.bad("waves.show", sc), "is the scale") != null);
    try t.expectEqualSlices(u32, &.{ 1, 2 }, f.e.sim.shown.items); // a refusal changes nothing
}

test "without an editor the rows say so, waves.show included" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    f.h.ports.ui = null;
    try t.expectEqualStrings(
        "select.get: needs the editor, which this harness run has not",
        try f.bad("select.get", "{}"),
    );
    try t.expectEqualStrings(
        "ui.state: needs the editor, which this harness run has not",
        try f.bad("ui.state", "{}"),
    );
    const w = try f.bad("waves.show", "{\"bench\":\"tb.shbench\",\"vectors\":[\"v(out)\"]}");
    try t.expectEqualStrings("waves.show: needs the editor, which this harness run has not", w);
}

test "a new file the agent stages is marked for the frame's step 13" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const port = f.stage.port();
    try t.expectEqual(@as(usize, 0), f.e.saves.created.items.len);
    try t.expect(try port.run(port.ctx, "new.shcomp", "insert var L1 0.5u\n", "a var") == null);
    try t.expectEqual(@as(usize, 1), f.e.saves.created.items.len);
    const created = f.e.saves.created.items[0];
    try t.expectEqualStrings(
        try std.fs.path.join(f.arena.allocator(), &.{ f.root, "new.shcomp" }),
        f.e.session.docs.pathOf(created).?,
    );
    // An existing cell staged on is not new.
    try t.expect(try port.run(port.ctx, "amp.shcomp", OPS, "w") == null);
    try t.expectEqual(@as(usize, 1), f.e.saves.created.items.len);
}
