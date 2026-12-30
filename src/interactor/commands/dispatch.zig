//! Command dispatch: a command name to a plugin event, a Lua call, or, past the guards of `run`, a
//! core command's family arm.
//!
//! The consent rules are the exactly (`caller.zig`): `needs_user` only for `.user`; a settings
//! write never for a plugin, Lua or the agent; `core.` never for a plugin; the trust and chat
//! buttons answer only their own node. While a dialog is open only its own commands run. Allocation
//! failure is the only error; a `Ran.plugin` is always a change.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const config = @import("../../entity/config/config.zig");
const commands = @import("../../entity/commands/cmd.zig");
const keymap = @import("../../entity/keymap/keymap.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const ed = @import("editor.zig");
const caller_mod = @import("caller.zig");
const family_mod = @import("family.zig");
const apply = @import("apply.zig");
const arms = @import("arms.zig");
const dialogs = @import("dialogs.zig");
const settings_cmd = @import("settings_cmd.zig");
const sim_cmd = @import("sim_cmd.zig");
const Cmd = commands.Cmd;
const Caller = caller_mod.Caller;
const Editor = ed.Editor;
const Family = family_mod.Family;
const Reqs = apply.Reqs;

/// What one dispatch did.
pub const Ran = struct {
    /// Anything changed.
    changed: bool,
    /// The plugin a command event was queued for.
    plugin: ?u32 = null,
};

/// One routed command request: a node's command, the node, the argument.
pub const Request = struct { command: []const u8, node: []const u8 = "", arg: []const u8 = "" };

/// Dispatches every routed request as the person's (`.user`). Returns whether any changed.
pub fn dispatchAll(e: *Editor, reqs: *Reqs, routed: []const Request) Allocator.Error!bool {
    assert(routed.len < 1 << 16);
    var changed = false;
    for (routed) |r| changed = (try dispatch(e, reqs, r.command, r.arg, r.node, .user)).changed or
        changed;
    return changed;
}

/// Runs command `name` with `arg` (else its `<name>.<word>` suffix) for `who`: a core
/// command, a plugin's (one `out.events` row), a user command (one `out.lua` row). An
/// old name runs as its current one. `node` is the clicked node's id (empty from a key).
pub fn dispatch(
    e: *Editor,
    reqs: *Reqs,
    name0: []const u8,
    arg0: []const u8,
    node: []const u8,
    who: Caller,
) Allocator.Error!Ran {
    assert(name0.len > 0);
    const name = keymap.commands.current(name0);
    // Every arm below takes its argument as text (an argv word or a file name may not be).
    if (!std.unicode.utf8ValidateSlice(arg0)) {
        try e.sayf("{s}: the argument is not UTF-8 text", .{name});
        return .{ .changed = true };
    }
    if (who == .plugin and try pluginGate(e, name, who.plugin)) return .{ .changed = true };
    // The edits this command pushes are its caller's; a nested dispatch is its own caller's.
    const before = e.who;
    e.who = who;
    defer e.who = before;
    const target, const suffix = e.commands.resolveArg(name);
    const arg = if (arg0.len == 0) suffix else arg0;
    const out: Ran = switch (target) {
        .core => |cmd| try core(e, reqs, cmd, .{ .command = name, .node = node, .arg = arg }, who),
        .plugin => |id| if (try tabGate(e, name, node, who)) .{ .changed = true } else blk: {
            const pages = std.mem.startsWith(u8, name, keymap.commands.TAB_PREFIX);
            if (!pages and pageOf(e) != null and pressed(e, node)) try leavePage(e);
            break :blk .{
                .changed = true,
                .plugin = try pluginEvent(e, id, name, suffix, arg),
            };
        },
        .user => if (who == .agent) blk: {
            try e.sayf("{s}: a user command runs only for you, not the agent", .{name});
            break :blk .{ .changed = true };
        } else blk: {
            try luaCall(e, name, arg);
            break :blk .{ .changed = true };
        },
        .unknown => if ((who == .user or who == .config) and isLua(e, name)) blk: {
            try luaCall(e, name, arg);
            break :blk .{ .changed = true };
        } else blk: {
            try e.refusef("{s}: not available yet", .{name});
            break :blk .{ .changed = true };
        },
    };
    assert(out.plugin == null or out.changed);
    return out;
}

/// Runs one core command past the modal gate and the guards that need no document.
/// Returns whether anything visible changed.
pub fn run(
    e: *Editor,
    reqs: *Reqs,
    cmd: Cmd,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!bool {
    assert(@backingInt(cmd) < commands.ROWS.len);
    const fam = family_mod.family(cmd);
    if (cmd == .field_typed) return dialogs.fieldTyped(e, node, arg);
    if (menuOpen(e) and cmd != .dialog_close) e.closeDialog(); // a row runs as from the menubar
    if (try besidePage(e, cmd, fam, node)) return true;
    if (e.dialogs.modal() and !dialogCmd(e, cmd, fam)) return false; // xschem: no-ops
    if (fam == .trust and !std.mem.eql(u8, node, cmd.name())) {
        try e.sayf("{s}: answers only its dialog's button", .{cmd.name()});
        return false;
    }
    if (std.mem.startsWith(u8, cmd.name(), "file.") and
        cmd != .open and cmd != .open_recent and cmd != .open_most_recent)
    {
        e.flags.tree_stale = true;
    }
    if (!fam.early()) {
        if (e.active() == null) return false;
        if (sim_cmd.kindFor(e, cmd)) |kind| if (!cmd.accepts(kind)) {
            var a: std.Io.Writer.Allocating = .init(e.gpa);
            defer a.deinit();
            caller_mod.kindRefusal(cmd, kind, &a.writer) catch return error.OutOfMemory;
            try e.refuse(a.written());
            return true;
        };
        // What an open dialog asks was begun: its answer is no matter of the tab behind it.
        if (e.session.tabs.textView() != null and !cmd.textTab() and !e.dialogs.modal()) {
            try e.refuse("read-only text view: switch to a schematic tab");
            return true;
        }
    }
    return arms.run(e, reqs, cmd, fam, arg, node);
}

fn core(e: *Editor, reqs: *Reqs, cmd: Cmd, r: Request, who: Caller) Allocator.Error!Ran {
    const name = r.command;
    const arg = r.arg;
    const node = r.node;
    assert(name.len > 0);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const user_only = who == .stream and cmd.writesSettings() and settings_cmd.userOnly(arg, node);
    const refused = caller_mod.refuse(cmd, name, who, user_only, &w) catch blk: {
        // A name past the buffer: say it through the allocator instead.
        w = .fixed(&buf);
        break :blk try refuseLong(e, cmd, name, who, user_only);
    };
    if (refused) {
        if (w.buffered().len > 0) try e.refuse(w.buffered());
        return .{ .changed = true };
    }
    return .{ .changed = try run(e, reqs, cmd, arg, node) };
}

fn refuseLong(e: *Editor, cmd: Cmd, name: []const u8, who: Caller, user_only: bool) !bool {
    assert(name.len + 55 > 256); // only a name past the stack buffer comes here
    var a: std.Io.Writer.Allocating = .init(e.gpa);
    defer a.deinit();
    const refused = caller_mod.refuse(cmd, name, who, user_only, &a.writer) catch
        return error.OutOfMemory;
    if (refused) try e.say(a.written());
    return refused;
}

/// The gate of a plugin's `command` record before name lookup: refuses a `core.` name and
/// starts the plugin's canvas tool for `tool.plugin`. Returns whether it took `name`.
fn pluginGate(e: *Editor, name: []const u8, owner: u32) Allocator.Error!bool {
    assert(name.len > 0);
    if (std.mem.startsWith(u8, name, caller_mod.CORE_PREFIX)) {
        try e.sayf("{s}: not for plugins", .{name});
        return true;
    }
    if (std.mem.eql(u8, name, tool_mod.PLUGIN_TOOL)) {
        e.g.tool = .{ .plugin = .{ .owner = owner } };
        return true;
    }
    return false;
}

/// Whether `name` is a button's of a package's marketplace tab that something other than the
/// person's click on that tab's own node asks for (said, refused): not the agent, a script, another
/// plugin, or a node that borrowed the name.
fn tabGate(e: *Editor, name: []const u8, node: []const u8, who: Caller) Allocator.Error!bool {
    const TAB = keymap.commands.TAB_PREFIX;
    if (!std.mem.startsWith(u8, name, TAB)) return false;
    const rest = name[TAB.len..];
    const key = rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse rest.len];
    const own = std.mem.startsWith(u8, node, TAB) and
        std.mem.startsWith(u8, node[TAB.len..], key) and
        node.len > TAB.len + key.len and node[TAB.len + key.len] == '.';
    if (who == .user and own and e.dialogs.open == .store) return false;
    try e.sayf("{s}: answers only its own button", .{name});
    return true;
}

/// Queues the command event for plugin `id`, under the plugin's own name (`git.diff.3`
/// reaches it as `git.diff` with `3`). A marketplace tab's (`ptab.<package>.pick`) reaches it as
/// the page wrote it, its argument as one value (a person typed it).
fn pluginEvent(e: *Editor, id: u32, name: []const u8, suffix: []const u8, arg: []const u8) !u32 {
    if (id == keymap.commands.APP) {
        const now = try e.gpa.dupe(u8, arg);
        if (e.store.page_pick) |was| e.gpa.free(was);
        e.store.page_pick = now;
        return id;
    }
    var own = name;
    if (suffix.len > 0 and std.mem.endsWith(u8, name, suffix) and name.len > suffix.len and
        name[name.len - suffix.len - 1] == '.')
    {
        own = name[0 .. name.len - suffix.len - 1];
    }
    var args: std.ArrayList(u8) = .empty;
    errdefer args.deinit(e.gpa);
    const TAB = keymap.commands.TAB_PREFIX;
    if (std.mem.startsWith(u8, own, TAB)) {
        const dot = std.mem.indexOfScalarPos(u8, own, TAB.len, '.').?; // the app made the row
        own = own[dot + 1 ..];
        if (arg.len > 0) try abi.text.pushValue(&args, e.gpa, arg);
    } else try args.appendSlice(e.gpa, arg);
    try e.out.events.ensureUnusedCapacity(e.gpa, 1);
    const n = try e.gpa.dupe(u8, own);
    errdefer e.gpa.free(n);
    const text = try args.toOwnedSlice(e.gpa);
    e.out.events.appendAssumeCapacity(.{ .owner = id, .name = n, .arg = text });
    assert(own.len > 0);
    return id;
}

fn luaCall(e: *Editor, name: []const u8, arg: []const u8) Allocator.Error!void {
    try e.out.lua.ensureUnusedCapacity(e.gpa, 1);
    const n = try e.gpa.dupe(u8, name);
    errdefer e.gpa.free(n);
    e.out.lua.appendAssumeCapacity(.{ .name = n, .arg = try e.gpa.dupe(u8, arg) });
    assert(e.out.lua.items.len > 0);
}

/// Whether the user config's Lua answers `name`: a keymap function.
fn isLua(e: *const Editor, name: []const u8) bool {
    return e.cfg != null and std.mem.startsWith(u8, name, config.table.FN_COMMAND);
}

/// The command of the page that is open (Settings, the Marketplace), which covers the drawing: the
/// menus, the toolbar and the icon bar beside it stay live. Null without one.
fn pageOf(e: *const Editor) ?Cmd {
    return switch (e.dialogs.open) {
        .settings => .settings,
        .store => .store,
        else => null,
    };
}

/// Whether the command that runs now is the person's press on `node`.
fn pressed(e: *const Editor, node: []const u8) bool {
    return node.len > 0 and e.who != null and e.who.? == .user;
}

fn leavePage(e: *Editor) Allocator.Error!void {
    assert(pageOf(e) != null);
    if (e.dialogs.open == .settings) try settings_cmd.cancel(e) else e.closeDialog();
    assert(!e.dialogs.modal());
}

/// What was pressed beside a page takes it away and runs. True when that was all: the page's own
/// icon only closes it, and its menu row finds it open.
fn besidePage(e: *Editor, cmd: Cmd, fam: Family, node: []const u8) Allocator.Error!bool {
    const own = pageOf(e) orelse return false;
    const icon = cmd == own and std.mem.startsWith(u8, node, "activity.");
    const key = node.len == 0 and e.byHand() and leavesPage(cmd);
    if (!key and (!pressed(e, node) or (!icon and dialogCmd(e, cmd, fam)))) return false;
    if (cmd == own and !icon) return true;
    try leavePage(e);
    return icon or cmd == .close; // Close: of the page, which is what is in front
}

/// Whether what is open is a menu: any command closes it and runs.
fn menuOpen(e: *const Editor) bool {
    return switch (e.dialogs.open) {
        .ctx, .pane_menu, .tab_menu, .view_menu, .row_menu => true,
        else => false,
    };
}

/// Whether the key of `cmd` works on a page too: it goes to another tab, or away.
fn leavesPage(cmd: Cmd) bool {
    return switch (cmd) {
        .close, .quit, .open, .open_most_recent, .tab_next, .tab_prev => true,
        else => false,
    };
}

/// Whether the open dialog keeps core command `name` from running.
pub fn behindDialog(e: *const Editor, name: []const u8) bool {
    if (!e.dialogs.modal() or menuOpen(e)) return false;
    const target, _ = e.commands.resolveArg(keymap.commands.current(name));
    if (target != .core or (pageOf(e) != null and leavesPage(target.core))) return false;
    return !dialogCmd(e, target.core, family_mod.family(target.core));
}

/// Whether `cmd` may run while the open dialog is up.
fn dialogCmd(e: *const Editor, cmd: Cmd, fam: Family) bool {
    assert(e.dialogs.modal());
    assert(fam == family_mod.family(cmd));
    switch (cmd) {
        .dialog_close, .choose_filter, .choose_pick, .enter_text_ok, .props_ok => return true,
        .props_field, .edit_file_ok, .recover, .discard_recovery => return true,
        .ask_yes, .ask_no => return true,
        .trust_project, .skip_project => return true,
        else => {},
    }
    return switch (e.dialogs.open) {
        .layers => cmd == .toggle_layer or cmd == .all_layers,
        .settings => fam == .settings or cmd == .store or cmd == .agent_prompt,
        .grants => fam == .store,
        .store => switch (fam) {
            .store, .tools, .pdk, .pdk_panel, .packages => true,
            else => cmd == .settings, // the way back from the themes
        },
        .palette => fam == .palette,
        .chat_activity => cmd == .agent_history or cmd == .agent_pick or cmd == .agent_drop,
        .chats => cmd == .agent_history or cmd == .agent_pick or cmd == .agent_new or
            cmd == .settings or cmd == .store,
        else => false,
    };
}
