//! Templates: text with `{expr}` holes; `{{` and `}}` are literal braces. All holes compile into
//! one scalar `Program` with one root per hole, so a template binds its identifiers once. Rendering
//! writes canonical number text; a failed render leaves the output as it was. Failures: X009
//! (braces, empty hole) and every hole's compile and evaluation errors, spanned in template
//! coordinates.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const expr = @import("expr.zig");
const program = @import("program.zig");
const eval = @import("eval.zig");
const compile = @import("compile.zig");
const num_text = @import("num_text.zig");

const Span = expr.Span;
const Diag = expr.Diag;
const Error = expr.Error;

/// One piece of a template, in source order: literal text (`{{`/`}}` resolved, never
/// empty), or a hole with the input slot of the bare identifier it is spelled as.
pub const Segment = union(enum) { lit: []const u8, hole: ?u32 };

const not_ident = std.math.maxInt(u32);

const Stored = union(enum) {
    literal: struct { start: u32, end: u32 },
    hole: struct { root: u32, span: Span, ident: u32 },
};

/// A parsed template; `deinit` frees it.
pub const Template = struct {
    program: program.Program,
    /// Literal text with escapes resolved.
    text: []u8,
    segments: []Stored,

    /// Parses `src` and compiles every hole in scalar mode. Asserts valid UTF-8 < 4 GiB.
    pub fn parse(gpa: std.mem.Allocator, src: []const u8, d: *Diag) Error!Template {
        assert(src.len <= std.math.maxInt(u32));
        assert(std.unicode.utf8ValidateSlice(src));
        var c = compile.Compiler.init(gpa, .scalar);
        defer c.deinit();
        var lit: std.ArrayList(u8) = .empty;
        defer lit.deinit(gpa);
        var segs: std.ArrayList(Stored) = .empty;
        defer segs.deinit(gpa);
        try scan(gpa, src, &c, &lit, &segs, d);
        var p = try c.finish();
        errdefer p.deinit(gpa);
        for (segs.items) |*sg| if (sg.* == .hole) {
            const h = &sg.hole;
            const hole = text.unicode.trim(src[h.span.start + 1 .. h.span.end - 1]);
            for (0..p.identCount()) |k| if (std.mem.eql(u8, p.identName(k), hole)) {
                h.ident = @intCast(k);
                break;
            };
        };
        const t_text = try lit.toOwnedSlice(gpa);
        errdefer gpa.free(t_text);
        const t: Template = .{
            .program = p,
            .text = t_text,
            .segments = try segs.toOwnedSlice(gpa),
        };
        assert(t.program.roots.len == t.holeCount());
        return t;
    }

    fn holeCount(t: *const Template) usize {
        var n: usize = 0;
        for (t.segments) |sg| n += @intFromBool(sg == .hole);
        assert(n <= t.segments.len);
        return n;
    }

    /// Frees the template.
    pub fn deinit(t: *Template, gpa: std.mem.Allocator) void {
        assert(t.program.mode == .scalar);
        t.program.deinit(gpa);
        gpa.free(t.text);
        gpa.free(t.segments);
        t.* = undefined;
    }

    /// Segment count.
    pub fn segmentCount(t: *const Template) usize {
        return t.segments.len;
    }

    /// Segment `k`.
    pub fn segment(t: *const Template, k: usize) Segment {
        assert(k < t.segments.len);
        return switch (t.segments[k]) {
            .literal => |l| blk: {
                assert(l.start < l.end);
                break :blk .{ .lit = t.text[l.start..l.end] };
            },
            .hole => |h| .{ .hole = if (h.ident == not_ident) null else h.ident },
        };
    }

    /// Renders onto `out`: literals verbatim, int/num canonical, bool `true`/`false`, str
    /// verbatim; a cnum hole is X003. On error `out` is restored to its length at entry.
    pub fn render(
        t: *const Template,
        inputs: []const expr.Value,
        s: *eval.Scratch,
        out: Out,
        d: *Diag,
    ) Error!void {
        assert(inputs.len == t.program.identCount());
        return t.renderWith(inputs, eval.NoPlugins{ .prog = &t.program }, s, out, d);
    }

    // tidy: allow-fn(allocation-in-loop) the output grows per segment; amortized appends
    /// `render` with plugin functions (see `eval.evalWith`).
    pub fn renderWith(
        t: *const Template,
        inputs: []const expr.Value,
        plugins: anytype,
        s: *eval.Scratch,
        out: Out,
        d: *Diag,
    ) Error!void {
        assert(inputs.len == t.program.identCount());
        const start_len = out.list.items.len;
        errdefer out.list.shrinkRetainingCapacity(start_len);
        assert(t.program.roots.len == t.holeCount());
        for (t.segments) |sg| switch (sg) {
            .literal => |l| try out.list.appendSlice(out.gpa, t.text[l.start..l.end]),
            .hole => |h| {
                const v = try eval.run(
                    eval.View.of(&t.program),
                    t.program.roots[h.root],
                    inputs,
                    plugins,
                    s,
                    d,
                );
                try appendHole(v, h.span, s, out, d);
            },
        };
        assert(out.list.items.len >= start_len);
    }
};

/// A caller-owned output list and its allocator.
pub const Out = struct { gpa: std.mem.Allocator, list: *std.ArrayList(u8) };

fn appendHole(v: eval.Scalar, span: Span, s: *const eval.Scratch, out: Out, d: *Diag) Error!void {
    var b: [num_text.num_text_max]u8 = undefined;
    const before = out.list.items.len;
    const txt: []const u8 = switch (v) {
        .int => |x| num_text.formatInt(&b, x),
        .num => |x| num_text.formatNum(&b, x),
        .bool => |x| if (x) "true" else "false",
        .str => |r| s.str(r),
        .cnum => return d.fail(.X003, span, "a cnum has no text form; use re/im/mag/ph", .{}),
    };
    try out.list.appendSlice(out.gpa, txt);
    assert(out.list.items.len == before + txt.len);
}

// tidy: allow-fn(allocation-in-loop) literal text and segments grow with the source
/// The byte scan: literals into `lit`, each hole compiled as one more root.
fn scan(
    gpa: std.mem.Allocator,
    src: []const u8,
    c: *compile.Compiler,
    lit: *std.ArrayList(u8),
    segs: *std.ArrayList(Stored),
    d: *Diag,
) Error!void {
    var lit_start: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const next: u8 = if (i + 1 < src.len) src[i + 1] else 0;
        if ((src[i] == '{' and next == '{') or (src[i] == '}' and next == '}')) {
            try lit.append(gpa, src[i]);
            i += 2;
        } else if (src[i] == '{') {
            const end = try holeEnd(src, i, d);
            if (text.unicode.trim(src[i + 1 .. end]).len == 0) {
                return d.fail(.X009, Span.init(i, end + 1), "empty template hole", .{});
            }
            try flush(gpa, lit, segs, &lit_start);
            const root = c.rootsLen();
            try c.addRoot(src, i + 1, end, d);
            try segs.append(
                gpa,
                .{ .hole = .{ .root = root, .span = Span.init(i, end + 1), .ident = not_ident } },
            );
            i = end + 1;
        } else if (src[i] == '}') {
            return d.fail(.X009, Span.init(i, i + 1), "lone `}}` in template (write `}}}}`)", .{});
        } else {
            const k = std.mem.indexOfAny(u8, src[i..], "{}") orelse (src.len - i);
            try lit.appendSlice(gpa, src[i .. i + k]);
            i += k;
        }
    }
    assert(i == src.len);
    try flush(gpa, lit, segs, &lit_start);
    assert(lit_start == lit.items.len);
}

fn flush(
    gpa: std.mem.Allocator,
    lit: *std.ArrayList(u8),
    segs: *std.ArrayList(Stored),
    lit_start: *usize,
) Error!void {
    assert(lit_start.* <= lit.items.len);
    if (lit.items.len > lit_start.*) {
        try segs.append(
            gpa,
            .{ .literal = .{ .start = @intCast(lit_start.*), .end = @intCast(lit.items.len) } },
        );
    }
    lit_start.* = lit.items.len;
    if (segs.items.len > 0 and segs.items[segs.items.len - 1] == .literal) {
        assert(segs.items[segs.items.len - 1].literal.end <= lit.items.len);
    }
}

/// The `}` closing the hole at `open`, skipping braces inside string literals.
fn holeEnd(src: []const u8, open: usize, d: *Diag) Error!usize {
    assert(src[open] == '{');
    var i = open + 1;
    var in_str = false;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '\\' => if (in_str) {
                i += 1;
            },
            '"' => in_str = !in_str,
            '}' => if (!in_str) {
                assert(i > open);
                return i;
            },
            else => {},
        }
    }
    return d.fail(
        .X009,
        Span.init(open, src.len),
        "unclosed `{{` in template (write `{{{{` for a literal brace)",
        .{},
    );
}
