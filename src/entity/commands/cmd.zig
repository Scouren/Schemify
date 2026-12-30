//! The core command enum: one variant per row of the `commands!` table, in name order, so a
//! variant's value is its row in `cmd_meta.ROWS` (asserted at compile time). The variant is the
//! snake_case of Rust variant (`Undo` → `.undo`); the public, stable spelling is `name(cmd)`
//! (`edit.undo`). Every other column (doc, consent and settings flags, file kinds, the harness
//! effect, text-tab use) is the comptime table in `cmd_meta.zig`, read from `commands.tsv`. A new
//! core command is one variant here and one row there.
//!
//! No state, no I/O; nothing fails.

const std = @import("std");
const assert = std.debug.assert;
const meta = @import("cmd_meta.zig");

/// See `cmd_meta.Effect`.
pub const Effect = meta.Effect;
/// See `cmd_meta.Kinds`.
pub const Kinds = meta.Kinds;
/// See `cmd_meta.Row`.
pub const Row = meta.Row;
/// See `cmd_meta.ROWS`.
pub const ROWS = meta.ROWS;
/// See `cmd_meta.CORE_MAX`.
pub const CORE_MAX = meta.CORE_MAX;
/// See `cmd_meta.lookup`.
pub const lookup = meta.lookup;

/// A core command. `u16` (it outgrew `u8` at 256 rows); fewer than `CORE_MAX` variants.
pub const Cmd = enum(u16) {
    agent_cancel,
    agent_context,
    agent_copy,
    agent_draft,
    agent_drop,
    agent_edit,
    agent_history,
    agent_image,
    agent_mode,
    agent_model,
    agent_new,
    agent_pick,
    agent_prompt,
    agent_send,
    agent_toggle,
    cell_add_bench,
    cell_add_impl,
    cell_add_param,
    cell_delete,
    cell_pin_down,
    cell_pin_up,
    cell_set,
    cell_symbol_from_ports,
    cell_sync_apply,
    cell_sync_cancel,
    cell_sync_ports,
    checks_pick,
    choose_filter,
    choose_pick,
    agent_accept_all,
    agent_allow,
    agent_approve,
    agent_deny,
    agent_reject_all,
    agent_restore,
    grants_cancel,
    grants_allow,
    program_cancel,
    program_install,
    program_log,
    program_page,
    program_remove,
    program_use,
    store_bundle,
    store_bundle_update,
    store_disable,
    store_enable,
    store_file,
    store_get,
    store_git,
    store_install,
    store_provide,
    store_rollback,
    store_uninstall,
    store_update,
    tab_disable,
    tab_restart,
    trust_project,
    skip_project,
    context_menu,
    ask_no,
    ask_yes,
    dialog_close,
    edit_file_ok,
    enter_text_ok,
    discard_recovery,
    recover,
    diff_jump,
    diff_list,
    docs_add_prose,
    docs_add_var,
    docs_delete,
    docs_edit,
    docs_down,
    docs_up,
    docs_prose_ok,
    docs_select,
    docs_source,
    docs_var_ok,
    accept_change,
    accept_staged,
    constrain_h,
    constrain_v,
    copy,
    cut,
    delete,
    duplicate,
    flip_in_place,
    flip,
    move,
    move_kiss,
    move_stretch,
    open_sub_tab,
    open_symbol_tab,
    paste,
    ascend,
    descend,
    descend_symbol,
    redo,
    reject_change,
    reject_staged,
    review_saved,
    rotate_in_place,
    rotate,
    select_all,
    show_staged,
    unconstrained,
    undo,
    unselect_area,
    unselect_under_mouse,
    v_flip_in_place,
    v_flip,
    explorer_file,
    explorer_menu,
    explorer_pick,
    explorer_toggle,
    field_typed,
    new_schematic,
    new_symbol,
    close,
    component_browser,
    new_window_tab,
    delete_files,
    export_cdl,
    export_project,
    export_virtuoso,
    export_xschem,
    export_eps,
    export_pdf_hier,
    export_pdf,
    export_pdf_full,
    export_png,
    export_png_full,
    export_svg,
    import_virtuoso,
    import_xschem,
    merge,
    open,
    open_most_recent,
    open_project,
    open_recent,
    pull_virtuoso,
    quit,
    reload,
    rename,
    save,
    save_as,
    save_as_symbol,
    gate_add_block,
    about,
    check_updates,
    guide,
    help,
    auto_highlight,
    compare_toggle,
    highlight_instances,
    dup_names,
    pin_mismatch,
    highlight,
    increment_color,
    rename_dups,
    select_highlighted,
    select_overlapped,
    send_to_viewer,
    compare_with,
    compare_swap,
    unhighlight,
    unhighlight_selected,
    only_probes,
    all_layers,
    current_layer_only,
    set_layer,
    toggle_layer,
    layout_annotate,
    layout_drc,
    layout_erc,
    layout_field,
    layout_lvs,
    layout_mismatches,
    layout_open,
    layout_pex,
    layout_pick,
    auto_trim,
    export_color,
    crosshair_size,
    crosshair,
    snap_cursor,
    cycle_dialect,
    double_snap,
    draw_grid,
    orthogonal,
    enable_stretch,
    export_page,
    half_snap,
    flat_netlist,
    persistent_wire,
    png_scale,
    export_transparent,
    palette_run,
    palette_search,
    pdk_export,
    pdk_install,
    pdk_list_remote,
    pdk_local_add,
    pdk_local_field,
    pdk_panel,
    pdk_prune,
    pdk_remote_add,
    pdk_remote_forget,
    pdk_remote_refresh,
    pdk_remote_sync,
    pdk_remote_trust,
    pdk_remove,
    pdk_use,
    pkg_check,
    pkg_lua,
    pkg_pick,
    pkg_use_sim,
    pkg_way,
    project_reload,
    props,
    edit_file,
    edit_header,
    props_editor,
    toggle_ignore,
    props_view,
    props_apply,
    props_close,
    props_field,
    props_ok,
    props_pick,
    props_scope,
    props_step,
    results_filter,
    results_history,
    results_log,
    results_pick,
    results_sort,
    results_waves,
    script_edit,
    script_run,
    search_query,
    settings_cancel,
    settings_color,
    settings_done,
    settings_group,
    settings_pick,
    settings_reset,
    settings_scope,
    settings_search,
    settings_set,
    settings_sim,
    settings_step,
    settings_theme,
    settings_toggle,
    sim_cancel,
    set_dialect,
    sim_forget,
    sim_form,
    sim_install,
    netlist,
    netlist_top,
    new_bench,
    optimize,
    sim_probe,
    sim_save,
    simulate,
    sim_use,
    changelog,
    edit_netlist,
    add_graph,
    op_annotate_graphs,
    auto_highlight_plotted,
    list_processes,
    send_highlighted,
    show_netlist,
    job_data,
    job_errors,
    store_category,
    store_close,
    store_from,
    store_page,
    store_pick,
    store_preview,
    store_search,
    store_sort,
    store_tab,
    attach_labels,
    pins_from_ports,
    labels_from_nets,
    labels_from_nets_i,
    ports_from_nets,
    list_nets,
    list_nets_buses,
    make_subcircuit,
    make_schematic,
    make_symbol,
    place_label,
    place_wire_label,
    place_in_port,
    place_out_port,
    place_sym_pin,
    symbol_width,
    symbols_cycle,
    symbols_boxes_all,
    symbols_boxes_sub,
    symbols_details,
    tab_close,
    tab_close_others,
    tab_copy_path,
    tab_menu,
    tab_move,
    tab_new,
    tab_next,
    tab_prev,
    tab_select,
    text_find,
    align_grid,
    break_at_mouse,
    break_at_mouse_align,
    break_at_pins,
    close_polygon,
    cycle_manhattan,
    insert_arc,
    insert_circle,
    insert_line,
    insert_polygon,
    insert_rect,
    insert_snap_wire,
    insert_symbol,
    insert_text,
    insert_wire,
    join_trim,
    package_status,
    remove_through,
    search,
    select_connected,
    select_connected_stop,
    cell_toggle,
    layer_color,
    changes,
    checks_toggle,
    diff_view,
    dim_colors,
    docs_toggle,
    fullscreen,
    layout,
    layout_delete,
    layout_save,
    line_width_down,
    line_width_up,
    view_open,
    view_open_menu,
    palette,
    pan_center,
    pan_down,
    pan_left,
    pan_right,
    pan_up,
    pane_toggle,
    pane_to_bottom,
    pane_to_left,
    pane_menu,
    pane_to_right,
    redraw,
    reset_colors,
    results_toggle,
    view_schematic,
    set_grid,
    grid_dialog,
    line_width,
    set_snap,
    snap_dialog,
    settings,
    grid_axes,
    erc_window,
    toolbar_toggle,
    symbol_text,
    layers_dialog,
    view_split,
    store,
    view_symbol,
    theme,
    dock_bottom,
    toggle_theme,
    fill_toggle,
    dock_left,
    dock_right,
    variable_width,
    ui_zoom_in,
    ui_zoom_out,
    ui_zoom_reset,
    zen,
    zoom_box,
    zoom_full,
    zoom_in,
    zoom_out,
    zoom_selection,
    waves_clear,
    waves,
    waves_load,
    op_annotate,
    waves_save,
    waves_signal,
    waves_view,

    /// The command's public name (`edit.undo`).
    pub fn name(c: Cmd) []const u8 {
        assert(@backingInt(c) < meta.ROWS.len);
        assert(meta.ROWS[@backingInt(c)].name.len > 0);
        return meta.ROWS[@backingInt(c)].name;
    }

    /// The command's doc comment as one line (its source lines trimmed and joined by one
    /// space): what the harness's `commands.describe` returns. Never empty.
    pub fn doc(c: Cmd) []const u8 {
        assert(@backingInt(c) < meta.ROWS.len);
        assert(meta.ROWS[@backingInt(c)].doc.len > 0);
        return meta.ROWS[@backingInt(c)].doc;
    }

    /// The file kinds the command acts on; `.any` (all bits clear) when it acts on any.
    /// Both the dispatcher's refusal and the UI's greying read it.
    pub fn fileKinds(c: Cmd) Kinds {
        assert(@backingInt(c) < meta.ROWS.len);
        assert(@sizeOf(Kinds) == 1);
        return meta.ROWS[@backingInt(c)].flags.kinds;
    }

    /// Whether the command acts on a file of `kind` (`fileKinds`).
    pub fn accepts(c: Cmd, kind: meta.FileKind) bool {
        assert(@backingInt(c) < meta.ROWS.len);
        assert(kind != .project);
        return meta.ROWS[@backingInt(c)].flags.kinds.accepts(kind);
    }

    /// Whether the command stands for the user's consent (accept or reject staged edits,
    /// trust a project, delete files, sign in, buy): it runs only from the window's own
    /// input, never from the command stream, a plugin, a Lua call or the agent.
    pub fn needsUser(c: Cmd) bool {
        assert(@backingInt(c) < meta.ROWS.len);
        const r = meta.ROWS[@backingInt(c)];
        assert(!r.flags.needs_user or r.effect == .consent);
        return meta.ROWS[@backingInt(c)].flags.needs_user;
    }

    /// Whether `<name>.<word>` names this command with `<word>` as its argument.
    pub fn takesSuffix(c: Cmd) bool {
        assert(@backingInt(c) < meta.ROWS.len);
        assert(meta.ROWS[@backingInt(c)].name.len > 0);
        return meta.ROWS[@backingInt(c)].flags.takes_suffix;
    }

    /// Whether the command writes a settings file: only the window's input and the command stream
    /// run it, never a plugin or a Lua call.
    pub fn writesSettings(c: Cmd) bool {
        assert(@backingInt(c) < meta.ROWS.len);
        const r = meta.ROWS[@backingInt(c)];
        assert(!r.flags.writes_settings or r.effect == .settings);
        return meta.ROWS[@backingInt(c)].flags.writes_settings;
    }

    /// Whether the command also runs on a read-only text tab.
    pub fn textTab(c: Cmd) bool {
        assert(@backingInt(c) < meta.ROWS.len);
        assert(meta.ROWS[@backingInt(c)].name.len > 0);
        return meta.ROWS[@backingInt(c)].flags.text_tab;
    }

    /// The agent harness gate's effect of the command.
    pub fn effect(c: Cmd) Effect {
        assert(@backingInt(c) < meta.ROWS.len);
        assert(!c.needsUser() or meta.ROWS[@backingInt(c)].effect == .consent);
        return meta.ROWS[@backingInt(c)].effect;
    }
};

comptime {
    @setEvalBranchQuota(200_000);
    const names = @typeInfo(Cmd).@"enum".field_names;
    assert(names.len == meta.ROWS.len);
    assert(names.len <= CORE_MAX);
    for (names, meta.ROWS) |n, r| {
        if (!meta.snakeEql(r.variant, n)) {
            @compileError("Cmd." ++ n ++ " is not row " ++ r.variant ++ " of commands.tsv");
        }
    }
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Cmd);
    std.testing.refAllDecls(meta);
    _ = @import("cmd_test.zig");
}
