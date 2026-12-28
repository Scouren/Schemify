//! Dialect spellings shared by the netlister: identifiers, element names, comment leaders, net
//! texts and the XSPICE respellings lookup. Owns nothing; every function appends to a caller list
//! or borrows its input. Cannot fail except for allocation.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");

/// The netlist dialect.
pub const Dialect = elab.Dialect;
/// A handle into `Elab.names`.
pub const Name = elab.Name;
/// "No row / no definition / unconnected" in `u32` columns.
pub const NONE: u32 = std.math.maxInt(u32);
/// Deepest hierarchy an elaboration builds.
pub const DEPTH_MAX: u32 = 1024;
/// A byte list every writer appends to.
pub const List = std.ArrayList(u8);

/// One net written under another name.
pub const Respelling = struct {
    net: Name,
    /// Never empty.
    text: []const u8,
};

/// Whether `d` is a SPICE-syntax dialect: verbatim names, `*` comments, `.subckt` blocks,
/// case-insensitive names.
pub fn isSpice(d: Dialect) bool {
    assert(@backingInt(d) < @typeInfo(Dialect).@"enum".field_names.len);
    const spice = d != .spectre and d != .verilog;
    assert(spice or d == .spectre or d == .verilog);
    return spice;
}

/// The comment leader: `*` for SPICE dialects, `//` otherwise.
pub fn comment(d: Dialect) []const u8 {
    const c: []const u8 = if (isSpice(d)) "*" else "//";
    assert(c.len >= 1);
    return c;
}

/// Appends `name` as `d` spells an identifier: SPICE verbatim; Spectre puts `\` before every
/// character outside `[A-Za-z0-9_]`; Verilog writes a name outside `[A-Za-z_][A-Za-z0-9_$]*`
/// as an escaped identifier (`\d[3] `).
pub fn pushIdent(a: Allocator, out: *List, name: []const u8, d: Dialect) Allocator.Error!void {
    assert(name.len < std.math.maxInt(u32));
    const start = out.items.len;
    switch (d) {
        .spectre => {
            try out.ensureUnusedCapacity(a, 2 * name.len);
            for (name) |c| {
                // A UTF-8 continuation byte belongs to the character already escaped.
                const plain = std.ascii.isAlphanumeric(c) or c == '_' or (c & 0xC0) == 0x80;
                if (!plain) out.appendAssumeCapacity('\\');
                out.appendAssumeCapacity(c);
            }
        },
        .verilog => if (verilogSimple(name)) {
            try out.appendSlice(a, name);
        } else {
            try out.ensureUnusedCapacity(a, name.len + 2);
            out.appendAssumeCapacity('\\');
            out.appendSliceAssumeCapacity(name);
            out.appendAssumeCapacity(' ');
        },
        else => try out.appendSlice(a, name),
    }
    assert(out.items.len >= start + name.len);
}

fn verilogSimple(name: []const u8) bool {
    assert(name.len < std.math.maxInt(u32));
    if (name.len == 0) return false;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) return false;
    }
    assert(name.len > 0);
    return true;
}

/// Appends a net: `?` (an unconnected pin) as is, any other name as an identifier.
pub fn pushNet(a: Allocator, out: *List, net: []const u8, d: Dialect) Allocator.Error!void {
    assert(net.len < std.math.maxInt(u32));
    const start = out.items.len;
    if (std.mem.eql(u8, net, "?")) {
        try out.append(a, '?');
    } else {
        try pushIdent(a, out, net, d);
    }
    assert(out.items.len >= start + net.len);
}

/// Appends the element name instance `name` is written with: SPICE dialects add the
/// subcircuit letter `X` unless the name starts with it (ASCII case-insensitively); Spectre
/// and Verilog escape the name.
pub fn pushElementName(a: Allocator, out: *List, name: []const u8, d: Dialect) !void {
    assert(name.len < std.math.maxInt(u32));
    const start = out.items.len;
    if (!isSpice(d)) return pushIdent(a, out, name, d);
    if (name.len == 0 or std.ascii.toUpper(name[0]) != 'X') try out.append(a, 'X');
    try out.appendSlice(a, name);
    assert(out.items.len >= start + name.len);
}

/// Rust `u8::is_ascii_whitespace`: space, `\t`, `\n`, form feed, `\r` (not `\x0B`).
fn isAsciiSpace(c: u8) bool {
    assert(@sizeOf(@TypeOf(c)) == 1);
    const ws = c == ' ' or c == '\t' or c == '\n' or c == 0x0C or c == '\r';
    assert(!ws or c <= ' ');
    return ws;
}

/// The element name of a written element line, its sort key: the first ASCII-whitespace
/// token, the second for Verilog (`<module> <instance> (…);`); empty for a blank line.
pub fn elementName(line: []const u8, d: Dialect) []const u8 {
    var skip: u32 = @intFromBool(d == .verilog);
    var i: usize = 0;
    // Bounded: each pass consumes one token, and the line ends the loop.
    while (true) {
        assert(i <= line.len);
        while (i < line.len and isAsciiSpace(line[i])) i += 1;
        if (i == line.len) return "";
        const start = i;
        while (i < line.len and !isAsciiSpace(line[i])) i += 1;
        if (skip == 0) {
            assert(i > start);
            return line[start..i];
        }
        skip -= 1;
    }
}

/// The text of net `net`; `?` for an unconnected bit (`NONE`).
pub fn netText(e: *const elab.Elab, net: Name) []const u8 {
    assert(e.names.len() <= elab.names.NAMES_MAX);
    if (net == NONE) return "?";
    const t = e.names.get(net);
    assert(net < e.names.len());
    return t;
}

/// The emitted text of `net` under `respellings`.
pub fn spelled(e: *const elab.Elab, respellings: []const Respelling, net: Name) []const u8 {
    assert(respellings.len < NONE);
    const i = std.sort.binarySearch(Respelling, respellings, net, cmpNet) orelse
        return netText(e, net);
    assert(respellings[i].text.len > 0);
    return respellings[i].text;
}

fn cmpNet(net: Name, r: Respelling) std.math.Order {
    return std.math.order(net, r.net);
}

/// Bytewise `x < y`, for `std.mem.sort` of texts.
pub fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// Handle order, for `std.sort.binarySearch` of names.
pub fn orderName(x: Name, y: Name) std.math.Order {
    return std.math.order(x, y);
}

test "identifiers and element names spell as SpiceRack's" {
    const t = std.testing;
    var s: List = .empty;
    defer s.deinit(t.allocator);
    for ([_][]const u8{ "X1", "x2", "M1" }) |n| {
        try pushElementName(t.allocator, &s, n, .ngspice);
        try s.append(t.allocator, ' ');
    }
    try t.expectEqualStrings("X1 x2 XM1 ", s.items);
    try t.expectEqualStrings("XM1", elementName("XM1 a b", .cdl));
    try t.expectEqualStrings("u1", elementName("  inv u1 (.a(x));", .verilog));
    try t.expectEqualStrings("", elementName("", .ngspice));
    const cases = [_]struct { []const u8, Dialect, []const u8 }{
        .{ "a[0]", .cdl, "a[0]" },
        .{ "a[0]", .spectre, "a\\[0\\]" },
        .{ "_x$1", .verilog, "_x$1" },
        .{ "1a", .verilog, "\\1a " },
        .{ "", .verilog, "\\ " },
    };
    for (cases) |c| {
        s.clearRetainingCapacity();
        try s.append(t.allocator, '>');
        try pushIdent(t.allocator, &s, c[0], c[1]);
        try t.expectEqualStrings(c[2], s.items[1..]);
    }
}
