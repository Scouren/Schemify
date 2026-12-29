//! `raw_plots`: one `RawPlot` per analysis block, columns stored column-major, plus the reader's
//! error report (`RawError`, `Diag`). All samples of a block live in one flat `[]f64` per part:
//! variable `v` occupies `re[v*n.. (v+1)*n]`, so a column is a plain slice the calculator and the
//! painter read without copying. Sweep steps are index ranges partitioning the points. A plot owns
//! its memory (`deinit`); it is immutable after construction, and every constructor exit asserts
//! the invariants (`check`).

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr/expr.zig");
const text = @import("../text/text.zig");

const Allocator = std.mem.Allocator;
/// One sweep step `[start, end)`: expr's type, so the calculator borrows `steps` as is.
pub const Step = expr.Step;
/// A run whose curve is among the steps of a plot: its name, and its first sample.
pub const Run = struct { name: []const u8, from: u32 };

/// Why a `.raw` file could not be read; details in the `Diag`.
pub const RawError = error{ Empty, Header, Truncated, Values, NoPlots };
/// Every expected reader failure.
pub const Error = RawError || error{OutOfMemory};

/// Where a reader failure is reported. `msg` (a `Header` message) lives in `arena`.
pub const Diag = struct {
    arena: Allocator,
    msg: []const u8 = "",
    /// `Truncated`: bytes the header implies and bytes present.
    expected: usize = 0,
    found: usize = 0,
    /// `Values`: the point the reader reached.
    point: u32 = 0,

    /// A diagnostic whose messages live in `arena`.
    pub fn init(arena: Allocator) Diag {
        assert(@sizeOf(Diag) > 0);
        return .{ .arena = arena };
    }

    /// Records a `Header` failure with message `fmt`.
    pub fn header(d: *Diag, comptime fmt: []const u8, args: anytype) Error {
        assert(fmt.len > 0);
        d.msg = try std.fmt.allocPrint(d.arena, fmt, args);
        assert(d.msg.len > 0);
        return error.Header;
    }

    /// Records a `Truncated` failure.
    pub fn truncated(d: *Diag, expected: usize, found: usize) Error {
        assert(expected > 0);
        assert(found < expected);
        d.expected = expected;
        d.found = found;
        return error.Truncated;
    }

    /// Records a `Values` failure at `point`.
    pub fn values(d: *Diag, point: u32) Error {
        assert(point <= std.math.maxInt(u32));
        d.point = point;
        assert(d.point == point);
        return error.Values;
    }

    /// The display text of failure `e` (`malformed header: …`, `data truncated: …`).
    pub fn write(d: *const Diag, e: RawError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(e != error.Truncated or d.found < d.expected);
        assert(e != error.Header or d.msg.len > 0);
        switch (e) {
            error.Empty => try w.writeAll("empty file"),
            error.Header => try w.print("malformed header: {s}", .{d.msg}),
            error.Truncated => try w.print(
                "data truncated: expected {d} bytes, found {d}",
                .{ d.expected, d.found },
            ),
            error.Values => try w.print("malformed ascii values at point {d}", .{d.point}),
            error.NoPlots => try w.writeAll("no plots found in file"),
        }
    }
};

/// Variable classification, from the type field of a `Variables:` header line.
pub const VarKind = enum(u8) {
    time = 0,
    frequency,
    voltage,
    current,
    other,

    /// Display unit (`"s"`, `"Hz"`, `"V"`, `"A"`, or `""` for `other`).
    pub fn unit(k: VarKind) []const u8 {
        const u = switch (k) {
            .time => "s",
            .frequency => "Hz",
            .voltage => "V",
            .current => "A",
            .other => "",
        };
        assert(u.len <= 2);
        assert((u.len == 0) == (k == .other));
        return u;
    }

    /// The kind a header type field names, trimmed and compared ignoring ASCII case.
    pub fn fromTypeStr(s: []const u8) VarKind {
        assert(s.len < std.math.maxInt(u32));
        const names = [_]struct { []const u8, VarKind }{
            .{ "time", .time },              .{ "frequency", .frequency },
            .{ "voltage", .voltage },        .{ "current", .current },
            .{ "device_current", .current }, .{ "subckt_current", .current },
        };
        const t = text.unicode.trim(s);
        for (names) |e| {
            if (std.ascii.eqlIgnoreCase(t, e[0])) return e[1];
        }
        assert(t.len != 4 or !std.ascii.eqlIgnoreCase(t, "time"));
        return .other;
    }
};

/// One `Variables:` entry.
pub const Variable = struct {
    /// Exactly as the simulator wrote it (`v(out)`, `OUT`, `V1#branch`, `i(@m1[id])`).
    name: []const u8,
    kind: VarKind,
};

/// One analysis block of a `.raw` file (or several merged by `groupDatasets`). At least one
/// variable and one point; `re` holds `vars × n` samples, `im` the same when complex and
/// nothing otherwise; `steps` partitions `0..n` into non-empty ranges. Column 0 is the scale.
pub const RawPlot = struct {
    /// The `Plotname:` value (merged: the first block's).
    name: []const u8,
    /// Variables in column order; names point into `pool`.
    vars: []const Variable,
    pool: []const u8,
    re: []f64,
    im: []f64,
    steps: []const Step,
    n: u32,
    complex: bool,

    /// Builds a block from column-major samples and detects its sweep steps (a step ends
    /// where the scale reverses direction). Takes ownership of `re` and `im` (freed on an
    /// error); copies `name` and `vars`. `Header` when there are no variables or points, or
    /// `re`/`im` are not `vars.len` equal columns (`im` empty for real data).
    pub fn fromColumns(
        gpa: Allocator,
        name: []const u8,
        vars: []const Variable,
        re: []f64,
        im: []f64,
        d: *Diag,
    ) Error!RawPlot {
        assert(name.len < std.math.maxInt(u32));
        errdefer gpa.free(re);
        errdefer gpa.free(im);
        const nv = vars.len;
        if (nv == 0 or re.len == 0 or re.len % nv != 0) {
            return d.header("{d} samples do not form {d} non-empty columns", .{ re.len, nv });
        }
        const n = re.len / nv;
        if (n > std.math.maxInt(u32)) return d.header("{d} points exceed 2^32", .{n});
        const complex = im.len != 0;
        if (complex and im.len != re.len) return d.header(
            "imaginary part has a different length",
            .{},
        );
        const steps = try detectSteps(gpa, re[0..n]);
        errdefer gpa.free(steps);
        const strings = try copyStrings(gpa, name, vars);
        const p: RawPlot = .{
            .name = strings.name,
            .vars = strings.vars,
            .pool = strings.pool,
            .re = re,
            .im = im,
            .steps = steps,
            .n = @intCast(n),
            .complex = complex,
        };
        p.check();
        assert(p.len() == n);
        return p;
    }

    /// Frees every column and name.
    pub fn deinit(p: *RawPlot, gpa: Allocator) void {
        assert(p.pool.len >= p.name.len);
        p.check();
        gpa.free(p.pool);
        gpa.free(p.vars);
        gpa.free(p.re);
        gpa.free(p.im);
        gpa.free(p.steps);
        p.* = undefined;
    }

    /// Points per column (all steps together).
    pub fn len(p: *const RawPlot) usize {
        assert(p.n > 0);
        assert(p.re.len == @as(usize, p.n) * p.vars.len);
        return p.n;
    }

    /// Real part of column `v`; asserts `v < vars.len`.
    pub fn col(p: *const RawPlot, v: usize) []const f64 {
        assert(p.re.len == @as(usize, p.n) * p.vars.len);
        assert(v < p.vars.len);
        const n = p.len();
        return p.re[v * n ..][0..n];
    }

    /// Imaginary part of column `v`; empty for real data.
    pub fn colIm(p: *const RawPlot, v: usize) []const f64 {
        assert(p.im.len == 0 or p.im.len == p.re.len);
        assert(v < p.vars.len);
        if (!p.complex) return &.{};
        const n = p.len();
        return p.im[v * n ..][0..n];
    }

    /// The scale (sweep axis) column, real part.
    pub fn scale(p: *const RawPlot) []const f64 {
        assert(p.n > 0);
        assert(p.vars.len > 0);
        return p.col(0);
    }

    /// Column of the variable named `name`, ignoring ASCII case (ngspice `v(out)`, Xyce
    /// `OUT`); the first match.
    pub fn findVar(p: *const RawPlot, name: []const u8) ?usize {
        assert(name.len < std.math.maxInt(u32));
        for (p.vars, 0..) |v, k| {
            if (std.ascii.eqlIgnoreCase(v.name, name)) return k;
        }
        assert(p.vars.len > 0);
        return null;
    }

    /// Column a calculator signal names: `v(net)` is the vector `v(net)`, else `net`; `i(dev)` is
    /// `i(dev)`, else `dev#branch`, else `dev`; `op` never is one.
    pub fn findSignal(p: *const RawPlot, kind: expr.SignalKind, name: []const u8) ?usize {
        assert(p.vars.len > 0);
        const f: u8 = switch (kind) {
            .v => 'v',
            .i => 'i',
            .op => return null,
        };
        if (p.findWrapped(&.{ f, '(' }, name, ")")) |k| return k;
        if (kind == .i) if (p.findWrapped("", name, "#branch")) |k| return k;
        const r = p.findVar(name);
        assert(r == null or r.? < p.vars.len);
        return r;
    }

    /// `findVar` of `pre ++ mid ++ post`, without building the text.
    pub fn findWrapped(
        p: *const RawPlot,
        pre: []const u8,
        mid: []const u8,
        post: []const u8,
    ) ?usize {
        assert(p.vars.len > 0);
        const total = pre.len + mid.len + post.len;
        for (p.vars, 0..) |v, k| {
            const s = v.name;
            if (s.len != total) continue;
            if (std.ascii.eqlIgnoreCase(s[0..pre.len], pre) and
                std.ascii.eqlIgnoreCase(s[pre.len..][0..mid.len], mid) and
                std.ascii.eqlIgnoreCase(s[pre.len + mid.len ..], post)) return k;
        }
        assert(total >= mid.len);
        return null;
    }

    /// Asserts the struct invariants (the exit check of every constructor).
    pub fn check(p: *const RawPlot) void {
        const n = p.len();
        assert(n > 0);
        assert(p.vars.len > 0);
        assert(p.im.len == if (p.complex) p.re.len else 0);
        var at: u32 = 0;
        for (p.steps) |s| {
            assert(s.start == at);
            assert(s.end > s.start);
            at = s.end;
        }
        assert(at == p.n);
    }
};

/// Frees every plot of `plots` and the list.
pub fn freePlots(gpa: Allocator, plots: *std.ArrayList(RawPlot)) void {
    assert(plots.items.len <= plots.capacity);
    assert(plots.items.len <= plots.capacity);
    for (plots.items) |*p| p.deinit(gpa);
    plots.deinit(gpa);
    plots.* = .empty;
}

/// Merges runs of consecutive blocks holding the same variables (names ignoring case,
/// kinds, real/complex) into one block whose steps are the blocks' steps (Xyce writes a
/// block per `.step`, ngspice `appendwrite` one per run). Cost: one copy of every merged
/// block's samples. Asserts a merged dataset stays under 2^32 points. On `OutOfMemory`
/// `plots` still holds every point, partly grouped.
pub fn groupDatasets(gpa: Allocator, plots: *std.ArrayList(RawPlot)) error{OutOfMemory}!void {
    assert(plots.items.len <= plots.capacity);
    var points: usize = 0;
    for (plots.items) |*p| points += p.len();
    const items = plots.items;
    var w: usize = 0;
    var r: usize = 0;
    // Bounded: every pass consumes at least one block.
    while (r < items.len) {
        var e = r + 1;
        while (e < items.len and sameVars(&items[r], &items[e])) e += 1;
        const merged = if (e - r == 1) items[r] else merge(gpa, items[r..e]) catch |err| {
            std.mem.copyForwards(RawPlot, items[w..], items[r..]);
            plots.shrinkRetainingCapacity(w + items.len - r);
            return err;
        };
        if (e - r > 1) for (items[r..e]) |*p| p.deinit(gpa);
        items[w] = merged;
        w += 1;
        r = e;
    }
    plots.shrinkRetainingCapacity(w);
    var grouped: usize = 0;
    for (plots.items) |*p| grouped += p.len();
    assert(grouped == points);
}

/// Splits `x` into sweep steps: a new one starts where `x` reverses direction. Equal
/// neighbours (and NaN differences) never split. O(n).
fn detectSteps(gpa: Allocator, x: []const f64) error{OutOfMemory}![]Step {
    assert(x.len > 0);
    assert(x.len <= std.math.maxInt(u32));
    var steps: std.ArrayList(Step) = .empty;
    errdefer steps.deinit(gpa);
    var start: u32 = 0;
    var dir: i8 = 0;
    for (1..x.len) |i| {
        const d = x[i] - x[i - 1];
        const s = @as(i8, @intFromBool(d > 0)) - @intFromBool(d < 0);
        if (s == 0) continue;
        if (dir == 0) {
            dir = s;
        } else if (s != dir) {
            try steps.append(gpa, .{ .start = start, .end = @intCast(i) });
            start = @intCast(i);
            dir = 0;
        }
    }
    try steps.append(gpa, .{ .start = start, .end = @intCast(x.len) });
    assert(steps.items[steps.items.len - 1].end == x.len);
    return steps.toOwnedSlice(gpa);
}

/// `name` and the variable names copied into one pool.
fn copyStrings(gpa: Allocator, name: []const u8, vars: []const Variable) error{OutOfMemory}!struct {
    name: []const u8,
    vars: []Variable,
    pool: []u8,
} {
    assert(name.len < std.math.maxInt(u32));
    var total = name.len;
    for (vars) |v| total += v.name.len;
    const pool = try gpa.alloc(u8, total);
    errdefer gpa.free(pool);
    const out = try gpa.alloc(Variable, vars.len);
    @memcpy(pool[0..name.len], name);
    var at = name.len;
    for (vars, out) |v, *o| {
        @memcpy(pool[at..][0..v.name.len], v.name);
        o.* = .{ .name = pool[at..][0..v.name.len], .kind = v.kind };
        at += v.name.len;
    }
    assert(at == total);
    return .{ .name = pool[0..name.len], .vars = out, .pool = pool };
}

/// True when `a` and `b` hold the same variables and both are real or both complex.
fn sameVars(a: *const RawPlot, b: *const RawPlot) bool {
    assert(a.vars.len > 0);
    assert(b.vars.len > 0);
    if (a.complex != b.complex or a.vars.len != b.vars.len) return false;
    for (a.vars, b.vars) |x, y| {
        if (x.kind != y.kind or !std.ascii.eqlIgnoreCase(x.name, y.name)) return false;
    }
    return true;
}

/// One block holding `run`'s samples column by column and its steps end to end. The run's
/// plots are left untouched (the caller frees them).
fn merge(gpa: Allocator, run: []const RawPlot) error{OutOfMemory}!RawPlot {
    assert(run.len > 1);
    var total: usize = 0;
    var nsteps: usize = 0;
    for (run) |*p| {
        total += p.len();
        nsteps += p.steps.len;
    }
    assert(total <= std.math.maxInt(u32));
    const first = &run[0];
    const nv = first.vars.len;
    const re = try gpa.alloc(f64, total * nv);
    errdefer gpa.free(re);
    const im = try gpa.alloc(f64, if (first.complex) total * nv else 0);
    errdefer gpa.free(im);
    const steps = try gpa.alloc(Step, nsteps);
    errdefer gpa.free(steps);
    var at: usize = 0;
    for (0..nv) |v| {
        for (run) |*p| {
            @memcpy(re[at..][0..p.len()], p.col(v));
            if (first.complex) @memcpy(im[at..][0..p.len()], p.colIm(v));
            at += p.len();
        }
    }
    assert(at == re.len);
    var k: usize = 0;
    var base: u32 = 0;
    for (run) |*p| {
        for (p.steps) |s| {
            steps[k] = .{ .start = s.start + base, .end = s.end + base };
            k += 1;
        }
        base += p.n;
    }
    const strings = try copyStrings(gpa, first.name, first.vars);
    const out: RawPlot = .{
        .name = strings.name,
        .vars = strings.vars,
        .pool = strings.pool,
        .re = re,
        .im = im,
        .steps = steps,
        .n = @intCast(total),
        .complex = first.complex,
    };
    out.check();
    return out;
}
