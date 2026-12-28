//! Test helpers: the default UI read from `builtin/default-ui`, parse-and-compose fixtures, and
//! file reads. Tests run from the repository root.

// tidy: allow-file(allocation-in-loop) fixtures built once per test

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ui = @import("../ui.zig");
const default_ui = @import("default_ui");

const Strings = ui.Strings;
const Sym = ui.Sym;
const Contribution = ui.Contribution;
const Reject = ui.Reject;

/// The default UI's records, by the names `read` gives them under: the build makes them of
/// `builtin/default-ui/*.lua`.
pub const UI_RECORDS = "ui.records";
pub const KEYMAP_RECORDS = "keymap.records";
pub const MODERN_RECORDS = "modern.records";

/// Reads `path` (relative to the repository root), or one of the names above; the caller frees it.
pub fn read(gpa: Allocator, path: []const u8) ![]u8 {
    assert(path.len > 0);
    for ([_][2][]const u8{
        .{ UI_RECORDS, default_ui.ui },
        .{ KEYMAP_RECORDS, default_ui.keymap },
        .{ MODERN_RECORDS, default_ui.modern },
        .{ "core_layer.records", @embedFile("core_layer.records") },
    }) |x| if (std.mem.eql(u8, path, x[0])) return gpa.dupe(u8, x[1]);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 << 20));
    assert(bytes.len < 64 << 20);
    return bytes;
}

/// The `DEFAULT_UI`: ui.records then keymap.records; the caller frees it.
pub fn defaultUi(gpa: Allocator) ![]u8 {
    const a = try read(gpa, UI_RECORDS);
    defer gpa.free(a);
    const b = try read(gpa, KEYMAP_RECORDS);
    defer gpa.free(b);
    const out = try std.mem.concat(gpa, u8, &.{ a, b });
    assert(out.len == a.len + b.len);
    return out;
}

/// Parses `text` and asserts it has no rejected line.
pub fn parseClean(gpa: Allocator, s: *Strings, text: []const u8) !Contribution {
    var c: Contribution = .{};
    errdefer c.deinit(gpa);
    var rej: std.ArrayList(Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, s, text, &c, &rej);
    try std.testing.expectEqualSlices(Reject, &.{}, rej.items);
    return c;
}

/// The default UI composed with `plugins` (named `plugin0`, …), as the test fixture.
pub const Fixture = struct {
    strings: Strings = .{},
    base: Contribution = .{},
    plugins: std.ArrayList(Contribution) = .empty,
    names: std.ArrayList(Sym) = .empty,
    tables: ui.UiTables = .{},

    pub fn init(gpa: Allocator, plugins: []const []const u8) !Fixture {
        var f: Fixture = .{};
        errdefer f.deinit(gpa);
        const src = try defaultUi(gpa);
        defer gpa.free(src);
        f.base = try parseClean(gpa, &f.strings, src);
        for (plugins, 0..) |p, i| {
            try f.plugins.append(gpa, try parseClean(gpa, &f.strings, p));
            var buf: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&buf, "plugin{d}", .{i});
            try f.names.append(gpa, try f.strings.intern(gpa, name));
        }
        try f.recompose(gpa);
        assert(f.plugins.items.len == plugins.len);
        return f;
    }

    pub fn recompose(f: *Fixture, gpa: Allocator) !void {
        var list: [16]ui.Plugin = undefined;
        assert(f.plugins.items.len <= list.len);
        for (f.plugins.items, f.names.items, 0..) |*c, n, i| {
            list[i] = .{ .name = n, .contribution = c };
        }
        const t = try ui.compose(gpa, &f.strings, &f.base, list[0..f.plugins.items.len], false);
        f.tables.deinit(gpa);
        f.tables = t;
    }

    pub fn deinit(f: *Fixture, gpa: Allocator) void {
        f.tables.deinit(gpa);
        for (f.plugins.items) |*c| c.deinit(gpa);
        f.plugins.deinit(gpa);
        f.names.deinit(gpa);
        f.base.deinit(gpa);
        f.strings.deinit(gpa);
        f.* = undefined;
    }

    /// The handle of an interned string; fails the test when it was never interned.
    pub fn sym(f: *const Fixture, s: []const u8) Sym {
        return f.strings.find(s) orelse std.debug.panic("{s} not interned", .{s});
    }

    /// The composed row of node `s`.
    pub fn node(f: *const Fixture, s: []const u8) ui.NodeIx {
        return f.tables.nodes.find(f.sym(s)) orelse std.debug.panic("{s} not composed", .{s});
    }

    /// The text of prop `p` of node row `i`.
    pub fn text(f: *const Fixture, p: ui.Prop, i: ui.NodeIx) []const u8 {
        return f.strings.get(f.tables.nodes.prop(p)[i]);
    }
};
