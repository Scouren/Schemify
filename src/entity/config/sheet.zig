//! The files a person writes as Lua tables: a project's `schemify.lua`, and a plugin's
//! `config/plugin.lua`, `programs.lua`, `tools.lua` and `tab.lua`. Each returns one table, and
//! `records` gives the record text of it, which the readers of `schemify.project` and the
//! `.records` files take as before. assets/lua/types.lua declares the tables for an editor's
//! language server.
//!
//! The file runs in the config's sandbox (`lua.zig`): no files, no programs, a limit on time and
//! memory, and none of the config's own functions. A mistake is a text that names the file and the
//! line, or the table's row and key. Pure; allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lua = @import("lua.zig");

const SCRIPT = @embedFile("sheet.lua");
/// Longest file read.
pub const TEXT_MAX: usize = 1 << 20;

/// What a file is.
pub const Kind = enum { project, plugin, programs, tools, tab, ui };

/// The config files a plugin.lua names by being beside them.
// tidy: allow-fn(bool-heavy-struct) one per read, never a table row
pub const Beside = struct {
    tools: bool = false,
    programs: bool = false,
    tab: bool = false,
    skill: bool = false,
    theme: bool = false,
    /// `themes/`, a folder of them.
    themes: bool = false,
    /// For a tab.lua that shows the package's programs: the text of `programs.lua`, and the one
    /// picked ("" the first), a name of letters, digits, `_`, `.` and `-`.
    programs_text: []const u8 = "",
    pick: []const u8 = "",
};

pub const Text = union(enum) { ok: []const u8, err: []const u8 };

const Host = struct {
    a: Allocator,
    file: []const u8,
    src: []const u8,
    programs: []const u8 = "",
    out: ?[]const u8 = null,

    fn answer(host: *anyopaque, id: lua.Raw, x: lua.Cx, nargs: u32) i32 {
        const h: *Host = @ptrCast(@alignCast(host));
        switch (id) {
            .find_module => {
                const want = if (nargs > 0) x.string(0) orelse "" else "";
                const programs = h.programs.len > 0 and std.mem.eql(u8, want, "programs.lua");
                if (!programs and !std.mem.eql(u8, want, h.file)) {
                    return h.no(x, "a config file reads no other");
                }
                var at: [256]u8 = undefined;
                const chunk = std.fmt.bufPrint(&at, "@{s}", .{want}) catch "@config.lua";
                switch (x.chunk(if (programs) h.programs else h.src, chunk)) {
                    .ok => |f| {
                        x.ret(f);
                        return 1;
                    },
                    .err => |why| return h.no(x, why),
                }
            },
            // The script's last word, the records; a file's own `print` comes before it.
            .notify => {
                h.out = h.a.dupe(u8, if (nargs > 0) x.string(0) orelse "" else "") catch null;
                return 0;
            },
            else => {
                x.raise("this file only returns a table");
                return -1;
            },
        }
    }

    fn no(_: *Host, x: lua.Cx, why: []const u8) i32 {
        x.ret(x.newNil());
        x.ret(x.newStr(why));
        return 2;
    }
};

/// The records of `src`, the file `name` (shown in messages) of kind `kind`; what is wrong with it.
pub fn records(
    a: Allocator,
    kind: Kind,
    name: []const u8,
    src: []const u8,
    beside: Beside,
) Allocator.Error!Text {
    assert(name.len > 0);
    if (src.len > TEXT_MAX) return .{ .err = "the file is over 1 MiB" };
    if (std.mem.indexOfAny(u8, name, "\"\\\n") != null) return .{ .err = "a strange file name" };
    var why: [256]u8 = undefined;
    var vm = switch (lua.Vm.start(a, Host.answer, &why)) {
        .ok => |v| v,
        .err => |e| return .{ .err = try a.dupe(u8, e) },
    };
    defer vm.deinit();
    var host: Host = .{ .a = a, .file = name, .src = src, .programs = beside.programs_text };
    for (beside.pick) |c| {
        const word = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_.-", c) != null;
        if (!word) return .{ .err = "no such program" };
    }
    const head = "local KIND, FILE, PICK, HAVE = \"{t}\", \"{s}\", \"{s}\", " ++
        "{{ tools = {}, programs = {}, tab = {}, skill = {}, theme = {}, " ++
        "themes = {} }} ";
    const b = beside;
    const text = try std.fmt.allocPrint(a, head ++ "{s}", .{
        kind, name, b.pick, b.tools, b.programs, b.tab, b.skill, b.theme, b.themes, SCRIPT,
    });
    if (vm.run(&host, "sheet", text)) |e| {
        const own = "sheet: ";
        return .{ .err = try a.dupe(u8, if (std.mem.startsWith(u8, e, own)) e[own.len..] else e) };
    }
    return .{ .ok = host.out orelse return error.OutOfMemory };
}
