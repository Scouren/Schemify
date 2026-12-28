//! Local installs end to end with fake programs first on `PATH` (`test_world.zig`). Oracles: the
//! exact argv of every step, the store layout, `STATE`, `tech.map`, `INSTALLS`, the manifest after
//! `pdk.use`, no `STATE ok` after a failed step, active and locked refusals, the exact prune set,
//! refused arguments run nothing, and a `local` kit is never copied or removed.

const std = @import("std");
const testing = std.testing;
const pdk = @import("pdk.zig");
const tw = @import("test_world.zig");
const World = tw.World;
const has = tw.has;

const V1 = "1111111111111111111111111111111111111111";
const V2 = "2222222222222222222222222222222222222222";

fn eqLog(w: *World, want: []const []const u8) !void {
    try testing.expectEqualDeep(want, try w.takeLog());
}

fn map(family: []const u8) []const u8 {
    return pdk.recipe.recipe(family).?.map;
}

test "flow: install, use, remove, prune" {
    var w: World = undefined;
    try w.init("flow");
    defer w.deinit();
    const a = w.a();
    try w.set("FAIL_CIEL", "v-bad-fetch");
    try w.set("FAIL_IMPORT", "v-bad-import");
    try testing.expectEqualStrings("2 sky130 versions", try w.cmd("pdk.list_remote", "sky130"));
    try eqLog(&w, &.{"ciel ls-remote --pdk-family sky130"});
    try testing.expectEqualDeep(@as([]const []const u8, &.{ V1, V2 }), w.last.versions.?.list);

    try testing.expect(
        std.mem.startsWith(u8, try w.cmd("pdk.install", "sky130 " ++ V1), "installed sky130"),
    );
    const d = ".schemify/pdks/sky130/" ++ V1;
    try eqLog(&w, &.{
        "ciel enable --pdk-family sky130 --pdk-root " ++ d ++ "/root -l sky130_fd_pr " ++ V1,
        "schemify-interop xschem-import " ++ d ++ "/root/sky130A/libs.tech/xschem --xschemrc " ++
            d ++ "/root/sky130A/libs.tech/xschem/xschemrc -o " ++ d ++ "/lib",
    });
    try testing.expectEqualStrings("ok\n", w.read(d ++ "/STATE").?);
    try testing.expectEqualStrings(map("sky130"), w.read(d ++ "/tech.map").?);
    try testing.expect(w.exists(d ++ "/root/sky130A/libs.tech/xschem/xschemrc"));
    try testing.expect(w.exists(d ++ "/lib/sky130_fd_pr/nfet_01v8.shprim"));
    try testing.expectEqualStrings("sky130 " ++ V1 ++ "\n", w.read(".schemify/pdks/INSTALLS").?);

    // Failing steps leave no `STATE ok` and stop the chain.
    const fetch = try w.cmd("pdk.install", "sky130 v-bad-fetch");
    try testing.expect(w.last.failed);
    try testing.expect(has(fetch, "fetch (ciel) failed (pdk.fetch) ciel exit 3: "));
    try testing.expect(has(fetch, "error: network unreachable"));
    try testing.expectEqual(@as(usize, 1), (try w.takeLog()).len);
    try testing.expect(w.read(".schemify/pdks/sky130/v-bad-fetch/STATE") == null);
    const import = try w.cmd("pdk.install", "sky130 v-bad-import");
    try testing.expect(has(import, "import (interop) failed"));
    var found = false;
    for (w.last.tail) |l| found = found or has(l, "no symbols found");
    try testing.expect(found);
    try testing.expectEqual(@as(usize, 2), (try w.takeLog()).len);
    try testing.expect(w.read(".schemify/pdks/sky130/v-bad-import/STATE") == null);
    try testing.expect(w.read(".schemify/pdks/sky130/v-bad-import/tech.map") == null);
    _ = try w.cmd("pdk.install", "sky130 " ++ V2);
    try testing.expectEqualStrings("ok\n", w.read(".schemify/pdks/sky130/" ++ V2 ++ "/STATE").?);
    try w.set("FAIL_CIEL", V2);
    _ = try w.cmd("pdk.install", "sky130 " ++ V2);
    try testing.expect(w.read(".schemify/pdks/sky130/" ++ V2 ++ "/STATE") == null);
    try w.set("FAIL_CIEL", "v-bad-fetch");
    _ = try w.cmd("pdk.install", "sky130 " ++ V2);
    _ = try w.takeLog();

    // `pdk.use` refuses an incomplete install, then rewrites the manifest.
    try testing.expect(has(try w.cmd("pdk.use", "sky130 v-bad-import"), "refused: not installed"));
    try testing.expectEqual(@as(usize, 0), w.reloads);
    try testing.expectEqualStrings(
        "using sky130 " ++ V1 ++ " (project reloaded)",
        try w.cmd("pdk.use", "sky130 " ++ V1),
    );
    try testing.expectEqual(@as(usize, 1), w.reloads);
    try testing.expectEqualStrings(
        "schemify 1 project\n\nlib mine path lib\nlib sky130_fd_pr path " ++ d ++
            "/lib/sky130_fd_pr\n" ++
            "lib tech map " ++ d ++ "/tech.map\n\nset PDK_ROOT " ++ d ++
            "/root\nset PDK sky130A\n" ++
            "set PDK_MODELS ${PDK_ROOT}/sky130A/libs.tech/combined/sky130.lib.spice\n" ++
            "set SKYWATER_MODELS ${PDK_ROOT}/${PDK}/libs.tech/combined\n",
        w.read("schemify.project").?,
    );
    const s = try pdk.status(&w.pctx, a, w.dir, null);
    try testing.expectEqualDeep(
        @as([]const pdk.Fv, &.{.{ .family = "sky130", .version = V1 }}),
        s.active,
    );

    // `pdk.remove` refuses the active and the locked version.
    try w.write("schemify.lock", try std.fmt.allocPrint(a, "schemify 1 lock\nlocked lib sky130_" ++
        "fd_pr path " ++
        "{s}/.schemify/pdks/sky130/" ++ V2 ++ "/lib/sky130_fd_pr 00\n", .{w.dir}));
    try testing.expect(has(try w.cmd("pdk.remove", "sky130 " ++ V1), "refused: active"));
    try testing.expect(w.exists(d));
    try testing.expect(has(try w.cmd("pdk.remove", "sky130 " ++ V2), "pinned by schemify.lock"));
    try testing.expect(w.exists(".schemify/pdks/sky130/" ++ V2));

    // `pdk.prune` lists, then removes exactly the unreferenced installs.
    _ = try w.cmd("pdk.install", "gf180mcu spare");
    const before = w.read(".schemify/pdks/INSTALLS").?;
    const listing = try w.cmd("pdk.prune", "");
    try testing.expectEqualStrings(before, w.read(".schemify/pdks/INSTALLS").?);
    try testing.expectEqualStrings("pdk.prune: would remove gf180mcu spare, sky130 v-bad-fetch, " ++
        "sky130 v-bad-import; run pdk.prune confirm", listing);
    _ = try w.cmd("pdk.prune", "confirm");
    for ([_][]const u8{ "gf180mcu/spare", "sky130/v-bad-fetch", "sky130/v-bad-import" }) |gone|
        try testing.expect(!w.exists(try std.fmt.allocPrint(a, ".schemify/pdks/{s}", .{gone})));
    try testing.expect(w.exists(d) and w.exists(".schemify/pdks/sky130/" ++ V2));
    try testing.expectEqualStrings(
        "sky130 " ++ V1 ++ "\nsky130 " ++ V2 ++ "\n",
        w.read(".schemify/pdks/INSTALLS").?,
    );
    try testing.expect(
        std.mem.startsWith(u8, try w.cmd("pdk.prune.confirm", ""), "pdk.prune: nothing to remove"),
    );
    try testing.expectEqualStrings("nothing to prune", try w.cmd("pdk.prune.confirm", ""));
    try std.Io.Dir.cwd().deleteFile(
        testing.io,
        try std.fs.path.join(a, &.{ w.dir, "schemify.lock" }),
    );
    try testing.expectEqualStrings(
        "removed sky130 " ++ V2,
        try w.cmd("pdk.remove", "sky130 " ++ V2),
    );
    try testing.expect(!w.exists(".schemify/pdks/sky130/" ++ V2));
    // A manifest that does not read hides the references: nothing is removed.
    try w.write("schemify.project", "not a manifest\n");
    try testing.expect(
        has(try w.cmd("pdk.remove", "sky130 " ++ V1), "refused: the references do not read"),
    );
    try testing.expect(w.exists(d));
}

test "flow: bad arguments change nothing" {
    var w: World = undefined;
    try w.init("args");
    defer w.deinit();
    const manifest = w.read("schemify.project").?;
    for ([_][2][]const u8{
        .{ "pdk.install", "sky130 latest" },
        .{ "pdk.install", "sky130 ../../x" },
        .{ "pdk.install", "asap7 v1" },
        .{ "pdk.install", "sky130" },
        .{ "pdk.use", "sky130 never-installed" },
        .{ "pdk.remove", "sky130 .." },
    }) |c| {
        _ = try w.cmd(c[0], c[1]);
        try testing.expectEqual(@as(usize, 0), (try w.takeLog()).len);
    }
    try testing.expectEqualStrings(manifest, w.read("schemify.project").?);
    try testing.expect(!w.exists(".schemify/pdks/sky130"));
    try testing.expectEqual(@as(usize, 0), w.reloads);
}

test "flow: the ciel step runs in the inherited environment, the job's pairs over it" {
    // `schemify-interop ciel` keeps its virtual environment under `$XDG_DATA_HOME/schemify` and
    // runs python from it: any variable the app set or dropped would move or break that
    // (a `PYTHONHOME`/`PYTHONPATH` of the app's own, a `XDG_DATA_HOME` of another home).
    var w: World = undefined;
    try w.init("env");
    defer w.deinit();
    try w.environ.put("XDG_DATA_HOME", "/xdg/data");
    try w.environ.put("PYTHONPATH", "inherited-py");
    try w.environ.put("PYTHONHOME", "inherited-home");
    try w.set("SFY_JOB", "1");
    _ = try w.cmd("pdk.install", "sky130 " ++ V1);
    try testing.expectEqualStrings(
        "XDG_DATA_HOME=/xdg/data\nPYTHONPATH=inherited-py\nPYTHONHOME=inherited-home\nSFY_JOB=1\n",
        w.read(".fakelog.env").?,
    );
    // A job pair wins over an inherited variable, and the others are untouched.
    try w.set("PYTHONPATH", "job-py");
    _ = try w.cmd("pdk.install", "sky130 " ++ V2);
    try testing.expectEqualStrings(
        "XDG_DATA_HOME=/xdg/data\nPYTHONPATH=job-py\nPYTHONHOME=inherited-home\nSFY_JOB=1\n",
        w.read(".fakelog.env").?,
    );
}

test "flow: the ciel steps are plugin jobs: progress is the step line, no plugin is a refusal" {
    var w: World = undefined;
    try w.init("jobs");
    defer w.deinit();
    const Seen = struct {
        saw: bool = false,
        fn call(ctx: ?*anyopaque, p: pdk.Progress) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, p.step, "fetch (ciel): fake plugin started")) s.saw = true;
        }
    };
    var seen: Seen = .{};
    const op = (try pdk.parse(w.a(), "pdk.install", "sky130 " ++ V1)).ok;
    var ctx = w.ctx;
    ctx.env = try w.jobEnv();
    const out = try pdk.run(&ctx, w.a(), op, .{ .ctx = &seen, .call = Seen.call });
    try testing.expect(!out.failed);
    try testing.expect(seen.saw);
    // No plugin offers pdk.fetch (schemify-interop is not there): the listing and the install
    // say what to install.
    w.ctx.jobs = null;
    const ls = try w.cmd("pdk.list_remote", "sky130");
    try testing.expect(has(ls, "install it beside Schemify to list or download ciel"));
    const install = try w.cmd("pdk.install", "sky130 " ++ V2);
    try testing.expect(w.last.failed and has(install, "install it beside Schemify"));
    // The plugin host is on but nothing provides the capability: the same refusal.
    w.ctx.jobs = .{ .ctx = &w, .run = noProvider };
    try testing.expect(has(try w.cmd("pdk.export", "sky130 " ++ V1 ++ " xschem"), "install it beside Schemify"));
}

/// A plugin host with no provider of the capability asked for (`bridge/jobs.zig`'s answer).
fn noProvider(
    ctx: *anyopaque,
    a: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
    sink: pdk.Sink,
) std.mem.Allocator.Error!pdk.platform.Res([]const u8) {
    _ = .{ ctx, args, sink };
    return .{ .err = try std.fmt.allocPrint(a, pdk.NO_PROVIDER ++ " `{s}`", .{name}) };
}
