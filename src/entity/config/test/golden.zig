//! The five goldens (tests/fixtures/config/PROVENANCE): each `.cases` file run case by case through
//! `Config.fromSource` (and `fire`), printed in the oracle's format, and compared with the
//! `.expected` file the oracle wrote.
// tidy: allow-file(print-in-loop) diagnostics printed only when a test fails
// tidy: allow-file(missing-assertion) test harness: the expectations are its assertions
// tidy: allow-file(nested-growable) test harness: per-case lists, freed with the arena

// tidy: allow-file(allocation-in-loop, missing-reserve) test helpers: small inputs, the test arena
const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;

const Allocator = std.mem.Allocator;
const Out = std.ArrayList(u8);

const Fire = struct { event: config.Event, doc: ?u32 };

const Case = struct {
    name: []const u8,
    files: std.ArrayList(config.File) = .empty,
    init: Out = .empty,
    fires: std.ArrayList(Fire) = .empty,
    current: ?u32 = null,
    docs: std.ArrayList([]const config.view.Cell) = .empty,
};

fn parseCases(a: Allocator, text: []const u8) ![]Case {
    var cases: std.ArrayList(Case) = .empty;
    var bodies: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "== ")) {
            try cases.append(a, .{ .name = line[3..] });
            try bodies.append(a, .empty);
        } else if (bodies.items.len != 0) try bodies.items[bodies.items.len - 1].append(a, line);
    }
    // `str::lines` drops the empty piece after a final newline.
    if (bodies.items.len != 0) {
        const last = &bodies.items[bodies.items.len - 1];
        if (last.items.len != 0 and last.items[last.items.len - 1].len == 0 and std.mem.endsWith(
            u8,
            text,
            "\n",
        )) _ = last.pop();
    }
    for (cases.items, bodies.items) |*c, b| try fill(a, c, b.items);
    return cases.items;
}

fn fill(a: Allocator, c: *Case, body: []const []const u8) !void {
    var has_files = false;
    for (body) |l| has_files = has_files or std.mem.startsWith(u8, l, "-- @file ");
    var init_lines: std.ArrayList([]const u8) = .empty;
    var file_text: std.ArrayList(Out) = .empty;
    const INIT = std.math.maxInt(usize);
    var section: ?usize = if (has_files) null else INIT;
    for (body) |line| {
        if (std.mem.startsWith(u8, line, "-- @file ")) {
            try c.files.append(a, .{ .path = std.mem.trim(u8, line[9..], " "), .bytes = "" });
            try file_text.append(a, .empty);
            section = c.files.items.len - 1;
        } else if (has_files and std.mem.eql(u8, line, "-- @init")) {
            section = INIT;
        } else if (std.mem.startsWith(u8, line, "-- @fire ")) {
            var w = std.mem.tokenizeScalar(u8, line[9..], ' ');
            const ev = config.Event.parse(w.next().?).?;
            const d = w.next().?;
            try c.fires.append(
                a,
                .{
                    .event = ev,
                    .doc = if (std.mem.eql(u8, d, "-")) null else try std.fmt.parseInt(u32, d, 10),
                },
            );
        } else if (std.mem.startsWith(u8, line, "-- @view ")) {
            var w = std.mem.tokenizeScalar(u8, line[9..], ' ');
            const cur = w.next().?;
            c.current = if (std.mem.eql(u8, cur, "-")) null else try std.fmt.parseInt(u32, cur, 10);
            while (w.next()) |cell| {
                const eq = std.mem.indexOfScalar(u8, cell, '=').?;
                const row = try a.dupe(config.view.Cell, &.{
                    .{
                        .int = try std.fmt.parseInt(i64, cell[0..eq], 10),
                    },
                    .{ .int = 1 },
                    .{ .int = 0 },
                    .{ .text = "" },
                    .{
                        .text = cell[eq + 1 ..],
                    },
                });
                try c.docs.append(a, row);
            }
        } else if (section == INIT) {
            try init_lines.append(a, line);
        } else if (section) |i| {
            try file_text.items[i].appendSlice(a, line);
            try file_text.items[i].append(a, '\n');
        }
    }
    for (c.files.items, file_text.items) |*f, t| f.bytes = t.items;
    for (init_lines.items, 0..) |l, i| {
        if (i != 0) try c.init.append(a, '\n');
        try c.init.appendSlice(a, l);
    }
    try c.init.append(a, '\n');
}

fn esc(a: Allocator, out: *Out, s: []const u8) !void {
    for (s) |b| switch (b) {
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\t' => try out.appendSlice(a, "\\t"),
        else => try out.append(a, b),
    };
}

fn emit(a: Allocator, out: *Out, reqs: []const config.Request) !void {
    for (reqs) |r| switch (r) {
        .command => |cm| {
            try out.appendSlice(a, "C ");
            try esc(a, out, cm.name);
            try out.append(a, '\t');
            try esc(a, out, cm.args);
            try out.append(a, '\n');
        },
        .notify => |n| {
            try out.appendSlice(a, switch (n.level) {
                .err => "E ",
                .warn => "W ",
                .info => "I ",
            });
            try esc(a, out, n.text);
            try out.append(a, '\n');
        },
    };
}

fn runCase(a: Allocator, c: *const Case, out: *Out) !void {
    try out.print(a, "== {s}\n", .{c.name});
    const root: ?[]const u8 = if (c.files.items.len != 0) "<root>" else null;
    var reqs: std.ArrayList(config.Request) = .empty;
    var cfg = try config.Config.fromSource(h.gpa, c.init.items, root, c.files.items, a, &reqs);
    defer cfg.deinit();
    try emit(a, out, reqs.items);
    const t = &cfg.table;
    for (t.plugin_opts.items) |p| {
        try out.print(a, "P {s} ", .{p.key});
        try esc(a, out, p.literal);
        try out.print(a, " {s}\n", .{p.layer.debugName()});
    }
    for (config.options.OPTIONS, 0..) |o, i| {
        if (t.opts_set & (@as(u64, 1) << @intCast(i)) == 0) continue;
        var txt: Out = .empty;
        try config.options.textOf(a, &txt, t.opts.get(i), o.kind);
        try out.print(a, "O {s} ", .{o.key});
        try esc(a, out, txt.items);
        try out.append(a, '\n');
    }
    const v: config.View = .{ .current = c.current, .docs = .{ .rows = c.docs.items } };
    for (c.fires.items, 1..) |f, n| {
        try out.print(a, "== fire {d}\n", .{n});
        var fr: std.ArrayList(config.Request) = .empty;
        const fields: []const config.Field = if (f.doc) |d| &.{
            .{ .name = "doc", .value = d },
        } else &.{};
        try cfg.fire(f.event, fields, &v, a, &fr);
        try emit(a, out, fr.items);
    }
}

fn golden(name: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(h.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = std.Io.Dir.cwd();
    const cases_path = try std.fmt.allocPrint(a, "tests/fixtures/config/{s}.cases", .{name});
    const want_path = try std.fmt.allocPrint(a, "tests/fixtures/config/{s}.expected", .{name});
    const cases = try parseCases(
        a,
        try dir.readFileAlloc(std.testing.io, cases_path, a, .limited(1 << 20)),
    );
    const want = try dir.readFileAlloc(std.testing.io, want_path, a, .limited(1 << 20));
    var got: Out = .empty;
    for (cases) |*c| try runCase(a, c, &got);
    if (std.mem.eql(u8, want, got.items)) return;
    var wl = std.mem.splitScalar(u8, want, '\n');
    var gl = std.mem.splitScalar(u8, got.items, '\n');
    var case_name: []const u8 = "";
    var bad: usize = 0;
    // bounded: both line lists end
    while (true) {
        const w = wl.next();
        const g = gl.next();
        if (w == null and g == null) break;
        if (w) |x| if (std.mem.startsWith(u8, x, "== ") and !std.mem.startsWith(u8, x, "== fire")) {
            case_name = x;
        };
        if (!std.mem.eql(u8, w orelse "<eof>", g orelse "<eof>")) {
            std.debug.print(
                "{s} {s}:\n  main: {s}\n  zig:  {s}\n",
                .{ name, case_name, w orelse "<eof>", g orelse "<eof>" },
            );
            bad += 1;
            if (bad > 12) break;
        }
    }
    return error.GoldenMismatch;
}

test "golden numbers" {
    try golden("numbers");
}

test "golden text_of" {
    try golden("text_of");
}

test "golden errors" {
    try golden("errors");
}

test "golden locations" {
    try golden("locations");
}

test "golden fire" {
    try golden("fire");
}
