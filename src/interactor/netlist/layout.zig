//! The deck writer: a `Deck` in, its text in the dialect's xschem layout out, byte for byte. The IR
//! components and instances are never used by the netlister (every row is a packed line), so only
//! packed `Lines` are ported.
//!
//! Order: title, globals, top params, setup, the top block (wrapped for CDL and Verilog),
//! bench code, each definition wrapped, Verilog-A loads, models, bodies, end. A block's
//! elements are sorted stably by element name (first token, the second for Verilog); a
//! multi-line element is one unit. Owns nothing past the call; never fails but for memory.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const Dialect = dialect.Dialect;
const List = dialect.List;
const pushIdent = dialect.pushIdent;

/// Element lines packed in one buffer: line `i` is `text[ends[i - 1]..ends[i]]`. A line may
/// end in a newline (a multi-line element) and is written with one if it does not.
pub const Lines = struct {
    text: List = .empty,
    /// End offset of each line in `text`, ascending.
    ends: std.ArrayList(u32) = .empty,
    /// The producer read every element name and found them in order.
    sorted: bool = false,

    /// Ends the line written into `text` since the last end.
    pub fn endLine(l: *Lines, a: Allocator) Allocator.Error!void {
        assert(l.text.items.len < std.math.maxInt(u32)); // lines below 4 GiB
        const end: u32 = @intCast(l.text.items.len);
        if (l.ends.items.len > 0) assert(l.ends.items[l.ends.items.len - 1] <= end);
        try l.ends.append(a, end);
    }

    /// Appends `line` as one line.
    pub fn push(l: *Lines, a: Allocator, line: []const u8) Allocator.Error!void {
        assert(l.text.items.len + line.len < std.math.maxInt(u32));
        const n = l.ends.items.len;
        try l.text.appendSlice(a, line);
        try l.endLine(a);
        assert(l.ends.items.len == n + 1);
    }

    /// Number of lines.
    pub fn len(l: *const Lines) usize {
        assert(l.ends.items.len == 0 or l.ends.items[l.ends.items.len - 1] <= l.text.items.len);
        assert(l.ends.items.len <= l.text.items.len + l.ends.items.len);
        return l.ends.items.len;
    }

    /// Line `i`.
    pub fn get(l: *const Lines, i: usize) []const u8 {
        assert(l.ends.items[i] <= l.text.items.len);
        assert(i < l.ends.items.len);
        const from: usize = if (i == 0) 0 else l.ends.items[i - 1];
        return l.text.items[from..l.ends.items[i]];
    }
};

/// A port's direction (CDL `*.PININFO`, Verilog declarations).
pub const PortDir = enum(u8) { input, output, inout };
/// One port of a block.
pub const Port = struct { name: []const u8, dir: PortDir };
/// One `name=value` (top params, CDL tuples).
pub const Param = struct { name: []const u8, value: []const u8 };
/// One corner line: `.lib <path> <section>`, `.include <path>`, `.temp <path>`.
pub const SetupLine = struct {
    kind: elab.tables.CornerLine,
    path: []const u8,
    section: []const u8,
};
/// One `.model <name> <kind> [simulation=<sim>]` line.
pub const Model = struct {
    name: []const u8,
    kind: []const u8,
    simulation: ?[]const u8 = null,
    /// The model of a Verilog leaf (the builder script's `verilog` call carries it).
    verilog: bool = false,
};

/// One block: the top (unwrapped but for CDL and Verilog) or a definition.
pub const Block = struct {
    name: []const u8 = "",
    ports: []const Port = &.{},
    /// The top's params (bench vars, or CDL's tuple); a definition's CDL tuple.
    params: []const Param = &.{},
    /// The cell's own code lines, after the elements.
    raw: []const []const u8 = &.{},
    lines: Lines = .{},
    /// Per line, the elab instance row it renders (the builder script reads rows on their
    /// default template from elab, not from the text).
    rows: []const u32 = &.{},
    /// Verilog `wire`s.
    nets: []const []const u8 = &.{},
};

/// Everything one deck writes.
pub const Deck = struct {
    title: []const u8,
    globals: []const []const u8 = &.{},
    setup: []const SetupLine = &.{},
    /// Bench code lines, after the top block.
    code: []const []const u8 = &.{},
    top: Block = .{},
    defs: []const Block = &.{},
    /// `<stem>.va` per Verilog-A source.
    osdi_loads: []const []const u8 = &.{},
    models: []const Model = &.{},
    /// Once-only text blocks, each ending in a newline.
    bodies: []const []const u8 = &.{},
    /// How many of `bodies` lead as espice `.verilog` loads (the script's `verilog` calls).
    verilog_loads: u32 = 0,
};

/// Appends the deck text of `deck` in `d` to `out` (`\n` line ends, ending in a newline).
/// `scratch` holds the copy of a block whose elements must be re-sorted.
pub fn write(
    gpa: Allocator,
    scratch: Allocator,
    deck: *const Deck,
    d: Dialect,
    out: *List,
) Allocator.Error!void {
    assert(deck.title.len > 0);
    const start = out.items.len;
    try header(gpa, out, deck.title, d);
    try globals(gpa, out, deck.globals, d);
    try params(gpa, out, deck.top.params, d);
    try setup(gpa, out, deck.setup, d);
    try block(gpa, scratch, out, &deck.top, d, d == .cdl or d == .verilog);
    for (deck.code) |l| try writeLine(gpa, out, l);
    for (deck.defs) |*b| try block(gpa, scratch, out, b, d, true);
    try loads(gpa, out, deck.osdi_loads, d);
    for (deck.models) |m| try model(gpa, out, m, d);
    for (deck.bodies) |b| {
        assert(b.len == 0 or b[b.len - 1] == '\n');
        if (d == .spectre) try out.appendSlice(gpa, "simulator lang=spice\n");
        try out.appendSlice(gpa, b);
        if (d == .spectre) try out.appendSlice(gpa, "simulator lang=spectre\n");
    }
    try out.appendSlice(gpa, switch (d) {
        .cdl => ".END\n",
        .spectre, .verilog => "",
        else => ".end\n",
    });
    assert(out.items.len > start);
    assert(out.items[out.items.len - 1] == '\n');
}

fn writeLine(gpa: Allocator, out: *List, l: []const u8) !void {
    const n = out.items.len;
    try out.appendSlice(gpa, l);
    try out.append(gpa, '\n');
    assert(out.items.len == n + l.len + 1);
}

fn header(gpa: Allocator, out: *List, title: []const u8, d: Dialect) !void {
    assert(out.items.len == 0 or out.items[out.items.len - 1] == '\n');
    try out.appendSlice(gpa, dialect.comment(d));
    try out.append(gpa, ' ');
    try writeLine(gpa, out, title);
    switch (d) {
        .spectre => try out.appendSlice(gpa, "simulator lang=spectre\n"),
        // LTspice compresses waveforms unless told otherwise; a deck read back keeps all.
        .ltspice => try out.appendSlice(gpa, ".options plotwinsize=0 numdgt=15\n"),
        else => {},
    }
    assert(out.items[out.items.len - 1] == '\n');
}

/// One `.global` line of every global but `0` (Spectre lists `0` too); none for Verilog.
fn globals(gpa: Allocator, out: *List, names: []const []const u8, d: Dialect) !void {
    assert(out.items.len > 0);
    const word: []const u8 = switch (d) {
        .cdl => ".GLOBAL",
        .spectre => "global",
        .verilog => return,
        else => ".global",
    };
    const n = out.items.len;
    for (names) |g| {
        if (d != .spectre and std.mem.eql(u8, g, "0")) continue;
        if (out.items.len == n) try out.appendSlice(gpa, word);
        try out.append(gpa, ' ');
        try pushIdent(gpa, out, g, d);
    }
    if (out.items.len > n) try out.append(gpa, '\n');
    assert(out.items.len == n or out.items[out.items.len - 1] == '\n');
}

/// `.param k=v` lines, one Spectre `parameters` line; none for CDL and Verilog.
fn params(gpa: Allocator, out: *List, ps: []const Param, d: Dialect) !void {
    assert(out.items.len > 0);
    if (d == .cdl or d == .verilog) return;
    const n = out.items.len;
    for (ps, 0..) |p, i| {
        if (d == .spectre) {
            try out.appendSlice(gpa, if (i == 0) "parameters " else " ");
        } else {
            try out.appendSlice(gpa, ".param ");
        }
        try out.appendSlice(gpa, p.name);
        try out.append(gpa, '=');
        try out.appendSlice(gpa, p.value);
        if (d != .spectre) try out.append(gpa, '\n');
    }
    if (d == .spectre and ps.len > 0) try out.append(gpa, '\n');
    assert(out.items.len >= n);
}

fn setup(gpa: Allocator, out: *List, lines: []const SetupLine, d: Dialect) !void {
    assert(out.items.len > 0);
    if (d == .cdl or d == .verilog) return;
    // HSPICE quotes paths: `.lib 'file' section`.
    const q: []const u8 = if (d == .hspice) "'" else "";
    for (lines) |l| {
        const parts: [5][]const u8 = if (d == .spectre) switch (l.kind) {
            .lib => .{ "include \"", l.path, "\" section=", l.section, "" },
            .include => .{ "include \"", l.path, "\"", "", "" },
            .temp => .{ "corner_temp options temp=", l.path, "", "", "" },
        } else switch (l.kind) {
            .lib => .{ ".lib ", q, l.path, q, "" },
            .include => .{ ".include ", q, l.path, q, "" },
            .temp => .{ if (d == .xyce) ".options device temp=" else ".temp ", l.path, "", "", "" },
        };
        for (parts) |p| try out.appendSlice(gpa, p);
        if (d != .spectre and l.kind == .lib) {
            try out.append(gpa, ' ');
            try out.appendSlice(gpa, l.section);
        }
        try out.append(gpa, '\n');
    }
    assert(out.items.len == 0 or out.items[out.items.len - 1] == '\n');
}

/// One element written into `out[start..end]`, newline included.
const Span = struct { start: usize, end: usize };

/// A block: its opening (when `wrap`), its elements sorted by element name, its raw lines,
/// its closing.
fn block(
    gpa: Allocator,
    scratch: Allocator,
    out: *List,
    b: *const Block,
    d: Dialect,
    wrap: bool,
) !void {
    assert(out.items.len > 0);
    if (wrap) try open(gpa, out, b, d);
    const indent: []const u8 = if (d == .verilog) "  " else "";
    const seg = out.items.len;
    const n = b.lines.len();
    const spans = try scratch.alloc(Span, n);
    var kept: usize = 0;
    var sorted = true;
    var prev: []const u8 = "";
    try out.ensureUnusedCapacity(gpa, b.lines.text.items.len + n * (indent.len + 1));
    for (0..n) |i| {
        const start = out.items.len;
        out.appendSliceAssumeCapacity(indent);
        out.appendSliceAssumeCapacity(b.lines.get(i));
        if (out.items.len == start + indent.len) {
            out.shrinkRetainingCapacity(start); // nothing to write
            continue;
        }
        if (out.items[out.items.len - 1] != '\n') out.appendAssumeCapacity('\n');
        const name = dialect.elementName(out.items[start..], d);
        sorted = sorted and (kept == 0 or std.mem.order(u8, prev, name) != .gt);
        prev = name;
        spans[kept] = .{ .start = start, .end = out.items.len };
        kept += 1;
    }
    if (!sorted) try sortSpans(scratch, out, seg, spans[0..kept], d);
    for (b.raw) |l| try writeLine(gpa, out, l);
    if (!wrap) return;
    try out.appendSlice(gpa, switch (d) {
        .cdl => ".ENDS ",
        .spectre => "ends ",
        .verilog => "endmodule",
        else => ".ends ",
    });
    if (d != .verilog) try pushIdent(gpa, out, b.name, d);
    try out.append(gpa, '\n');
    assert(out.items[out.items.len - 1] == '\n');
}

const Keyed = struct { name: []const u8, i: u32 };

fn keyLess(_: void, x: Keyed, y: Keyed) bool {
    return switch (std.mem.order(u8, x.name, y.name)) {
        .lt => true,
        .gt => false,
        .eq => x.i < y.i,
    };
}

/// Reorders the elements written since `seg` by (element name, index): a stable sort.
fn sortSpans(scratch: Allocator, out: *List, seg: usize, spans: []const Span, d: Dialect) !void {
    assert(spans.len > 0);
    assert(spans[0].start == seg);
    assert(spans[spans.len - 1].end == out.items.len);
    // ponytail: the out-of-order case copies the block's text once; fine while templates
    // that reorder names are rare.
    const text = try scratch.dupe(u8, out.items[seg..]);
    const order = try scratch.alloc(Keyed, spans.len);
    for (spans, 0..) |s, i| {
        const el = text[s.start - seg .. s.end - seg];
        order[i] = .{ .name = dialect.elementName(el, d), .i = @intCast(i) };
    }
    std.mem.sort(Keyed, order, {}, keyLess);
    out.shrinkRetainingCapacity(seg);
    for (order) |o| {
        const s = spans[o.i];
        out.appendSliceAssumeCapacity(text[s.start - seg .. s.end - seg]);
    }
    assert(out.items.len == seg + text.len);
}

fn dirIndex(p: Port) usize {
    assert(p.name.len < std.math.maxInt(u32));
    const k: usize = @backingInt(p.dir);
    assert(k < 3);
    return k;
}

fn open(gpa: Allocator, out: *List, b: *const Block, d: Dialect) !void {
    assert(out.items.len > 0);
    const opener: []const u8, const sep: []const u8, const close: []const u8 = switch (d) {
        .cdl => .{ ".SUBCKT ", " ", "" },
        .spectre => .{ "subckt ", " ", ")" },
        .verilog => .{ "module ", ", ", ");" },
        else => .{ ".subckt ", " ", "" },
    };
    try out.appendSlice(gpa, opener);
    try pushIdent(gpa, out, b.name, d);
    if (close.len > 0) try out.appendSlice(gpa, " (");
    for (b.ports, 0..) |p, i| {
        if (i > 0 or close.len == 0) try out.appendSlice(gpa, sep);
        try pushIdent(gpa, out, p.name, d);
    }
    // CDL has no `.param`: a definition's parameters are its `.SUBCKT` line's.
    if (d == .cdl) for (b.params) |p| {
        try out.append(gpa, ' ');
        try out.appendSlice(gpa, p.name);
        try out.append(gpa, '=');
        try out.appendSlice(gpa, p.value);
    };
    try out.appendSlice(gpa, close);
    try out.append(gpa, '\n');
    if (d == .cdl and b.ports.len > 0) {
        try out.appendSlice(gpa, "*.PININFO");
        for (b.ports) |p| {
            try out.append(gpa, ' ');
            try out.appendSlice(gpa, p.name);
            try out.appendSlice(gpa, ([_][]const u8{ ":I", ":O", ":B" })[dirIndex(p)]);
        }
        try out.append(gpa, '\n');
    }
    if (d == .verilog) {
        const dirs = [_][]const u8{ "  input ", "  output ", "  inout " };
        for (b.ports) |p| {
            try out.appendSlice(gpa, dirs[dirIndex(p)]);
            try pushIdent(gpa, out, p.name, d);
            try out.appendSlice(gpa, ";\n");
        }
        for (b.nets) |n| {
            try out.appendSlice(gpa, "  wire ");
            try pushIdent(gpa, out, n, d);
            try out.appendSlice(gpa, ";\n");
        }
    }
    assert(out.items[out.items.len - 1] == '\n');
}

/// One load per Verilog-A source (`<stem>.va`): ngspice the compiled OSDI, ESPice and HSPICE
/// the source (`.hdl`), Spectre `ahdl_include`; a comment where none loads it.
fn loads(gpa: Allocator, out: *List, osdi: []const []const u8, d: Dialect) !void {
    assert(out.items.len > 0);
    for (osdi) |l| {
        const stem = if (std.mem.lastIndexOfScalar(u8, l, '.')) |i| l[0..i] else l;
        const parts: [3][]const u8 = switch (d) {
            .ngspice => .{ ".control\npre_osdi ", stem, ".osdi\n.endc\n" },
            .espice, .hspice => .{ ".hdl \"", l, "\"\n" },
            .spectre => .{ "ahdl_include \"", l, "\"\n" },
            else => .{ dialect.comment(d), " error: ", d.asStr() },
        };
        for (parts) |p| try out.appendSlice(gpa, p);
        switch (d) {
            .ngspice, .espice, .hspice, .spectre => {},
            else => {
                try out.appendSlice(gpa, " loads no Verilog-A (");
                try out.appendSlice(gpa, l);
                try out.appendSlice(gpa, ")\n");
            },
        }
        assert(out.items[out.items.len - 1] == '\n');
    }
}

fn model(gpa: Allocator, out: *List, m: Model, d: Dialect) !void {
    assert(m.name.len > 0);
    try out.appendSlice(gpa, if (dialect.isSpice(d)) ".model " else "model ");
    try out.appendSlice(gpa, m.name);
    try out.append(gpa, ' ');
    try out.appendSlice(gpa, m.kind);
    if (m.simulation) |s| {
        try out.appendSlice(gpa, " simulation=");
        try out.appendSlice(gpa, s);
    }
    try out.append(gpa, '\n');
    assert(out.items[out.items.len - 1] == '\n');
}
