//! The sandbox's negative space (absent libraries, budget, memory cap) and error locations.

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;

const exhausted = "instruction budget exhausted (100000000 per call)";

fn firstError(src: []const u8, needle: []const u8) !void {
    var r = try h.run(src);
    defer r.deinit();
    const e = try h.errors(r.scratch(), r.out.items);
    if (e.len == 0 or std.mem.indexOf(u8, e[0], needle) == null) {
        std.debug.print("{s}: {any}\n", .{ src, e });
        return error.TestUnexpectedResult;
    }
}

test "sandbox has no io os debug or loaders" {
    const absent = [_][]const u8{
        "io",
        "os",
        "debug",
        "package",
        "coroutine",
        "dofile",
        "loadfile",
        "load",
        "collectgarbage",
    };
    var buf: [128]u8 = undefined;
    for (absent) |name| {
        var r = try h.run(
            try std.fmt.bufPrint(&buf, "assert({s} == nil, '{s} is present')", .{ name, name }),
        );
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
    }
    {
        var r = try h.run("os.execute('touch /tmp/schemify-sandbox-escape')");
        defer r.deinit();
        const e = (try h.errors(r.scratch(), r.out.items))[0];
        try t.expect(
            std.mem.startsWith(u8, e, "init.lua:1:") and std.mem.indexOf(u8, e, "os") != null,
        );
        // WASI (the web build's tests) sees only the repository, not /tmp.
        if (@import("builtin").os.tag != .wasi) try t.expectError(
            error.FileNotFound,
            std.Io.Dir.cwd().access(t.io, "/tmp/schemify-sandbox-escape", .{}),
        );
    }
    try firstError("package.loadlib('libc.so.6', 'system')", "package");
    try firstError("require('os')", "no config directory");
    try firstError("\x1bLuaT\x00", "binary chunk");
}

test "a pathological pattern is killed by the budget" {
    var r = try h.run("local s = string.rep('a', 4000)\nstring.find(s, '.-.-.-.-.-.-b')");
    defer r.deinit();
    const e = try h.errors(r.scratch(), r.out.items);
    try t.expectEqual(1, e.len);
    try t.expect(std.mem.endsWith(u8, e[0], exhausted));
    var ok = try h.run("assert(string.find(string.rep('a', 4000) .. 'b', 'a-b') == 1)");
    defer ok.deinit();
    try h.expectNoRequests(ok.out.items);
}

test "an infinite loop is killed by the budget" {
    for ([_][]const u8{
        "local x = 0\nwhile true do x = x + 1 end",
        "while true do pcall(function() while true do end end) end",
        "while true do xpcall(function() while true do end end, function(m) return m end) end",
    }) |src| {
        var r = try h.run(src);
        defer r.deinit();
        const e = try h.errors(r.scratch(), r.out.items);
        try t.expectEqual(1, e.len);
        try t.expect(std.mem.endsWith(u8, e[0], exhausted));
        try t.expect(std.mem.startsWith(u8, e[0], "init.lua:"));
    }
}

test "the budget counts instructions not time" {
    {
        var r = try h.run("for i = 1, 10000000 do end");
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
    }
    var r = try h.run("for i = 1, 200000000 do end");
    defer r.deinit();
    const e = try h.errors(r.scratch(), r.out.items);
    try t.expectEqual(1, e.len);
    try t.expect(std.mem.endsWith(u8, e[0], exhausted));
}

test "a memory bomb is killed by the cap" {
    for ([_][]const u8{
        "local s = string.rep('x', 1 << 30)",
        "local t = {}\nfor i = 1, 1e9 do t[i] = string.rep('x', 4096) .. i end",
    }) |src| {
        var r = try h.run(src);
        defer r.deinit();
        const e = try h.errors(r.scratch(), r.out.items);
        try t.expectEqual(1, e.len);
        try t.expect(std.mem.indexOf(u8, e[0], "not enough memory") != null);
        try h.expectDefault(&r.cfg.table);
    }
    var r = try h.run("for i = 1, 3 do assert(not pcall(string.rep, 'x', 1 << 30)) end");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
}

/// The cap lua.zig enforces (`MEMORY_MAX`).
const cap_bytes = 64 << 20;

/// Peak resident bytes since the last `resetPeak` (Linux `VmHWM`).
fn peak() !u64 {
    var buf: [4096]u8 = undefined;
    const status = try std.Io.Dir.cwd().readFile(t.io, "/proc/self/status", &buf);
    const at = std.mem.indexOf(u8, status, "VmHWM:") orelse return error.NoPeak;
    var words = std.mem.tokenizeAny(u8, status[at + "VmHWM:".len ..], " \t\n");
    return 1024 * try std.fmt.parseInt(u64, words.next() orelse return error.NoPeak, 10);
}

/// Resets `VmHWM` to the current resident size (Linux `clear_refs` 5).
fn resetPeak() !void {
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = "/proc/self/clear_refs", .data = "5" });
}

test "a memory bomb is refused at allocation, not after it" {
    // The peak is Linux's /proc `VmHWM`: elsewhere (WASI) there is nothing to measure.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    // One instruction each builds a string past the cap; the 1000-instruction sample alone
    // let these reach gigabytes before it fired.
    for ([_][]const u8{
        "local s = 'x'\nfor i = 1, 40 do s = s .. s end",
        "local s = string.rep('x', 1 << 24)\nlocal t = s..s..s..s..s..s..s..s..s..s..s..s..s..s",
        "local s = string.rep('x', 1 << 14)\nlocal r = s:gsub('.', s)",
        "local s, t = string.rep('x', 1 << 20), {}\nfor i = 1, 1000 do t[i] = s end\n" ++
            "local r = table.concat(t)",
    }) |src| {
        try resetPeak();
        const before = try peak();
        var r = try h.run(src);
        defer r.deinit();
        // VmHWM's counters are batched, so it can read below `before`: saturate.
        const grew = (try peak()) -| before;
        const e = try h.errors(r.scratch(), r.out.items);
        try t.expectEqual(1, e.len);
        try t.expect(std.mem.endsWith(u8, e[0], "not enough memory (64 MiB cap)"));
        if (grew > 2 * cap_bytes) {
            std.debug.print("{s}: peak grew {d} MiB\n", .{ src, grew >> 20 });
            return error.TestUnexpectedResult;
        }
    }
}

test "errors are located and earlier settings stay" {
    {
        var r = try h.run(
            "schemify.opt.snap = 5\n\nschemify.opt.bogus = 1\nschemify.opt.light = true",
        );
        defer r.deinit();
        try h.expectTexts(
            &.{"init.lua:3: unknown option `bogus`"},
            try h.errors(r.scratch(), r.out.items),
        );
        try t.expectEqual(5_000, r.cfg.table.opts.snap);
        try t.expect(!r.cfg.table.opts.light);
    }
    {
        var r = try h.run("\nerror('boom')");
        defer r.deinit();
        try h.expectTexts(&.{"init.lua:2: boom"}, try h.errors(r.scratch(), r.out.items));
    }
    try firstError("schemify.opt.snap = 'wide'", "init.lua:1: option `snap`");
    try firstError("schemify.opt.snap = 0", "bad value");
    try firstError("local x = = 1", "init.lua:1:");
    try firstError("schemify.on('bogus_event', function() end)", "unknown event");
    try firstError("schemify.sim('not a name', { path = 'x' })", "a simulator name is");
    try firstError("schemify.keymap.set('Ctrl+X', 42)", "init.lua:1:");
    try firstError("\nschemify.on('saved', 5)", "init.lua:2:");
}

test "number text is the same on every target" {
    // tostring, tonumber and string.format's floats run in Zig (lua_num.zig, lua_fmt.zig).
    var r = try h.run(
        \\print(0/0, -(0/0), 1/0, -1/0, 0.1, 2^63, tonumber(' 0x1p4 '), tonumber('1e'))
        \\print(string.format('%5.1f|%+g|%E|%a|%q|%.3e', 0/0, 1/0, -1/0, 1.0, 0.5, 12345.678))
    );
    defer r.deinit();
    try h.expectTexts(&.{
        "nan\tnan\tinf\t-inf\t0.1\t9.2233720368548e+18\t16.0\tnil",
        "  nan|+inf|-INF|0x1p+0|0x1p-1|1.235e+04",
    }, try h.notes(r.scratch(), r.out.items));
}
