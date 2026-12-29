//! Who runs a command, and the refusals that follow from it.
//!
//! Security-critical: a command that stands for the person's consent (`Cmd.needsUser`) runs only
//! for `.user`; a settings write never for a plugin, a Lua call or the agent; a `core.` name never
//! for a plugin; a core-layer button answers only a click on its own node. Every function here is
//! pure and total; the

const std = @import("std");
const assert = std.debug.assert;
const commands = @import("../../entity/commands/cmd.zig");
const Cmd = commands.Cmd;
const FileKind = @import("../../entity/format/format.zig").FileKind;
const Writer = std.Io.Writer;

/// The prefix of the core layer's node ids and commands (plugins may not name them).
pub const CORE_PREFIX = "core.";

/// Who runs a command.
pub const Caller = union(enum(u8)) {
    /// A menu row, key or button (routed input), a mouse chord, the palette's pick.
    user,
    /// The user config's Lua (`schemify.cmd`, a hook, a keymap function, a user command):
    /// the user's own code, never their consent.
    config,
    /// The command stream: CLI `cmd`, JSON-RPC, scripted tests.
    stream,
    /// A plugin's `command` record (granted `commands`), by plugin id.
    plugin: u32,
    /// The agent harness's tool executor.
    agent,

    /// Where a refused command came from, as the status line names it.
    pub fn from(c: Caller) []const u8 {
        const s: []const u8 = switch (c) {
            .config => "a Lua call",
            .plugin => "a plugin",
            .agent => "the agent",
            .stream, .user => "the command stream",
        };
        assert(s.len > 0);
        return s;
    }
};

/// The refusal of core command `cmd` (named `name`) for `caller` before it runs, written to `out`;
/// false (nothing written) when it may run. `user_only`: a stream settings write names a user-only
/// option's row.
pub fn refuse(cmd: Cmd, name: []const u8, caller: Caller, user_only: bool, out: *Writer) !bool {
    assert(name.len > 0);
    assert(out.end == 0 or out.buffer.len > 0);
    if (caller != .user and cmd.needsUser()) {
        try out.print("{s}: needs you (a click or a key), not {s}", .{ name, caller.from() });
        return true;
    }
    const settings_barred = switch (caller) {
        .plugin, .config, .agent => true,
        .stream => user_only,
        .user => false,
    };
    if (cmd.writesSettings() and settings_barred) {
        try out.print("{s}: settings change only from the settings editor", .{name});
        return true;
    }
    return false;
}

/// The status line for `cmd` refused on a file of `kind`: what the command needs
/// (`<name>: needs a .shbench file (this is a .shcomp)`), in a person's words when `to` is `.user`.
pub fn kindRefusal(cmd: Cmd, kind: FileKind, to: Caller, out: *Writer) !void {
    const want = cmd.fileKinds();
    assert(!want.isAny());
    assert(!cmd.accepts(kind));
    if (to == .user) {
        try out.writeAll("This needs ");
        var n: usize = 0;
        for ([_]FileKind{ .shcomp, .shprim, .shbench }) |k| {
            if (!want.accepts(k)) continue;
            try out.print("{s}{s}", .{ if (n > 0) " or " else "", calledBy(k) });
            n += 1;
        }
        return out.print(", and here is {s}", .{calledBy(kind)});
    }
    try out.print("{s}: needs a ", .{cmd.name()});
    var first = true;
    for ([_]FileKind{ .shcomp, .shprim, .shbench }) |k| {
        if (!want.accepts(k)) continue;
        if (!first) try out.writeAll(" or ");
        try out.print(".{s}", .{@tagName(k)});
        first = false;
    }
    try out.print(" file (this is a .{s})", .{@tagName(kind)});
}

/// What a person calls a file of `kind`.
fn calledBy(kind: FileKind) []const u8 {
    return switch (kind) {
        .shcomp => "a cell with a schematic",
        .shprim => "a symbol on its own",
        .shbench => "a bench",
        else => "another file",
    };
}

/// Whether a chat command's click came from its own node: the staged bar's answer only `<name>`
/// plus one of `""`, `.pane`, `.card`, `.bar`, `.settings` with no argument; every other chat
/// command only `<name>.<arg>` with a non-empty argument.
pub fn ownNode(cmd: Cmd, arg: []const u8, node: []const u8) bool {
    const name = cmd.name();
    assert(name.len > 0);
    switch (cmd) {
        .agent_accept_all,
        .agent_reject_all,
        => {
            if (arg.len != 0 or !std.mem.startsWith(u8, node, name)) return false;
            const rest = node[name.len..];
            for ([_][]const u8{ "", ".pane", ".card", ".bar", ".settings" }) |s| {
                if (std.mem.eql(u8, rest, s)) return true;
            }
            return false;
        },
        else => {
            if (arg.len == 0 or node.len != name.len + 1 + arg.len) return false;
            return std.mem.startsWith(u8, node, name) and node[name.len] == '.' and
                std.mem.endsWith(u8, node, arg);
        },
    }
}

test "refusals name the caller" {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try std.testing.expect(try refuse(.accept_staged, "edit.accept_staged", .agent, false, &w));
    try std.testing.expectEqualStrings(
        "edit.accept_staged: needs you (a click or a key), not the agent",
        w.buffered(),
    );
    w = .fixed(&buf);
    try std.testing.expect(!try refuse(.undo, "edit.undo", .{ .plugin = 3 }, false, &w));
    try std.testing.expect(ownNode(.agent_accept_all, "", "core.agent.accept_all.bar"));
    try std.testing.expect(!ownNode(.agent_accept_all, "", "core.agent.accept_all.x"));
    try std.testing.expect(ownNode(.agent_allow, "3", "core.agent.allow.3"));
    try std.testing.expect(!ownNode(.agent_allow, "3", "core.agent.allow.4"));
    try std.testing.expect(!ownNode(.agent_allow, "", "core.agent.allow."));
}
