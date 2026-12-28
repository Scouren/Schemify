//! The destination grammar, records round trip, the exact ssh argv, adversarial scan output,
//! frames, and fetch paths under the root.

const std = @import("std");
const testing = std.testing;
const remote = @import("pdk.zig").remote;
const Remote = remote.Remote;

fn tsmc() Remote {
    return .{
        .family = "tsmc28",
        .dest = "pdk@pdkhost:/proj/pdk/tsmc28/1.3",
        .models = "models/spectre/toplevel.scs",
        .dialect = "spectre",
        .section = "tt",
    };
}

test "remote: destinations follow the grammar" {
    for ([_][]const u8{
        "pdk@pdkhost:/proj/pdk/tsmc28/1.3",
        "pdkhost:/p",
        "_svc.x-1@host.example.com:/a/b+c/d_e-f.g",
        "Alias9:/x",
    }) |ok| try testing.expect(remote.destRefusal(ok) == null);
    const long_host = &@as([254]u8, @splat('h')) ++ ":/p";
    const long = "h:/" ++ &@as([remote.DEST_MAX]u8, @splat('a'));
    for ([_][]const u8{
        "",            "host",       "host:",                  "host:relative/path",
        "host:/",      "host:/a//b", "host:/a/",               "host:/a/../b",
        "host:/a/./b", "host:/..",   "-oProxyCommand=evil:/p", "host:/-oProxyCommand=evil",
        "-host:/p",    "@host:/p",   "-u@host:/p",             "User@host:/p",
        "u@h@x:/p",    "[::1]:/p",   "::1:/p",                 "fe80::1:/p",
        "host:/a b",   "host :/a",   "'host':/p",              "\"host\":/p",
        "host:/a'b",   "host:/a;rm", "host:/a|b",              "host:/a&b",
        "host:/$HOME", "host:/`id`", "host:/a\\b",             "host:/a*",
        "host:/a?",    "host:/a\nb", "host;id:/p",             "ho$t:/p",
        long_host,     long,
    }) |bad| {
        if (remote.destRefusal(bad) == null) std.debug.print("accepted {s}\n", .{bad});
        try testing.expect(remote.destRefusal(bad) != null);
    }
}

test "remote: records parse, validate and round trip" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const src = "# team kits\n\nremote tsmc28 pdk@pdkhost:/proj/pdk/tsmc28/1.3 models " ++
        "models/spectre/toplevel.scs dialect spectre section tt\nremote gf12 lab:/kits/gf12 mod" ++
        "els m.lib dialect hspice\n";
    const rows = (try remote.parseRemotes(a, src)).ok;
    try testing.expectEqualDeep(tsmc(), rows[0]);
    try testing.expect(rows[1].section == null);
    try testing.expectEqualStrings("pdk@pdkhost", rows[0].host());
    try testing.expectEqualStrings("/proj/pdk/tsmc28/1.3", rows[0].root());
    try testing.expectEqualStrings(
        "/proj/pdk/tsmc28/1.3/models/spectre/toplevel.scs",
        try rows[0].entry(a),
    );
    const written = try remote.writeRemotes(a, rows);
    try testing.expectEqualDeep(rows, (try remote.parseRemotes(a, written)).ok);
    var lines = std.mem.splitScalar(u8, written, '\n');
    _ = lines.next();
    try testing.expectEqualStrings("remote tsmc28 pdk@pdkhost:/proj/pdk/tsmc28/1.3 models " ++
        "models/spectre/toplevel.scs dialect spectre section tt", lines.next().?);
    const L = "remote ";
    for ([_][]const u8{
        L ++ "sky130 h:/p models m dialect spice\n",
        L ++ "Tsmc h:/p models m dialect spice\n",
        L ++ "9x h:/p models m dialect spice\n",
        L ++ &@as([33]u8, @splat('a')) ++ " h:/p models m dialect spice\n",
        L ++ "x -oProxyCommand=y:/p models m dialect spice\n",
        L ++ "x h:/p models ../m dialect spice\n",
        L ++ "x h:/p models /abs dialect spice\n",
        L ++ "x h:/p models m dialect eldo\n",
        L ++ "x h:/p models m dialect spice section a;b\n",
        L ++ "x h:/p models m dialect spice section\n",
        L ++ "x h:/p model m dialect spice\n",
        L ++ "x \"h:/p\" models m dialect spice\n",
        "lib x path y\n",
        L ++ "x h:/p models m dialect spice\n" ++ L ++ "x h:/q models m dialect spice\n",
    }) |bad| try testing.expect(try remote.parseRemotes(a, bad) == .err);
    var many: std.ArrayList(u8) = .empty;
    for (
        0..remote.REMOTES_MAX + 1,
    ) |i| try many.print(a, "remote f{d} h:/p models m dialect spice\n", .{i});
    try testing.expect(try remote.parseRemotes(a, many.items) == .err);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "b:/x", "a@b:/y" }),
        try remote.parseTrusted(a, "b:/x\njunk line\n a@b:/y \nb:/x\n"),
    );
    try testing.expectEqualStrings(
        "b:/x\na:/y\n",
        try remote.writeTrusted(a, &.{ "b:/x", "a:/y", "b:/x" }),
    );
}

test "remote: ssh argv is exactly the design" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const r = tsmc();
    const head = "ssh -T -x -a -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 " ++
        "-o ServerAliveCountMax=2 -o ForwardAgent=no -o ClearAllForwardings=yes -o PermitLocalC" ++
        "ommand=no " ++
        "-o StrictHostKeyChecking=yes -- pdk@pdkhost";
    const j = struct {
        fn f(al: std.mem.Allocator, w: []const []const u8) ![]const u8 {
            return std.mem.join(al, " ", w);
        }
    }.f;
    try testing.expectEqualStrings(
        head ++ " schemify-interop pdk-scan --protocol",
        try j(a, try remote.probeArgv(a, &r)),
    );
    try testing.expectEqualStrings(head ++
        " schemify-interop pdk-scan --root '/proj/pdk/tsmc28/1.3' --entry " ++
        "'models/spectre/toplevel.scs' --dialect 'spectre' --section 'tt' --lib 'tsmc28'", try j(
        a,
        try remote.agentArgv(a, &r),
    ));
    try testing.expectEqualStrings(
        head ++ " sh -s -- '/proj/a' '/proj/b_c'",
        try j(a, try remote.framesArgv(a, &r, &.{ "/proj/a", "/proj/b_c" })),
    );
    const ag = try remote.agentArgv(a, &r);
    var at: usize = 0;
    while (!std.mem.eql(u8, ag[at], "--")) at += 1;
    try testing.expectEqual(remote.SSH.len, at);
    for (ag[at + 2 ..]) |w| try testing.expect(!std.mem.startsWith(u8, w, "-o"));
}

test "remote: scans parse and adversarial output is refused" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cell = "schemify 1 shprim\n";
    const out = "motd banner\npdkscan 1\nversion 0123456789abcdef\nfile nch.shprim 18\n" ++ cell ++
        "file pch.shprim 18\n" ++ cell ++ "issue bins skipped\nend\nssh: warning on stderr\n";
    const s = (try remote.parseScan(a, out)).ok;
    try testing.expectEqualStrings("0123456789abcdef", s.version);
    try testing.expectEqual(@as(usize, 2), s.files.items.len);
    try testing.expectEqualStrings("pch.shprim", s.files.items[1].name);
    try testing.expectEqualStrings(cell, s.files.items[1].bytes);
    try testing.expectEqual(@as(u32, 1), s.issues);
    try testing.expectEqual(@as(usize, 0), s.needs.items.len);
    const needs = (try remote.parseScan(
        a,
        "pdkscan 1\nversion 0123456789abcdef\nneed /k/a.inc\nneed /k/b.inc\nend\n",
    )).ok;
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "/k/a.inc", "/k/b.inc" }),
        needs.needs.items,
    );
    try testing.expectEqualStrings(
        "pdk-scan: cannot read /k/m.lib",
        (try remote.parseScan(a, "pdkscan 1\nerror \"cannot read /k/m.lib\"\nend\n")).err,
    );
    const v = "pdkscan 1\nversion 0123456789abcdef\n";
    for ([_][]const u8{
        "",                                                       "hello\n",
        "pdkscan 2\nend\n",                                       "pdkscan 1\nend\n",
        v ++ "file nch.shprim 18\nshort",                         v ++ "file nch.shprim 5\nabcde",
        v ++ "file nch.shprim 99999999999999999999999\nx\nend\n", v ++ "file nch.shprim -1\nend\n",
        v ++ "file ../x.shprim 1\nx\nend\n",
        v ++
            "file a/x.shprim 1\nx\nend\n",
        v ++ "file ...shprim 1\nx\nend\n",                        v ++ "file .shprim 1\nx\nend\n",
        v ++ "file x.shcomp 1\nx\nend\n",
        v ++
            "file x\\y.shprim 1\nx\nend\n",
        v ++ "file x.shprim\nend\n",
        v ++
            "file a.shprim 1\nxfile a.shprim 1\nx\nend\n",
        v ++ "version 0123456789abcdef\nend\n",                   "pdkscan 1\nversion 0123\nend\n",
        "pdkscan 1\nversion 0123456789abcdeg\nend\n",             v ++ "bogus\nend\n",
    }) |bad| try testing.expect(try remote.parseScan(a, bad) == .err);
    var huge: std.ArrayList(u8) = .empty;
    try huge.appendSlice(a, v);
    for (0..remote.FILES_MAX + 1) |i| try huge.print(a, "file c{d}.shprim 0\n", .{i});
    try huge.appendSlice(a, "end\n");
    try testing.expect(try remote.parseScan(a, huge.items) == .err);
}

test "remote: frames strip to their body" {
    const out = "banner\nsfyframe 1\nf 3 /k/a\nabcf 0 ! /k/b\nf 4 /k/c\nend\n\nend\nssh: stderr\n";
    const f = remote.frameBody(out).ok;
    try testing.expectEqualStrings("f 3 /k/a\nabcf 0 ! /k/b\nf 4 /k/c\nend\n\n", f.body);
    try testing.expectEqual(@as(usize, 3), f.files);
    const e = remote.frameBody("sfyframe 1\nend\n").ok;
    try testing.expectEqual(@as(usize, 0), e.body.len + e.files);
    for ([_][]const u8{
        "f 1 /x\nx\nend\n",
        "sfyframe 1\nf 9 /x\nab",
        "sfyframe 1\nf 1 /x\nx",
        "sfyframe 1\nf 2 ! /x\nend\n",
        "sfyframe 1\ng 1 /x\nx\nend\n",
        "sfyframe 1\nf x /x\nend\n",
    }) |bad| try testing.expect(remote.frameBody(bad) == .err);
}

test "remote: fetches stay under the root and fit the argv" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const root = "/proj/kit";
    const ok = [_][]const u8{ "/proj/kit/a.inc", "/proj/kit/m/b.inc" };
    try testing.expectEqualDeep(@as([]const []const u8, &ok), remote.fetchPaths(root, &ok).ok);
    for ([_][]const u8{
        "/proj/kitx/a",  "/proj/kit", "/etc/passwd",  "/proj/kit/../x",
        "/proj/kit/a b", "relative",  "/proj/kit/'x",
    }) |bad| try testing.expect(remote.fetchPaths(root, &.{bad}) == .err);
    var many: std.ArrayList([]const u8) = .empty;
    for (0..400) |i| try many.append(
        a,
        try std.fmt.allocPrint(a, "{s}/{s}{d}.inc", .{ root, &@as([40]u8, @splat('d')), i }),
    );
    const first = remote.fetchPaths(root, many.items).ok;
    try testing.expect(first.len > 0 and first.len < many.items.len);
    var quoted: usize = 0;
    for (first) |p| quoted += p.len + 3;
    try testing.expect(quoted <= remote.ARGV_PATHS_MAX);
    const r = tsmc();
    try testing.expect(
        (try std.mem.join(a, " ", try remote.framesArgv(a, &r, first))).len < 8 << 10,
    );
}
