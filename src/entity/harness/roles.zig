//! What each device of a flat circuit is there for: the MOS
//! graph in, a set of roles per device out. Structure only: no name, no size, no model and no kit
//! is looked at, so a renamed circuit, a reordered one or one with a drain and source swapped gives
//! the same roles. What structure does not decide is `other` (no bit), never a guess: a lone device
//! biased from outside, a logic gate and a digital switch have the shapes of analog devices.
//!
//! Spine: `recognize` = index the pins per net → rails (`findRails`) → which end of a channel is
//! its source (`orient`) → parallel devices taken as one → the passes, each from what the ones
//! before it found. O(pins) a pass, but for the gates of one net, which are scanned per mirror
//! reference.
//!
//! Contents: Kind, Pol, Device, Graph, Roles, NONE, Result, recognize, name, parse.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// No net, no device.
pub const NONE: u32 = std.math.maxInt(u32);

/// What a device is electrically; anything else is left out of the graph.
pub const Kind = enum(u8) { mos, res, cap, vsrc, isrc };
/// A MOS device's polarity; a device of unknown polarity has no role.
pub const Pol = enum(u8) { none, n, p };

/// One device by its nets: a MOS device's drain, gate, source and bulk (`NONE` without one), or a
/// two-terminal device's ends in `d` and `s`; `dc` is a voltage source's value when it is a number.
pub const Device = struct {
    kind: Kind,
    pol: Pol = .none,
    d: u32,
    g: u32 = NONE,
    s: u32,
    b: u32 = NONE,
    dc: f64 = std.math.nan(f64),
};

/// A flat circuit over nets `0..nets`: `ground` is the reference net (`NONE` without one), `ext[n]`
/// says that net `n` goes on outside the circuit.
pub const Graph = struct {
    devs: []const Device,
    nets: u32,
    ground: u32 = NONE,
    ext: []const bool = &.{},
};

/// The roles of one device; none is `other`.
// tidy: allow-fn(bool-heavy-struct) a bit set, two bytes a device
pub const Roles = bitpack struct(u16) {
    diff_pair: bool = false,
    tail: bool = false,
    current_source: bool = false,
    mirror_ref: bool = false,
    mirror_out: bool = false,
    cascode: bool = false,
    active_load: bool = false,
    common_source: bool = false,
    source_follower: bool = false,
    @"switch": bool = false,
    cross_coupled: bool = false,
    comp_cap: bool = false,
    comp_res: bool = false,
    feedback: bool = false,
    divider: bool = false,
    bias_diode: bool = false,

    /// Whether the device has no role.
    pub fn other(r: Roles) bool {
        return @as(u16, @bitCast(r)) == 0;
    }

    /// Whether `r` has every role of `x`, which is at least one.
    pub fn has(r: Roles, x: Roles) bool {
        const want: u16 = @bitCast(x);
        assert(want != 0);
        return @as(u16, @bitCast(r)) & want == want;
    }

    fn with(r: Roles, x: Roles) Roles {
        return @bitCast(@as(u16, @bitCast(r)) | @as(u16, @bitCast(x)));
    }
};

comptime {
    assert(@sizeOf(Roles) == 2);
    assert(@bitSizeOf(Roles) == NAMES.len);
}

/// The role words, in bit order.
pub const NAMES = @typeInfo(Roles).@"struct".field_names;

/// Appends the words of `r` joined by `+`; `other` for none.
pub fn name(a: Allocator, r: Roles, out: *std.ArrayList(u8)) Allocator.Error!void {
    if (r.other()) return out.appendSlice(a, "other");
    const bits: u16 = @bitCast(r);
    var first = true;
    for (NAMES, 0..) |n, i| if ((bits >> @intCast(i)) & 1 == 1) {
        if (!first) try out.append(a, '+');
        first = false;
        try out.appendSlice(a, n);
    };
}

/// The roles `text` names (`tail`, `mirror_out+current_source`); null for a word that is none.
pub fn parse(text: []const u8) ?Roles {
    assert(text.len < 1 << 16);
    if (std.mem.eql(u8, text, "other")) return .{};
    var bits: u16 = 0;
    var words = std.mem.splitScalar(u8, text, '+');
    next: while (words.next()) |w| {
        for (NAMES, 0..) |n, i| if (std.mem.eql(u8, n, w)) {
            bits |= @as(u16, 1) << @intCast(i);
            continue :next;
        };
        return null;
    }
    return @bitCast(bits);
}

/// Per device its roles, and of a mirror's output the reference it copies, of a reference its first
/// output (`NONE` otherwise); `source_d[i]`: device `i`'s `d` is its source.
pub const Result = struct {
    roles: []Roles,
    ref: []u32,
    source_d: []bool,
};

/// What a net is for a supply; `held`: a source holds it, so it may be one, or a measured output.
const Rail = enum(u8) { no, low, high, held };
/// A pin a net is on.
const Pin = enum(u8) { d, g, s };
const At = struct { dev: u32, pin: Pin };

/// The working tables: `devs` oriented (`d` the drain), pins per net as CSR.
const Work = struct {
    a: Allocator,
    g: *const Graph,
    devs: []Device,
    oriented: []bool,
    rail: []Rail,
    start: []u32,
    at: []At,
    /// The device a parallel one is taken as; itself for the first.
    rep: []u32,
    roles: []Roles,
    ref: []u32,

    fn pins(w: *const Work, net: u32) []const At {
        assert(net < w.g.nets);
        return w.at[w.start[net]..w.start[net + 1]];
    }

    /// A MOS device that can be judged: oriented, of a known polarity, its channel between two
    /// nets, and the first of its parallel group.
    fn ok(w: *const Work, i: u32) bool {
        const d = &w.devs[i];
        return d.kind == .mos and d.pol != .none and w.oriented[i] and d.d != d.s and w.rep[i] == i;
    }

    fn diode(w: *const Work, i: u32) bool {
        return w.devs[i].d == w.devs[i].g;
    }

    fn isRail(w: *const Work, net: u32) bool {
        return w.rail[net] != .no;
    }

    /// Whether `i`'s source is on a supply.
    fn grounded(w: *const Work, i: u32) bool {
        return w.isRail(w.devs[i].s);
    }

    /// Whether two nets are at one potential: one net, or two supplies held at the same voltage.
    fn level(w: *const Work, x: u32, y: u32) bool {
        if (x == y) return true;
        if (!w.isRail(x) or w.rail[x] != w.rail[y]) return false;
        return w.dc(x) == w.dc(y); // a NaN is equal to nothing
    }

    fn dc(w: *const Work, net: u32) f64 {
        for (w.pins(net)) |x| {
            const d = &w.devs[x.dev];
            if (d.kind == .vsrc and x.pin == .d and d.s == w.g.ground) return d.dc;
        }
        return std.math.nan(f64);
    }

    fn ext(w: *const Work, net: u32) bool {
        return w.g.ext.len > 0 and w.g.ext[net];
    }

    fn add(w: *Work, i: u32, r: Roles) void {
        w.roles[i] = w.roles[i].with(r);
    }

    /// The judged devices with pin `pin` on `net`, one a step.
    fn on(w: *const Work, net: u32, pin: Pin) Each {
        return .{ .w = w, .rest = w.pins(net), .pin = pin };
    }

    /// Whether `net` has a two-terminal device of kind `k`.
    fn hasKind(w: *const Work, net: u32, k: Kind) bool {
        for (w.pins(net)) |x| if (w.devs[x.dev].kind == k) return true;
        return false;
    }

    /// Whether a source or a resistor ties `net` to a supply.
    fn fed(w: *const Work, net: u32) bool {
        for (w.pins(net)) |x| switch (w.devs[x.dev].kind) {
            .res, .isrc => if (w.isRail(otherEnd(w.devs[x.dev], net))) return true,
            else => {},
        };
        return false;
    }

    /// A device whose reference gate is closed around itself: a diode, or the lower device of a
    /// wide-swing pair, whose gate is the drain of the cascode above it.
    fn reference(w: *const Work, i: u32) bool {
        if (w.roles[i].has(.{ .diff_pair = true })) return false;
        if (w.diode(i)) return true;
        const d = &w.devs[i];
        if (w.isRail(d.d)) return false;
        var it = w.on(d.g, .d);
        while (it.next()) |c| {
            const x = &w.devs[c];
            if (c != i and x.pol == d.pol and x.s == d.d and x.g != d.g) return true;
        }
        return false;
    }

    /// Whether a reference holds `net`: it is a bias or a mirror's gate.
    fn stiff(w: *const Work, net: u32) bool {
        var it = w.on(net, .g);
        while (it.next()) |i| if (w.reference(i)) return true;
        return false;
    }

    /// Whether some device drives `net` as a signal: a drain or a source on it, and no reference.
    fn signal(w: *const Work, net: u32) bool {
        if (w.isRail(net) or w.stiff(net)) return false;
        for (w.pins(net)) |x| {
            if (w.devs[x.dev].kind == .mos and x.pin != .g) return true;
        }
        return false;
    }

    /// Whether gates of both polarities are on `net`: complementary logic.
    fn mixed(w: *const Work, net: u32) bool {
        var seen: [3]bool = @splat(false);
        for (w.pins(net)) |x| if (x.pin == .g) {
            seen[@backingInt(w.devs[x.dev].pol)] = true;
        };
        return seen[1] and seen[2];
    }
};

/// `Work.on`.
const Each = struct {
    w: *const Work,
    rest: []const At,
    pin: Pin,

    fn next(e: *Each) ?u32 {
        while (e.rest.len > 0) {
            const x = e.rest[0];
            e.rest = e.rest[1..];
            if (x.pin == e.pin and e.w.ok(x.dev)) return x.dev;
        }
        return null;
    }
};

fn otherEnd(d: Device, net: u32) u32 {
    return if (d.d == net) d.s else d.d;
}

/// The roles of `g`'s devices, in `a` with the scratch.
pub fn recognize(a: Allocator, g: *const Graph) Allocator.Error!Result {
    assert(g.devs.len < NONE);
    assert(g.ext.len == 0 or g.ext.len == g.nets);
    for (g.devs) |d| {
        assert(d.d < g.nets);
        assert(d.s < g.nets);
        assert(d.kind != .mos or d.g < g.nets);
    }
    const n = g.devs.len;
    var w: Work = .{
        .a = a,
        .g = g,
        .devs = try a.dupe(Device, g.devs),
        .oriented = try a.alloc(bool, n),
        .rail = try a.alloc(Rail, g.nets),
        .start = undefined,
        .at = undefined,
        .rep = try a.alloc(u32, n),
        .roles = try a.alloc(Roles, n),
        .ref = try a.alloc(u32, n),
    };
    @memset(w.oriented, false);
    @memset(w.rail, .no);
    @memset(w.roles, .{});
    @memset(w.ref, NONE);
    for (w.rep, 0..) |*r, i| r.* = @intCast(i);
    try index(&w);
    findRails(&w);
    const swapped = try orient(&w);
    try index(&w); // the pins under the oriented names
    try merge(&w);
    crossed(&w);
    pairs(&w); // before the mirrors: a pair in unity gain has a device that looks like a diode
    mirrors(&w);
    followers(&w);
    cascodes(&w);
    try amplifiers(&w);
    loads(&w);
    switches(&w);
    passives(&w);
    for (w.rep, 0..) |r, i| if (r != i) {
        w.roles[i] = w.roles[r];
        w.ref[i] = w.ref[r];
    };
    return .{ .roles = w.roles, .ref = w.ref, .source_d = swapped };
}

/// Builds the pins per net; a two-terminal device is on its nets as `d` and `s`.
fn index(w: *Work) Allocator.Error!void {
    const nets = w.g.nets;
    w.start = try w.a.alloc(u32, nets + 1);
    @memset(w.start, 0);
    var total: u32 = 0;
    for (w.devs) |d| {
        for ([_]u32{ d.d, d.g, d.s }) |x| if (x != NONE) {
            w.start[x] += 1;
            total += 1;
        };
    }
    var sum: u32 = 0;
    for (w.start) |*s| {
        const c = s.*;
        s.* = sum;
        sum += c;
    }
    assert(sum == total);
    w.at = try w.a.alloc(At, total);
    const fill = try w.a.dupe(u32, w.start[0..nets]);
    for (w.devs, 0..) |d, i| {
        for ([_]u32{ d.d, d.g, d.s }, [_]Pin{ .d, .g, .s }) |x, pin| if (x != NONE) {
            w.at[fill[x]] = .{ .dev = @intCast(i), .pin = pin };
            fill[x] += 1;
        };
    }
}

/// The supplies: the reference net; a net that is the bulk and an end of the channels of one
/// polarity, with no end of a channel of that polarity whose bulk is elsewhere (a well tied to its
/// source is not a supply: the device that feeds it has its own); and a net a source holds with no
/// gate on it and no channel of another bulk.
fn findRails(w: *Work) void {
    assert(w.rail.len == w.g.nets);
    assert(w.start.len == w.g.nets + 1);
    for (0..w.g.nets) |k| {
        const net: u32 = @intCast(k);
        if (net == w.g.ground) {
            w.rail[net] = .low;
            continue;
        }
        for ([_]Pol{ .n, .p }, [_]Rail{ .low, .high }) |pol, rail| {
            var tied = false;
            var foreign = false;
            for (w.pins(net)) |x| {
                const d = &w.devs[x.dev];
                if (d.kind != .mos or d.pol != pol or x.pin == .g or d.d == d.s) continue;
                if (d.b == net) tied = true else foreign = true;
            }
            if (tied and !foreign) w.rail[net] = rail;
        }
        if (w.rail[net] == .no and held(w, net)) w.rail[net] = .held;
    }
}

/// Whether a voltage source from the reference holds `net` as a supply would be held.
fn held(w: *const Work, net: u32) bool {
    var source = false;
    for (w.pins(net)) |x| {
        const d = &w.devs[x.dev];
        if (x.pin == .g) return false;
        if (d.kind == .vsrc and otherEnd(d.*, net) == w.g.ground) source = true;
        if (d.kind == .mos and d.pol == .p and d.b != NONE and d.b != net) return false;
    }
    return source;
}

/// Puts each MOS device's source in `s`: the end on its own supply; else not the one on the
/// opposite one; else the end fewer channels of its polarity away from its own. A device neither
/// decides stays as it is and is judged by no pass but `switches`. The devices turned over.
fn orient(w: *Work) Allocator.Error![]bool {
    assert(w.oriented.len == w.devs.len);
    const swapped = try w.a.alloc(bool, w.devs.len);
    @memset(swapped, false);
    const far = NONE;
    for ([_]Pol{ .n, .p }, [_]Rail{ .low, .high }) |pol, own| {
        const hops = try w.a.alloc(u32, w.g.nets);
        const loose = try w.a.alloc(u32, w.g.nets);
        try reach(w, pol, own, hops, false);
        try reach(w, pol, own, loose, true);
        for (w.devs, 0..) |*d, i| {
            if (d.kind != .mos or d.pol != pol or d.d == d.s) continue;
            const sd = [2]bool{ w.rail[d.s] == own, w.rail[d.d] == own };
            const opposite = [2]bool{
                w.isRail(d.s) and !sd[0], w.isRail(d.d) and !sd[1],
            };
            var turn = false;
            var known = true;
            if (sd[0] != sd[1]) turn = sd[1] else if (opposite[0] != opposite[1]) {
                turn = opposite[0];
            } else if (hops[d.s] != hops[d.d]) turn = hops[d.d] < hops[d.s] else {
                // A feedback network ties ends that channels do not: only when nothing else says.
                known = hops[d.s] == far and loose[d.s] != loose[d.d];
                turn = known and loose[d.d] < loose[d.s];
            }
            w.oriented[i] = known;
            if (turn) std.mem.swap(u32, &d.d, &d.s);
            swapped[i] = turn;
        }
    }
    return swapped;
}

/// Channels of `pol` between each net and a supply of its own; with `loose` resistors and current
/// sources count too. A walk does not go on past the other supply.
fn reach(w: *const Work, pol: Pol, own: Rail, hops: []u32, loose: bool) Allocator.Error!void {
    @memset(hops, NONE);
    var queue: std.ArrayList(u32) = try .initCapacity(w.a, w.g.nets);
    for (w.rail, 0..) |r, net| if (r == own) {
        hops[net] = 0;
        queue.appendAssumeCapacity(@intCast(net));
    };
    var head: usize = 0;
    // Bounded by the nets: each enters the queue once.
    while (head < queue.items.len) : (head += 1) {
        const net = queue.items[head];
        if (head > 0 and w.isRail(net) and w.rail[net] != own) continue;
        for (w.pins(net)) |x| {
            const d = &w.devs[x.dev];
            const through = switch (d.kind) {
                .mos => d.pol == pol and x.pin != .g,
                .res, .isrc => loose,
                .cap, .vsrc => false,
            };
            if (!through) continue;
            const to = otherEnd(d.*, net);
            if (hops[to] != NONE) continue;
            hops[to] = hops[net] + 1;
            queue.appendAssumeCapacity(to);
        }
    }
    assert(queue.items.len <= w.g.nets);
}

/// Parallel devices (the same polarity and nets) are judged as the first of them.
fn merge(w: *Work) Allocator.Error!void {
    const Key = struct { d: u32, g: u32, s: u32, pol: Pol };
    var first: std.AutoHashMapUnmanaged(Key, u32) = .empty;
    try first.ensureTotalCapacity(w.a, @intCast(w.devs.len));
    for (w.devs, 0..) |d, i| {
        if (d.kind != .mos or !w.oriented[i]) continue;
        const key: Key = .{ .d = d.d, .g = d.g, .s = d.s, .pol = d.pol };
        const slot = first.getOrPutAssumeCapacity(key);
        if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
        w.rep[i] = slot.value_ptr.*;
    }
}

/// Mirrors: a reference and the devices of its polarity with its gate, their sources at one
/// potential.
fn mirrors(w: *Work) void {
    assert(w.ref.len == w.devs.len);
    for (0..w.devs.len) |k| {
        const i: u32 = @intCast(k);
        if (!w.ok(i) or !w.reference(i)) continue;
        const d = &w.devs[i];
        var it = w.on(d.g, .g);
        while (it.next()) |o| {
            const x = &w.devs[o];
            if (o == i or x.pol != d.pol or !w.level(x.s, d.s) or w.reference(o)) continue;
            w.add(o, .{ .mirror_out = true });
            w.ref[o] = i;
            if (w.ref[i] == NONE) w.ref[i] = o;
        }
        if (w.ref[i] != NONE) w.add(i, .{ .mirror_ref = true }) else if (w.diode(i)) {
            w.add(i, .{ .bias_diode = true });
        }
    }
}

/// Two devices of one source, each one's gate on the other's drain.
fn crossed(w: *Work) void {
    for (0..w.devs.len) |k| {
        const i: u32 = @intCast(k);
        if (!w.ok(i) or w.diode(i)) continue;
        const d = &w.devs[i];
        var it = w.on(d.g, .d);
        while (it.next()) |o| {
            const x = &w.devs[o];
            if (o != i and x.pol == d.pol and x.s == d.s and x.g == d.d) {
                w.add(i, .{ .cross_coupled = true });
            }
        }
    }
}

/// Differential pairs and what feeds them: two devices alone on a net that is no supply, with
/// different gates and different drains, and a current from that net toward the supply. One of them
/// may be closed around itself (unity gain).
fn pairs(w: *Work) void {
    assert(w.roles.len == w.devs.len);
    for (0..w.g.nets) |k| {
        const net: u32 = @intCast(k);
        if (w.isRail(net)) continue;
        var two: [2]u32 = undefined;
        var n: usize = 0;
        var it = w.on(net, .s);
        while (it.next()) |i| : (n += 1) if (n < 2) {
            two[n] = i;
        };
        if (n != 2) continue;
        const x, const y = .{ &w.devs[two[0]], &w.devs[two[1]] };
        if (x.pol != y.pol or x.g == y.g or x.d == y.d) continue;
        if (w.isRail(x.d) and w.isRail(y.d)) continue;
        const bad = Roles{ .cross_coupled = true };
        if ((w.diode(two[0]) and w.diode(two[1])) or w.roles[two[0]].has(bad)) continue;
        var tails: usize = 0;
        var drains = w.on(net, .d);
        while (drains.next()) |t| if (w.devs[t].pol == x.pol) {
            tails += 1;
            feed(w, t);
        };
        if (tails == 0 and !w.fed(net)) continue;
        for (two) |i| w.add(i, .{ .diff_pair = true });
    }
}

/// `t` feeds a pair: the tail, or the cascode on it.
fn feed(w: *Work, t: u32) void {
    if (w.grounded(t)) return w.add(t, .{ .tail = true });
    var it = w.on(w.devs[t].s, .d);
    while (it.next()) |b| {
        if (w.devs[b].pol == w.devs[t].pol and w.devs[b].g != w.devs[t].g and w.grounded(b)) {
            w.add(b, .{ .tail = true });
            w.add(t, .{ .cascode = true });
        }
    }
}

/// Source followers: the drain on the opposite supply, the source alone on a net a current source
/// or a resistor feeds, the gate on no supply and on no bias (that is a cascode, into a source that
/// measures it).
fn followers(w: *Work) void {
    assert(w.roles.len == w.devs.len);
    for (0..w.devs.len) |k| {
        const i: u32 = @intCast(k);
        if (!w.ok(i) or w.diode(i)) continue;
        const d = &w.devs[i];
        if (!w.isRail(d.d) or w.isRail(d.s) or w.isRail(d.g) or w.stiff(d.g)) continue;
        if (w.roles[i].has(.{ .diff_pair = true })) continue;
        var alone = true;
        var it = w.on(d.s, .s);
        while (it.next()) |o| alone = alone and (o == i or w.devs[o].pol != d.pol);
        var current = w.fed(d.s);
        var drains = w.on(d.s, .d);
        while (drains.next()) |o| {
            current = current or (w.devs[o].pol == d.pol and w.grounded(o));
        }
        if (alone and current) w.add(i, .{ .source_follower = true });
    }
}

/// Cascodes: the source alone on a net that another device's drain is on, the gate held still. A
/// gate only the outside holds may be an enable: it must hold two such devices.
fn cascodes(w: *Work) void {
    for (0..w.devs.len) |k| {
        const i: u32 = @intCast(k);
        if (!w.ok(i) or w.diode(i)) continue;
        if (stacked(w, i) and still(w, i)) w.add(i, .{ .cascode = true });
    }
}

/// Whether `i` stands on another device and carries its current on.
fn stacked(w: *const Work, i: u32) bool {
    const d = &w.devs[i];
    const out = w.isRail(d.d) and w.rail[d.d] != .held;
    if (w.isRail(d.s) or out or w.roles[i].has(.{ .diff_pair = true })) return false;
    var it = w.on(d.s, .s);
    while (it.next()) |o| if (o != i) return false;
    var below = w.on(d.s, .d);
    while (below.next()) |o| {
        if (w.devs[o].g != d.g and !w.diode(o)) return true;
    }
    return false;
}

fn still(w: *const Work, i: u32) bool {
    const d = &w.devs[i];
    if (w.isRail(d.g) or w.mixed(d.g) or w.signal(d.g)) return false;
    if (w.stiff(d.g)) return true;
    if (!w.ext(d.g) and !w.hasKind(d.g, .vsrc) and !w.hasKind(d.g, .res)) return false;
    var n: usize = 0;
    var it = w.on(d.g, .g);
    while (it.next()) |o| n += @intFromBool(stacked(w, o));
    return n >= 2;
}

/// Common-source devices: the source on a supply, the gate a signal (another stage's output), or
/// one the outside drives when the load is a mirror or a resistor. A gate both polarities share
/// with one drain is an inverter: nothing.
fn amplifiers(w: *Work) Allocator.Error!void {
    assert(w.roles.len == w.devs.len);
    for (0..w.devs.len) |k| {
        const i: u32 = @intCast(k);
        if (!w.ok(i) or w.diode(i) or !w.grounded(i)) continue;
        const d = &w.devs[i];
        const taken: u16 = @bitCast(w.roles[i]);
        const busy: u16 = @bitCast(Roles{
            .tail = true,
            .mirror_out = true,
            .mirror_ref = true,
            .cross_coupled = true,
        });
        if (taken & busy != 0 or w.isRail(d.d) or w.isRail(d.g) or w.stiff(d.g)) continue;
        if (w.mixed(d.g)) continue;
        const driven = w.signal(d.g);
        const outside = w.ext(d.g) or w.hasKind(d.g, .vsrc);
        if (!driven and !outside) continue;
        if (loaded(w, d.*, driven)) w.add(i, .{ .common_source = true });
    }
}

/// Whether what is across from the amplifying device `d` is a load: a held device (any of the other
/// polarity when the gate is another stage's output), or a resistor (to the other supply, when the
/// gate is none).
fn loaded(w: *const Work, d: Device, driven: bool) bool {
    assert(d.kind == .mos);
    var it = w.on(d.d, .d);
    while (it.next()) |o| {
        if (w.devs[o].pol == d.pol) continue;
        if (driven or w.roles[o].has(.{ .mirror_out = true })) return true;
    }
    for (w.pins(d.d)) |x| {
        const r = &w.devs[x.dev];
        if (r.kind != .res) continue;
        const end = otherEnd(r.*, d.d);
        if (driven or (w.isRail(end) and end != d.s)) return true;
    }
    return false;
}

/// Active loads (the mirror across from an amplifying device, through cascodes) and the current
/// sources that are none.
fn loads(w: *Work) void {
    assert(w.roles.len == w.devs.len);
    for (0..w.devs.len) |k| {
        const i: u32 = @intCast(k);
        if (!w.ok(i)) continue;
        const amp = w.roles[i].has(.{ .diff_pair = true }) or
            w.roles[i].has(.{ .common_source = true });
        if (!amp) continue;
        across(w, w.devs[i].d, w.devs[i].pol);
        // Through the cascode on it: its own polarity (telescopic), or the other (folded).
        var it = w.on(w.devs[i].d, .s);
        while (it.next()) |c| if (w.roles[c].has(.{ .cascode = true })) {
            across(w, w.devs[c].d, w.devs[c].pol);
        };
    }
    for (w.roles, 0..) |r, i| {
        if (!r.has(.{ .mirror_out = true }) or r.has(.{ .active_load = true })) continue;
        if (w.grounded(@intCast(i))) w.add(@intCast(i), .{ .current_source = true });
    }
}

/// Marks the loads on `net` of a device of polarity `pol`: the other polarity's mirrors and diodes,
/// and those under the other polarity's cascode.
fn across(w: *Work, net: u32, pol: Pol) void {
    assert(pol != .none);
    if (w.isRail(net)) return;
    var it = w.on(net, .d);
    while (it.next()) |o| {
        if (w.devs[o].pol == pol) continue;
        load(w, o);
        if (!w.roles[o].has(.{ .cascode = true })) continue;
        var below = w.on(w.devs[o].s, .d);
        while (below.next()) |b| if (w.devs[b].pol == w.devs[o].pol) load(w, b);
    }
}

fn load(w: *Work, i: u32) void {
    const r: u16 = @bitCast(w.roles[i]);
    const held_by: u16 = @bitCast(Roles{
        .mirror_ref = true,
        .mirror_out = true,
        .bias_diode = true,
    });
    if (w.grounded(i) and r & held_by != 0) w.add(i, .{ .active_load = true });
}

/// Switches: both polarities across the same two nets with different gates (a transmission gate),
/// and a lone channel into a net that only holds charge.
fn switches(w: *Work) void {
    for (w.devs, 0..) |d, k| {
        const i: u32 = @intCast(k);
        if (d.kind != .mos or d.pol == .none or d.d == d.s) continue;
        if (w.isRail(d.d) or w.isRail(d.s) or !w.roles[w.rep[i]].other()) continue;
        for (w.pins(d.d)) |x| {
            const o = &w.devs[x.dev];
            if (o.kind != .mos or o.pol == d.pol or o.pol == .none or x.pin == .g) continue;
            const same = (o.d == d.d and o.s == d.s) or (o.d == d.s and o.s == d.d);
            if (same and o.g != d.g) w.add(i, .{ .@"switch" = true });
        }
        const held_end = keeps(w, i, d.d) or keeps(w, i, d.s);
        if (held_end and !w.stiff(d.g)) w.add(i, .{ .@"switch" = true });
    }
}

/// Whether `net` only holds charge but for device `i`: a capacitor on it, else gates.
fn keeps(w: *const Work, i: u32, net: u32) bool {
    if (w.ext(net)) return false;
    var cap = false;
    for (w.pins(net)) |x| {
        const d = &w.devs[x.dev];
        if (x.dev == i and x.pin != .g) continue;
        if (d.kind == .cap) cap = true else if (d.kind != .mos or x.pin != .g) return false;
    }
    return cap;
}

/// Compensation, feedback and dividers.
fn passives(w: *Work) void {
    assert(w.roles.len == w.devs.len);
    for (w.devs, 0..) |d, k| {
        const i: u32 = @intCast(k);
        switch (d.kind) {
            .cap => {
                compensate(w, i, d.d, d.s);
                for ([_][2]u32{ .{ d.d, d.s }, .{ d.s, d.d } }) |e| {
                    const r = series(w, i, e[0]) orelse continue;
                    const before = w.roles[i];
                    compensate(w, i, otherEnd(w.devs[r], e[0]), e[1]);
                    if (w.roles[i].has(.{ .comp_cap = true }) and
                        !before.has(.{ .comp_cap = true })) w.add(r, .{ .comp_res = true });
                }
                feedback(w, i);
            },
            .res => {
                feedback(w, i);
                divider(w, i);
            },
            .mos, .vsrc, .isrc => {},
        }
    }
}

/// The resistor alone with device `i` on `net`; null for anything else there.
fn series(w: *const Work, i: u32, net: u32) ?u32 {
    const at = w.pins(net);
    if (at.len != 2 or w.ext(net) or w.isRail(net)) return null;
    const o = if (at[0].dev == i) at[1].dev else at[0].dev;
    return if (o != i and w.devs[o].kind == .res) o else null;
}

/// Marks capacitor `i` between nets `x` and `y` when it goes around a common-source device, or
/// from its drain to the source of the cascode that drives it.
fn compensate(w: *Work, i: u32, x: u32, y: u32) void {
    assert(w.devs[i].kind == .cap);
    for ([_][2]u32{ .{ x, y }, .{ y, x } }) |e| {
        var it = w.on(e[0], .d);
        while (it.next()) |m| {
            if (!w.roles[m].has(.{ .common_source = true })) continue;
            const g = w.devs[m].g;
            var around = g == e[1];
            var cas = w.on(e[1], .s);
            while (cas.next()) |c| {
                around = around or (w.roles[c].has(.{ .cascode = true }) and w.devs[c].d == g);
            }
            if (around) w.add(i, .{ .comp_cap = true });
        }
    }
}

/// Marks passive `i` when it goes from a pair's gate to a net some device drives.
fn feedback(w: *Work, i: u32) void {
    assert(w.devs[i].kind != .mos);
    const d = w.devs[i];
    for ([_][2]u32{ .{ d.d, d.s }, .{ d.s, d.d } }) |e| {
        if (w.isRail(e[0]) or w.isRail(e[1])) continue;
        var pair = false;
        var it = w.on(e[0], .g);
        while (it.next()) |m| pair = pair or w.roles[m].has(.{ .diff_pair = true });
        var driven = false;
        for (w.pins(e[1])) |x| {
            driven = driven or (w.devs[x.dev].kind == .mos and x.pin != .g);
        }
        if (pair and driven) w.add(i, .{ .feedback = true });
    }
}

/// Marks both resistors of a divider: alone with gates on one net, one of them to a supply.
fn divider(w: *Work, i: u32) void {
    assert(w.devs[i].kind == .res);
    for ([_]u32{ w.devs[i].d, w.devs[i].s }) |net| {
        if (w.isRail(net) or w.ext(net)) continue;
        var o: u32 = NONE;
        var gates: usize = 0;
        var clean = true;
        for (w.pins(net)) |x| {
            const d = &w.devs[x.dev];
            if (x.dev == i) continue;
            if (d.kind == .mos and x.pin == .g) gates += 1 else if (d.kind == .res and o == NONE) {
                o = x.dev;
            } else if (d.kind != .cap) clean = false;
        }
        if (!clean or o == NONE or gates == 0) continue;
        const ends = [2]u32{ otherEnd(w.devs[i], net), otherEnd(w.devs[o], net) };
        if (ends[0] == ends[1]) continue;
        if (w.isRail(ends[0]) or w.isRail(ends[1])) w.add(i, .{ .divider = true });
    }
}
