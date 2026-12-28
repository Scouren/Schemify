//! A remote kit needs this user's trust of its exact destination; its scan (agent and fallback)
//! writes only the cells and the manifest rows, and no kit byte reaches the project tree, the trust
//! list or an outcome line; forget removes them; exports refuse it and run interop's exact argv on
//! local installs.

const std = @import("std");
const testing = std.testing;
const pdk = @import("pdk.zig");
const tw = @import("test_world.zig");
const World = tw.World;
const has = tw.has;

const SSH = "ssh -T -x -a -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 " ++
    "-o ServerAliveCountMax=2 -o ForwardAgent=no -o ClearAllForwardings=yes -o PermitLocalComma" ++
    "nd=no " ++
    "-o StrictHostKeyChecking=yes --";
const V1 = "1111111111111111111111111111111111111111";

/// A fixture kit outside the project: `models/top.lib` includes `inc.spice`; both hold the
/// marker `SECRET`.
fn remoteKit(w: *World) ![]const u8 {
    const k = w.outside("kit");
    try w.write(
        try std.fmt.allocPrint(w.a(), "{s}/models/top.lib", .{k}),
        "* SECRET corner library\n.lib tt\n.include inc.spice\n.endl tt\n",
    );
    try w.write(
        try std.fmt.allocPrint(w.a(), "{s}/models/inc.spice", .{k}),
        ".subckt nch d g s b w=1u l=1u\n.model nmos_SECRET nmos level=54 vth0=0.42\n.ends nch\n",
    );
    try testing.expect(
        pdk.remote.destRefusal(try std.fmt.allocPrint(w.a(), "h:{s}", .{k})) == null,
    );
    return k;
}

fn fmt(w: *World, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(w.a(), f, args) catch @panic("oom");
}

test "remote: kits need trust and never leave the host" {
    var w: World = undefined;
    try w.init("remote");
    defer w.deinit();
    const k = try remoteKit(&w);
    const dest = fmt(&w, "pdk@pdkhost:{s}", .{k});
    for ([_][]const u8{
        fmt(&w, "sky130 {s} models/top.lib spice", .{dest}),
        fmt(&w, "tsmc28 -oProxyCommand=x:{s} models/top.lib spice", .{k}),
        fmt(&w, "tsmc28 {s} ../top.lib spice", .{dest}),
        fmt(&w, "tsmc28 {s} models/top.lib eldo", .{dest}),
        fmt(&w, "tsmc28 \"pdk@pdkhost:{s};id\" models/top.lib spice", .{k}),
    }) |args| {
        _ = try w.cmd("pdk.remote.add", args);
        try testing.expect(w.read("pdks.remote") == null);
    }
    _ = try w.cmd("pdk.remote.add", fmt(&w, "tsmc28 {s} models/top.lib spice", .{dest}));
    var lines = std.mem.splitScalar(u8, w.read("pdks.remote").?, '\n');
    _ = lines.next();
    try testing.expectEqualStrings(
        fmt(&w, "remote tsmc28 {s} models models/top.lib dialect spice", .{dest}),
        lines.next().?,
    );
    // Untrusted: no ssh, the refusal names the exact destination.
    const untrusted = try w.cmd("pdk.remote.refresh", "tsmc28");
    try testing.expectEqual(@as(usize, 0), (try w.takeLog()).len);
    try testing.expect(has(untrusted, fmt(&w, "{s} is not trusted", .{dest})));
    // Trust lives in the user state directory, never in the project.
    _ = try w.cmd("pdk.remote.trust", "tsmc28");
    try testing.expectEqualStrings(fmt(&w, "{s}\n", .{dest}), w.read(".state/pdk-trusted").?);
    var nostate = w.ctx;
    nostate.state = null;
    const op = (try pdk.parse(w.a(), "pdk.remote.trust", "tsmc28")).ok;
    try testing.expect((try pdk.run(&nostate, w.a(), op, .{})).failed);

    // Agent mode: the probe, then the scan; the cache and the manifest rows.
    const out = try w.cmd("pdk.remote.refresh", "tsmc28");
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        SSH ++ " pdk@pdkhost schemify-interop pdk-scan --protocol",
        "schemify-interop pdk-scan --protocol",
        fmt(&w, SSH ++
            " pdk@pdkhost schemify-interop pdk-scan --root '{s}' --entry 'models/top.lib' " ++
            "--dialect 'spice' --lib 'tsmc28'", .{k}),
        fmt(
            &w,
            "schemify-interop pdk-scan --root {s} --entry models/top.lib --dialect spice --lib " ++
                "tsmc28",
            .{k},
        ),
        fmt(&w, "schemify-interop pdk-remote-models {s} --host pdk@pdkhost", .{w.dir}),
    }), try w.takeLog());
    const cache = ".schemify/pdk-manager/remote/tsmc28";
    try testing.expectEqualStrings("schemify 1 shprim\n", w.read(cache ++ "/nch.shprim").?);
    try testing.expect(w.read(cache ++ "/pch.shprim") != null);
    const manifest = fmt(&w, "schemify 1 project\n\nlib mine path lib\nlib tsmc28 path " ++ cache ++
        "\n\nset PDK_MODELS {s}/models/top.lib\n", .{k});
    try testing.expectEqualStrings(manifest, w.read("schemify.project").?);
    try testing.expectEqualStrings("tsmc28: 2 cells from pdk@pdkhost (agent), 1 issues; tsmc28: " ++
        "PDK_MODELS is /host/models (on pdk@pdkhost)", out);
    try testing.expectEqual(@as(usize, 1), w.reloads);

    // Fallback: no agent on the host.
    try w.write(cache ++ "/stale.shprim", "old");
    try w.set("NO_AGENT", "1");
    const fb = try w.cmd("pdk.remote.refresh", "tsmc28");
    const stdin_scan = fmt(
        &w,
        "schemify-interop pdk-scan --stdin --dialect spice --entry {s}/models/top.lib --lib tsmc28",
        .{k},
    );
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        SSH ++ " pdk@pdkhost schemify-interop pdk-scan --protocol",
        "schemify-interop pdk-scan --remote-script",
        fmt(&w, SSH ++ " pdk@pdkhost sh -s -- '{s}/models/top.lib'", .{k}),
        stdin_scan,
        fmt(&w, SSH ++ " pdk@pdkhost sh -s -- '{s}/models/inc.spice'", .{k}),
        stdin_scan,
        fmt(&w, "schemify-interop pdk-remote-models {s} --host pdk@pdkhost", .{w.dir}),
    }), try w.takeLog());
    try testing.expect(w.read(cache ++ "/stale.shprim") == null);
    try testing.expect(w.read(cache ++ "/nch.shprim") != null);
    try testing.expectEqualStrings(manifest, w.read("schemify.project").?);
    try testing.expect(has(fb, "from pdk@pdkhost (fallback)"));
    try testing.expect(!try tw.treeContains(w.a(), w.dir, "SECRET"));
    try testing.expect(!has(fb, "SECRET"));
    try w.set("NO_AGENT", "");
    try laterSteps(&w, k, cache);
}

/// Exports refuse a remote family; a changed destination needs trust again; forget;
/// ssh's own failure; the scan's own error.
fn laterSteps(w: *World, k: []const u8, cache: []const u8) !void {
    const ex = try w.cmd("pdk.export", "tsmc28 v1 xschem");
    try testing.expectEqual(@as(usize, 0), (try w.takeLog()).len);
    try testing.expect(has(ex, "a remote family is never exported"));
    _ = try w.cmd("pdk.remote.add", fmt(w, "tsmc28 pdk@otherhost:{s} models/top.lib spice", .{k}));
    const other = try w.cmd("pdk.remote.refresh", "tsmc28");
    try testing.expectEqual(@as(usize, 0), (try w.takeLog()).len);
    try testing.expect(has(other, fmt(w, "pdk@otherhost:{s} is not trusted", .{k})));
    const reloads = w.reloads;
    _ = try w.cmd("pdk.remote.forget", "tsmc28");
    try testing.expect(!w.exists(cache));
    try testing.expectEqualStrings(
        "schemify 1 project\n\nlib mine path lib\n",
        w.read("schemify.project").?,
    );
    try testing.expectEqual(reloads + 1, w.reloads);
    try testing.expect(has(w.read("pdks.remote").?, "tsmc28"));
    _ = try w.cmd("pdk.remote.add", fmt(w, "lab pdk@down:{s} models/top.lib spice", .{k}));
    _ = try w.cmd("pdk.remote.trust", "lab");
    const down = try w.cmd("pdk.remote.refresh", "lab");
    try testing.expectEqual(@as(usize, 1), (try w.takeLog()).len);
    try testing.expectEqualStrings(
        "lab: ssh to pdk@down failed: ssh: connect to host down port 22: Connection refused",
        down,
    );
    _ = try w.cmd("pdk.remote.add", fmt(w, "lab pdk@pdkhost:{s} models/missing.lib spice", .{k}));
    _ = try w.cmd("pdk.remote.trust", "lab");
    const missing = try w.cmd("pdk.remote.refresh", "lab");
    try testing.expect(has(missing, "lab: pdk-scan: cannot read models/missing.lib"));
    try testing.expect(!w.exists(".schemify/pdk-manager/remote/lab"));
}

test "remote: exports spawn interop on local installs" {
    var w: World = undefined;
    try w.init("export");
    defer w.deinit();
    const ext = w.outside("fp45");
    try w.write(fmt(&w, "{s}/FreePDK45/.keep", .{ext}), "");
    _ = try w.cmd("pdk.export", "freepdk45 ncsu xschem");
    try testing.expectEqual(@as(usize, 0), (try w.takeLog()).len);
    _ = try w.cmd("pdk.install", fmt(&w, "freepdk45 ncsu {s}", .{ext}));
    const out = try w.cmd("pdk.export", "freepdk45 ncsu xschem");
    const d = ".schemify/pdks/freepdk45/ncsu";
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        fmt(&w, "schemify-interop xschem-export {s}/" ++ d ++ "/lib . -o ../export/xschem", .{
            w.dir,
        }),
    }), try w.takeLog());
    try testing.expectEqualStrings("exported freepdk45 ncsu into " ++ d ++ "/export", out);
    _ = try w.cmd("pdk.export", "freepdk45 ncsu virtuoso");
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        fmt(&w, "schemify-interop virtuoso-export {s}/" ++ d ++
            "/lib . -o ../export/freepdk45.sfyx", .{w.dir}),
    }), try w.takeLog());
    _ = try w.cmd("pdk.install", "sky130 " ++ V1);
    _ = try w.takeLog();
    _ = try w.cmd("pdk.export", "sky130 " ++ V1 ++ " virtuoso");
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        fmt(&w, "schemify-interop virtuoso-export {s}/.schemify/pdks/sky130/" ++ V1 ++
            "/lib . -o ../export/sky130.sfyx", .{w.dir}),
    }), try w.takeLog());
    _ = try w.cmd("pdk.export", "freepdk45 ncsu spectre");
    const log = try w.takeLog();
    try testing.expectEqual(@as(usize, 1), log.len);
    try testing.expect(
        std.mem.startsWith(
            u8,
            log[0],
            fmt(&w, "schemify-interop pdk-models --root {s} --entry ", .{ext}),
        ),
    );
    try testing.expect(
        std.mem.endsWith(u8, log[0], "--from spice --to spectre -o " ++ d ++ "/export/spectre"),
    );
    for ([_][]const u8{ "freepdk45 ncsu eldo", "freepdk45 ncsu", "nope v xschem" }) |bad| {
        _ = try w.cmd("pdk.export", bad);
        try testing.expectEqual(@as(usize, 0), (try w.takeLog()).len);
    }
}
