//! `.raw` reader: ngspice, Xyce and LTspice, ASCII (`Values:`) and binary (`Binary:`), and HSPICE's
//! ASCII files (handed to tr0.zig). Bytes in, one `RawPlot` per analysis block out, in file order.
//! Total: any bytes give plots or a `RawError` with its `Diag`, never a panic, and no allocation
//! exceeds what the input's size can fill (a header claiming 2^32 points in a 100-byte file fails
//! before allocating).

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const plot = @import("plot.zig");
const binary = @import("binary.zig");
const tr0 = @import("tr0.zig");
const reader = @import("reader.zig");
const Reader = reader.Reader;

const Allocator = std.mem.Allocator;
const RawPlot = plot.RawPlot;
const Variable = plot.Variable;
const Diag = plot.Diag;
const Error = plot.Error;

/// One block's header; strings live in the block's arena.
const Header = struct {
    plotname: []const u8 = "",
    command: []const u8 = "",
    flags: []const u8 = "",
    variables: std.ArrayList(Variable) = .empty,
    var_count: u32 = 0,
    point_count: u32 = 0,
    binary: bool = false,
};

/// Parses a whole `.raw` (or HSPICE) file into one plot per block; the first malformed block
/// fails the file. The caller owns the list (`plot.freePlots`). O(bytes).
pub fn parseRaw(gpa: Allocator, bytes: []const u8, d: *Diag) Error!std.ArrayList(RawPlot) {
    var plots: std.ArrayList(RawPlot) = .empty;
    errdefer plot.freePlots(gpa, &plots);
    if (bytes.len == 0) return error.Empty;
    if (tr0.sniff(bytes)) {
        try tr0.parse(gpa, bytes, d, &plots);
        return plots;
    }
    var r = Reader.init(bytes);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    // Bounded: every pass consumes at least one header line or ends the loop.
    while (!r.atEnd()) {
        const before = r.pos;
        const p = try parseOnePlot(gpa, &r, &line, d) orelse break; // trailing blank lines
        // tidy: allow(allocation-in-loop) one entry per block, amortized
        plots.append(gpa, p) catch |e| {
            var q = p;
            q.deinit(gpa);
            return e;
        };
        assert(r.pos > before);
    }
    if (plots.items.len == 0) return error.NoPlots;
    for (plots.items) |*p| assert(p.steps.len > 0);
    return plots;
}

fn parseOnePlot(gpa: Allocator, r: *Reader, line: *std.ArrayList(u8), d: *Diag) Error!?RawPlot {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var h: Header = .{};
    if (!try parseHeader(arena.allocator(), gpa, r, line, &h, d)) return null;
    assert(h.variables.items.len == h.var_count);
    const layout: binary.Layout = .{
        .complex = std.ascii.findIgnoreCase(h.flags, "complex") != null,
        .fastaccess = std.ascii.findIgnoreCase(h.flags, "fastaccess") != null,
        .ltspice = std.ascii.findIgnoreCase(h.command, "ltspice") != null or
            std.ascii.findIgnoreCase(h.command, "linear technology") != null,
    };
    const n: usize = h.point_count;
    const s = if (h.binary)
        try binary.parse(gpa, r, n, h.var_count, layout, d)
    else
        try asciiValues(gpa, r, n, h.var_count, layout.complex, d);
    // LTspice marks compressed transient points with a negative time; consumers take |t|.
    if (layout.ltspice and h.variables.items[0].kind == .time) {
        for (s.re[0..n]) |*x| x.* = @abs(x.*);
    }
    const p = try RawPlot.fromColumns(gpa, h.plotname, h.variables.items, s.re, s.im, d);
    assert(p.len() == n);
    assert(p.complex == layout.complex);
    return p;
}

/// Reads header lines through `Values:`/`Binary:` into `h`; false when only blank lines
/// were left. Strings are copied into `arena`.
fn parseHeader(
    arena: Allocator,
    gpa: Allocator,
    r: *Reader,
    line: *std.ArrayList(u8),
    h: *Header,
    d: *Diag,
) Error!bool {
    assert(h.variables.items.len == 0);
    var seen_any = false;
    // Bounded: every pass reads a line or returns.
    while (true) {
        const raw = try r.readLine(gpa, line) orelse {
            if (seen_any) return d.header("unexpected end of file in header", .{});
            return false;
        };
        const t = text.unicode.trim(raw);
        if (t.len == 0) continue;
        seen_any = true;
        if (valueOf(t, "plotname:")) |v| {
            h.plotname = try arena.dupe(u8, v);
        } else if (valueOf(t, "command:")) |v| {
            h.command = try arena.dupe(u8, v);
        } else if (valueOf(t, "flags:")) |v| {
            h.flags = try arena.dupe(u8, v);
        } else if (valueOf(t, "no. variables:")) |v| {
            h.var_count = text.int.parse(u32, v, 10) catch
                return d.header("bad variable count: {s}", .{v});
        } else if (valueOf(t, "no. points:")) |v| {
            h.point_count = text.int.parse(u32, v, 10) catch
                return d.header("bad point count: {s}", .{v});
        } else if (valueOf(t, "variables:")) |rest| {
            if (h.var_count == 0) return d.header("Variables: before No. Variables:", .{});
            // Some writers put the first entry on the `Variables:` line itself.
            if (rest.len > 0) try h.variables.append(arena, try varLine(arena, rest, d));
            // Bounded by var_count: each pass consumes a line or fails.
            while (h.variables.items.len < h.var_count) {
                const vl = try r.readLine(gpa, line) orelse
                    return d.header("end of file in variable list", .{});
                try h.variables.append(arena, try varLine(arena, vl, d));
            }
        } else if (valueOf(t, "values:") != null) {
            h.binary = false;
            break;
        } else if (valueOf(t, "binary:") != null) {
            h.binary = true;
            break;
        }
        // Unknown header lines are skipped.
    }
    if (h.point_count == 0 or h.var_count == 0) return d.header("zero points or variables", .{});
    if (h.variables.items.len != h.var_count) {
        return d.header(
            "variable count mismatch: declared {d}, listed {d}",
            .{ h.var_count, h.variables.items.len },
        );
    }
    assert(h.variables.items.len == h.var_count);
    return true;
}

/// `"<idx> <name> <type> [params…]"`, whitespace-split as Rust's `split_whitespace`.
fn varLine(arena: Allocator, line: []const u8, d: *Diag) Error!Variable {
    assert(std.unicode.utf8ValidateSlice(line));
    var at: usize = 0;
    _ = reader.nextWord(line, &at);
    const name = reader.nextWord(line, &at) orelse return d.header(
        "bad variable line: {s}",
        .{line},
    );
    const kind: plot.VarKind = if (reader.nextWord(line, &at)) |t| .fromTypeStr(t) else .other;
    assert(name.len > 0);
    return .{ .name = try arena.dupe(u8, name), .kind = kind };
}

/// Case-insensitive `"Key:" value` extractor, byte-wise; the value is trimmed.
fn valueOf(line: []const u8, key: []const u8) ?[]const u8 {
    assert(key[key.len - 1] == ':');
    assert(key.len > 0);
    if (line.len < key.len or !std.ascii.eqlIgnoreCase(line[0..key.len], key)) return null;
    // `key` is ASCII and matched, so `key.len` is a char boundary.
    return text.unicode.trim(line[key.len..]);
}

/// The `Values:` section as a token stream: per point the index, then one value per
/// variable (two for complex). Commas and whitespace both separate (ngspice `re,im`, Xyce
/// `re, im`); line breaks carry no meaning.
fn asciiValues(
    gpa: Allocator,
    r: *Reader,
    n: usize,
    nv: usize,
    complex: bool,
    d: *Diag,
) Error!binary.Samples {
    assert(nv > 0);
    const parts: usize = if (complex) 2 else 1;
    // Every number needs at least two units (a digit and a separator): refuse before
    // allocating what the input cannot fill.
    const need = std.math.mul(usize, n, nv) catch return binary.overflow(d);
    const need2 = std.math.mul(usize, need, parts + 1) catch return binary.overflow(d);
    const need3 = std.math.mul(usize, need2, r.unit) catch return binary.overflow(d);
    if (need3 > r.remaining()) return d.truncated(need3, r.remaining());
    const re = try gpa.alloc(f64, nv * n);
    errdefer gpa.free(re);
    const im = try gpa.alloc(f64, if (complex) nv * n else 0);
    errdefer gpa.free(im);
    for (0..n) |point| {
        const pt: u32 = @intCast(point);
        const idx = r.number() orelse return d.values(pt);
        if (idx != @as(f64, @floatFromInt(point))) return d.values(pt);
        for (0..nv) |v| {
            re[v * n + point] = r.number() orelse return d.values(pt);
            if (complex) im[v * n + point] = r.number() orelse return d.values(pt);
        }
    }
    r.skipLine();
    assert(re.len == nv * n);
    return .{ .re = re, .im = im };
}
