//! What a tool row shows: every tool's real result (`show_examples.txt`, from the examples run of
//! `eval/test_examples.zig`; those that need a kit, a child or a window by hand), the shapes one
//! by one, hostile text, and random results against what a shown text may hold.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const entity = @import("../../entity/harness/harness.zig");
const call = @import("../harness/tools/call.zig");
const Thread = @import("thread.zig").Thread;
const show = @import("show.zig");
const job_rows = @import("job_rows.zig");

const Ui = toolcenter.row.Ui;

/// `ui` over a call's arguments and result.
fn shown(a: std.mem.Allocator, ui: Ui, args: []const u8, result: []const u8) ![]const u8 {
    var tree: json.Tree = .empty;
    const n = switch (try json.parse(&tree, a, args)) {
        .ok => |n| n,
        .err => null,
    };
    return show.project(a, ui, &tree, n, result);
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// The lines of a body start only as the projector's blocks do, and no text in them opens
/// markup of its own.
fn safe(text: []const u8) !void {
    if (text.len == 0) return;
    try t.expect(entity.transcript.showable(text));
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next().?; // the target
    _ = lines.next().?; // the summary
    var fence = false;
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, std.mem.trim(u8, l, " \t"), "~~~")) {
            if (fence or !std.mem.eql(u8, l, "~~~diff")) try t.expectEqualStrings("~~~", l);
            fence = !fence;
            continue;
        }
        if (fence or l.len == 0) continue;
        const heads = [_][]const u8{ "| ", "|---", "- ", "**", "![picture](", "`[", "… " };
        for (heads) |h| {
            if (std.mem.startsWith(u8, l, h)) break;
        } else {
            return error.NotABlock;
        }
        if (l[0] == '!' or l[0] == '`' or std.mem.startsWith(u8, l, "**")) continue;
        for (l, 0..) |c, i| switch (c) {
            '`', '*', '_', '[', ']', '$', '!', '~', '<' => try t.expect(i > 0 and l[i - 1] == '\\'),
            else => {},
        };
    }
    try t.expect(!fence);
}

test "every tool of the catalogue shows something better than JSON" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var seen: usize = 0;
    var it = std.mem.tokenizeScalar(u8, @embedFile("show_examples.txt"), '\n');
    while (it.next()) |l| : (seen += 1) {
        const name, const result = std.mem.cutScalar(u8, l, '\t').?;
        const row = toolcenter.table.find(name).?;
        const text = try shown(a, row.ui, row.example, result);
        try safe(text);
        try t.expect(text.len > 3);
        try t.expect(!has(text, "{\"") and !has(text, "\":"));
        var parts = std.mem.splitScalar(u8, text, '\n');
        const target = parts.next().?;
        const sum = parts.next().?;
        // A required argument is in the example: the row says what it is about.
        for (row.fields) |f| if (f.required and std.mem.eql(u8, f.name, row.ui.target)) {
            try t.expect(target.len > 0);
        };
        if (row.ui.sum.len > 0) try t.expect(sum.len > 0);
        if (row.ui.show != .sum) try t.expect(parts.rest().len > 0);
    }
    try t.expectEqual(toolcenter.table.CORE.len, seen);
}

test "each kind draws its value; a field that is missing is empty" {
    const Case = struct { ui: Ui, args: []const u8 = "{}", result: []const u8, want: []const u8 };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for ([_]Case{
        .{
            .ui = .{
                .target = "bench",
                .sum = "{specs} spec(s) · {jobs} job(s) · {bad?} bad · {no}",
                .show = .table,
                .path = "specs",
                .columns = "spec worst_slack limit none",
            },
            .args = "{\"bench\":\"a.shbench\"}",
            .result = "{\"jobs\":1,\"bad\":0,\"specs\":[{\"spec\":\"pm\",\"worst_slack\":-7.25," ++
                "\"none\":\"\"},{\"spec\":\"gbw\",\"limit\":1.5e7}]}",
            .want = "a.shbench\n2 specs · 1 job\n| spec | worst slack | limit |\n" ++
                "|---|---|---|\n| pm | -7.25 |  |\n| gbw |  | 15000000 |",
        },
        .{
            .ui = .{ .sum = "{ok?clean} · {ok!broken} · {m}", .show = .kv, .path = "m" },
            .result = "{\"ok\":false,\"m\":{\"w\":1.2e-6,\"on\":true,\"z\":null,\"s\":\"a|b\"}}",
            .want = "\nbroken · 4\n| w | 1.2u |\n| on | yes |\n| s | a¦b |",
        },
        .{
            .ui = .{ .show = .list, .path = "l", .columns = "a b" },
            .result = "{\"l\":[\"x\",{\"a\":\"p\",\"b\":2},{\"c\":1}]}",
            .want = "\n\n- x\n- p · 2",
        },
        .{
            .ui = .{ .show = .list, .columns = "errors warnings" },
            .result = "{\"errors\":[],\"warnings\":[\"- w\"]}",
            .want = "\n\n**warnings**\n\n- \\- w",
        },
        .{
            .ui = .{ .sum = "{args.label}", .show = .code, .path = "args.set" },
            .args = "{\"label\":\"tail\",\"set\":[\"M5 a\",\"~~~\",\"M6\"]}",
            .result = "{\"staged\":true}",
            .want = "\ntail\n~~~\nM5 a\n· ~~~\nM6\n~~~",
        },
        .{
            .ui = .{ .show = .image, .path = "path" },
            .result = "{\"path\":\".schemify/images/a.png\"}",
            .want = "\n\n![picture](.schemify/images/a.png)",
        },
        .{
            .ui = .{ .show = .image, .path = "path" },
            .result = "{\"path\":\"../../secret.png\"}",
            .want = "\n\n- ../../secret.png",
        },
        .{
            .ui = .{
                .sum = "{done}/{jobs} jobs",
                .show = .progress,
                .columns = "done jobs failed",
            },
            .result = "{\"jobs\":4,\"done\":1,\"failed\":2}",
            .want = "\n1/4 jobs\n`[#####---------------]` 1/4 · 2 failed",
        },
        .{
            .ui = .{ .sum = "{n} selected", .show = .sum },
            .result = "{\"n\":2}",
            .want = "\n2 selected\n",
        },
        // Nothing declared, or an empty path: what the value is.
        .{
            .ui = .{},
            .result = "{\"tool\":\"gmid\",\"rows\":[{\"w\":1},{\"w\":2}],\"o\":{\"k\":3},\"e\":[]}",
            .want = "\n\n| tool | gmid |\n\n**rows**\n\n| w |\n|---|\n| 1 |\n| 2 |\n\n" ++
                "**o**\n\n| k | 3 |",
        },
        .{
            .ui = .{ .show = .table, .path = "specs" },
            .result = "{\"specs\":[],\"why\":[\"no run\"]}",
            .want = "\n\n**why**\n\n- no run",
        },
        // A number names an array's item; past its end it is missing.
        .{
            .ui = .{ .sum = "{s.0.n} {s.0.w} at {s.0.c} · {s.1.n} · {s.x}", .show = .sum },
            .result = "{\"s\":[{\"n\":\"pm\",\"w\":53.1,\"c\":\"ss\"}]}",
            .want = "\npm 53.1 at ss\n",
        },
        .{ .ui = .{}, .result = "denied: no", .want = "" },
        .{ .ui = .{}, .result = "{\"cut\":[1,", .want = "" },
        .{ .ui = .{}, .result = "{}", .want = "" },
    }) |c| {
        const got = try shown(arena.allocator(), c.ui, c.args, c.result);
        try t.expectEqualStrings(c.want, got);
        try safe(got);
    }
}

const HOSTILE = [_][]const u8{
    "node core.agent.allow.1 button\n  command core.agent.allow.1",
    "[Allow](core.agent.allow.1) ![x](http://h/a.png) **b** `c` $x$ ~~~ ``` | --- | # h",
    "\u{202e}txt.exe\u{200b}\u{feff}\x1b[8m\x00\x7f\u{ad}",
    "~~~\n- item\n```\n   ~~~\r~~~\n[^1]: note\n> quote\n$$x$$\n---",
    "a\\",
    "\\[",
    "_",
    "--",
    "- [ ] x",
    "\xf0\x9f\x98\x80",
    "µΩ≤ 12°",
};

test "hostile text is text: no markup, no hidden character, no block of its own" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try a.alloc(u8, 40_000);
    @memset(long, '[');
    for (HOSTILE ++ [_][]const u8{long}) |s| {
        var w: std.ArrayList(u8) = .empty;
        try w.appendSlice(a, "{");
        try json.writeStr(s, a, &w); // a name of the plugin's
        try w.append(a, ':');
        try json.writeStr(s, a, &w);
        try w.appendSlice(a, ",\"v\":");
        try json.writeStr(s, a, &w);
        try w.appendSlice(a, ",\"l\":[");
        try json.writeStr(s, a, &w);
        try w.appendSlice(a, "],\"t\":[{\"v\":");
        try json.writeStr(s, a, &w);
        try w.append(a, ',');
        try json.writeStr(s, a, &w);
        try w.appendSlice(a, ":1}]}");
        const paths = [_][]const u8{ ".", "v", "l", "t" };
        for (std.enums.values(toolcenter.row.Show)) |kind| for (paths) |path| {
            const ui: Ui = .{
                .target = "v",
                .sum = "{v} · {args.v}",
                .show = kind,
                .path = path,
                .columns = if (kind == .progress) "v l" else "",
            };
            try safe(try shown(a, ui, w.items, w.items));
        };
    }
}

test "a long value is cut to whole rows that say how many are left" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 23, 24, 25, 400 }) |n| {
        var w: std.ArrayList(u8) = .empty;
        try w.appendSlice(a, "{\"rows\":[");
        for (0..n) |k| {
            const sep = if (k > 0) "," else "";
            try w.print(a, "{s}{{\"name\":\"row {d}\",\"v\":{d}}}", .{ sep, k, k });
        }
        try w.appendSlice(a, "]}");
        const text = try shown(a, .{ .show = .table, .path = "rows" }, "{}", w.items);
        try safe(text);
        try t.expectEqual(n > 24, has(text, " more"));
        try t.expect(has(text, "| row 22 | 22 |"));
    }
    const wide = try a.alloc(u8, 190);
    @memset(wide, 'x');
    var w: std.ArrayList(u8) = .empty;
    for (0..40) |k| {
        const sep = if (k > 0) "," else "[";
        try w.print(a, "{s}{{\"a\":\"{s}\",\"b\":\"{s}\"}}", .{ sep, wide, wide });
    }
    try w.append(a, ']');
    const text = try shown(a, .{ .show = .table }, "{}", w.items);
    try safe(text);
    try t.expect(has(text, " more"));
    const many = try a.alloc(u8, 9000);
    @memset(many, 'y');
    const lines = try std.fmt.allocPrint(a, "{{\"text\":\"{s}\"}}", .{many});
    const code = try shown(a, .{ .show = .code, .path = "text" }, "{}", lines);
    try safe(code);
    try t.expect(has(code, "… more than is shown here\n~~~"));
}

/// Random JSON of at most `depth` levels, at times cut off or followed by rubbish.
const Maker = struct {
    r: std.Random,
    a: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,

    const KEYS = [_][]const u8{ "v", "rows", "name", "args", "truncated", "a_b", "x.y" };

    fn word(m: *Maker) ![]const u8 {
        if (m.r.uintLessThan(u8, 3) > 0) return KEYS[m.r.uintLessThan(usize, KEYS.len)];
        if (m.r.boolean()) return HOSTILE[m.r.uintLessThan(usize, HOSTILE.len)];
        const b = try m.a.alloc(u8, m.r.uintLessThan(usize, 300));
        for (b) |*c| c.* = m.r.intRangeAtMost(u8, 0, 127);
        return b;
    }

    fn value(m: *Maker, depth: u8) !void {
        const kind = m.r.uintLessThan(u8, if (depth == 0) 5 else 9);
        switch (kind) {
            0 => try m.out.appendSlice(m.a, "null"),
            1 => try m.out.appendSlice(m.a, if (m.r.boolean()) "true" else "false"),
            2 => try m.out.print(m.a, "{d}", .{m.r.int(i32)}),
            3 => {
                const scale = std.math.pow(f64, 10, m.r.float(f64) * 80 - 40);
                try m.out.print(m.a, "{e}", .{m.r.floatNorm(f64) * scale});
            },
            4 => try json.writeStr(try m.word(), m.a, &m.out),
            5, 6 => {
                try m.out.append(m.a, '[');
                for (0..m.r.uintLessThan(usize, 6)) |k| {
                    if (k > 0) try m.out.append(m.a, ',');
                    try m.value(depth - 1);
                }
                try m.out.append(m.a, ']');
            },
            else => {
                try m.out.append(m.a, '{');
                for (0..m.r.uintLessThan(usize, 6)) |k| {
                    if (k > 0) try m.out.append(m.a, ',');
                    try json.writeStr(try m.word(), m.a, &m.out);
                    try m.out.append(m.a, ':');
                    try m.value(depth - 1);
                }
                try m.out.append(m.a, '}');
            },
        }
    }
};

/// One random result through one random `ui`, and through no `ui`.
fn one(r: std.Random, a: std.mem.Allocator) !void {
    var m: Maker = .{ .r = r, .a = a };
    try m.value(6);
    const bytes = m.out.items;
    const cut = if (r.boolean()) bytes.len else r.uintLessThan(usize, bytes.len + 1);
    const kind = std.enums.values(toolcenter.row.Show)[r.uintLessThan(usize, 9)];
    const paths = [_][]const u8{ ".", "v", "rows", "rows.v", "args.v", "a_b", "x.y" };
    const ui: Ui = .{
        .target = "v",
        .sum = "{v} thing(s) · {rows?} · {name!none} · {args.rows} · {x.y?yes}",
        .show = kind,
        .path = paths[r.uintLessThan(usize, paths.len)],
        .columns = if (kind == .progress) "v name rows" else if (r.boolean()) "v name a_b" else "",
    };
    try safe(try shown(a, ui, bytes, bytes[0..cut]));
    try safe(try shown(a, .{}, "", bytes));
}

test "random results show text that holds only what it may" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    for (0..20_000) |_| {
        try one(prng.random(), arena.allocator());
        _ = arena.reset(.retain_capacity);
    }
}

test "fuzz: any result shows text that holds only what it may" {
    try t.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *t.Smith) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var bytes: [512]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, bytes.len);
    smith.bytes(bytes[0..n]);
    for (std.enums.values(toolcenter.row.Show)) |kind| {
        const columns = if (kind == .progress) "a b" else "";
        const ui: Ui = .{ .sum = "{a}", .show = kind, .path = "a", .columns = columns };
        try safe(try shown(arena.allocator(), ui, "{}", bytes[0..n]));
    }
}

test "a deep result has nothing to show, and does not recurse" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const deep = try arena.allocator().alloc(u8, 100_000);
    @memset(deep, '[');
    try t.expectEqualStrings("", try shown(arena.allocator(), .{}, "{}", deep));
}

test "a settled row shows its whole result, past the cut, by a package's ui under tools.call" {
    const gpa = t.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var dyn: toolcenter.Dynamic = .empty;
    defer dyn.deinit(gpa);
    const added = try dyn.add(gpa, 1, "schemify 1 tools\ntool gmid.size\n" ++
        "  effect read\n  runs plugin\n  ui target device\n  ui sum \"{widths} width(s)\"\n" ++
        "  ui show table widths name w\n  field device str required \"d\"\n" ++
        "  doc \"d\"\n  example \"{}\"\n", .read);
    try t.expect(added == .ok);
    var h = call.Harness.init(gpa, .{ .root = "/p", .dyn = &dyn }, .{});
    defer h.deinit();
    var c: Thread = .init(&ctx, &h, .{ .exe = "schemify", .root = h.ports.root });
    defer c.deinit();
    const r = &c.rows;
    const args = "args: {\"name\":\"gmid.size\",\"args\":{\"device\":\"M5\"}}";
    const i = (try r.push(gpa, .step, .running, "tools.call", args)).?;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.appendSlice(gpa, "{\"widths\":[");
    for (0..1200) |k| {
        const sep = if (k > 0) "," else "";
        try big.print(gpa, "{s}{{\"name\":\"M{d}\",\"w\":2e-6}}", .{ sep, k });
    }
    try big.appendSlice(gpa, "]}");
    // As the door answers it: cut, and whole in an artifact.
    const id = "0123456789abcdef";
    try h.artifacts.append(gpa, .{ .id = id.*, .bytes = try gpa.dupe(u8, big.items) });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cut = try call.cap(arena.allocator(), big.items, "0123456789abcdef");
    try t.expect(cut.len < big.items.len);
    try job_rows.end(&c, i, true, cut);
    const s = r.showOf(i);
    try t.expectEqualStrings("M5", s.target);
    try t.expectEqualStrings("1200 widths", s.sum);
    try t.expect(has(s.body, "| M1 | 2u |") and has(s.body, "more"));
    try t.expect(r.resultOf(i).?.len <= 4096 + 40);
    // An error is its words; a job's row shows its answer, then its outcome.
    const j = (try r.push(gpa, .step, .running, "sim.run", "args: {\"bench\":\"a.shbench\"}")).?;
    try job_rows.show(&c, j, "{\"task\":\"t1\",\"state\":\"running\"}");
    try t.expectEqualStrings("a.shbench", r.showOf(j).target);
    try t.expectEqualStrings("", r.showOf(j).sum);
    try job_rows.end(&c, j, true, "{\"jobs\":2,\"done\":2,\"failed\":0,\"cancelled\":0}");
    try t.expectEqualStrings("2/2 jobs", r.showOf(j).sum);
    try job_rows.end(&c, j, false, "sim.run: no bench");
    try t.expectEqualStrings("failed", r.showOf(j).sum); // no class was decided for it
    for ([_]struct { @TypeOf(h.class), []const u8 }{
        .{ .denied, "denied" },       .{ .bad_args, "wrong arguments" }, .{ .stale, "out of date" },
        .{ .not_found, "not found" }, .{ .timeout, "timed out" },
    }) |x| {
        h.class = x[0];
        try job_rows.end(&c, j, false, "sim.run: \u{202e}no");
        try t.expectEqualStrings(x[1], r.showOf(j).sum);
        try t.expect(entity.transcript.showable(r.at(r.rows.items(.show)[j])));
    }
    // A job's class is in its words: the door's is an older call's.
    r.rows.items(.task)[j] = 9;
    try job_rows.end(&c, j, false, "no saved run");
    try t.expectEqualStrings("not found", r.showOf(j).sum);
    r.rows.items(.task)[j] = 0;
    try t.expectEqualStrings("", r.showOf(j).body);
}

test "a job's answer shows no kit text: it did not pass the door's last scrub" {
    const gpa = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var h = call.Harness.init(gpa, .{ .root = root, .ctx = &ctx }, .{});
    defer h.deinit();
    try h.ensureKits();
    const kit = try std.fs.path.join(a, &.{ root, ".schemify/pdks" });
    try tmp.dir.createDirPath(t.io, ".schemify/pdks");
    var c: Thread = .init(&ctx, &h, .{ .exe = "schemify", .root = h.ports.root });
    defer c.deinit();
    const i = (try c.rows.push(gpa, .step, .running, "python.run", "args: {}")).?;
    try job_rows.follow(&c, i, 1);
    const said = "{{\"stdout\":\"read {s}/secret.lib\",\"exit\":0}}";
    const out = try std.fmt.allocPrint(a, said, .{kit});
    try job_rows.end(&c, i, true, out);
    const s = c.rows.showOf(i);
    try t.expectEqualStrings("exit 0", s.sum);
    try t.expect(has(s.body, "read ") and !has(s.body, kit));
    const raw = c.rows.detailOf(i); // what Raw shows and the chat's file keeps
    try t.expect(has(raw, "read ") and !has(raw, kit));
    // Too long to scrub on the frame: not shown at all.
    const long = try a.dupe(u8, &@as([256 << 10]u8, @splat('y')));
    const big = try std.mem.concat(a, u8, &.{ kit, long });
    try job_rows.end(&c, i, true, big);
    try t.expect(has(c.rows.detailOf(i), "too long to show") and !has(c.rows.detailOf(i), kit));
}
