//! The report formats the checkers write, read into counts: a Calibre LVS report → its verdict and
//! device and net counts; a SPEF or DSPF extraction → per-net capacitance and the capacitor cards.
//! Only counts, names and numbers are kept.
//!
//! Numbers parse as Rust's `str::parse` (`u32`, `u64`, `f64`: no `_`, no hex). Counts add with
//! wrap-around, as the release build does. Bounded: `LINES_MAX` lines per report.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per run or report, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../../entity/text/text.zig");
const abi = @import("../../abi/abi.zig");
const spice = @import("spice.zig");
const summary = @import("summary.zig");
const parseInt = abi.text.parseRustInt;
const parseFloat = abi.text.parseRustFloat;

/// Rows one list in a result holds (rules, nets, labels, reasons).
pub const LIST_MAX: usize = 64;
/// Lines one report may hold before the reader stops.
pub const LINES_MAX: usize = 1 << 22;

/// A rule (check, category) and its count.
pub const Count = struct { name: []const u8, n: u32 };

/// A Calibre LVS report's verdict and its `nets` and `devices` rows.
const CalibreLvs = struct { matched: bool, rows: []const summary.LvsRow };

/// A Calibre LVS report's verdict and counts; null when `t` has no overall result.
pub fn calibreLvs(a: Allocator, t: []const u8) Allocator.Error!?CalibreLvs {
    assert(t.len <= std.math.maxInt(u32));
    const upper = try std.ascii.allocUpperString(a, t);
    const at = std.mem.indexOf(u8, upper, "OVERALL COMPARISON RESULTS") orelse return null;
    const rest = upper[at..];
    const incorrect = std.mem.indexOf(u8, rest, "INCORRECT");
    var correct: ?usize = null;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, rest, pos, "CORRECT")) |i| : (pos = i + 7) {
        if (i < 2 or !std.mem.eql(u8, rest[i - 2 .. i], "IN")) {
            correct = i;
            break;
        }
    }
    const matched = if (correct) |c| (if (incorrect) |i| c < i else true) else false;
    var rows: std.ArrayList(summary.LvsRow) = .empty;
    const labels = [_][2][]const u8{
        .{ "NETS:", "nets" }, .{ "INSTANCES:", "devices" }, .{ "TOTAL INST:", "devices" },
    };
    for (labels) |li| {
        if (rows.items.len > 0 and std.mem.eql(u8, rows.items[rows.items.len - 1].item, li[1]))
            continue;
        if (try calibreRow(a, upper, li[0], li[1])) |r| try rows.append(a, r);
    }
    assert(rows.items.len <= 2);
    return .{ .matched = matched, .rows = rows.items };
}

/// The first line (trimmed at the start) starting with `label` whose next two words are
/// both `u64`: layout, then source.
fn calibreRow(
    a: Allocator,
    upper: []const u8,
    label: []const u8,
    item: []const u8,
) !?summary.LvsRow {
    assert(label.len > 0);
    assert(item.len > 0);
    var it = Lines{ .it = text.lines.lines(upper), .trim = false };
    const line = while (it.next()) |l| {
        const s = trimStart(l);
        if (std.mem.startsWith(u8, s, label)) break s;
    } else return null;
    const w = try spice.words(a, line[label.len..]);
    if (w.len < 2) return null;
    if (parseInt(u64, w[0]) == null or parseInt(u64, w[1]) == null) return null;
    return .{ .item = item, .schematic = w[1], .layout = w[0] };
}

/// Whether `rel` names an extraction this module reads (`.spef`, `.dspf`, any case).
pub fn isExtraction(rel: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(rel, ".spef") or std.ascii.endsWithIgnoreCase(rel, ".dspf");
}

/// One net's capacitance, farads.
pub const NetCap = struct { net: []const u8, f: f64 };

/// A SPEF or DSPF extraction: per-net capacitance (file order, at most `LIST_MAX` nets) and
/// its capacitor cards.
pub const Extraction = struct { nets: []const NetCap, caps: spice.Caps };

/// Reads a SPEF or DSPF extraction (module header).
pub fn extraction(a: Allocator, t: []const u8) Allocator.Error!Extraction {
    assert(t.len <= std.math.maxInt(u32));
    var unit: f64 = 1e-15;
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;
    var nets: std.ArrayList(NetCap) = .empty;
    var c: spice.Caps = .{};
    var in_caps = false;
    var it = Lines{ .it = text.lines.lines(t) };
    while (it.next()) |line| {
        const w = try spice.words(a, line);
        if (w.len == 0) continue;
        const k = w[0];
        const w1: ?[]const u8 = if (w.len > 1) w[1] else null;
        const w2: ?[]const u8 = if (w.len > 2) w[2] else null;
        if (std.mem.eql(u8, k, "*C_UNIT")) {
            const scale = if (w1) |s| parseFloat(s) orelse 1.0 else 1.0;
            unit = scale * (if (w2) |u| farads(u) else 1e-15);
        } else if (k.len > 1 and k[0] == '*' and allDigits(k[1..])) {
            if (w1) |n| try names.put(a, k, n);
        } else if (std.mem.eql(u8, k, "*D_NET")) {
            in_caps = false;
            const name = if (w1) |n| names.get(n) orelse n else null;
            const total = if (w2) |v| parseFloat(v) else null;
            if (name != null and total != null and nets.items.len < LIST_MAX)
                try nets.append(a, .{ .net = name.?, .f = total.? * unit });
        } else if (std.mem.eql(u8, k, "*|NET")) {
            const total = if (w2) |v| try suffixed(a, v) else null;
            if (w1 != null and total != null and nets.items.len < LIST_MAX)
                try nets.append(a, .{ .net = w1.?, .f = total.? });
        } else if (std.mem.eql(u8, k, "*CAP")) {
            in_caps = true;
        } else if (k[0] == '*') {
            in_caps = false;
        } else if (in_caps and parseInt(u64, k) != null) {
            const v = (parseFloat(w[w.len - 1]) orelse 0) * unit;
            count(&c, w.len == 4, v);
        } else if ((k[0] == 'C' or k[0] == 'c') and w.len >= 4) {
            const v = try suffixed(a, w[3]) orelse 0;
            count(&c, !isGround(w[2]) and !isGround(w[1]), v);
        }
    }
    assert(nets.items.len <= LIST_MAX);
    return .{ .nets = nets.items, .caps = c };
}

// ---- private ----

/// Lines of a report, trimmed (Rust `trim`), at most `LINES_MAX`.
const Lines = struct {
    it: text.lines.Lines,
    n: usize = 0,
    trim: bool = true,

    fn next(l: *Lines) ?[]const u8 {
        assert(l.n <= LINES_MAX);
        if (l.n >= LINES_MAX) return null;
        const line = l.it.next() orelse return null;
        l.n += 1;
        return if (l.trim) text.unicode.trim(line) else line;
    }
};

fn trimStart(s: []const u8) []const u8 {
    assert(s.len <= std.math.maxInt(u32));
    const t = text.unicode.trim(s);
    if (t.len == 0) return t;
    const start = @intFromPtr(t.ptr) - @intFromPtr(s.ptr);
    assert(start + t.len <= s.len);
    return s[start..];
}

fn allDigits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn count(c: *spice.Caps, coupling: bool, v: f64) void {
    const before = c.coupling +% c.ground;
    defer assert(c.coupling +% c.ground == before +% 1);
    if (coupling) {
        c.coupling +%= 1;
        c.coupling_f += v;
    } else {
        c.ground +%= 1;
        c.ground_f += v;
    }
}

fn isGround(node: []const u8) bool {
    assert(node.len > 0);
    return std.mem.eql(u8, node, "0") or std.ascii.eqlIgnoreCase(node, "gnd");
}

/// A unit word's farads (`FF`, `PF`, `NF`, `UF`, `F`; anything else fF).
fn farads(unit: []const u8) f64 {
    assert(unit.len > 0);
    const units = [_]struct { []const u8, f64 }{
        .{ "PF", 1e-12 }, .{ "NF", 1e-9 }, .{ "UF", 1e-6 }, .{ "F", 1.0 },
    };
    for (units) |u| if (std.ascii.eqlIgnoreCase(unit, u[0])) return u[1];
    return 1e-15;
}

/// A value with an optional `PF`/`FF`/`NF`/`UF` suffix (any case), in farads; a bare
/// number is farads.
fn suffixed(a: Allocator, v: []const u8) Allocator.Error!?f64 {
    assert(v.len > 0);
    const upper = try std.ascii.allocUpperString(a, v);
    assert(upper.len == v.len);
    const sfx = [_]struct { []const u8, f64 }{
        .{ "PF", 1e-12 }, .{ "FF", 1e-15 }, .{ "NF", 1e-9 }, .{ "UF", 1e-6 },
    };
    for (sfx) |s| if (std.mem.endsWith(u8, upper, s[0])) {
        const x = parseFloat(upper[0 .. upper.len - 2]) orelse return null;
        return x * s[1];
    };
    return parseFloat(upper);
}

test "a SPEF's numbers follow Rust's grammar: `+2` is an index, `1_0` and `0x10` are not numbers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = "*C_UNIT 1 PF\n*1 netA\n*D_NET *1 2.5\n*CAP\n" ++
        "1 *1:1 3e-1\n+2 *1:1 *2:1 0.5\n7 *1:1 *2:1 0x10\n1_0 *1:1 *2:1 9\n1e3 *1:1 *2:1 9\n";
    const x = try extraction(arena.allocator(), t);
    try std.testing.expectEqual(1, x.nets.len);
    try std.testing.expectEqualStrings("netA", x.nets[0].net);
    try std.testing.expectApproxEqAbs(2.5e-12, x.nets[0].f, 1e-24);
    try std.testing.expectEqual([2]u32{ 2, 1 }, [2]u32{ x.caps.coupling, x.caps.ground });
    try std.testing.expectApproxEqAbs(0.5e-12, x.caps.coupling_f, 1e-24);
    try std.testing.expectApproxEqAbs(0.3e-12, x.caps.ground_f, 1e-24);
    // A bare `*CAP` card's last word is a value in the default unit (fF): Rust's float words.
    const lone = struct {
        fn caps(a: Allocator, key: []const u8, value: []const u8) !spice.Caps {
            const line = try std.fmt.allocPrint(a, "*CAP\n{s} a b {s}\n", .{ key, value });
            return (try extraction(a, line)).caps;
        }
    }.caps;
    const a = arena.allocator();
    try std.testing.expect(std.math.isInf((try lone(a, "1", "inf")).coupling_f));
    try std.testing.expect(std.math.isNan((try lone(a, "1", "nan")).coupling_f));
    try std.testing.expectApproxEqAbs(0.5e-15, (try lone(a, "1", ".5")).coupling_f, 1e-30);
    try std.testing.expectApproxEqAbs(5e-15, (try lone(a, "1", "5.")).coupling_f, 1e-30);
    // An index over u64 is no index: the line is no card.
    const max = "18446744073709551615";
    try std.testing.expectEqual(1, (try lone(a, max, "1")).coupling);
    try std.testing.expectEqual(0, (try lone(a, "18446744073709551616", "1")).coupling);
}
