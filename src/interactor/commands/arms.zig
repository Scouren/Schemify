//! A core command's family to its arm, and the `net` family's commands to the file that owns each.
//!
//! `run` switches over `Family` with no `else`, so a new family is a compile error until it
//! has an arm. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const family_mod = @import("family.zig");
const apply = @import("apply.zig");
const chat = @import("chat.zig");
const panes = @import("panes.zig");
const view = @import("view.zig");
const edit = @import("edit.zig");
const files = @import("files.zig");
const opening = @import("opening.zig");
const highlight_cmd = @import("highlight_cmd.zig");
const symbol_cmd = @import("symbol_cmd.zig");
const dialogs = @import("dialogs.zig");
const shell = @import("shell.zig");
const palette = @import("palette.zig");
const stage_port = @import("stage_port.zig");
const store_cmd = @import("store_cmd.zig");
const pdk_cmd = @import("pdk_cmd.zig");
const sim_use_cmd = @import("sim_use_cmd.zig");
const sim_cmd = @import("sim_cmd.zig");
const results_cmd = @import("results_cmd.zig");
const checks_cmd = @import("checks_cmd.zig");
const settings_cmd = @import("settings_cmd.zig");
const theme_cmd = @import("theme_cmd.zig");
const update_cmd = @import("update_cmd.zig");
const visual_cmd = @import("visual_cmd.zig");
const visual_compare = @import("visual_compare.zig");
const docs_cmd = @import("docs_cmd.zig");
const net_cmd = @import("net_cmd.zig");
const text_tab = @import("text_tab.zig");
const cell_cmd = @import("cell_cmd.zig");
const trust_cmd = @import("trust_cmd.zig");
const bench_cmd = @import("bench_cmd.zig");
const pkg_cmd = @import("pkg_cmd.zig");
const subckt_cmd = @import("subckt_cmd.zig");
const layout_bridge_cmd = @import("layout_bridge_cmd.zig");
const layout_bridge_ops = @import("layout_bridge_ops.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Family = family_mod.Family;
const Reqs = apply.Reqs;

/// Runs `cmd` of family `fam`. The early families need no document; the others arrive past
/// `dispatch.run`'s guards (an active document, the file kind, a text tab).
pub fn run(
    e: *Editor,
    reqs: *Reqs,
    cmd: Cmd,
    fam: Family,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!bool {
    assert(fam.early() or e.active() != null);
    assert(reqs.items.len <= ed.REQUESTS_MAX);
    return switch (fam) {
        .theme => theme_cmd.run(e, cmd, arg),
        .project_reload => opening.projectReload(e),
        .trust => trust_cmd.run(e, cmd),
        .shell_pane => shell.run(e, cmd, arg, node),
        .explorer_toggle => panes.explorerToggle(e, arg),
        .palette => palette.run(e, reqs, cmd, arg, node),
        .agent => chat.runAgent(e, cmd, arg, node),
        .layout => panes.runLayout(e, cmd, arg),
        .settings_open => settings_cmd.open(e, arg),
        .settings => settings_cmd.run(e, cmd, arg, node),
        .pdk_panel, .store => store_cmd.run(e, cmd, arg, node),
        .pdk => pdk_cmd.runPdk(e, cmd, arg, node),
        .packages => if (cmd == .pkg_check)
            store_cmd.run(e, cmd, arg, node)
        else if (cmd == .pkg_use_sim)
            sim_use_cmd.run(e, cmd, arg, node)
        else
            pkg_cmd.run(e, cmd, arg, node),
        .tools => pdk_cmd.runTools(e, cmd, arg, node),
        .edit => edit.run(e, reqs, cmd, node),
        .file => files.run(e, reqs, cmd, arg, node),
        .dialog => dialogs.run(e, reqs, cmd, arg, node),
        .view => view.run(e, cmd, arg),
        .net => net(e, reqs, cmd, arg, node),
        .panel => switch (cmd) {
            .docs_add_prose,
            .docs_add_var,
            .docs_delete,
            .docs_edit,
            .docs_down,
            .docs_up,
            .docs_prose_ok,
            .docs_select,
            .docs_var_ok,
            .add_graph,
            => docs_cmd.run(e, reqs, cmd, arg, node),
            else => cell_cmd.run(e, reqs, cmd, arg, node),
        },
        .open_layout, .bridge => layout_bridge_cmd.run(e, reqs, cmd, arg, node),
        .visual => visual_cmd.run(e, reqs, cmd, arg),
        .check_updates => update_cmd.run(e),
        .guide => guide(e),
        .field_typed => unreachable, // `dispatch.run` takes it first
    };
}

/// The `net` family: each command to the file that owns it; the rest are the View menu's.
fn net(
    e: *Editor,
    reqs: *Reqs,
    cmd: Cmd,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!bool {
    assert(family_mod.family(cmd) == .net);
    return switch (cmd) {
        .accept_staged, .reject_staged => stage_port.decide(
            e,
            reqs,
            cmd == .accept_staged,
            arg,
        ),
        .simulate,
        .optimize,
        .sim_cancel,
        .results_pick,
        .results_waves,
        => sim_cmd.run(e, cmd, arg, node),
        .results_sort,
        .results_filter,
        .results_history,
        .results_log,
        .waves_clear,
        => results_cmd.run(e, cmd, arg, node),
        .checks_pick => checks_cmd.pick(e, node),
        .send_to_viewer, .send_highlighted => layout_bridge_ops.sendToViewer(e),
        .new_bench => bench_cmd.run(e, e.active().?[0]),
        .package_status => pkg_cmd.status(e),
        .make_subcircuit => subckt_cmd.run(e, reqs, e.active().?[0], arg),
        .show_staged => visual_cmd.showStaged(e, arg),
        .compare_with => chooser(e, .compare, ""),
        .compare_swap => visual_compare.swap(e),
        .compare_toggle => if (try visual_compare.drop(e)) true else chooser(e, .compare, ""),
        .waves_load => chooser(e, .waves, wavesNote(node)),
        .highlight,
        .unhighlight,
        .unhighlight_selected,
        .select_highlighted,
        .pin_mismatch,
        .dup_names,
        .rename_dups,
        .select_overlapped,
        => highlight_cmd.run(e, reqs, cmd),
        .make_symbol,
        .make_schematic,
        .attach_labels,
        .pins_from_ports,
        .labels_from_nets,
        .labels_from_nets_i,
        .ports_from_nets,
        => symbol_cmd.run(e, reqs, cmd, arg),
        .netlist,
        .netlist_top,
        .export_cdl,
        .edit_netlist,
        .text_find,
        .about,
        .help,
        .changelog,
        .list_processes,
        .job_data,
        .job_errors,
        .list_nets,
        .list_nets_buses,
        .script_edit,
        .script_run,
        => net_cmd.run(e, cmd, arg),
        else => view.runNet(e, cmd, arg, node),
    };
}

/// Opens the chooser for `purpose` (`note`: what it is for); the status or dialog changed.
fn chooser(e: *Editor, purpose: router.ChooseFor, note: []const u8) Allocator.Error!bool {
    try dialogs.openChooserFor(e, purpose, note);
    return true;
}

/// The analysis of `waves.load.<a>` (`tran`, `ac`...), "" for the bare command.
fn wavesNote(node: []const u8) []const u8 {
    const prefix = "waves.load.";
    return if (std.mem.startsWith(u8, node, prefix)) node[prefix.len..] else "";
}

fn guide(e: *Editor) Allocator.Error!bool {
    try e.out.urls.append(e.gpa, try e.gpa.dupe(u8, ed.GUIDE_URL));
    try e.sayf("opened {s}", .{ed.GUIDE_URL});
    assert(e.out.urls.items.len > 0);
    return true;
}
