//! The command lines both modes share: argument words -> `Startup` (where the user config comes
//! from) and the editor's `GuiLaunch`. Pure.

const std = @import("std");
const assert = std.debug.assert;
const table = @import("table.zig");

/// Where the user config comes from (`--clean`, the default, `-u <file>`).
pub const Startup = union(enum) {
    /// No init file and no user packages (`--clean`).
    clean,
    /// `<config>/init.lua` when it exists.
    user,
    /// `-u <file>`.
    file: []const u8,

    /// Splits the global flags off the front of `args`: the startup and the index of the
    /// first other argument, or the refusal. No flags gives `.user`.
    pub fn parse(args: []const []const u8) table.Res(struct { Startup, usize }) {
        var start: Startup = .user;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const w = args[i];
            const clean = std.mem.eql(u8, w, "--clean");
            const u = std.mem.eql(u8, w, "-u");
            if (!clean and !u) break;
            if (start != .user) return .{ .err = "give --clean or -u once" };
            if (clean) {
                start = .clean;
            } else {
                if (i + 1 >= args.len) return .{ .err = "-u needs a file" };
                start = .{ .file = args[i + 1] };
                i += 1;
            }
        }
        const taken: usize = switch (start) {
            .user => 0,
            .clean => 1,
            .file => 2,
        };
        assert(i == taken);
        return .{ .ok = .{ start, i } };
    }

    /// The flags that reproduce this startup; `parse` of them gives it back.
    pub fn flags(s: Startup, buf: *[2][]const u8) []const []const u8 {
        switch (s) {
            .clean => buf[0] = "--clean",
            .user => return buf[0..0],
            .file => |f| {
                buf[0] = "-u";
                buf[1] = f;
                return buf[0..2];
            },
        }
        assert(s == .clean);
        return buf[0..1];
    }
};

/// `schemify-gui`'s usage text: the whole error for a bad editor command line.
const GUI_USAGE =
    \\usage: schemify-gui [--project <dir>] [--clean | -u <init.lua>] [<project-dir>|<cell-file>]
    \\                    [--store-preview <index>]
    \\  --project  the project (a directory holding schemify.project) of every file named
    \\  --store-preview  open the store on a local listing (schemify plugin preview); installs
++ " nothing\n";

/// The editor's command line: `[flags] [edit] [<path>] [--rpc <socket>]
/// [--store-preview <index>]`, the words after the flags in any order.
pub const GuiLaunch = struct {
    startup: Startup = .user,
    path: ?[]const u8 = null,
    rpc: ?[]const u8 = null,
    store_preview: ?[]const u8 = null,

    /// Parses the editor's command line; the refusal is `GUI_USAGE`, after the flag's own
    /// message and a newline for a bad global flag (allocated in `arena`).
    pub fn parse(arena: std.mem.Allocator, args: []const []const u8) !table.Res(GuiLaunch) {
        const sp = switch (Startup.parse(args)) {
            .ok => |v| v,
            .err => |e| return .{ .err = try std.mem.concat(arena, u8, &.{ e, "\n", GUI_USAGE }) },
        };
        var rest = args[sp[1]..];
        if (rest.len > 0 and std.mem.eql(u8, rest[0], "edit")) rest = rest[1..];
        var l: GuiLaunch = .{ .startup = sp[0] };
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const w = rest[i];
            if (std.mem.eql(u8, w, "--rpc") and l.rpc == null) {
                i += 1;
                if (i >= rest.len) return .{ .err = GUI_USAGE };
                l.rpc = rest[i];
            } else if (std.mem.eql(u8, w, "--store-preview") and l.store_preview == null) {
                i += 1;
                if (i >= rest.len) return .{ .err = GUI_USAGE };
                l.store_preview = rest[i];
            } else if (std.mem.startsWith(u8, w, "-") or l.path != null) {
                return .{ .err = GUI_USAGE };
            } else l.path = w;
        }
        assert(sp[1] <= 2);
        if (l.path) |p| assert(!std.mem.startsWith(u8, p, "-"));
        return .{ .ok = l };
    }
};

test "startup flags parse" {
    const t = std.testing;
    try t.expectEqual(0, Startup.parse(&.{ "netlist", "x" }).ok[1]);
    try t.expect(Startup.parse(&.{ "netlist", "x" }).ok[0] == .user);
    try t.expect(Startup.parse(&.{ "--clean", "fmt" }).ok[0] == .clean);
    try t.expectEqual(1, Startup.parse(&.{ "--clean", "fmt" }).ok[1]);
    const f = Startup.parse(&.{ "-u", "t.lua", "pack", "sync" }).ok;
    try t.expectEqualStrings("t.lua", f[0].file);
    try t.expectEqual(2, f[1]);
    try t.expect(Startup.parse(&.{"-u"}) == .err);
    try t.expect(Startup.parse(&.{ "--clean", "-u", "x" }) == .err);
    for ([_]Startup{ .clean, .user, .{ .file = "a.lua" } }) |s| {
        var buf: [2][]const u8 = undefined;
        var words: [3][]const u8 = undefined;
        const fl = s.flags(&buf);
        @memcpy(words[0..fl.len], fl);
        words[fl.len] = "edit";
        const back = Startup.parse(words[0 .. fl.len + 1]).ok;
        try t.expectEqualDeep(s, back[0]);
        try t.expectEqual(fl.len, back[1]);
    }
}

test "launch parses the editor command line" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const t = std.testing;
    try t.expectEqualDeep(GuiLaunch{}, (try GuiLaunch.parse(ar, &.{})).ok);
    const full: GuiLaunch = .{
        .startup = .clean,
        .path = "top.shcomp",
        .rpc = "/tmp/s",
    };
    const orders = [_][]const []const u8{
        &.{ "--clean", "edit", "top.shcomp", "--rpc", "/tmp/s" },
        &.{ "--clean", "--rpc", "/tmp/s", "top.shcomp" },
        &.{ "--clean", "top.shcomp", "--rpc", "/tmp/s" },
    };
    for (orders) |o| try t.expectEqualDeep(full, (try GuiLaunch.parse(ar, o)).ok);
    try t.expectEqualDeep(GuiLaunch{}, (try GuiLaunch.parse(ar, &.{"edit"})).ok);
    try t.expectEqualDeep(GuiLaunch{ .path = "dir" }, (try GuiLaunch.parse(ar, &.{"dir"})).ok);
    try t.expectEqualDeep(
        GuiLaunch{ .path = "edit" },
        (try GuiLaunch.parse(ar, &.{ "edit", "edit" })).ok,
    );
    try t.expectEqualDeep(
        GuiLaunch{ .startup = .{ .file = "t.lua" }, .path = "x" },
        (try GuiLaunch.parse(ar, &.{ "-u", "t.lua", "x" })).ok,
    );
    try t.expectEqualDeep(
        GuiLaunch{ .store_preview = "/tmp/p/index" },
        (try GuiLaunch.parse(ar, &.{ "--store-preview", "/tmp/p/index" })).ok,
    );
    const bads = [_][]const []const u8{
        &.{"--store-preview"},            &.{ "--store-preview", "a", "--store-preview", "b" },
        &.{"--rpc"},                      &.{ "x", "--rpc" },
        &.{ "--rpc", "a", "--rpc", "b" }, &.{ "a", "b" },
        &.{ "edit", "a", "b" },           &.{"--bogus"},
        &.{ "-x", "a" },                  &.{ "a", "--clean" },
    };
    for (bads) |b| try t.expectEqualStrings(GUI_USAGE, (try GuiLaunch.parse(ar, b)).err);
    try t.expectEqualStrings(
        "-u needs a file\n" ++ GUI_USAGE,
        (try GuiLaunch.parse(ar, &.{"-u"})).err,
    );
    try t.expectEqualStrings(
        "give --clean or -u once\n" ++ GUI_USAGE,
        (try GuiLaunch.parse(ar, &.{ "--clean", "-u", "x" })).err,
    );
}
