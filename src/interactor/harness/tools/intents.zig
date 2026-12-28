//! The sizing intent a design declares for a device: its width, when that is one of the gm/Id
//! functions of a plugin (`gmid.w(device, gm_id, l, id)`), as the cell writes it or through one
//! `param` or `var` row. Read from the text of the bench and of the cells it reaches, so it says
//! what was asked, never what came out. The gm/Id and the current are given as numbers only
//! when they are typed there: a parameter may be set again above.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const expr = @import("../../../entity/expr/expr.zig");
const platform = @import("../../platform/platform.zig");
const reach = @import("recompute/reach.zig");
const recompute = @import("recompute/recompute.zig");

/// What a device was sized by.
pub const Intent = struct {
    /// The width's text.
    w: []const u8,
    gm_id: ?f64 = null,
    id: ?f64 = null,
};

/// The texts of a bench and the cells it reaches.
pub const Intents = struct {
    a: Allocator,
    files: []const reach.File,
    libs: []const [2][]const u8,

    /// Of project bench `rel`.
    pub fn read(rc: *const recompute.Rc, rel: []const u8) !Intents {
        return .{ .a = rc.a, .files = try reach.files(rc, rel), .libs = try reach.libs(rc) };
    }

    /// The intent of the device at `path` (`X1/M2`), null when it declares none or is not found.
    pub fn find(in: *const Intents, path: []const u8) Allocator.Error!?Intent {
        if (in.files.len == 0 or path.len == 0) return null;
        var file = in.files[0]; // the bench
        var names = std.mem.splitScalar(u8, path, '/');
        while (names.next()) |name| {
            if (name.len == 0) return null;
            const inst = instOf(file.bytes, name) orelse return null;
            if (names.peek() == null) return in.ofWidth(file.bytes, inst.w orelse return null);
            file = try in.target(file.rel, inst.ref) orelse return null;
        }
        return null;
    }

    fn target(in: *const Intents, rel: []const u8, ref: []const u8) Allocator.Error!?reach.File {
        const r = doc.library.CellRef.parse(ref) orelse return null;
        const at = reach.dirOf(in.libs, rel, r) orelse return null;
        for ([_][]const u8{ "shcomp", "shprim" }) |ext| {
            const p = try std.fmt.allocPrint(in.a, "{s}/{s}.{s}", .{ at[0], at[1], ext });
            const want = try platform.paths.normal(in.a, p);
            for (in.files) |f| {
                if (std.mem.eql(u8, try platform.paths.normal(in.a, f.rel), want)) return f;
            }
        }
        return null;
    }

    fn ofWidth(in: *const Intents, text: []const u8, raw: []const u8) Allocator.Error!?Intent {
        const typed = try plain(in.a, raw);
        const w = if (defOf(text, typed)) |v| try plain(in.a, v) else typed;
        const call = std.mem.indexOf(u8, w, "gmid.") orelse return null;
        const open = std.mem.indexOfScalarPos(u8, w, call, '(') orelse return null;
        var out: Intent = .{ .w = w };
        if (!std.mem.eql(u8, w[call..open], "gmid.w")) return out;
        out.gm_id = arg(w[open + 1 ..], 1);
        out.id = arg(w[open + 1 ..], 3);
        return out;
    }
};

/// Argument `n` of the call whose text after `(` is `s`, when it is a typed number.
fn arg(s: []const u8, n: usize) ?f64 {
    var depth: usize = 0;
    var k: usize = 0;
    var from: usize = 0;
    for (s, 0..) |c, i| {
        const end = depth == 0 and (c == ',' or c == ')');
        const text = std.mem.trim(u8, s[from..i], " ");
        if (end and k == n) return switch (expr.num_text.parseNum(text)) {
            .ok => |x| x,
            .err => null,
        };
        if (end) {
            k += 1;
            from = i + 1;
            if (c == ')') return null;
        } else if (c == '(') depth += 1 else if (c == ')') depth -= 1;
    }
    return null;
}

/// An instance record: its cell reference and the text of its width.
const Inst = struct { ref: []const u8, w: ?[]const u8 };

/// The `inst` named `name` (any case) in cell text `text`.
fn instOf(text: []const u8, name: []const u8) ?Inst {
    assert(name.len > 0);
    var at: ?Inst = null;
    var mine = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, " ")) {
            if (mine) return at;
            at = null;
            if (!std.mem.startsWith(u8, line, "inst ")) continue;
            var words = std.mem.tokenizeAny(u8, line[5..], " \t\r");
            _ = words.next();
            at = .{ .ref = words.next() orelse continue, .w = null };
            continue;
        }
        const inst = &(at orelse continue);
        const l = std.mem.trim(u8, line, &std.ascii.whitespace);
        const sp = std.mem.indexOfScalar(u8, l, ' ') orelse continue;
        const value = std.mem.trim(u8, l[sp..], " ");
        if (std.mem.eql(u8, l[0..sp], "name")) {
            mine = std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, "\""), name);
        } else if (std.ascii.eqlIgnoreCase(l[0..sp], "w")) inst.w = value;
    }
    return if (mine) at else null;
}

/// The value text of `param` or `var` row `name` in `text`.
fn defOf(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var words = std.mem.splitScalar(u8, l, ' ');
        const kind = words.first();
        if (!std.mem.eql(u8, kind, "param") and !std.mem.eql(u8, kind, "var")) continue;
        if (!std.mem.eql(u8, words.next() orelse continue, name)) continue;
        return std.mem.trim(u8, words.rest(), &std.ascii.whitespace);
    }
    return null;
}

/// A value without its quotes and their escapes.
fn plain(a: Allocator, v: []const u8) Allocator.Error![]const u8 {
    if (v.len < 2 or v[0] != '"' or v[v.len - 1] != '"') return v;
    return std.mem.replaceOwned(u8, a, v[1 .. v.len - 1], "\\\"", "\"");
}

test "a device's intent, through a hierarchy and a parameter row" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tb = "schemify 1 shbench\n\ninst 0a ./ota\n  at 0 0 R0\n  name X1\n  w 3\n";
    const ota = "schemify 1 shcomp\n\n" ++
        "param WT \"gmid.w(\\\"n\\\", GMID, 1u, 2*IB)\"\n\n" ++
        "inst 0b core:nmos4\n  at 0 0 R0\n  name M1\n" ++
        "  w \"gmid.w(\\\"nmos\\\", 12, f(1, 2), 10u)\"\n" ++
        "inst 0c core:nmos4\n  w WT\n  name M2\n\ninst 0d core:nmos4\n  name M3\n  w 1u\n" ++
        "inst 0e core:nmos4\n  name M4\n  W \"2 * gmid.jd(\\\"n\\\", 5)\"\n";
    const in: Intents = .{
        .a = a,
        .files = &.{
            .{ .rel = "x/tb.shbench", .bytes = tb }, .{ .rel = "x/ota.shcomp", .bytes = ota },
        },
        .libs = &.{.{ "", "." }},
    };
    const m1 = (try in.find("X1/M1")).?;
    try t.expectEqualStrings("gmid.w(\"nmos\", 12, f(1, 2), 10u)", m1.w);
    try t.expectEqual(@as(?f64, 12), m1.gm_id);
    try t.expectEqual(@as(?f64, 10e-6), m1.id);
    const m2 = (try in.find("X1/m2")).?;
    try t.expectEqualStrings("gmid.w(\"n\", GMID, 1u, 2*IB)", m2.w);
    try t.expectEqual(@as(?f64, null), m2.gm_id); // a parameter's value is not guessed
    try t.expectEqual(@as(?f64, null), m2.id);
    try t.expect((try in.find("X1/M4")).?.gm_id == null);
    for ([_][]const u8{ "X1/M3", "X1/M9", "X2/M1", "M1", "X1" }) |p| {
        try t.expect(try in.find(p) == null);
    }
}
