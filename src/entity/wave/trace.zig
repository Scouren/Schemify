//! Trace rows and their evaluation: source text in, the column a trace draws out (a borrowed raw
//! column, evaluated values, a bus's integer values, or values on the trace's own axis), or a
//! measurement's text. `Traces` is a fixed-capacity SoA table (`max_traces` rows, legend order);
//! every column has one entry per row, and `push`/`retain` are the only resizes. Evaluated columns
//! and sources are owned by the table (`gpa`); messages and value texts go to the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr/expr.zig");
const text = @import("../text/text.zig");
const pane = @import("pane.zig");
const plot_mod = @import("plot.zig");
const calc = @import("calc.zig");
const si = @import("si.zig");
const request = @import("request.zig");

const Allocator = std.mem.Allocator;
const RawPlot = plot_mod.RawPlot;
const Step = plot_mod.Step;
const Refusal = request.Refusal;
const max_traces = pane.max_traces;

/// Where a trace's displayed y values live.
const TraceY = union(enum) {
    /// A real raw column of the dataset, borrowed (plain `v(x)` / `i(x)` traces).
    raw: u32,
    /// Evaluated values (a complex result's magnitude, 0/1 of a comparison, a bus's value).
    owned: []f64,
};

/// A trace's own x axis (`fft` bins, per-step results), not the dataset's scale.
const OwnAxis = struct { x: []f64, steps: []Step };

/// One trace's evaluation over its dataset.
pub const Eval = struct {
    y: TraceY,
    /// Null on the dataset's scale.
    axis: ?OwnAxis,
    /// The magnitude of a complex result.
    complex: bool,
    /// Bus width `1..=max_bus_bits`; 0 for a single-signal trace.
    bits: u8,

    /// Frees the owned columns.
    pub fn deinit(e: *Eval, gpa: Allocator) void {
        assert(e.bits <= pane.max_bus_bits);
        if (e.y == .owned) gpa.free(e.y.owned);
        if (e.axis) |a| {
            gpa.free(a.x);
            gpa.free(a.steps);
        }
        e.* = undefined;
    }
};

/// What a source evaluates to.
pub const Evaluated = union(enum) {
    /// A column to draw (owned by the caller now).
    trace: Eval,
    /// Measurement text `src = value`, in the arena.
    value: []const u8,
    refused: Refusal,
};

/// The trace rows.
pub const Traces = struct {
    len: u8 = 0,
    /// Expression text as typed (owned).
    src: [max_traces][]const u8 = undefined,
    eval: [max_traces]Eval = undefined,
    /// RGBA8.
    color: [max_traces]u32 = undefined,
    dataset: [max_traces]u8 = undefined,
    pane: [max_traces]u8 = undefined,
    style: [max_traces]pane.LineStyle = undefined,

    /// A new row's fields besides its evaluation.
    pub const Row = struct { src: []const u8, dataset: u8, pane: u8, color: u32 };

    /// Appends a thin row, copying `row.src` and taking `e`. Asserts capacity (callers
    /// refuse first). On `OutOfMemory` `e` is still the caller's.
    pub fn push(t: *Traces, gpa: Allocator, row: Row, e: Eval) !void {
        assert(t.len < max_traces);
        assert(e.bits <= pane.max_bus_bits);
        const i = t.len;
        t.src[i] = try gpa.dupe(u8, row.src);
        t.eval[i] = e;
        t.color[i] = row.color;
        t.dataset[i] = row.dataset;
        t.pane[i] = row.pane;
        t.style[i] = .thin;
        t.len += 1;
    }

    /// Keeps the rows whose `keep` flag is set, in order; frees the others.
    pub fn retain(t: *Traces, gpa: Allocator, keep: []const bool) void {
        assert(keep.len == t.len);
        var w: u8 = 0;
        for (0..t.len) |i| {
            if (!keep[i]) {
                gpa.free(t.src[i]);
                t.eval[i].deinit(gpa);
                continue;
            }
            t.src[w] = t.src[i];
            t.eval[w] = t.eval[i];
            t.color[w] = t.color[i];
            t.dataset[w] = t.dataset[i];
            t.pane[w] = t.pane[i];
            t.style[w] = t.style[i];
            w += 1;
        }
        t.len = w;
        assert(t.len <= keep.len);
    }

    /// Frees every row.
    pub fn deinit(t: *Traces, gpa: Allocator) void {
        assert(t.len <= max_traces);
        for (t.src[0..t.len], t.eval[0..t.len]) |s, *e| {
            gpa.free(s);
            e.deinit(gpa);
        }
        t.len = 0;
    }
};

/// Evaluates trace source `src` over `d`: a bus, a borrowed raw column, an evaluated column, or
/// measurement text; failures come back as refusals. `threshold` is the logic threshold of a bus's
/// bits (asserted finite).
pub fn evaluate(
    gpa: Allocator,
    arena: Allocator,
    d: *const RawPlot,
    src: []const u8,
    threshold: f64,
) !Evaluated {
    assert(d.n > 0);
    assert(std.math.isFinite(threshold));
    if (busBody(src)) |body| {
        return switch (try evalBus(gpa, arena, d, body, threshold)) {
            .values => |v| .{ .trace = .{
                .y = .{ .owned = v },
                .axis = null,
                .complex = false,
                .bits = busBits(body),
            } },
            .refused => |r| .{ .refused = r },
        };
    }
    var diag: expr.Diag = .init(arena);
    var p = expr.Program.compile(gpa, src, .calc, &diag) catch |e| return exprRefusal(e, diag);
    defer p.deinit(gpa);
    const cols = try gpa.alloc(expr.Column, p.signalCount());
    defer gpa.free(cols);
    calc.bind(&p, d, null, cols, &diag) catch |e| return exprRefusal(e, diag);
    if (bareSignal(src) and cols.len == 1 and !d.complex) {
        const sig = p.signal(0);
        const v = d.findSignal(sig.kind, sig.name).?; // bound above
        return .{
            .trace = .{ .y = .{ .raw = @intCast(v) }, .axis = null, .complex = false, .bits = 0 },
        };
    }
    var s: expr.Scratch = .init(gpa);
    defer s.deinit();
    const r = calc.eval(&p, d, null, calc.NoIdents{}, &s, &diag) catch |e|
        return exprRefusal(e, diag);
    const c = switch (r) {
        .scalar => |v| return .{ .value = try valueText(arena, src, v) },
        .column => |c| c,
    };
    return column(gpa, arena, d, src, c);
}

/// The trace a column result draws (or the measurement a one-value per-step result is).
fn column(
    gpa: Allocator,
    arena: Allocator,
    d: *const RawPlot,
    src: []const u8,
    c: expr.ColumnOut,
) !Evaluated {
    const complex = c.kind == .complex;
    if (c.axis != null and c.re.len == 1) {
        const y0 = if (complex) expr.libm.hypot(c.re[0], c.im[0]) else c.re[0];
        var b: [si.si_max]u8 = undefined;
        return .{ .value = try std.fmt.allocPrint(
            arena,
            "{s} = {s}",
            .{ src, si.formatSi(&b, y0, 4) },
        ) };
    }
    if (c.axis == null) assert(c.re.len == d.len()); // `Waves.xy`'s pair: x is the scale
    const y = try gpa.alloc(f64, c.re.len);
    errdefer gpa.free(y);
    if (complex) {
        for (y, c.re, c.im) |*o, re, im| o.* = expr.libm.hypot(re, im);
    } else @memcpy(y, c.re);
    var axis: ?OwnAxis = null;
    if (c.axis) |a| {
        assert(a.x.len == y.len);
        const x = try gpa.dupe(f64, a.x);
        errdefer gpa.free(x);
        axis = .{ .x = x, .steps = try gpa.dupe(Step, a.steps) };
    }
    return .{ .trace = .{ .y = .{ .owned = y }, .axis = axis, .complex = complex, .bits = 0 } };
}

fn exprRefusal(e: expr.Error, diag: expr.Diag) error{OutOfMemory}!Evaluated {
    assert(diag.msg.len > 0 or e == error.OutOfMemory);
    if (e == error.OutOfMemory) return error.OutOfMemory;
    assert(e == error.Expr);
    return .{ .refused = .{ .expr = diag } };
}

/// A bus's values or why it is refused.
const BusResult = union(enum) { values: []f64, refused: Refusal };

/// Bus source `src` re-evaluated over `d` at logic threshold `threshold`. Asserts `src` is
/// a bus source and `threshold` finite.
pub fn busValues(
    gpa: Allocator,
    arena: Allocator,
    d: *const RawPlot,
    src: []const u8,
    threshold: f64,
) !BusResult {
    assert(std.math.isFinite(threshold));
    const body = busBody(src).?; // a bus trace has a bus source
    const r = try evalBus(gpa, arena, d, body, threshold);
    if (r == .values) assert(r.values.len == d.len());
    return r;
}

/// The inside of a bus source `{b1, …, bn}`, or null when `src` is none.
pub fn busBody(src: []const u8) ?[]const u8 {
    assert(src.len < std.math.maxInt(u32));
    const t = text.unicode.trim(src);
    if (t.len < 2 or t[0] != '{' or t[t.len - 1] != '}') return null;
    assert(t.len <= src.len);
    return t[1 .. t.len - 1];
}

fn busBits(body: []const u8) u8 {
    var it: SplitTop = .{ .s = body };
    var n: u8 = 0;
    while (it.next()) |_| n += 1;
    assert(n >= 1);
    assert(n <= pane.max_bus_bits);
    return n;
}

/// A bus's value column: each bit a real column on `d`'s axis thresholded at `threshold`, the first
/// bit the most significant.
fn evalBus(
    gpa: Allocator,
    arena: Allocator,
    d: *const RawPlot,
    body: []const u8,
    threshold: f64,
) !BusResult {
    var parts: usize = 0;
    var it: SplitTop = .{ .s = body };
    var blank = false;
    while (it.next()) |part| {
        parts += 1;
        if (text.unicode.trim(part).len == 0) blank = true;
    }
    if (parts > pane.max_bus_bits or blank) return .{ .refused = .{ .bus = std.fmt.comptimePrint(
        "1 to {d} comma-separated bits, none empty",
        .{pane.max_bus_bits},
    ) } };
    const n = d.len();
    const acc = try gpa.alloc(u32, n);
    defer gpa.free(acc);
    @memset(acc, 0);
    var s: expr.Scratch = .init(gpa);
    defer s.deinit();
    it = .{ .s = body };
    while (it.next()) |part| {
        const e = text.unicode.trim(part);
        const col = switch (try busBit(gpa, arena, d, e, &s)) {
            .refused => |r| return .{ .refused = r },
            .col => |c| c,
        };
        assert(col.len == acc.len);
        for (acc, col) |*a, v| a.* = (a.* << 1) | @intFromBool(v >= threshold);
    }
    const values = try gpa.alloc(f64, n);
    for (values, acc) |*v, a| v.* = @floatFromInt(a);
    assert(parts >= 1);
    return .{ .values = values };
}

/// One bus bit: a real column on the dataset's axis (borrowing the scratch), or why not.
const Bit = union(enum) { col: []const f64, refused: Refusal };

/// Bit `e` evaluated over `d`.
fn busBit(
    gpa: Allocator,
    arena: Allocator,
    d: *const RawPlot,
    e: []const u8,
    s: *expr.Scratch,
) !Bit {
    assert(e.len <= text.unicode.trim(e).len);
    assert(e.len > 0);
    var diag: expr.Diag = .init(arena);
    var p = expr.Program.compile(
        gpa,
        e,
        .calc,
        &diag,
    ) catch |err| return .{ .refused = (try exprRefusal(err, diag)).refused };
    defer p.deinit(gpa);
    const r = calc.eval(&p, d, null, calc.NoIdents{}, s, &diag) catch |err|
        return .{ .refused = (try exprRefusal(err, diag)).refused };
    const c = switch (r) {
        .scalar => return .{ .refused = .{ .bus = try std.fmt.allocPrint(
            arena,
            "`{s}` is a value, not a signal",
            .{e},
        ) } },
        .column => |c| c,
    };
    if (c.axis != null or c.kind == .complex or c.re.len != d.len()) {
        return .{ .refused = .{ .bus = try std.fmt.allocPrint(
            arena,
            "`{s}` is not a real column on the dataset's axis",
            .{e},
        ) } };
    }
    return .{ .col = c.re };
}

/// Iterates `s` split at the commas outside parentheses, brackets and string quotes (with
/// `\` escapes); the text after the last comma is always a part.
pub const SplitTop = struct {
    s: []const u8,
    at: usize = 0,
    done: bool = false,

    /// The next part, or null after the last.
    pub fn next(it: *SplitTop) ?[]const u8 {
        assert(it.at <= it.s.len);
        if (it.done) return null;
        var depth: i32 = 0;
        var quote = false;
        var escape = false;
        var k = it.at;
        while (k < it.s.len) : (k += 1) {
            const b = it.s[k];
            if (quote) {
                if (escape) {
                    escape = false;
                } else if (b == '\\') {
                    escape = true;
                } else if (b == '"') quote = false;
                continue;
            }
            switch (b) {
                '"' => quote = true,
                '(', '[' => depth += 1,
                ')', ']' => depth -= 1,
                ',' => if (depth == 0) {
                    const part = it.s[it.at..k];
                    it.at = k + 1;
                    return part;
                },
                else => {},
            }
        }
        it.done = true;
        assert(it.at <= it.s.len);
        return it.s[it.at..];
    }
};

/// `v(x)` / `i(x)` with nothing around it: the trace can borrow the raw column.
pub fn bareSignal(src: []const u8) bool {
    assert(src.len < std.math.maxInt(u32));
    const s = text.unicode.trim(src);
    if (s.len == 0 or std.mem.indexOfScalar(u8, "vViI", s[0]) == null) return false;
    const rest = trimStart(s[1..]);
    const bare = rest.len >= 2 and rest[0] == '(' and rest[rest.len - 1] == ')' and
        std.mem.indexOfAny(u8, rest[1 .. rest.len - 1], "()") == null;
    assert(!bare or s[s.len - 1] == ')');
    return bare;
}

fn trimStart(s: []const u8) []const u8 {
    assert(s.len < std.math.maxInt(u32));
    var a: usize = 0;
    while (a < s.len) {
        const c = text.unicode.decode(s, a);
        if (!text.unicode.isWhitespace(c[0])) break;
        a += c[1];
    }
    assert(a <= s.len);
    return s[a..];
}

/// `src = value` with a measurement's value as readout text: engineering units for
/// numbers, `re ± imj` for complex values.
pub fn valueText(arena: Allocator, src: []const u8, v: expr.Value) ![]const u8 {
    assert(src.len < std.math.maxInt(u32));
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s} = ", .{src});
    switch (v) {
        .int => |i| try out.print(arena, "{d}", .{i}),
        .num => |x| try si.appendSi(&out, arena, x, 6),
        .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .cnum => |z| {
            try si.appendSi(&out, arena, z.re, 6);
            try out.appendSlice(arena, if (z.im < 0) " - " else " + ");
            try si.appendSi(&out, arena, @abs(z.im), 6);
            try out.append(arena, 'j');
        },
        .str => |s| try out.print(arena, "\"{s}\"", .{s}),
    }
    assert(out.items.len > src.len);
    return out.items;
}
