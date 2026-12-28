//! The extracted netlist's pure half: logical lines, the `.subckt` scan with the devices it needs,
//! the subckt pick, the pin/port match, the impl plan and the `$` escape. Results live in the
//! caller's arena. ponytail: whitespace is ASCII; netlists are ASCII.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const ws = &std.ascii.whitespace;

/// One logical line: its first physical line's byte offset and number, `+` lines joined.
pub const Logical = struct { at: u32, line: u32, text: []const u8 };

/// A `.subckt` as written: name, byte offset of its line, line number.
pub const Subckt = struct { name: []const u8, at: u32, line: u32 };

/// The scan: subckts in file order, and the called names no line defines (sorted, lower).
pub const Scan = struct { subckts: []const Subckt, needs: []const []const u8 };

/// A value or the refusal text.
pub fn Res(comptime T: type) type {
    comptime assert(@sizeOf(T) > 0);
    return union(enum) { ok: T, err: []const u8 };
}

/// The logical lines of `text`: cut at the first `;` or `$`, trimmed; empty and `*` lines
/// skipped; a `+` line joins the one before with a space.
pub fn logical(a: Allocator, text: []const u8) Allocator.Error![]Logical {
    assert(text.len < std.math.maxInt(u32));
    var out: std.ArrayList(Logical) = .empty;
    // The last line's text while `+` lines grow it: copied into `out` once, when it is whole.
    var buf: std.ArrayList(u8) = .empty;
    var joining = false;
    var at: usize = 0;
    var k: u32 = 0;
    while (at < text.len) : (k += 1) {
        const nl = std.mem.indexOfScalarPos(u8, text, at, '\n');
        const raw = text[at..if (nl) |i| i + 1 else text.len];
        const start = at;
        at += raw.len;
        var line = std.mem.trimStart(u8, raw, ws);
        const cut = std.mem.indexOfAny(u8, line, ";$") orelse line.len;
        line = std.mem.trimEnd(u8, line[0..cut], ws);
        if (line.len == 0 or line[0] == '*') continue;
        if (line[0] == '+' and out.items.len > 0) {
            if (!joining) {
                buf.clearRetainingCapacity();
                try buf.appendSlice(a, out.items[out.items.len - 1].text);
                joining = true;
            }
            try buf.append(a, ' ');
            try buf.appendSlice(a, line[1..]);
        } else {
            if (joining) try finishJoin(a, &out, buf.items);
            joining = false;
            try out.append(a, .{ .at = @intCast(start), .line = k + 1, .text = line });
        }
    }
    if (joining) try finishJoin(a, &out, buf.items);
    assert(at == text.len);
    return out.items;
}

fn finishJoin(a: Allocator, out: *std.ArrayList(Logical), joined: []const u8) Allocator.Error!void {
    assert(out.items.len > 0);
    out.items[out.items.len - 1].text = try a.dupe(u8, joined);
}

fn lower(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    assert(s.len > 0);
    const l = try std.ascii.allocLowerString(a, s);
    assert(l.len == s.len);
    return l;
}

const Set = std.StringArrayHashMapUnmanaged(void);

/// Reads the `.subckt`s and the device calls of an extracted netlist; refuses what would
/// leak into the bench's top level.
pub fn scan(a: Allocator, text: []const u8) Allocator.Error!Res(Scan) {
    assert(text.len < std.math.maxInt(u32));
    var subckts: std.ArrayList(Subckt) = .empty;
    var defined: Set = .empty;
    var calls: Set = .empty;
    var open: std.ArrayList(u32) = .empty;
    for (try logical(a, text)) |l| {
        var words = std.mem.tokenizeAny(u8, l.text, ws);
        const first = words.next().?;
        const word = try lower(a, first);
        if (std.mem.eql(u8, word, ".subckt")) {
            const name = words.next() orelse return fail(
                a,
                "line {d}: .subckt without a name",
                .{l.line},
            );
            try defined.put(a, try lower(a, name), {});
            try subckts.append(a, .{ .name = name, .at = l.at, .line = l.line });
            try open.append(a, l.line);
        } else if (std.mem.eql(u8, word, ".ends")) {
            if (open.pop() == null) return fail(a, "line {d}: .ends without .subckt", .{l.line});
        } else if (std.mem.eql(u8, word, ".end")) {
            return fail(a, "line {d}: .end would end the bench's netlist", .{l.line});
        } else if (std.mem.eql(u8, word, ".model")) {
            if (words.next()) |m| try defined.put(a, try lower(a, m), {});
        } else if (first[0] == '.') {} else if (open.items.len == 0) {
            return fail(a, "line {d}: `{s}` is outside every .subckt, so it would join the " ++
                "bench's top level", .{ l.line, first });
        } else if (word[0] == 'x') {
            // ponytail: X and M calls only.
            var last: ?[]const u8 = null;
            while (words.next()) |w| if (std.mem.indexOfScalar(u8, w, '=') == null) {
                last = w;
            };
            if (last) |m| try calls.put(a, try lower(a, m), {});
        } else if (word[0] == 'm') {
            var m: ?[]const u8 = null;
            for (0..5) |_| m = words.next();
            if (m) |w| {
                const plain = std.mem.indexOfScalar(u8, w, '=') == null;
                if (plain) try calls.put(a, try lower(a, w), {});
            }
        }
    }
    if (open.items.len > 0) {
        return fail(a, "line {d}: .subckt without .ends", .{open.items[open.items.len - 1]});
    }
    var needs: std.ArrayList([]const u8) = .empty;
    for (calls.keys()) |c| if (!defined.contains(c)) try needs.append(a, c);
    std.mem.sortUnstable([]const u8, needs.items, {}, lessBytes);
    assert(needs.items.len <= calls.count());
    return .{ .ok = .{ .subckts = subckts.items, .needs = needs.items } };
}

fn lessBytes(_: void, x: []const u8, y: []const u8) bool {
    assert(y.len < 1 << 16);
    assert(x.ptr != y.ptr or x.len == y.len);
    return std.mem.order(u8, x, y) == .lt;
}

fn fail(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Res(Scan) {
    assert(f.len > 0);
    const t = try std.fmt.allocPrint(a, f, args);
    assert(t.len > 0);
    return .{ .err = t };
}

/// The `.subckt` named `want` (ASCII case-insensitively), else the refusal.
pub fn pick(a: Allocator, s: Scan, want: []const u8) Allocator.Error!Res(Subckt) {
    assert(s.subckts.len < 1 << 20);
    assert(want.len > 0);
    var hits: std.ArrayList(Subckt) = .empty;
    for (s.subckts) |d| if (std.ascii.eqlIgnoreCase(d.name, want)) try hits.append(a, d);
    if (hits.items.len == 1) return .{ .ok = hits.items[0] };
    if (s.subckts.len == 0) return .{ .err = "no .subckt" };
    var list: std.ArrayList(u8) = .empty;
    if (hits.items.len == 0) {
        for (s.subckts, 0..) |d, i| {
            try list.print(a, "{s}{s}", .{ if (i > 0) ", " else "", d.name });
        }
        const f = "no .subckt {s} (it defines {s}; name one with --subckt)";
        return .{ .err = try std.fmt.allocPrint(a, f, .{ want, list.items }) };
    }
    for (hits.items, 0..) |d, i| try list.print(a, "{s}{d}", .{ if (i > 0) ", " else "", d.line });
    assert(hits.items.len > 1);
    return .{ .err = try std.fmt.allocPrint(a, ".subckt {s} is defined {d} times (lines {s})", .{
        want, hits.items.len, list.items,
    }) };
}

/// Null when `ports` names `pins` up to case, else what is wrong (`missing …; extra …`).
pub fn matchPorts(
    a: Allocator,
    pins: []const []const u8,
    ports: []const []const u8,
) Allocator.Error!?[]const u8 {
    assert(pins.len < 1 << 16);
    assert(ports.len < 1 << 16);
    const sides = [_]struct {
        []const u8,
        []const []const u8,
    }{
        .{ "pins", pins },
        .{
            "ports",
            ports,
        },
    };
    var keys: [2]Set = .{ .empty, .empty };
    for (sides, &keys) |side, *set| {
        var sorted: std.ArrayList([]const u8) = .empty;
        for (side[1]) |n| try sorted.append(a, try std.ascii.allocLowerString(a, n));
        std.mem.sortUnstable([]const u8, sorted.items, {}, lessBytes);
        for (sorted.items, 0..) |k, i| {
            if (i > 0 and std.mem.eql(u8, sorted.items[i - 1], k)) {
                return try std.fmt.allocPrint(a, "two {s} named {s} up to case", .{ side[0], k });
            }
            try set.put(a, k, {});
        }
    }
    var why: std.ArrayList(u8) = .empty;
    for ([_]struct { []const u8, []const []const u8, *Set }{
        .{ "missing", pins, &keys[1] },
        .{ "extra", ports, &keys[0] },
    }) |part| {
        var first = true;
        for (part[1]) |n| {
            if (part[2].contains(try std.ascii.allocLowerString(a, n))) continue;
            if (first) try why.print(
                a,
                "{s}{s}",
                .{
                    if (why.items.len > 0) "; " else "",
                    part[0],
                },
            );
            try why.print(a, " {s}", .{n});
            first = false;
        }
    }
    if (why.items.len == 0) {
        assert(pins.len == ports.len);
        return null;
    }
    return why.items;
}

/// `plan`'s inputs: the cell `stem`, the impl name, the cell's `pins`, the subckt `pname`
/// with its `ports`, the names the text defines, the extracted text.
const PlanIn = struct {
    stem: []const u8,
    imp: []const u8,
    pins: []const []const u8,
    ports: []const []const u8,
    pname: []const u8,
    defined: []const []const u8,
    text: []const u8,
};

/// What `plan` decided: an optional `format spice` template, the body lines, the wrapper.
pub const Plan = struct { format: ?[]const u8, body: []const []const u8, wrapper: ?[]const u8 };

/// Plans the impl of cell `stem` for the extracted `text`, whose `.subckt pname` declares
/// `ports` (checked against `pins` by `matchPorts`): as is when in pin order and named after
/// the cell, else behind a wrapper `.subckt` in pin order (the text is never edited).
pub fn plan(a: Allocator, in: PlanIn) Allocator.Error!Plan {
    assert(in.pins.len == in.ports.len);
    const verbatim = try lines(a, in.text);
    for (verbatim) |*l| l.* = try escape(a, l.*);
    var in_order = true;
    for (in.pins, in.ports) |x, y| in_order = in_order and std.ascii.eqlIgnoreCase(x, y);
    if (in_order and std.ascii.eqlIgnoreCase(in.pname, in.stem)) {
        return .{ .format = null, .body = verbatim, .wrapper = null };
    }
    var name: []const u8 = in.stem;
    if (taken(in.defined, name)) {
        name = try std.fmt.allocPrint(a, "{s}__{s}", .{ in.stem, in.imp });
        // Bounded: each pass skips one name the text defines.
        for (0..in.defined.len + 1) |_| {
            if (!taken(in.defined, name)) break;
            name = try std.fmt.allocPrint(a, "{s}_", .{name});
        }
    }
    assert(!taken(in.defined, name));
    const call = try a.alloc([]const u8, in.ports.len);
    for (in.ports, call) |port, *c| {
        c.* = for (in.pins) |p| {
            if (std.ascii.eqlIgnoreCase(p, port)) break p;
        } else unreachable; // matched by matchPorts
    }
    var body: std.ArrayList([]const u8) = .empty;
    const joined = try std.mem.join(a, " ", in.pins);
    try body.append(a, try std.fmt.allocPrint(a, "* schemify annotate: {s}'s pins in pin order, " ++
        "onto .subckt {s}", .{ in.stem, in.pname }));
    try body.append(a, try std.fmt.allocPrint(a, ".subckt {s} {s}", .{ name, joined }));
    try body.append(
        a,
        try std.fmt.allocPrint(
            a,
            "X1 {s} {s}",
            .{
                try std.mem.join(a, " ", call),
                in.pname,
            },
        ),
    );
    try body.append(a, try std.fmt.allocPrint(a, ".ends {s}", .{name}));
    try body.appendSlice(a, verbatim);
    const same = std.mem.eql(u8, name, in.stem);
    const format = if (same) null else try std.fmt.allocPrint(a, "X{{name}} {{pins}} {s}", .{name});
    return .{ .format = format, .body = body.items, .wrapper = name };
}

/// Rust's `str::lines`: split at `\n`, a `\r` dropped only before one, no final empty line.
pub fn lines(a: Allocator, text: []const u8) Allocator.Error![][]const u8 {
    assert(text.len < std.math.maxInt(u32));
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const last = it.index == null;
        if (last and l.len == 0) break;
        const cut = if (!last and l.len > 0 and l[l.len - 1] == '\r') l[0 .. l.len - 1] else l;
        try out.append(a, cut);
    }
    assert(out.items.len <= text.len + 1);
    return out.items;
}

fn taken(defined: []const []const u8, n: []const u8) bool {
    assert(defined.len < 1 << 16);
    assert(n.len > 0);
    for (defined) |d| if (std.ascii.eqlIgnoreCase(d, n)) return true;
    return false;
}

/// `line` with each `$` before `$` or `{` doubled, so `${NAME}` expansion keeps the text.
pub fn escape(a: Allocator, line: []const u8) Allocator.Error![]const u8 {
    assert(line.len < std.math.maxInt(u32));
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, line.len);
    for (line, 0..) |c, i| {
        try out.append(a, c);
        if (c == '$' and i + 1 < line.len and (line[i + 1] == '$' or line[i + 1] == '{')) {
            try out.append(a, '$');
        }
    }
    assert(out.items.len >= line.len);
    return out.items;
}
