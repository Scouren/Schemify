//! Parser: a byte range of source → an `Ast`, a flat SoA node table with u32 children, children
//! before parents (row order is a post-order; the root is the last row). Recursive descent, one
//! function per precedence level. Recursion is bounded by `max_depth` (256 levels, ~9 frames each);
//! left-associative chains loop and are bounded only by `max_nodes`. Failures: X002 (depth, nodes),
//! X009, and the lexer's.

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("expr.zig");
const lex = @import("lex.zig");

const Span = expr.Span;
const Diag = expr.Diag;
const Tag = lex.Tag;

/// Node kind; the 14 binary operators are flattened in (`or_` … `pow`).
pub const Kind = enum(u8) {
    int,
    num,
    str,
    true_,
    false_,
    pi,
    ident,
    ns_ident,
    neg,
    not,
    ternary,
    call,
    ns_call,
    or_,
    and_,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    add,
    sub,
    mul,
    div,
    rem,
    pow,
};

/// One parsed expression (lifetime: one compile call). Payload by kind: int/num: `a` indexes
/// `ints`/`nums`; str: `a`, `b` = pool start, length; neg/not: `a` = child; binary: `a`, `b`
/// = children; ternary: `a` = cond, `b` indexes `extra` = [then, else]; call/ns_call: `a`
/// indexes `extra` = [name_end, args…], `b` = argc.
pub const Ast = struct {
    kind: std.ArrayList(Kind) = .empty,
    a: std.ArrayList(u32) = .empty,
    b: std.ArrayList(u32) = .empty,
    span: std.ArrayList(Span) = .empty,
    extra: std.ArrayList(u32) = .empty,
    ints: std.ArrayList(i64) = .empty,
    nums: std.ArrayList(f64) = .empty,
    pool: std.ArrayList(u8) = .empty,
    root: u32 = 0,

    /// The unescaped text of string literal node `n`.
    pub fn strLit(ast: *const Ast, n: u32) []const u8 {
        assert(ast.kind.items[n] == .str);
        const s = ast.a.items[n];
        assert(s + ast.b.items[n] <= ast.pool.items.len);
        return ast.pool.items[s .. s + ast.b.items[n]];
    }

    /// The source text node `n` spans (an identifier's name).
    pub fn text(ast: *const Ast, src: []const u8, n: u32) []const u8 {
        const sp = ast.span.items[n];
        assert(sp.start < sp.end);
        assert(sp.end <= src.len);
        return src[sp.start..sp.end];
    }
};

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    tok: lex.Token,
    depth: u32 = 0,
    /// Call arguments being collected; nested calls share it as a stack.
    args: std.ArrayList(u32) = .empty,
    ast: Ast = .{},
    d: *Diag,

    fn advance(p: *Parser) expr.Error!void {
        assert(p.tok.tag != .eof);
        const from = p.tok.span.end;
        p.tok = try lex.next(p.arena, p.src, from, &p.ast.pool, p.d);
        assert(p.tok.span.start >= from);
    }

    fn unexpected(p: *Parser, suffix: []const u8) expr.Error {
        const t = p.tok;
        assert(t.span.start <= t.span.end);
        assert(t.span.end <= p.src.len);
        if (t.tag == .eof) return p.d.fail(
            .X009,
            t.span,
            "unexpected end of expression{s}",
            .{suffix},
        );
        return p.d.fail(
            .X009,
            t.span,
            "unexpected `{s}`{s}",
            .{ p.src[t.span.start..t.span.end], suffix },
        );
    }

    fn expect(p: *Parser, tag: Tag, suffix: []const u8) expr.Error!void {
        assert(tag != .eof);
        if (p.tok.tag != tag) return p.unexpected(suffix);
        try p.advance();
    }

    fn enter(p: *Parser) expr.Error!void {
        assert(p.depth <= expr.max_depth);
        p.depth += 1;
        assert(p.depth > 0);
        if (p.depth > expr.max_depth) {
            return p.d.fail(
                .X002,
                p.tok.span,
                "expression nested deeper than {d}",
                .{expr.max_depth},
            );
        }
    }

    fn leave(p: *Parser) void {
        assert(p.depth > 0);
        p.depth -= 1;
        assert(p.depth < expr.max_depth);
    }

    fn node(p: *Parser, kind: Kind, a: u32, b: u32, span: Span) expr.Error!u32 {
        const id = p.ast.kind.items.len;
        if (id == expr.max_nodes) {
            return p.d.fail(.X002, span, "expression has more than {d} nodes", .{expr.max_nodes});
        }
        assert(p.ast.a.items.len == id);
        try p.ast.kind.append(p.arena, kind);
        try p.ast.a.append(p.arena, a);
        try p.ast.b.append(p.arena, b);
        try p.ast.span.append(p.arena, span);
        assert(id < expr.max_nodes);
        return @intCast(id);
    }

    fn spanOf(p: *const Parser, n: u32) Span {
        const s = p.ast.span.items[n];
        assert(n < p.ast.kind.items.len);
        assert(s.start < s.end);
        return s;
    }

    fn bin(p: *Parser, kind: Kind, l: u32, r: u32) expr.Error!u32 {
        assert(l < r);
        assert(r < p.ast.kind.items.len);
        return p.node(kind, l, r, p.spanOf(l).join(p.spanOf(r)));
    }

    // expr = or ["?" expr ":" expr]
    // tidy: allow(recursion) depth bounded by enter(): max_depth (256) levels, ~9 frames each
    fn expression(p: *Parser) expr.Error!u32 {
        try p.enter();
        const cond = try p.or_();
        var out = cond;
        if (p.tok.tag == .question) {
            try p.advance();
            const then = try p.expression();
            try p.expect(.colon, ", expected `:`");
            const els = try p.expression();
            assert(cond < then);
            assert(then < els);
            const x: u32 = @intCast(p.ast.extra.items.len);
            try p.ast.extra.appendSlice(p.arena, &.{ then, els });
            out = try p.node(.ternary, cond, x, p.spanOf(cond).join(p.spanOf(els)));
        }
        p.leave();
        return out;
    }

    fn or_(p: *Parser) expr.Error!u32 {
        assert(p.depth <= expr.max_depth);
        var l = try p.and_();
        while (p.tok.tag == .or_or) {
            try p.advance();
            const r = try p.and_();
            l = try p.bin(.or_, l, r);
        }
        assert(l < p.ast.kind.items.len);
        return l;
    }

    fn and_(p: *Parser) expr.Error!u32 {
        assert(p.depth <= expr.max_depth);
        var l = try p.cmp();
        while (p.tok.tag == .and_and) {
            try p.advance();
            const r = try p.cmp();
            l = try p.bin(.and_, l, r);
        }
        assert(l < p.ast.kind.items.len);
        return l;
    }

    fn cmpOp(p: *const Parser) ?Kind {
        return switch (p.tok.tag) {
            .eq_eq => .eq,
            .not_eq => .ne,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            else => null,
        };
    }

    fn cmp(p: *Parser) expr.Error!u32 {
        const l = try p.add();
        assert(l < p.ast.kind.items.len);
        const op = p.cmpOp() orelse return l;
        try p.advance();
        const r = try p.add();
        if (p.cmpOp() != null) return p.unexpected(": comparisons do not chain");
        return p.bin(op, l, r);
    }

    fn add(p: *Parser) expr.Error!u32 {
        var l = try p.mul();
        while (true) { // bounded: each pass consumes an operator token
            const op: Kind = switch (p.tok.tag) {
                .plus => .add,
                .minus => .sub,
                else => {
                    assert(l < p.ast.kind.items.len);
                    return l;
                },
            };
            try p.advance();
            const r = try p.mul();
            l = try p.bin(op, l, r);
        }
    }

    fn mul(p: *Parser) expr.Error!u32 {
        var l = try p.unary();
        while (true) { // bounded: each pass consumes an operator token
            const op: Kind = switch (p.tok.tag) {
                .star => .mul,
                .slash => .div,
                .percent => .rem,
                else => {
                    assert(l < p.ast.kind.items.len);
                    return l;
                },
            };
            try p.advance();
            const r = try p.unary();
            l = try p.bin(op, l, r);
        }
    }

    // unary = ("-" | "!") unary | pow
    // tidy: allow(recursion) depth bounded by enter(): max_depth levels
    fn unary(p: *Parser) expr.Error!u32 {
        const kind: Kind = switch (p.tok.tag) {
            .minus => .neg,
            .bang => .not,
            else => return p.pow(),
        };
        const start = p.tok.span;
        const depth = p.depth;
        try p.advance();
        try p.enter();
        const c = try p.unary();
        p.leave();
        assert(p.depth == depth);
        assert(c < p.ast.kind.items.len);
        return p.node(kind, c, 0, start.join(p.spanOf(c)));
    }

    // pow = primary ["^" unary]   (right-associative through unary)
    fn pow(p: *Parser) expr.Error!u32 {
        const base = try p.primary();
        assert(base < p.ast.kind.items.len);
        if (p.tok.tag != .caret) return base;
        const depth = p.depth;
        try p.advance();
        try p.enter();
        const e = try p.unary();
        p.leave();
        assert(p.depth == depth);
        return p.bin(.pow, base, e);
    }

    fn primary(p: *Parser) expr.Error!u32 {
        const t = p.tok;
        var kind: Kind = undefined;
        var a: u32 = 0;
        var b: u32 = 0;
        switch (t.tag) {
            .int => {
                try p.ast.ints.append(p.arena, t.int);
                kind = .int;
                a = @intCast(p.ast.ints.items.len - 1);
            },
            .num => {
                try p.ast.nums.append(p.arena, t.num);
                kind = .num;
                a = @intCast(p.ast.nums.items.len - 1);
            },
            .str => {
                kind = .str;
                a = t.str_start;
                b = t.str_len;
            },
            .true_ => kind = .true_,
            .false_ => kind = .false_,
            .pi => kind = .pi,
            .ident, .ns_ident => {
                try p.advance();
                if (p.tok.tag == .lparen) return p.call(t);
                return p.node(if (t.tag == .ident) .ident else .ns_ident, 0, 0, t.span);
            },
            .lparen => {
                try p.advance();
                const e = try p.expression();
                try p.expect(.rparen, ", expected `)`");
                return e;
            },
            else => return p.unexpected(""),
        }
        try p.advance();
        // Only leaves reach here: literals, `true`/`false`/`pi`.
        assert(t.tag != .eof);
        assert(t.span.start < t.span.end);
        return p.node(kind, a, b, t.span);
    }

    /// `name(args…)`; the current token is `(`.
    fn call(p: *Parser, name: lex.Token) expr.Error!u32 {
        assert(p.tok.tag == .lparen);
        try p.advance();
        const base = p.args.items.len;
        if (p.tok.tag != .rparen) {
            while (true) { // bounded: each pass parses one argument and stops without a comma
                const arg = try p.expression();
                try p.args.append(p.arena, arg);
                if (p.tok.tag != .comma) break;
                try p.advance();
            }
        }
        const close = p.tok.span;
        try p.expect(.rparen, ", expected `,` or `)`");
        const x: u32 = @intCast(p.ast.extra.items.len);
        const argc: u32 = @intCast(p.args.items.len - base);
        try p.ast.extra.append(p.arena, name.span.end);
        try p.ast.extra.appendSlice(p.arena, p.args.items[base..]);
        p.args.shrinkRetainingCapacity(base);
        assert(p.ast.extra.items.len == x + 1 + argc);
        const kind: Kind = if (name.tag == .ident) .call else .ns_call;
        return p.node(kind, x, argc, name.span.join(close));
    }
};

/// Parses `src[start..end]` into nodes allocated in `arena`; spans are absolute in `src`.
pub fn parse(
    arena: std.mem.Allocator,
    src: []const u8,
    start: usize,
    end: usize,
    d: *Diag,
) expr.Error!Ast {
    assert(start <= end);
    assert(end <= src.len);
    const cut = src[0..end];
    var p: Parser = .{ .arena = arena, .src = cut, .tok = undefined, .d = d };
    p.tok = try lex.next(arena, cut, start, &p.ast.pool, d);
    const root = try p.expression();
    if (p.tok.tag != .eof) return p.unexpected("");
    assert(p.depth == 0);
    assert(p.args.items.len == 0);
    assert(root + 1 == p.ast.kind.items.len);
    p.ast.root = root;
    return p.ast;
}

test "parse shapes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var d: Diag = .init(arena.allocator());
    const ast = try parse(arena.allocator(), "f(a, 2) + -b", 0, 12, &d);
    try std.testing.expectEqual(Kind.add, ast.kind.items[ast.root]);
    try std.testing.expectError(error.Expr, parse(arena.allocator(), "1 +", 0, 3, &d));
    try std.testing.expectEqualStrings("unexpected end of expression", d.msg);
}
