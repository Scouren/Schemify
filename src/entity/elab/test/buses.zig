//! Buses, bundles, repeats, iterated instances, `ignore` modes, duplicate names, single connections
//! and domains.

const std = @import("std");
const testing = std.testing;
const common = @import("common.zig");
const conn = @import("connectivity.zig");
const nets = @import("../nets.zig");
const gpa = common.gpa;
const Bench = conn.Bench;
const ONE = conn.ONE;
const BUS = conn.BUS;

test "buses, bundles, repeats and iterated instances" {
    const cases = [_]struct { []const u8, []const u8, []const u8, bool }{
        .{
            "inst 000001 ./bus\n  at 0 0 R0\n  name X1\nlabel 000002 0 0 R0 d[3:0]\n" ++
                "label 000003 0 20 R0 q\n",
            "X1",
            "d[3] d[2] d[1] d[0] q",
            false,
        },
        .{
            "inst 000001 ./bus\n  at 0 0 R0\n  name X1\nlabel 000002 0 0 R0 d[0:3]\n" ++
                "label 000003 0 20 R0 q\n",
            "X1",
            "d[0] d[1] d[2] d[3] q",
            false,
        },
        .{
            "inst 000001 ./bus\n  at 0 0 R0\n  name X1\nlabel 000002 0 0 R0 a,b[1:0],c\n" ++
                "label 000003 0 20 R0 q\n",
            "X1",
            "a b[1] b[0] c q",
            false,
        },
        .{
            "inst 000001 ./bus\n  at 0 0 R0\n  name X1\nlabel 000002 0 0 R0 2*s[1:0]\n" ++
                "label 000003 0 20 R0 q\n",
            "X1",
            "s[1] s[0] s[1] s[0] q",
            false,
        },
        .{
            "inst 000001 ./one\n  at 0 0 R0\n  name X[3:0]\nlabel 000002 0 0 R0 d[3:0]\n",
            "X[3:0]",
            "d[3]|d[2]|d[1]|d[0]",
            false,
        },
        .{
            "inst 000001 ./one\n  at 0 0 R0\n  name X[0:1]\nlabel 000002 0 0 R0 clk\n",
            "X[0:1]",
            "clk|clk",
            false,
        },
        .{
            "inst 000001 ./bus\n  at 0 0 R0\n  name Y[1:0]\nlabel 000002 0 0 R0 w[7:0]\n" ++
                "label 000003 0 20 R0 q\n",
            "Y[1:0]",
            "w[7] w[6] w[5] w[4] q|w[3] w[2] w[1] w[0] q",
            false,
        },
        .{
            "inst 000001 ./one\n  at 0 0 R0\n  name X[3:0]\nlabel 000002 0 0 R0 d[2:0]\n",
            "X[3:0]",
            "-|-|-|-",
            true,
        },
        .{
            "inst 000001 ./one\n  at 0 0 R0\n  name X1\nlabel 000002 0 0 R0 a\n" ++
                "label 000003 0 0 R0 b[1:0]\n",
            "X1",
            "a",
            true,
        },
        .{
            "inst 000001 ./bus\n  at 0 0 R0\n  name X1\ninst 000002 ./bus\n  at 0 0 R0\n" ++
                "  name X2\nlabel 000003 0 20 R0 q\n",
            "X2",
            "net_000001_0[0] net_000001_0[1] net_000001_0[2] net_000001_0[3] q",
            false,
        },
    };
    for (cases) |cs| {
        const bench = try std.fmt.allocPrint(gpa, "schemify 1 shbench\n\n{s}", .{cs[0]});
        defer gpa.free(bench);
        var b = try Bench.init(bench, &.{ .{ "one.shprim", ONE }, .{ "bus.shprim", BUS } });
        defer b.deinit();
        try testing.expectEqualStrings(cs[2], try b.conns(cs[1]));
        try testing.expectEqual(cs[3], b.count("E011") > 0);
    }
}

test "ignore modes short, open and true" {
    var b = try Bench.init(
        "schemify 1 shbench\n\ninst 000001 ./dev\n  at 0 0 R0\n  name S\n  ignore short\n" ++
            "label 000002 0 0 R0 a\nlabel 000003 20 0 R0 b\ninst 000004 ./dev\n" ++
            "  at 100 0 R0\n  name O\n  ignore open\nlabel 000005 100 0 R0 c\n" ++
            "inst 000006 ./dev\n  at 200 0 R0\n  name T\n  ignore true\nlabel 000007 200 0 R0 d\n",
        &.{.{ "dev.shprim", common.DEV }},
    );
    defer b.deinit();
    try testing.expectEqualStrings("a a a", try b.conns("S"));
    try testing.expectEqualStrings("- - -", try b.conns("O"));
    try testing.expect(std.mem.startsWith(u8, try b.conns("T"), "d "));
    try testing.expect(std.mem.indexOfScalar(nets.Ignore, b.st.nets.ignore.items, .true) != null);
}

test "duplicate names, single connections and domains" {
    const real = "schemify 1 shprim\n\npin R inout 0 0\n  domain real\n\nimpl spice spice\n";
    var b = try Bench.init(
        "schemify 1 shbench\n\ninst 000001 ./one\n  at 0 0 R0\n  name X[1:0]\n" ++
            "inst 000002 ./one\n  at 100 0 R0\n  name X[1]\nwire 000003 100 0 150 0\n" ++
            "inst 000004 ./real\n  at 0 0 R0\n  name R1\nlabel 000005 0 0 R0 n\n",
        &.{ .{ "one.shprim", ONE }, .{ "real.shprim", real } },
    );
    defer b.deinit();
    try testing.expect(b.count("E009") > 0);
    try testing.expect(b.count("W016") > 0);
    try testing.expect(b.count("W010") > 0);
    try testing.expectEqual(@as(usize, 0), b.count("W004"));
    for (b.st.violations.rows.items) |v| if (v.code == .E009) {
        try testing.expectEqualStrings("X[1]", b.st.names.get(v.param));
        break;
    };
}
