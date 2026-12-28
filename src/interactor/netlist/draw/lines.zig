//! A cell as connectivity lines: its ports, and one line an instance,
//! `<name> <cellref> <pin>=<net>… / <param>=<value>…`. `netlist.read` writes them, `netlist.stage`
//! patches them (`set`, `remove`, `rename`, `ports`), and `classify` says what the patch changes:
//! parameters, names, or the topology (only the last redraws). Pure; every slice lives in the
//! caller's arena, so growing lists need no reserve.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, sized by the request

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Out = std.ArrayList(u8);

/// `key=value`, `pin=net` or `name:dir`.
pub const Pair = [2][]const u8;

/// Lines one cell may have.
pub const LINES_MAX = 4096;

/// One instance.
pub const Line = struct {
    name: []const u8,
    cellref: []const u8,
    pins: []const Pair,
    params: []const Pair,

    /// The net pin `pin` is on, or null.
    pub fn net(l: *const Line, pin: []const u8) ?[]const u8 {
        return valueOf(l.pins, pin);
    }

    /// The value of parameter `key`, or null.
    pub fn param(l: *const Line, key: []const u8) ?[]const u8 {
        return valueOf(l.params, key);
    }
};

fn valueOf(pairs: []const Pair, key: []const u8) ?[]const u8 {
    for (pairs) |p| if (std.mem.eql(u8, p[0], key)) return p[1];
    return null;
}

/// A cell's connectivity.
pub const Cell = struct {
    /// `name`, `dir` in port order.
    ports: []const Pair,
    lines: []const Line,
    /// Its drawing hints, `*@` lines (`hints.zig`).
    hints: []const []const u8 = &.{},

    /// The line named `name`, or null.
    pub fn find(c: *const Cell, name: []const u8) ?u32 {
        assert(c.lines.len <= LINES_MAX);
        for (c.lines, 0..) |l, i| if (std.mem.eql(u8, l.name, name)) return @intCast(i);
        return null;
    }

    /// Every net name, ports first, then in line order, each once.
    pub fn nets(c: *const Cell, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (c.ports) |p| try once(a, &out, p[0]);
        for (c.lines) |l| for (l.pins) |p| try once(a, &out, p[1]);
        return out.items;
    }
};

fn once(a: Allocator, out: *std.ArrayList([]const u8), s: []const u8) Allocator.Error!void {
    for (out.items) |x| if (std.mem.eql(u8, x, s)) return;
    try out.append(a, s);
}

/// A line, or what is wrong with it.
pub const Parsed = union(enum) { ok: Line, err: []const u8 };

/// Parses one instance line.
pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Parsed {
    var it: Words = .{ .text = text };
    const name = it.next() orelse return bad(a, text, "an empty line");
    const cellref = it.next() orelse return bad(a, text, "no cell reference after the name");
    if (std.mem.indexOfScalar(u8, cellref, '=') != null) {
        return bad(a, text, "the second word is the cell reference");
    }
    var pins: std.ArrayList(Pair) = .empty;
    var params: std.ArrayList(Pair) = .empty;
    var after_slash = false;
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, "/")) {
            if (after_slash) return bad(a, text, "two `/`");
            after_slash = true;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, w, '=') orelse
            return bad(a, text, "a word with no `=` (quote a value with spaces: value=\"DC 1\")");
        if (eq == 0 or eq + 1 == w.len) return bad(a, text, "an empty side of `=`");
        const value = unquoted(w[eq + 1 ..]) orelse return bad(a, text, "a quote not closed");
        if (value.len == 0) return bad(a, text, "an empty side of `=`");
        const list = if (after_slash) &params else &pins;
        if (valueOf(list.items, w[0..eq]) != null) return bad(a, text, "a name given twice");
        try list.append(a, .{ w[0..eq], value });
    }
    if (pins.items.len == 0) return bad(a, text, "no pin=net");
    assert(name.len > 0);
    return .{ .ok = .{
        .name = name,
        .cellref = cellref,
        .pins = pins.items,
        .params = params.items,
    } };
}

/// The words of a line; a `"…"` part keeps its spaces (no escape: a value holds no `"`).
const Words = struct {
    text: []const u8,
    i: usize = 0,

    fn next(w: *Words) ?[]const u8 {
        while (w.i < w.text.len and isBlank(w.text[w.i])) w.i += 1;
        const start = w.i;
        var quoted = false;
        while (w.i < w.text.len and (quoted or !isBlank(w.text[w.i]))) : (w.i += 1) {
            if (w.text[w.i] == '"') quoted = !quoted;
        }
        return if (w.i > start) w.text[start..w.i] else null;
    }
};

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// `v` without its quotes; null when only one side has one.
fn unquoted(v: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, v, '"') == null) return v;
    if (v.len < 2 or v[0] != '"' or v[v.len - 1] != '"') return null;
    const inner = v[1 .. v.len - 1];
    return if (std.mem.indexOfScalar(u8, inner, '"') == null) inner else null;
}

/// Appends ` key=value`, the value quoted when it has a space: `parse` reads it back.
pub fn pair(a: Allocator, out: *Out, key: []const u8, value: []const u8) Allocator.Error!void {
    const q = if (std.mem.indexOfAny(u8, value, " \t") != null) "\"" else "";
    try out.print(a, " {s}={s}{s}{s}", .{ key, q, value, q });
}

fn bad(a: Allocator, text: []const u8, why: []const u8) Allocator.Error!Parsed {
    const fix = "write `<name> <cellref> <pin>=<net>… / <param>=<value>…`";
    return .{ .err = try std.fmt.allocPrint(a, "`{s}`: {s}; {s}", .{ text, why, fix }) };
}

/// Appends `l` as a line.
pub fn write(a: Allocator, l: *const Line, out: *Out) Allocator.Error!void {
    assert(l.pins.len > 0); // `parse` refuses a line with none
    const start = out.items.len;
    defer assert(out.items.len > start + l.name.len);
    try out.print(a, "{s} {s}", .{ l.name, l.cellref });
    for (l.pins) |p| try pair(a, out, p[0], p[1]);
    if (l.params.len > 0) try out.appendSlice(a, " /");
    for (l.params) |p| try pair(a, out, p[0], p[1]);
}

/// What `netlist.stage` asks for.
pub const Patch = struct {
    set: []const []const u8 = &.{},
    remove: []const []const u8 = &.{},
    /// `old=new`: an instance name, else a net name.
    rename: []const []const u8 = &.{},
    /// `name:dir` lines replacing the cell's, or null to keep them.
    ports: ?[]const []const u8 = null,
    /// `*@` lines replacing the cell's hints, or null to keep them.
    hints: ?[]const []const u8 = null,
};

/// A patched cell with each new line's old line (null: added) and the renames applied.
pub const Patched = struct {
    cell: Cell,
    from: []const ?u32,
    /// `old`, `new` net renames.
    net_renames: []const Pair,
};

/// The patched cell, or the first wrong request.
pub const Applied = union(enum) { ok: Patched, err: []const u8 };

/// The lines being patched.
const Work = struct {
    lines: std.ArrayList(Line) = .empty,
    from: std.ArrayList(?u32) = .empty,
    ports: std.ArrayList(Pair) = .empty,
    net_renames: std.ArrayList(Pair) = .empty,
};

/// Applies `p` to `c`: renames, then removes, then sets (a line replaces the one of its
/// name, or is added), then the ports.
pub fn apply(a: Allocator, c: *const Cell, p: *const Patch) Allocator.Error!Applied {
    assert(c.lines.len <= LINES_MAX);
    var w: Work = .{};
    try w.lines.appendSlice(a, c.lines);
    for (c.lines, 0..) |_, i| try w.from.append(a, @intCast(i));
    try w.ports.appendSlice(a, c.ports);
    for (p.rename) |r| if (try rename(a, &w, r)) |e| return .{ .err = e };
    for (p.remove) |name| {
        const i = find(w.lines.items, name) orelse
            return err(a, "remove {s}: no such instance", .{name});
        _ = w.lines.orderedRemove(i);
        _ = w.from.orderedRemove(i);
    }
    for (p.set) |text| {
        const l = switch (try parse(a, text)) {
            .ok => |l| l,
            .err => |e| return .{ .err = e },
        };
        if (find(w.lines.items, l.name)) |i| w.lines.items[i] = l else {
            try w.lines.append(a, l);
            try w.from.append(a, null);
        }
    }
    if (p.ports) |pl| {
        w.ports.clearRetainingCapacity();
        for (pl) |text| {
            const colon = std.mem.indexOfScalar(u8, text, ':') orelse
                return err(a, "port `{s}`: write name:dir (in, out, inout)", .{text});
            try w.ports.append(a, .{ text[0..colon], text[colon + 1 ..] });
        }
    }
    if (w.lines.items.len > LINES_MAX) return err(a, "more than {d} instances", .{LINES_MAX});
    assert(w.lines.items.len == w.from.items.len);
    const hints = p.hints orelse c.hints;
    return .{ .ok = .{
        .cell = .{ .ports = w.ports.items, .lines = w.lines.items, .hints = hints },
        .from = w.from.items,
        .net_renames = w.net_renames.items,
    } };
}

/// One `old=new` rename: an instance's name, else a net's on every pin and port.
fn rename(a: Allocator, w: *Work, r: []const u8) Allocator.Error!?[]const u8 {
    assert(w.lines.items.len == w.from.items.len);
    const eq = std.mem.indexOfScalar(u8, r, '=') orelse
        return try std.fmt.allocPrint(a, "rename `{s}`: write old=new", .{r});
    const old, const new = .{ r[0..eq], r[eq + 1 ..] };
    if (old.len == 0 or new.len == 0) {
        return try std.fmt.allocPrint(a, "rename `{s}`: write old=new", .{r});
    }
    if (find(w.lines.items, old)) |i| {
        if (find(w.lines.items, new) != null) {
            return try std.fmt.allocPrint(a, "rename `{s}`: {s} exists", .{ r, new });
        }
        w.lines.items[i].name = new;
        return null;
    }
    // Two nets under one name are a short: never "names only".
    for (w.lines.items) |l| for (l.pins) |pin| if (std.mem.eql(u8, pin[1], new)) {
        return try std.fmt.allocPrint(a, "rename `{s}`: net {s} exists, so this would join the " ++
            "two; to connect them, restate the lines in `set`", .{ r, new });
    };
    for (w.ports.items) |pt| if (std.mem.eql(u8, pt[0], new)) {
        return try std.fmt.allocPrint(a, "rename `{s}`: port {s} exists", .{ r, new });
    };
    var hit = false;
    for (w.lines.items) |*l| {
        const pins = try a.dupe(Pair, l.pins);
        for (pins) |*pin| if (std.mem.eql(u8, pin[1], old)) {
            pin[1] = new;
            hit = true;
        };
        l.pins = pins;
    }
    for (w.ports.items) |*pt| if (std.mem.eql(u8, pt[0], old)) {
        pt[0] = new;
        hit = true;
    };
    if (!hit) {
        const why = "rename `{s}`: no instance or net is named {s}";
        return try std.fmt.allocPrint(a, why, .{ r, old });
    }
    try w.net_renames.append(a, .{ old, new });
    return null;
}

fn find(lines: []const Line, name: []const u8) ?usize {
    for (lines, 0..) |l, i| if (std.mem.eql(u8, l.name, name)) return i;
    return null;
}

fn err(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Applied {
    return .{ .err = try std.fmt.allocPrint(a, f, args) };
}

/// What a patch can change.
pub const Change = enum { params, names, topology };
/// What a patch changes. Only `topology` needs a redraw.
pub const Kind = std.EnumSet(Change);

/// Classifies `p` against the cell it was applied to.
pub fn classify(old: *const Cell, p: *const Patched) Kind {
    assert(p.from.len == p.cell.lines.len);
    var k: Kind = .empty;
    if (p.net_renames.len > 0) k.insert(.names);
    if (p.cell.lines.len != old.lines.len) k.insert(.topology);
    if (!samePorts(old.ports, p.cell.ports, p.net_renames)) k.insert(.topology);
    if (!sameLines(old.hints, p.cell.hints)) k.insert(.topology);
    for (p.cell.lines, p.from) |*l, f| {
        const o = &old.lines[
            f orelse {
                k.insert(.topology);
                continue;
            }
        ];
        k.setUnion(lineChange(o, l, p.net_renames));
    }
    return k;
}

/// What changed from `o` to `l`, a line kept across the patch.
fn lineChange(o: *const Line, l: *const Line, rs: []const Pair) Kind {
    assert(o.pins.len > 0);
    var k: Kind = .empty;
    if (!std.mem.eql(u8, o.name, l.name)) k.insert(.names);
    if (!std.mem.eql(u8, o.cellref, l.cellref)) k.insert(.topology);
    if (o.pins.len != l.pins.len) k.insert(.topology);
    for (o.pins) |pin| {
        const now = l.net(pin[0]) orelse "";
        if (!std.mem.eql(u8, renamed(rs, pin[1]), now)) k.insert(.topology);
    }
    if (o.params.len != l.params.len) k.insert(.params);
    for (o.params) |kv| {
        if (!std.mem.eql(u8, l.param(kv[0]) orelse "", kv[1])) k.insert(.params);
    }
    return k;
}

/// Whether two lists of lines are equal.
pub fn sameLines(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

fn renamed(rs: []const Pair, net: []const u8) []const u8 {
    var n = net;
    for (rs) |r| {
        if (std.mem.eql(u8, n, r[0])) n = r[1];
    }
    return n;
}

fn samePorts(old: []const Pair, new: []const Pair, rs: []const Pair) bool {
    if (old.len != new.len) return false;
    for (old, new) |o, n| {
        if (!std.mem.eql(u8, renamed(rs, o[0]), n[0])) return false;
        if (!std.mem.eql(u8, o[1], n[1])) return false;
    }
    // A renamed port renames the cell's pin: the symbol changes.
    for (rs) |r| for (old) |o| if (std.mem.eql(u8, o[0], r[0])) return false;
    return true;
}

test "lines: parse, write, patch, classify" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m1 = (try parse(a, "M1 core:nmos4 d=out g=in s=0 b=0 / w=1u l=1u")).ok;
    var out: Out = .empty;
    try write(a, &m1, &out);
    try t.expectEqualStrings("M1 core:nmos4 d=out g=in s=0 b=0 / w=1u l=1u", out.items);
    try t.expect(std.mem.indexOf(u8, (try parse(a, "M1 d=x")).err, "cell reference") != null);
    const r1 = (try parse(a, "R1 core:res p=vdd n=out / value=10k")).ok;
    const ports = [_]Pair{ .{ "in", "in" }, .{ "out", "out" } };
    const cell: Cell = .{ .ports = &ports, .lines = &.{ m1, r1 } };

    const v1 = (try parse(a, "V1 core:vsource p=in n=0 / value=\"DC 0.9 AC 1\" m=1")).ok;
    try t.expectEqualStrings("DC 0.9 AC 1", v1.params[0][1]);
    out.clearRetainingCapacity();
    try write(a, &v1, &out);
    try t.expectEqualStrings("V1 core:vsource p=in n=0 / value=\"DC 0.9 AC 1\" m=1", out.items);
    try t.expect((try parse(a, "V1 core:vsource p=in n=0 / value=\"DC 1")) == .err);
    try t.expect((try apply(a, &cell, &.{ .rename = &.{"vdd=out"} })) == .err); // a short

    const w2u = "M1 core:nmos4 d=out g=in s=0 b=0 / w=2u l=1u";
    const sizing = (try apply(a, &cell, &.{ .set = &.{w2u} })).ok;
    try t.expect(classify(&cell, &sizing).eql(.initOne(.params)));
    const names = (try apply(a, &cell, &.{ .rename = &.{ "M1=MN", "vdd=VPWR" } })).ok;
    try t.expect(classify(&cell, &names).eql(.initOne(.names)));
    try t.expectEqualStrings("VPWR", names.cell.lines[1].pins[0][1]);
    const r1_in = "R1 core:res p=vdd n=in / value=10k";
    const moved = (try apply(a, &cell, &.{ .set = &.{r1_in} })).ok;
    try t.expect(classify(&cell, &moved).eql(.initOne(.topology)));
    const c1 = "C1 core:cap p=out n=0";
    const added = (try apply(a, &cell, &.{ .set = &.{c1}, .remove = &.{"R1"} })).ok;
    try t.expect(classify(&cell, &added).contains(.topology));
    try t.expectEqual(@as(?u32, null), added.from[1]);
    const port = (try apply(a, &cell, &.{ .rename = &.{"out=OUT"} })).ok;
    try t.expect(classify(&cell, &port).contains(.topology)); // the cell's pin changes
    const gone = (try apply(a, &cell, &.{ .remove = &.{"X9"} })).err;
    try t.expect(std.mem.indexOf(u8, gone, "no such") != null);
}
