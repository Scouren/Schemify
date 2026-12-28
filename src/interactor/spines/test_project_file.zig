//! The project file (`project_file.zig`): both names read as the same records, what the app writes
//! into a Lua one keeps what the person wrote around it, and one that computes its rows is left as
//! it is.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const project_file = @import("project_file.zig");
const lua_edit = @import("lua_edit.zig");

const t = std.testing;

fn becomes(old: []const u8, want: []const u8, new: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    switch (try project_file.change(a, old, want)) {
        .ok => |text| try t.expectEqualStrings(new, text),
        .err => |why| {
            std.debug.print("{s}\n", .{why});
            return error.Refused;
        },
    }
}

const MINE =
    \\-- The amplifier for the spring tape-out.
    \\---@type schemify.Project
    \\return {
    \\  root = "cells",
    \\  libs = {
    \\    -- ours
    \\    { name = "ip", path = "../ip" }, -- shared with the ADC
    \\    { name = "sky130", path = ".schemify/pdks/sky130/a/lib/sky130" },
    \\    { name = "tech", map = ".schemify/pdks/sky130/a/tech.map" }, -- the kit's
    \\  },
    \\  set = { vdd = 1.8, PDK_ROOT = "a{,}b" },
    \\}
    \\
;

test "a new kit changes its own rows, and nothing around them" {
    try becomes(MINE,
        \\schemify 1 project
        \\  root cells
        \\lib ip path ../ip
        \\lib gf180 path .schemify/pdks/gf180/b/lib/gf180
        \\lib tech map .schemify/pdks/gf180/b/tech.map
        \\set vdd 1.8
        \\set PDK_ROOT /opt/kits
        \\set PDK "gf \"C\""
        \\
    ,
        \\-- The amplifier for the spring tape-out.
        \\---@type schemify.Project
        \\return {
        \\  root = "cells",
        \\  libs = {
        \\    -- ours
        \\    { name = "ip", path = "../ip" }, -- shared with the ADC
        \\    { name = "tech", map = ".schemify/pdks/gf180/b/tech.map" }, -- the kit's
        \\    { name = "gf180", path = ".schemify/pdks/gf180/b/lib/gf180" },
        \\  },
        \\  set = { vdd = 1.8, PDK_ROOT = "/opt/kits",
        \\    PDK = "gf \"C\"",
        \\  },
        \\}
        \\
    );
}

test "a project with nothing in it, and one without the table" {
    const want = "schemify 1 project\nlib a path a\nset X-1 y\n";
    try becomes(lua_edit.NEW, want,
        \\---@type schemify.Project
        \\return {
        \\  set = {
        \\    ["X-1"] = "y",
        \\  },
        \\  libs = {
        \\    { name = "a", path = "a" },
        \\  },
        \\}
        \\
    );
    try becomes("return { root = \"c\" }", "schemify 1 project\n  root c\nlib a path a\n",
        \\return { root = "c",
        \\  libs = {
        \\    { name = "a", path = "a" },
        \\  },
        \\  }
    );
    try becomes(MINE, "schemify 1 project\n  root cells\nlib ip path ../ip\n",
        \\-- The amplifier for the spring tape-out.
        \\---@type schemify.Project
        \\return {
        \\  root = "cells",
        \\  libs = {
        \\    -- ours
        \\    { name = "ip", path = "../ip" }, -- shared with the ADC
        \\  },
        \\  set = {  },
        \\}
        \\
    );
}

test "a file that computes its rows is left alone, and says what to put in it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\local libs = {}
        \\for _, n in ipairs { "a", "b" } do libs[#libs + 1] = { name = n, path = "ip/" .. n } end
        \\return { libs = libs }
    ;
    const want = "schemify 1 project\nlib a path ip/a\nlib b path ip/b\nlib c path c\nset X 1\n";
    const why = (try project_file.change(a, old, want)).err;
    try t.expectEqualStrings("schemify.lua computes its rows, so it was left as it is: put " ++
        "these in it by hand: { name = \"c\", path = \"c\" }, X = \"1\"", why);
}

test "both names are read, the Lua one first, and written as they are" {
    const io = t.io;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try t.expectEqual(null, (try project_file.read(io, a, root)).ok);
    const old = "schemify 1 project\n\nlib a path a\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "schemify.project", .data = old });
    try t.expectEqualStrings(old, (try project_file.read(io, a, root)).ok.?);
    const next = "schemify 1 project\n\nlib b path b\n";
    try t.expectEqual(null, try project_file.write(io, a, root, next));
    try t.expectEqualStrings(next, (try project_file.read(io, a, root)).ok.?);
    try tmp.dir.writeFile(io, .{ .sub_path = "schemify.lua", .data = "return { libs = 1 }" });
    const why = (try project_file.read(io, a, root)).err;
    try t.expectEqualStrings("schemify.lua: libs: a number, expected a table", why);
    try tmp.dir.writeFile(io, .{ .sub_path = "schemify.lua", .data = lua_edit.NEW });
    try t.expectEqual(null, try project_file.write(io, a, root, next));
    const got = try tmp.dir.readFileAlloc(io, "schemify.lua", a, .limited(1 << 16));
    try t.expect(std.mem.indexOf(u8, got, "{ name = \"b\", path = \"b\" },") != null);
}
