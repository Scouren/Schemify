//! A plugin's Lua config files (`sheet.zig`): what each kind becomes, that computing in one works,
//! what is said of a mistake, what the sandbox refuses, and that the declarations an editor reads
//! (assets/lua/types.lua) know the keys the reader takes.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const sheet = @import("../sheet.zig");

const t = std.testing;

fn is(kind: sheet.Kind, src: []const u8, beside: sheet.Beside, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    switch (try sheet.records(arena.allocator(), kind, "x.lua", src, beside)) {
        .ok => |text| try t.expectEqualStrings(want, text),
        .err => |why| {
            std.debug.print("{s}\n", .{why});
            return error.Refused;
        },
    }
}

fn refused(kind: sheet.Kind, src: []const u8, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    switch (try sheet.records(arena.allocator(), kind, "x.lua", src, .{})) {
        .ok => return error.Taken,
        .err => |why| try t.expectEqualStrings(want, why),
    }
}

test "each file becomes the records its reader takes" {
    try is(.plugin,
        \\return { name = "p", module = "p.wasm", prefix = "p", tab = "My Page",
        \\  child = { "python3", "src/plugin.py" }, grants = { "network", "read:*" },
        \\  fuel = 500000000 }
    , .{ .tab = true, .tools = true, .skill = true },
        \\schemify 1 project
        \\plugin p path p.wasm
        \\  prefix p
        \\  child python3 src/plugin.py
        \\  fuel 500000000
        \\  tools config/tools.lua
        \\  skill config/skill.md
        \\  tab "My Page" config/tab.lua
        \\  grant network
        \\  grant read:*
        \\
    );
    try is(.programs,
        \\return { { id = "x", title = "X \"1\"", remote = true, args = { "-r", "{raw}" },
        \\    about = [[
        \\    Two
        \\    lines.]], get = { { "build", os = "linux", url = "https://e.x/a", sha256 = "00",
        \\    script = "tools/b.sh", bytes = 7, needs = { "cc", "make" } } } } }
    , .{},
        \\schemify 1 programs
        \\program x
        \\  about "Two lines."
        \\  args -r {raw}
        \\  remote yes
        \\  title "X \"1\""
        \\  build linux any https://e.x/a 00 script tools/b.sh bytes 7 needs cc make
        \\
    );
    try is(.tools,
        \\return { { name = "p.go", group = "sim", effect = "read", long = true,
        \\  ui = { verb = { "Going", "Went" } }, fields = {
        \\    { "n", "int", min = 0, max = 9, "How many." },
        \\    { "how", one_of = { "a", "b" }, required = true, "Which \"way\"." } },
        \\  doc = [[
        \\    Goes.
        \\    Far.]], example = [[{"n":1}]] } }
    , .{},
        \\schemify 1 tools
        \\tool p.go
        \\  runs plugin
        \\  group sim
        \\  effect read
        \\  long
        \\  ui verb "Going" "Went"
        \\  field n int 0 9 "How many."
        \\  field how enum a b required "Which "way"."
        \\  doc
        \\    | Goes.
        \\    | Far.
        \\  example
        \\    | {"n":1}
        \\
    );
}

test "a project's file" {
    try is(.project,
        \\return {
        \\  root = "cells", place = { { "tb_*", "benches" } },
        \\  libs = {
        \\    { name = "ip", path = "../ip lib", subdir = "a" },
        \\    { name = "pub", git = "https://e.x/r", rev = "v1" },
        \\    { name = "tech", map = "tech.map" },
        \\  },
        \\  set = { vdd = 1.8, private = true, PDK_MODELS = "${PDK_ROOT}/x.lib" },
        \\}
    , .{},
        \\schemify 1 project
        \\  root cells
        \\  place tb_* benches
        \\lib ip path "../ip lib"
        \\  subdir a
        \\lib pub git https://e.x/r v1
        \\lib tech map tech.map
        \\set PDK_MODELS "${PDK_ROOT}/x.lib"
        \\set private true
        \\set vdd 1.8
        \\
    );
    try refused(.project, "return { libs = { { name = \"a\" } } }", "x.lua: libs[1] a: it needs " ++
        "a `path`, a `git` and `rev`, a `url` and `sha256`, or a `map`");
    try refused(.project, "return { libs = { { name = \"a\", git = \"x\" } } }", "x.lua: " ++
        "libs[1] a: `git` needs `rev`");
}

test "a file may compute its table" {
    try is(.tab,
        \\local rows = { { "node", "title", "label", label = "Two" } }
        \\for _, id in ipairs { "a", "b" } do
        \\  rows[#rows + 1] = { "slot", id .. ".p", "program", id, parent = "title" }
        \\end
        \\return rows
    , .{},
        \\schemify 1 tab
        \\node title label
        \\  label Two
        \\slot a.p program a
        \\  parent title
        \\slot b.p program b
        \\  parent title
        \\
    );
}

test "a mistake is said where the author looks for it" {
    try refused(.programs, "return {\n  { id = \"x\", titel = \"X\" } }", "x.lua: program x: " ++
        "unknown key `titel`");
    try refused(.programs, "return {\n  { id = \"x\" title = 1 } }", "x.lua:2: '}' expected " ++
        "near 'title'");
    try refused(.plugin, "return { name = \"a b\" }", "x.lua: plugin: `name` is a name of " ++
        "letters, digits, `_`, `.` and `-`");
    try refused(.plugin, "return { name = \"p\", tab = \"T\" }", "x.lua: plugin: `tab` is the " ++
        "title of config/tab.lua, which is not there");
    try refused(.tools, "return { { name = \"p.x\" } }", "x.lua: tool p.x: `doc` is missing");
    try refused(.tab, "return 5", "x.lua: it does not `return { ... }`");
}

test "a file reaches nothing, and cannot run for ever" {
    try refused(.tab, "return { io.open(\"/etc/passwd\") }", "x.lua:1: attempt to index a nil " ++
        "value (global 'io')");
    try refused(.tab, "return require(\"other\")", "a config file reads no other");
    try refused(.tab, "schemify.opt.snap = 5", "this file only returns a table");
    try refused(.tab, "while true do end", "instruction budget exhausted (100000000 per call)");
}

test "the editor's declarations and the reader know the same keys" {
    const io = t.io;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const types = try cwd.readFileAlloc(io, "assets/lua/types.lua", a, .limited(1 << 20));
    const script = try cwd.readFileAlloc(io, "src/entity/config/sheet.lua", a, .limited(1 << 20));
    for ([_][4][]const u8{
        .{ "only(t, set \"name", "\"", "schemify.Plugin", "name" },
        .{ "only(t, set \"root", "\"", "schemify.Project", "root" },
        .{ "only(l, set \"", "\"", "schemify.Lib", "" },
        .{ "local PROGRAM = set [[", "]]", "schemify.Program", "" },
        .{ "local WAY = set \"", "\"", "schemify.Way", "[1]" },
        .{ "local TOOL = set \"", "\"", "schemify.Tool", "" },
        .{ "only(f, set \"", "\"", "schemify.Field", "[1] [2] [3]" },
    }) |x| {
        const from = std.mem.indexOf(u8, script, x[0]).? + x[0].len;
        const list = script[from..std.mem.indexOfPos(u8, script, from, x[1]).?];
        const head = try std.fmt.allocPrint(a, "---@class (exact) {s}\n", .{x[2]});
        const at = std.mem.indexOf(u8, types, head).? + head.len;
        const class = types[at .. std.mem.indexOfPos(u8, types, at, "\n\n") orelse types.len];
        var known: usize = 0;
        for ([_][]const u8{ list, x[3] }) |some| {
            var it = std.mem.tokenizeAny(u8, some, " \n");
            while (it.next()) |k| : (known += 1) {
                const plain = try std.fmt.allocPrint(a, "---@field {s} ", .{k});
                const maybe = try std.fmt.allocPrint(a, "---@field {s}? ", .{k});
                const has = std.mem.indexOf(u8, class, plain) != null or
                    std.mem.indexOf(u8, class, maybe) != null;
                if (!has) std.debug.print("{s}: no {s}\n", .{ x[2], k });
                try t.expect(has);
            }
        }
        try t.expectEqual(known, std.mem.count(u8, class, "---@field "));
    }
}
