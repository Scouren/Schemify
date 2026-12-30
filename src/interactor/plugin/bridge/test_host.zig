//! The plugin host's gaps, closed: the snapshot's document, net, violation and session tables, the
//! document events (`DocOpened`, `DocClosed`, `Saved`), and the requests a plugin makes. A real
//! editor and bridge, plugins assembled in the test (`test_guest.zig`, whose output records the
//! test chooses).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const abi = @import("../../../abi/abi.zig");
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const editor = @import("../../commands/editor.zig");
const bridge = @import("bridge.zig");
const guest = @import("test_guest.zig");
const feed = @import("feed.zig");
const snapshot = @import("snapshot.zig");

const Editor = editor.Editor;
const ObjKey = @typeInfo(@TypeOf(Editor.selected(undefined))).pointer.child;

/// The output records `build` makes, as the guest's extra text.
pub fn records(comptime what: enum { state, run, text, compare, ui }) ![]u8 {
    const gpa = t.allocator;
    var o: abi.output.Out = .{};
    defer o.deinit(gpa);
    switch (what) {
        .state => try o.state(gpa, "set status.msg label \"hi\"\n"),
        .run => try o.run(gpa, "a", "cfg", "tt", &.{.{ .name = "vdd", .value = "1.8" }}),
        .text => try o.textTab(gpa, "notes", "line one\n"),
        .ui => try o.contributeUi(gpa, "node tools.x item\n  parent menu.tools\n  label \"X\"\n"),
        .compare => try o.compare(gpa, 1, "HEAD", "schemify 1 shcomp\n"),
    }
    return gpa.dupe(u8, o.bytes());
}

/// One cell: an unresolved instance, a wire and a label on it.
const SEED =
    \\schemify 1 shcomp
    \\  doc seed
    \\
    \\pin OUT out 40 0
    \\param w 3
    \\
    \\impl sch schematic
    \\
    \\inst 0a0001 ./nothing
    \\  at 0 0 R0
    \\  name X1
    \\
    \\wire 0w0001 0 0 40 0
    \\label 0n0001 40 0 R0 OUT
    \\
;

/// Starts the children of `b` and waits until each is up, or could not start.
pub fn upAll(b: *bridge.Bridge) void {
    const h = b.procs orelse return;
    for (0..h.count()) |i| _ = h.start(i);
    while (h.starting()) {
        h.tick();
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
}

/// An editor over `SEED` as `a.shcomp`, a bridge on it, and the test guest loaded.
pub const World = struct {
    e: Editor,
    b: *bridge.Bridge,
    h: doc.open.DocHandle,
    diags: std.ArrayList(format.Diagnostic) = .empty,

    /// What a test world is made of.
    pub const Opts = struct {
        /// Records the test guest writes on every event.
        extra: []const u8 = "",
        /// A wasm module instead of the test guest, and the grants it loads with.
        wasm: ?[]const u8 = null,
        grants: []const []const u8 = &.{},
        root: []const u8 = "/p",
        name: []const u8 = "gmid",
        /// Load the plugin (false: a host with none).
        load: bool = true,
    };

    fn init(w: *World, extra: []const u8) !void {
        try w.initWith(.{ .extra = extra });
    }

    pub fn initWith(w: *World, opts: Opts) !void {
        const gpa = t.allocator;
        w.diags = .empty;
        var p = try doc.project.Project.init(gpa, null, null, 7, &w.diags);
        const o = try p.open(gpa, "", "a.shcomp", SEED, null, &w.diags);
        gpa.free(o.diags);
        w.h = o.handle;
        w.e = .init(gpa, p, try session_mod.Session.init(gpa, opts.root, &.{opts.root}));
        try w.e.session.docs.add(gpa, o.handle, "/p/a.shcomp", "/p/j");
        try w.e.session.tabs.openTab(gpa, &w.e.sel, o.handle, .schematic, false);
        w.e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
        w.b = try bridge.Bridge.create(gpa);
        if (opts.load) {
            const wasm = opts.wasm orelse try guest.buildWith(gpa, opts.extra);
            defer if (opts.wasm == null) gpa.free(wasm);
            _ = try w.b.plugins.load(opts.name, wasm, opts.grants, abi.fuel_default);
        }
        w.e.host = w.b.port();
    }

    pub fn deinit(w: *World) void {
        w.b.destroy();
        w.diags.deinit(t.allocator);
        w.e.deinit();
    }

    pub fn frame(w: *World, now: u64) !void {
        _ = try editor.frame.step(&w.e, .{}, now);
    }

    pub fn open(w: *World, name: []const u8) !doc.open.DocHandle {
        const gpa = t.allocator;
        const o = try w.e.project.open(gpa, "", name, SEED, null, &w.diags);
        gpa.free(o.diags);
        const path = try std.fmt.allocPrint(gpa, "/p/{s}", .{name});
        defer gpa.free(path);
        try w.e.session.docs.add(gpa, o.handle, path, "/p/j2");
        return o.handle;
    }
};

fn expectOne(want: []const u8, got: []const []const u8) !void {
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expectEqualStrings(want, got[0]);
}

fn eventKinds(w: *World, a: std.mem.Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const ev = &w.b.events;
    for (0..ev.len()) |i| try out.append(a, ev.get(i).bytes);
    return out.items;
}

test "the snapshot holds the active document's rows, nets and findings" {
    var w: World = undefined;
    try w.init("");
    defer w.deinit();
    try w.frame(1);
    const s = &w.b.snapshots;
    const id: i64 = snapshot.idOf(w.h);
    try t.expectEqual(@as(u32, 1), s.rows(.docs));
    try t.expectEqual(@as(u32, 1), s.rows(.instances));
    try t.expectEqual(@as(u32, 1), s.rows(.wires));
    try t.expectEqual(@as(u32, 1), s.rows(.labels));
    try t.expectEqual(id, s.int(.instances, abi.col.instances.doc, 0).?);
    try t.expectEqualStrings("X1", s.text(.instances, abi.col.instances.name, 0).?);
    try t.expectEqualStrings("./nothing", s.text(.instances, abi.col.instances.cell, 0).?);
    try t.expectEqual(@as(i64, 40000), s.int(.wires, abi.col.wires.x2, 0).?);
    try t.expectEqualStrings("OUT", s.text(.labels, abi.col.labels.text, 0).?);
    // The elab state is built after the first delivery; the sync step refills what it moved.
    try t.expect(s.rows(.nets) >= 1);
    try t.expect(s.rows(.violations) >= 1); // the unresolved instance
    const net = s.int(.wires, abi.col.wires.net, 0).?;
    try t.expect(net != std.math.maxInt(u32));
    try t.expect(s.check() == null);
}

test "a click refills the selection only and an edit refills the document tables" {
    var w: World = undefined;
    try w.init("");
    defer w.deinit();
    try w.frame(1);
    const k = w.b.key;
    try w.e.setSelection(&.{ObjKey.init(.wires, 7)});
    try w.frame(2);
    try t.expectEqual(@as(u32, 1), w.b.snapshots.rows(.selection));
    try t.expectEqual(@as(i64, 7), w.b.snapshots.int(.selection, abi.col.selection.id, 0).?);
    try t.expect(w.b.key.sel != k.sel);
    try t.expectEqual(k.doc, w.b.key.doc);
    try t.expectEqual(k.docs, w.b.key.docs);
    w.e.generation +%= 1; // an applied edit anywhere
    try w.frame(3);
    try t.expect(w.b.key.doc != k.doc);
}

test "the session-state tables come from the app's hook, and subscribers hear of changes" {
    const Hook = struct {
        var calls: u32 = 0;
        var seen_options: usize = 0;
        fn fill(
            _: ?*anyopaque,
            _: *Editor,
            snap: *abi.Snapshots,
            gpa: std.mem.Allocator,
            opts: []const [2][]const u8,
        ) std.mem.Allocator.Error!bool {
            calls += 1;
            seen_options = opts.len;
            if (calls > 2) return false;
            try snap.fillStrings(gpa, .tool, abi.col.tool.name, &.{"wire"});
            try snap.fill(gpa, .tool, abi.col.tool.owner, u32, &.{std.math.maxInt(u32)});
            return true;
        }
    };
    var w: World = undefined;
    const extra = try records(.state);
    defer t.allocator.free(extra);
    try w.init(extra);
    defer w.deinit();
    w.b.state = .{ .fill = Hook.fill };
    try w.frame(1);
    try t.expectEqual(@as(usize, 1), w.b.states.items.len); // the plugin wrote a projection
    try t.expectEqual(@as(u32, 1), w.b.snapshots.rows(.tool));
    try t.expectEqualStrings("wire", w.b.snapshots.text(.tool, abi.col.tool.name, 0).?);
    const given = w.b.plugins.eventCounts(w.b.plugins.ids()[0]).?.given;
    try w.frame(2); // the fill said "changed": the subscriber hears StateChanged
    try t.expect(w.b.plugins.eventCounts(w.b.plugins.ids()[0]).?.given > given);
    try t.expect(Hook.calls >= 2);
}

test "documents opening, closing and saving are events; a plugin loaded late hears none" {
    var w: World = undefined;
    try w.init("");
    defer w.deinit();
    try w.frame(1);
    const gpa = t.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const second = try w.open("b.shcomp");
    try feed.take(gpa, &w.e, &w.b.events, &w.b.docs);
    var want = try std.fmt.allocPrint(a, "event doc_opened {d}\n", .{snapshot.idOf(second)});
    try expectOne(want, try eventKinds(&w, a));
    w.b.events.clear();
    try w.e.out.saved.append(gpa, w.h);
    try feed.take(gpa, &w.e, &w.b.events, &w.b.docs);
    want = try std.fmt.allocPrint(a, "event saved {d}\n", .{snapshot.idOf(w.h)});
    try expectOne(want, try eventKinds(&w, a));
    w.b.events.clear();
    _ = try w.e.project.close(gpa, second);
    try feed.take(gpa, &w.e, &w.b.events, &w.b.docs);
    want = try std.fmt.allocPrint(a, "event doc_closed {d}\n", .{snapshot.idOf(second)});
    try expectOne(want, try eventKinds(&w, a));
    w.b.events.clear();
    // Nobody listens: the rows go, and what was open then is not news later.
    var late: feed.Docs = .{};
    defer late.deinit(gpa);
    try w.e.out.saved.append(gpa, w.h);
    try feed.discard(gpa, &w.e, &late);
    try t.expectEqual(@as(usize, 0), w.e.out.saved.items.len);
    try feed.take(gpa, &w.e, &w.b.events, &late);
    try t.expectEqual(@as(usize, 0), w.b.events.len());
}

test "plugins' ui sets compose, and the default UI's own stock set is the app's base" {
    const gpa = t.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const extra = try records(.ui);
    defer gpa.free(extra);
    var w: World = undefined;
    try w.initWith(.{ .extra = extra, .name = "somebody" });
    defer w.deinit();
    try w.frame(1);
    const sets = try w.b.uiSets(a);
    try t.expectEqual(@as(usize, 1), sets.len);
    try t.expectEqualStrings("somebody", sets[0].name);
    try t.expect(std.mem.indexOf(u8, sets[0].body, "label \"X\"") != null);
}

test "a plugin's command named as the person's own is not taken, and is said once" {
    const gpa = t.allocator;
    var o: abi.output.Out = .{};
    defer o.deinit(gpa);
    try o.contributeCommands(gpa, "command core.agent.deny Deny\ncommand sizer.run Run\n");
    var w: World = undefined;
    try w.initWith(.{ .extra = o.bytes(), .name = "sizer" });
    defer w.deinit();
    try w.frame(1);
    try t.expect(w.e.commands.resolve("core.agent.deny") == .core);
    try t.expect(w.e.commands.resolve("sizer.run") == .plugin);
    const said = "sizer: core.agent.deny: only the editor's own buttons and keys run it; " ++
        "the record is dropped";
    try t.expectEqualStrings(said, w.e.status());
    try w.e.say("later");
    w.b.commands_epoch +%= 1; // composed again, the same rows
    try w.frame(2);
    try t.expectEqualStrings("later", w.e.status());
}
