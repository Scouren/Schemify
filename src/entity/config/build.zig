//! PUC-Rio Lua 5.4.7 (the `lua` dependency in build.zig.zon) as the `lua_c` module: without the
//! libraries the sandbox never opens (io, os, package, coroutine, `linit`) or the `lua`/`luac`
//! programs, with `lstrlib.c` through `c/lstrlib_step.c` (pattern steps charge the budget) and
//! `lobject.c` through `c/lobject_num.c` (number text in Zig, `lua_num.zig`).
const std = @import("std");

const dir = "src/entity/config/c";

/// Lua's core and the five libraries the sandbox opens (base, string via `c/`, table, math,
/// utf8) plus debug, whose `getinfo` the prelude keeps before the global is removed.
const sources = [_][]const u8{
    "lapi.c",   "lcode.c",   "lctype.c",   "ldebug.c",  "ldo.c",      "ldump.c",
    "lfunc.c",  "lgc.c",     "llex.c",     "lmem.c",    "lopcodes.c", "lparser.c",
    "lstate.c", "lstring.c", "ltable.c",   "ltm.c",     "lundump.c",  "lvm.c",
    "lzio.c",   "lauxlib.c", "lbaselib.c", "ltablib.c", "lmathlib.c", "lutf8lib.c",
    "ldblib.c",
};

/// A fixed string-hash seed (no clock, no address), so `pairs` order is the same every run;
/// the decimal point is `.` whatever the C locale says.
const flags = [_][]const u8{
    "-std=gnu99",
    "-Dluai_makeseed(L)=0u",
    "-Dlua_getlocaledecpoint()='.'",
};

/// The `lua_c` import: Lua's C API translated, with its sources and link requirements.
pub fn module(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const src = b.dependency("lua", .{}).path("src");
    // Zig cannot translate a header against musl ("invalid ABI version '2.31'"); Lua's needs nothing
    // of a libc that differs between the two.
    const musl = target.result.abi.isMusl();
    const header = b.addTranslateC(.{
        .root_source_file = b.path(dir ++ "/lua_api.h"),
        .target = if (!musl) target else b.resolveTargetQuery(.{
            .cpu_arch = target.result.cpu.arch,
            .os_tag = target.result.os.tag,
            .abi = .gnu,
        }),
        .optimize = optimize,
    });
    header.addIncludePath(src);
    const m = header.createModule();
    m.optimize = .fast; // Debug Lua makes the config tests ~10x slower, and nobody steps into it
    m.addCSourceFiles(.{ .root = src, .files = &sources, .flags = &flags });
    m.addCSourceFile(.{ .file = b.path(dir ++ "/lstrlib_step.c"), .flags = &flags });
    m.addCSourceFile(.{ .file = b.path(dir ++ "/lobject_num.c"), .flags = &flags });
    m.addIncludePath(src);
    m.link_libc = true;
    return m;
}
