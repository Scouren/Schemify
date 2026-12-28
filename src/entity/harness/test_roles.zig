//! The recognizer against circuits drawn by hand: each device's roles as a person names them, the
//! shapes that must have none, and the property that names, order and channel ends do not matter.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const roles = @import("roles.zig");

/// A circuit and what each device of it is; `ports` go on outside.
const Case = struct { what: []const u8, ports: []const u8 = "", cards: []const u8 };

/// `name kind nets = roles`: `n`/`p` with d g s b, `r`/`c`/`v`/`i` with two nets. Net `0` is
/// ground.
const CASES = [_]Case{
    .{ .what = "five-transistor OTA in a bench", .cards =
    \\M1 n x inn tail 0 = diff_pair
    \\M2 n out inp tail 0 = diff_pair
    \\M3 p x x vdd vdd = mirror_ref+active_load
    \\M4 p out x vdd vdd = mirror_out+active_load
    \\M5 n tail ib 0 0 = tail+current_source+mirror_out
    \\M6 n ib ib 0 0 = mirror_ref
    \\I1 i vdd ib = other
    \\V1 v vdd 0 = other
    \\V2 v inp 0 = other
    \\V3 v inn 0 = other
    },
    .{ .what = "the same in unity gain", .cards =
    \\M1 n x inp tail 0 = diff_pair
    \\M2 n out out tail 0 = diff_pair
    \\M3 p x x vdd vdd = mirror_ref+active_load
    \\M4 p out x vdd vdd = mirror_out+active_load
    \\M5 n tail ib 0 0 = tail+current_source+mirror_out
    \\M6 n ib ib 0 0 = mirror_ref
    },
    .{ .what = "two diodes on one source are no pair", .ports = "a b ib vss", .cards =
    \\M1 n a a s vss = bias_diode
    \\M2 n b b s vss = bias_diode
    \\M3 n s ib vss vss = mirror_out+current_source
    \\M4 n ib ib vss vss = mirror_ref
    },
    .{ .what = "the same, the cell alone", .ports = "inp inn out ib vdd vss", .cards =
    \\M1 n x inn tail vss = diff_pair
    \\M2 n out inp tail vss = diff_pair
    \\M3 p x x vdd vdd = mirror_ref+active_load
    \\M4 p out x vdd vdd = mirror_out+active_load
    \\M5 n tail ib vss vss = tail+current_source+mirror_out
    \\M6 n ib ib vss vss = mirror_ref
    },
    .{ .what = "PMOS-input OTA, wells tied to the tail", .ports = "inp inn out vb vdd vss", .cards =
    \\M1 p x inn tail tail = diff_pair
    \\M2 p out inp tail tail = diff_pair
    \\M3 n x x vss vss = mirror_ref+active_load
    \\M4 n out x vss vss = mirror_out+active_load
    \\M5 p tail vb vdd vdd = tail
    },
    .{ .what = "two-stage op-amp, Miller with a nulling resistor", .cards =
    \\M1 n x inn tail 0 = diff_pair
    \\M2 n y inp tail 0 = diff_pair
    \\M3 p x x vdd vdd = mirror_ref+active_load
    \\M4 p y x vdd vdd = mirror_out+active_load
    \\M5 n tail ib 0 0 = tail+current_source+mirror_out
    \\M6 n ib ib 0 0 = mirror_ref
    \\M7 p out y vdd vdd = common_source
    \\M8 n out ib 0 0 = mirror_out+active_load
    \\CC c y zc = comp_cap
    \\RZ r zc out = comp_res
    \\CL c out 0 = other
    },
    .{ .what = "wide-swing cascode mirror", .cards =
    \\M1 n a ref 0 0 = mirror_ref
    \\M2 n b ref 0 0 = mirror_out+current_source
    \\M3 n ref ib a 0 = cascode
    \\M4 n out ib b 0 = cascode
    \\M5 n ib ib 0 0 = bias_diode
    },
    .{ .what = "the same, its output into a source that measures it", .cards =
    \\M1 n a ref 0 0 = mirror_ref
    \\M2 n b ref 0 0 = mirror_out+current_source
    \\M3 n ref ib a 0 = cascode
    \\M4 n out ib b 0 = cascode
    \\M5 n ib ib 0 0 = bias_diode
    \\VO v out 0 = other
    \\I1 i vdd ref = other
    \\VS v vdd 0 = other
    },
    .{ .what = "stacked cascode mirror", .cards =
    \\M1 n a a 0 0 = mirror_ref
    \\M2 n b a 0 0 = mirror_out+current_source
    \\M3 n ref ref a 0 = bias_diode
    \\M4 n out ref b 0 = cascode
    },
    .{ .what = "telescopic OTA", .ports = "inp inn out vbn vbp vt vdd vss", .cards =
    \\M1 n a inn tail vss = diff_pair
    \\M2 n b inp tail vss = diff_pair
    \\M3 n x vbn a vss = cascode
    \\M4 n out vbn b vss = cascode
    \\M5 p x vbp c vdd = cascode
    \\M6 p out vbp d vdd = cascode
    \\M7 p c x vdd vdd = mirror_ref+active_load
    \\M8 p d x vdd vdd = mirror_out+active_load
    \\M9 n tail vt vss vss = tail
    },
    .{ .what = "folded cascode", .ports = "inp inn out vbp vbn ib vdd vss", .cards =
    \\M1 n f inn tail vss = diff_pair
    \\M2 n g inp tail vss = diff_pair
    \\M3 p f bp vdd vdd = mirror_out+active_load
    \\M4 p g bp vdd vdd = mirror_out+active_load
    \\MB p bp bp vdd vdd = mirror_ref
    \\M5 p x vbp f vdd = cascode
    \\M6 p out vbp g vdd = cascode
    \\M7 n x x vss vss = mirror_ref+active_load
    \\M8 n out x vss vss = mirror_out+active_load
    \\M9 n tail ib vss vss = tail+mirror_out+current_source
    \\MI n ib ib vss vss = mirror_ref
    },
    .{ .what = "PMOS buffer on a shared bias", .cards =
    \\M1 p 0 in out vdd = source_follower
    \\M2 p out vbp vdd vdd = mirror_out+current_source
    \\M3 p vbp vbp vdd vdd = mirror_ref
    },
    .{ .what = "a mirror across two supplies of one voltage, and of another", .cards =
    \\M1 p b b vdd vdd = mirror_ref
    \\M2 p o b vdd2 vdd2 = mirror_out+current_source
    \\M3 p q b vdd3 vdd3 = other
    \\VA v vdd 0 1.8 = other
    \\VB v vdd2 0 1.8 = other
    \\VC v vdd3 0 3.3 = other
    },
    .{ .what = "follower into a resistor", .cards =
    \\M1 n vdd in out 0 = source_follower
    \\R1 r out 0 = other
    \\V1 v vdd 0 = other
    },
    .{ .what = "common source, resistor load", .cards =
    \\M1 n out in 0 0 = common_source
    \\R1 r vdd out = other
    \\V1 v vdd 0 = other
    \\V2 v in 0 = other
    },
    .{ .what = "two-stage with a resistive feedback divider", .cards =
    \\M1 n x fb tail 0 = diff_pair
    \\M2 n y inp tail 0 = diff_pair
    \\M3 p x x vdd vdd = mirror_ref+active_load
    \\M4 p y x vdd vdd = mirror_out+active_load
    \\M5 n tail ib 0 0 = tail+current_source+mirror_out
    \\M6 n ib ib 0 0 = mirror_ref
    \\M7 p out y vdd vdd = common_source
    \\R1 r out fb = feedback+divider
    \\R2 r fb 0 = divider
    },
    .{ .what = "comparator: cross-coupled latch on a pair, with parallel fingers", .cards =
    \\M1 n a inp tail 0 = diff_pair
    \\M2 n b inn tail 0 = diff_pair
    \\M2b n b inn tail 0 = diff_pair
    \\M3 p a b vdd vdd = cross_coupled
    \\M4 p b a vdd vdd = cross_coupled
    \\M5 n tail ib 0 0 = tail+mirror_out+current_source
    \\M6 n ib ib 0 0 = mirror_ref
    },
    .{ .what = "cascoded tail", .ports = "inp inn a b", .cards =
    \\M1 n a inp tail 0 = diff_pair
    \\M2 n b inn tail 0 = diff_pair
    \\M3 n tail c1 t 0 = cascode
    \\M4 n t ib 0 0 = tail+mirror_out+current_source
    \\M5 n ib ib 0 0 = mirror_ref
    \\M6 n c1 c1 0 0 = bias_diode
    },
    .{ .what = "transmission gate and sampling switch", .ports = "in out q nq ck s vdd", .cards =
    \\M1 n out q in 0 = switch
    \\M2 p out nq in vdd = switch
    \\M3 n h ck s 0 = switch
    \\C1 c h 0 = other
    },
    // What looks analog and is not, or does not say.
    .{ .what = "inverter", .ports = "in out vdd vss", .cards =
    \\M1 n out in vss vss = other
    \\M2 p out in vdd vdd = other
    },
    .{ .what = "NAND2", .ports = "a b out vdd vss", .cards =
    \\M1 n out a m vss = other
    \\M2 n m b vss vss = other
    \\M3 p out a vdd vdd = other
    \\M4 p out b vdd vdd = other
    },
    .{ .what = "NOR2", .ports = "a b out vdd vss", .cards =
    \\M1 n out a vss vss = other
    \\M2 n out b vss vss = other
    \\M3 p m a vdd vdd = other
    \\M4 p out b m vdd = other
    },
    .{ .what = "two-way multiplexer of pass gates", .ports = "a b out s ns vss", .cards =
    \\M1 n out s a vss = other
    \\M2 n out ns b vss = other
    },
    .{ .what = "a lone device biased from outside", .ports = "vb out vdd vss", .cards =
    \\M1 n out vb vss vss = other
    },
    .{ .what = "an enable under a current source", .ports = "en out vdd vss ib", .cards =
    \\M1 n x ib vss vss = mirror_out+current_source
    \\M2 n ib ib vss vss = mirror_ref
    \\M3 n out en x vss = other
    },
    .{ .what = "self-cascode", .ports = "g out vdd vss", .cards =
    \\M1 n x g vss vss = other
    \\M2 n out g x vss = other
    },
    .{ .what = "MOS capacitor and a dummy", .ports = "n1 vss", .cards =
    \\M1 n vss n1 vss vss = other
    \\M2 n n1 vss vss vss = other
    },
    .{ .what = "a device of unknown polarity", .ports = "a b vdd vss", .cards =
    \\M1 x a a vss vss = other
    \\M2 x b a vss vss = other
    },
    .{ .what = "ring oscillator", .ports = "vdd vss", .cards =
    \\M1 n b a vss vss = other
    \\M2 p b a vdd vdd = other
    \\M3 n c b vss vss = other
    \\M4 p c b vdd vdd = other
    \\M5 n a c vss vss = other
    \\M6 p a c vdd vdd = other
    },
    .{ .what = "a gate on a supply is no follower", .ports = "o vss vdd", .cards =
    \\M1 n vdd vdd o vss = other
    },
};

const Read = struct {
    g: roles.Graph,
    names: []const []const u8,
    want: []const roles.Roles,
    nets: std.StringArrayHashMapUnmanaged(void),
};

fn read(a: Allocator, c: Case) !Read {
    var nets: std.StringArrayHashMapUnmanaged(void) = .empty;
    var devs: std.ArrayList(roles.Device) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var want: std.ArrayList(roles.Roles) = .empty;
    var lines = std.mem.splitScalar(u8, c.cards, '\n');
    while (lines.next()) |l| {
        const eq = std.mem.indexOf(u8, l, " = ").?;
        var w = std.mem.tokenizeScalar(u8, l[0..eq], ' ');
        try names.append(a, w.next().?);
        const kind = w.next().?[0];
        var n: [4]u32 = @splat(roles.NONE);
        var k: usize = 0;
        var dc = std.math.nan(f64);
        while (w.next()) |x| : (k += 1) {
            if (kind == 'v' and k == 2) {
                dc = try std.fmt.parseFloat(f64, x);
                break;
            }
            n[k] = @intCast((try nets.getOrPut(a, x)).index);
        }
        const mos = kind == 'n' or kind == 'p' or kind == 'x';
        try t.expectEqual(@as(usize, if (mos) 4 else 2), k);
        try devs.append(a, if (mos) .{
            .kind = .mos,
            .pol = if (kind == 'n') .n else if (kind == 'p') .p else .none,
            .d = n[0],
            .g = n[1],
            .s = n[2],
            .b = n[3],
        } else .{
            .kind = switch (kind) {
                'r' => .res,
                'c' => .cap,
                'v' => .vsrc,
                else => .isrc,
            },
            .d = n[0],
            .s = n[1],
            .dc = dc,
        });
        try want.append(a, roles.parse(l[eq + 3 ..]).?);
    }
    var ports = std.mem.tokenizeScalar(u8, c.ports, ' ');
    while (ports.next()) |p| _ = try nets.getOrPut(a, p);
    const ext = try a.alloc(bool, nets.count());
    for (ext, nets.keys()) |*e, n| {
        e.* = false;
        var it = std.mem.tokenizeScalar(u8, c.ports, ' ');
        while (it.next()) |p| e.* = e.* or std.mem.eql(u8, p, n);
    }
    return .{
        .g = .{
            .devs = devs.items,
            .nets = @intCast(nets.count()),
            .ground = if (nets.getIndex("0")) |i| @intCast(i) else roles.NONE,
            .ext = ext,
        },
        .names = names.items,
        .want = want.items,
        .nets = nets,
    };
}

fn word(a: Allocator, r: roles.Roles) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try roles.name(a, r, &out);
    return out.items;
}

test "each device's roles, as a person names them; what does not say has none" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bad: usize = 0;
    for (CASES) |c| {
        const r = try read(a, c);
        const got = try roles.recognize(a, &r.g);
        for (r.names, r.want, got.roles) |n, want, is| {
            if (want == is) continue;
            bad += 1;
            if (bad > 0) std.debug.print("{s}: {s} is {s}, not {s}\n", .{
                c.what, n, try word(a, is), try word(a, want),
            });
        }
    }
    try t.expectEqual(@as(usize, 0), bad);
}

test "a mirror's output names its reference, and a reference an output" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = try read(arena.allocator(), CASES[0]);
    const got = try roles.recognize(arena.allocator(), &r.g);
    try t.expectEqual(@as(u32, 5), got.ref[4]);
    try t.expectEqual(@as(u32, 4), got.ref[5]);
    try t.expectEqual(@as(u32, 2), got.ref[3]);
    try t.expectEqual(roles.NONE, got.ref[0]);
}

test "property: names, order and channel ends change no role" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const rng = prng.random();
    for (0..40) |_| for (CASES) |c| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try read(a, c);
        // New numbers for the nets, some nobody uses.
        const spare = rng.uintLessThan(u32, 4);
        const to = try a.alloc(u32, r.g.nets + spare);
        for (to, 0..) |*x, i| x.* = @intCast(i);
        rng.shuffle(u32, to);
        const ext = try a.alloc(bool, to.len);
        @memset(ext, false);
        for (r.g.ext, 0..) |e, i| ext[to[i]] = e;
        const order = try a.alloc(u32, r.g.devs.len);
        for (order, 0..) |*x, i| x.* = @intCast(i);
        rng.shuffle(u32, order);
        const devs = try a.alloc(roles.Device, order.len);
        for (devs, order) |*d, i| {
            const o = r.g.devs[i];
            d.* = .{
                .kind = o.kind,
                .pol = o.pol,
                .d = to[o.d],
                .g = if (o.g == roles.NONE) roles.NONE else to[o.g],
                .s = to[o.s],
                .b = if (o.b == roles.NONE) roles.NONE else to[o.b],
                .dc = o.dc,
            };
            if (o.kind != .vsrc and rng.boolean()) std.mem.swap(u32, &d.d, &d.s);
        }
        const g: roles.Graph = .{
            .devs = devs,
            .nets = @intCast(to.len),
            .ground = if (r.g.ground == roles.NONE) roles.NONE else to[r.g.ground],
            .ext = ext,
        };
        const got = try roles.recognize(a, &g);
        for (order, got.roles) |i, is| if (r.want[i] != is) {
            std.debug.print("{s}: {s} turned into {s}\n", .{ c.what, r.names[i], try word(a, is) });
            return error.TestUnexpectedResult;
        };
    };
}

test "property: any graph is judged, and a device of no polarity never has a role" {
    var prng: std.Random.DefaultPrng = .init(7);
    const rng = prng.random();
    for (0..300) |_| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const nets = rng.intRangeAtMost(u32, 1, 12);
        const devs = try a.alloc(roles.Device, rng.uintLessThan(usize, 30));
        for (devs) |*d| d.* = .{
            .kind = rng.enumValue(roles.Kind),
            .pol = rng.enumValue(roles.Pol),
            .d = rng.uintLessThan(u32, nets),
            .g = rng.uintLessThan(u32, nets),
            .s = rng.uintLessThan(u32, nets),
            .b = rng.uintLessThan(u32, nets),
        };
        const ext = try a.alloc(bool, nets);
        for (ext) |*e| e.* = rng.boolean();
        const g: roles.Graph = .{ .devs = devs, .nets = nets, .ground = 0, .ext = ext };
        const got = try roles.recognize(a, &g);
        for (devs, got.roles) |d, r| if (d.kind == .mos and d.pol == .none) {
            try t.expect(r.other());
        };
    }
}

test "the role words read back" {
    for (roles.NAMES, 0..) |n, i| {
        const r = roles.parse(n).?;
        try t.expectEqual(@as(u16, 1) << @intCast(i), @as(u16, @bitCast(r)));
    }
    try t.expect(roles.parse("other").?.other());
    try t.expect(roles.parse("tail+nothing") == null);
}
