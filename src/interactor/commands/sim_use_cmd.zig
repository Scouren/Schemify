//! The program commands of the Simulators page that are not the form's (simulator form spec):
//! `pkg.use_sim` (`sim_choice.zig`), `sim.use` (a program runs a layout check, a `schemify.step`
//! row) and `sim.install`. Each takes its subject in `arg` (`<simulator>`; `<check> <program>`;
//! `<program>`), else the form's picked program.
//!
//! `sim.install <program>` is the Install of the package that offers it (`program_cmd.zig`), else
//! the store's Install of the index's `kind tool` entry of that name (its consent dialog, then
//! `store/program.zig`): with the store open and the entry
//! listed it asks at once; else the store opens on the Simulators tab at that entry, where
//! its Install button is. A program Schemify never downloads says why.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const config = @import("../../entity/config/config.zig");
const store = @import("../../entity/store/store.zig");
const ed = @import("editor.zig");
const store_cmd = @import("store_cmd.zig");
const settings_tools = @import("settings_tools.zig");
const sim_choice = @import("sim_choice.zig");
const program_cmd = @import("program_cmd.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// Runs `cmd` (`pkg.use_sim`, `sim.use`, `sim.install`).
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    switch (cmd) {
        .pkg_use_sim => try sim_choice.run(e, arg, node),
        .sim_use => try useFor(e, arg, node),
        .sim_install => try install(e, std.mem.trim(u8, arg, " \t\r\n")),
        else => unreachable,
    }
    e.flags.ui_stale = true;
    return true;
}

fn picked(e: *const Editor, arg: []const u8) []const u8 {
    return if (arg.len > 0) arg else e.store.field(.kind);
}

/// `sim.use <check> <program>`, or a click on `core.check.use.<check>.<program>`: the program runs
/// that layout check, the person's own choice; `auto` takes it back.
fn useFor(e: *Editor, arg: []const u8, node: []const u8) Allocator.Error!void {
    const usage = "sim.use: <drc|erc|lvs|pex> <program>";
    const clicked = std.mem.cutPrefix(u8, node, "core.check.use.");
    var it = std.mem.tokenizeAny(u8, clicked orelse arg, " .\t\r\n");
    const check = it.next() orelse return e.say(usage);
    const role = config.programs.Role.parse(check) orelse return e.say(usage);
    if (role.checkIndex() == null) return e.say(usage);
    const tool = it.next() orelse e.store.field(.kind);
    if (tool.len == 0) return e.say(usage);
    try settings_tools.choose(e, role, if (std.mem.eql(u8, tool, "auto")) "" else tool);
    e.store.tools_epoch +%= 1; // what runs, and why, is looked at again
}

/// `sim.install <program>`: the store's Install of its index entry (see the file doc).
fn install(e: *Editor, arg: []const u8) Allocator.Error!void {
    const name = picked(e, arg);
    if (name.len == 0) return e.say("sim.install: pick a program first");
    assert(name.len > 0);
    if (try program_cmd.install(e, name)) return;
    if (config.table.SimKind.parse(name)) |kind| {
        const p = config.programs.program(kind);
        if (p.no_download) |why| return e.sayf("sim.install: {s}: {s}", .{ name, why });
    }
    const listed = store.items.byNameIn(e.store.items, name) != null;
    if (e.dialogs.open == .store and listed) {
        _ = try store_cmd.run(e, .store_pick, name, "");
        _ = try store_cmd.run(e, .store_install, "", "core.store.install");
        return;
    }
    const at = try std.fmt.allocPrint(e.frame.allocator(), "sim:{s}", .{name});
    _ = try store_cmd.run(e, .store, at, "");
    try e.sayf("sim.install: {s}: its store page has the Install button", .{name});
}
