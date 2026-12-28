//! The Netlist view in the active simulator's dialect and the script commands, through the
//! editor's frame with a door that stands in for SpiceRack's plugin (no Python): on a text
//! tab `n` netlists the schematic tab before it; a simulator that is no core SPICE dialect
//! (VACASK) has its netlist written by the plugin's `netlist.emit` job, polled per frame, and
//! a failed job says the deck's last line; `script.edit` opens a `.py` in the edit-file text
//! area and its OK saves the file; `script.run` runs it through `script.run` and shows the log.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../../entity/config/config.zig");
const platform = @import("../../platform/platform.zig");
const run = @import("../../run/run.zig");
const frame = @import("../frame.zig");
const sim = @import("sim_test.zig");
const net = @import("net_test.zig");

const gpa = t.allocator;

/// The stand-in plugin: `netlist.emit` writes `netlist.cir` (or fails when `fail`), and
/// `script.run` writes the script's log and one result file. Answers at the second poll, so
/// the answer lands a frame after the start.
const Fake = struct {
    var fail: bool = false;
    var asked: [64]u8 = undefined;
    var asked_len: usize = 0;
    var answer: [512]u8 = undefined;
    var answer_len: usize = 0;
    var token: u8 = 0;
    var polls: u32 = 0;

    const door: run.deck.Door = .{ .ctx = &token, .start = start, .poll = poll };

    const Res = platform.Res;
    const E = Allocator.Error;

    fn start(_: *anyopaque, a: Allocator, cap: []const u8, args: []const u8) E!Res(u32) {
        assert(cap.len < asked.len);
        @memcpy(asked[0..cap.len], cap);
        asked_len = cap.len;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch
            return .{ .err = "bad args" };
        var out: std.Io.Writer = .fixed(&answer);
        if (std.mem.eql(u8, cap, "netlist.emit")) {
            const d = v.object.get("dir").?.string;
            const deck = read(a, try std.fs.path.join(a, &.{ d, "deck.py" })) orelse
                return .{ .err = "no deck.py" };
            const ours = std.mem.indexOf(u8, deck, "\"vacask\")") != null;
            if (!ours) return .{ .err = "not for vacask" };
            if (fail) {
                out.writeAll("{\"exit\":1,\"why\":\"SprackError: boom\"}") catch unreachable;
            } else {
                const cir = try std.fs.path.join(a, &.{ d, "netlist.cir" });
                const body = "// vacask netlist\nload \"x.osdi\"\n";
                if (!write(cir, body)) return .{ .err = "no write" };
                out.writeAll("{\"exit\":0,\"why\":\"\"}") catch unreachable;
            }
        } else {
            const path = v.object.get("path").?.string;
            const log = try std.fmt.allocPrint(a, "{s}.log", .{path[0 .. path.len - ".py".len]});
            const in = v.object.get("simulator").?.string;
            const said = try std.fmt.allocPrint(a, "ran in {s}\n", .{in});
            if (!write(log, said)) return .{ .err = "no write" };
            const ok = "{\"exit\":0,\"why\":\"ran\",\"log\":\"\",\"files\":[\"sim/out.raw\"]}";
            out.writeAll(ok) catch unreachable;
        }
        answer_len = out.buffered().len;
        polls = 0;
        return .{ .ok = 7 };
    }

    fn poll(_: *anyopaque, a: Allocator, _: []const u8, ticket: u32) E!?Res([]const u8) {
        assert(ticket == 7);
        polls += 1;
        if (polls == 1) return null;
        return .{ .ok = try a.dupe(u8, answer[0..answer_len]) };
    }

    fn read(a: Allocator, path: []const u8) ?[]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20)) catch null;
    }

    fn write(path: []const u8, data: []const u8) bool {
        std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = data }) catch return false;
        return true;
    }
};

/// A bed on the `inv` fixture whose simulator is `simulator` and whose deck door is `Fake`.
fn bed(b: *sim.Bed, a: Allocator, cfg: *config.Config, lua: []const u8) !void {
    try net.open(b, a, null);
    var reqs: std.ArrayList(config.Request) = .empty;
    cfg.* = try config.Config.fromSource(gpa, lua, null, &.{}, b.arena.allocator(), &reqs);
    b.e.sim.rig.table = &cfg.table;
    b.e.sim.rig.deck = Fake.door;
    Fake.fail = false;
}

test "n on a text tab netlists the schematic tab before it" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try net.open(&b, arena.allocator(), null);
    defer b.deinit();
    try net.run(&b, "sim.netlist", "");
    try t.expect(b.e.session.tabs.textView() != null);
    try net.run(&b, "sim.netlist", "");
    try t.expectEqual(@as(usize, 2), b.e.saves.plain.items.len);
    try t.expect(std.mem.startsWith(u8, b.e.status(), "netlist (ngspice) written: "));
    try net.run(&b, "sim.netlist_top_only", "");
    try t.expectEqual(@as(usize, 3), b.e.saves.plain.items.len);
}

test "VACASK's netlist is SpiceRack's, written by the plugin job and shown" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var cfg: config.Config = undefined;
    try bed(&b, arena.allocator(), &cfg, "schemify.opt.simulator = 'vacask'");
    defer b.deinit();
    defer cfg.deinit();
    try net.run(&b, "sim.netlist", "");
    try t.expectEqualStrings("netlist.emit", Fake.asked[0..Fake.asked_len]);
    try t.expectEqualStrings("netlist (vacask): SpiceRack is writing it...", b.e.status());
    try t.expect(b.e.sim.polling()); // the window keeps waking for the answer
    _ = try frame.step(&b.e, .{}, 3);
    try t.expect(!b.e.sim.polling());
    const plain = b.e.saves.plain.items;
    try t.expectEqual(@as(usize, 1), plain.len);
    try t.expect(std.mem.endsWith(u8, plain[0].path, "/.schemify/netlist/top.vacask"));
    try t.expectEqualStrings("// vacask netlist\nload \"x.osdi\"\n", plain[0].bytes);
    const v = b.e.session.tabs.textView().?;
    try t.expectEqualStrings("top.vacask (netlist)", v.title);
    try t.expect(std.mem.startsWith(u8, b.e.status(), "netlist (vacask) written: "));
    // A deck that fails says its last log line and writes nothing.
    Fake.fail = true;
    try net.run(&b, "sim.netlist", "");
    _ = try frame.step(&b.e, .{}, 4);
    try t.expectEqualStrings("netlist (vacask) failed: SprackError: boom", b.e.status());
    try t.expectEqual(@as(usize, 1), b.e.saves.plain.items.len);
}

test "ngspice, the default, keeps the synchronous netlist and never asks the plugin" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var cfg: config.Config = undefined;
    try bed(&b, arena.allocator(), &cfg, "");
    defer b.deinit();
    defer cfg.deinit();
    Fake.asked_len = 0;
    try net.run(&b, "sim.netlist", "");
    try t.expectEqual(@as(usize, 0), Fake.asked_len);
    try t.expect(std.mem.endsWith(u8, b.e.saves.plain.items[0].path, "/top.spice"));
}

test "script.edit opens a .py in the edit-file area and saves it; script.run shows its log" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var cfg: config.Config = undefined;
    try bed(&b, arena.allocator(), &cfg, "schemify.opt.simulator = 'vacask'");
    defer b.deinit();
    defer cfg.deinit();
    try b.tmp.dir.createDirPath(t.io, "sim/scripts");
    try b.tmp.dir.writeFile(t.io, .{ .sub_path = "sim/scripts/rc.py", .data = "import sprack\n" });
    try net.run(&b, "script.edit", "../outside.py");
    try t.expect(std.mem.endsWith(u8, b.e.status(), "is not a .py file of the project"));
    try net.run(&b, "script.edit", "sim/scripts/rc.py");
    try t.expectEqualStrings("import sprack\n", b.e.dialogs.open.file);
    const typed = "import sprack\nprint('hi')\n";
    _ = try frame.step(&b.e, .{ .routed = &.{.{
        .command = "dialog.edit_file.ok",
        .node = "dialog.edit_file.ok",
        .arg = typed,
    }} }, 3);
    try t.expect(!b.e.dialogs.modal());
    const saved = b.e.saves.plain.items;
    try t.expectEqual(@as(usize, 1), saved.len);
    try t.expect(std.mem.endsWith(u8, saved[0].path, "/sim/scripts/rc.py"));
    try t.expectEqualStrings(typed, saved[0].bytes);
    // Bare, script.run runs the script being edited; the log opens in a text tab.
    try net.run(&b, "script.run", "");
    try t.expectEqualStrings("script.run", Fake.asked[0..Fake.asked_len]);
    try t.expectEqualStrings("script.run: rc.py is running...", b.e.status());
    _ = try frame.step(&b.e, .{}, 4);
    const v = b.e.session.tabs.textView().?;
    try t.expectEqualStrings("rc.log", v.title);
    try t.expectEqualStrings("ran in vacask\n", v.body); // the simulator picked when it ran
    try t.expectEqualStrings("script.run rc.py: done, 1 file(s) written", b.e.status());
    // On the log tab a bare script.edit has no .py to edit but the one being edited.
    try net.run(&b, "script.edit", "");
    try t.expect(b.e.dialogs.open == .file);
    // A cell's edit-file dialog is no script's: its OK edits the cell again.
    try net.run(&b, "dialog.close", "");
    b.e.session.tabs.switchTab(0);
    try net.run(&b, "properties.edit_file_danger", "");
    try t.expect(!@import("../script_cmd.zig").editing(&b.e));
}
