//! Libraries: manifest and lockfile rows; `root` and `place`; index hashes and lock status;
//! resolution per; snapping journaled snapped; `E030`; redundant overrides (W002) report and
//! canonicalizer.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;
const Project = doc.project.Project;
const Op = doc.Op;
const Allocator = std.mem.Allocator;
const File = doc.index.File;

const DEV =
    \\schemify 1 shprim
    \\
    \\pin D inout 0 0
    \\
    \\param L 0.15
    \\  grid 0.005
    \\param W 1
    \\  step 0.5
    \\  min 0.25
    \\param ad 0
    \\  computed W*0.29
    \\
    \\impl spice spice
    \\
;

const Fx = struct {
    manifest: []u8,
    lock: []u8,
    fn load() !Fx {
        return .{
            .manifest = try common.fixture("schemify.project"),
            .lock = try common.fixture("schemify.lock"),
        };
    }
    fn free(f: Fx) void {
        gpa.free(f.manifest);
        gpa.free(f.lock);
    }
};

fn newProject(m: ?[]const u8, l: ?[]const u8, seed: u64) !Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    return Project.init(gpa, m, l, seed, &diags);
}

fn index(
    p: *Project,
    name: []const u8,
    resolved: []const u8,
    files: []const File,
) !doc.library.LockStatus {
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    return p.indexLibrary(gpa, name, resolved, files, &pd);
}

test "manifest and lockfile parse into rows" {
    const fx = try Fx.load();
    defer fx.free();
    var p = try newProject(fx.manifest, fx.lock, 3);
    defer p.deinit(gpa);
    const names = p.libs.rows.items(.name);
    const want = [_][]const u8{ "", "sky130", "analog", "mine", "core" };
    try std.testing.expectEqual(want.len, names.len);
    for (want, names) |w, n| try std.testing.expectEqualStrings(w, n);
    const src = p.libs.rows.items(.source);
    try std.testing.expect(src[0] == .project);
    try std.testing.expectEqualStrings(
        "https://github.com/example/sky130-schemify",
        src[1].git.url,
    );
    try std.testing.expectEqualStrings("v1.2.0", src[1].git.rev);
    try std.testing.expectEqualStrings("libs/sky130", p.libs.rows.items(.subdir)[1].?);
    try std.testing.expect(src[2] == .url);
    try std.testing.expectEqualStrings("./lib", src[3].path);
    try std.testing.expect(src[4] == .builtin);
    try std.testing.expectEqual(1, p.manifest.plugins.len);
    try std.testing.expectEqualStrings("PDK_ROOT", p.manifest.sets[0].name);
    try std.testing.expectEqualStrings("/opt/pdk", p.manifest.sets[0].value);
    const ln = p.lock.rows.items(.name);
    for (
        [_][]const u8{ "analog", "sky130", "gmid-lut" },
        ln,
    ) |w, n| try std.testing.expectEqualStrings(w, n);
    const wl = try p.writeLock(gpa);
    defer gpa.free(wl);
    try std.testing.expectEqualStrings(fx.lock, wl);
    var bare = try newProject(null, null, 0);
    defer bare.deinit(gpa);
    try std.testing.expectEqual(2, bare.libs.rows.len);
    try std.testing.expect(!p.nda());
    try std.testing.expect(!bare.nda());
    for ([_][]const u8{ "true", "false", "yes" }) |v| {
        var buf: [64]u8 = undefined;
        var q = try newProject(
            try std.fmt.bufPrint(&buf, "schemify 1 project\n\nset nda {s}\n", .{v}),
            null,
            0,
        );
        defer q.deinit(gpa);
        try std.testing.expectEqual(std.mem.eql(u8, v, "true"), q.nda());
    }
    try std.testing.expectEqual(null, bare.manifest.init);
    try std.testing.expectEqual(null, p.manifest.init);
    var wi = try newProject("schemify 1 project\n  init lua/project.lua\n", null, 0);
    defer wi.deinit(gpa);
    try std.testing.expectEqualStrings("lua/project.lua", wi.manifest.init.?);
    try std.testing.expectError(error.Invalid, newProject(fx.lock, null, 0));
}

test "root and place route new cells" {
    const manifest =
        \\schemify 1 project
        \\  init project.lua
        \\  root ../..
        \\  place tb_*.shcomp test
        \\  place *.shbench test
        \\  place *.shcomp schematics
        \\  place *.shprim .
        \\
        \\lib dev path dev
        \\
    ;
    var p = try newProject(manifest, null, 0);
    defer p.deinit(gpa);
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    try std.testing.expectEqualStrings("../..", p.manifest.root.?);
    try std.testing.expectEqualStrings("project.lua", p.manifest.init.?);
    const cases = [_][2][]const u8{
        .{ "tb_amp.shcomp", "test/tb_amp.shcomp" }, .{ "amp.shcomp", "schematics/amp.shcomp" },
        .{ "tb.shbench", "test/tb.shbench" },       .{ "nfet.shprim", "nfet.shprim" },
        .{ "notes.md", "notes.md" },                .{ "sub/amp.shcomp", "sub/amp.shcomp" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try p.place(ar, c[0]));
    var bare = try newProject(null, null, 0);
    defer bare.deinit(gpa);
    try std.testing.expectEqual(null, bare.manifest.root);
    try std.testing.expectEqualStrings("a.shcomp", try bare.place(ar, "a.shcomp"));
    for ([_][]const u8{
        "  root /abs\n",
        "  root ./x\n",
        "  place *.shcomp ../out\n",
        "  place *.shcomp /abs\n",
        "  place sub/*.shcomp x\n",
        "  place *.shcomp\n",
        "  place *.shcomp a b\n",
    }) |tail| {
        const bad = try std.mem.concat(ar, u8, &.{ "schemify 1 project\n", tail });
        try std.testing.expectError(error.Invalid, newProject(bad, null, 0));
    }
}

test "indexing hashes content and checks the lock" {
    const fx = try Fx.load();
    defer fx.free();
    const nfet = try common.fixture("nfet_01v8.shprim");
    defer gpa.free(nfet);
    var p = try newProject(fx.manifest, fx.lock, 3);
    defer p.deinit(gpa);
    const files = [_]File{
        .{ .path = "nfet_01v8.shprim", .bytes = nfet },
        .{ .path = "README.md", .bytes = "x" },
    };
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    const status = try p.indexLibrary(gpa, "sky130", "4e1c2a9", &files, &pd);
    try std.testing.expectEqual(0, pd.items.len);
    try std.testing.expectEqualStrings("0b5d3c7f1e9a2846", status.mismatch);
    try p.lockLibrary(gpa, "sky130");
    const lock = try p.writeLock(gpa);
    defer gpa.free(lock);
    const hash = doc.index.hex(p.libs.rows.items(.hash)[1].?);
    var buf: [256]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(
        u8,
        lock,
        try std.fmt.bufPrint(&buf, "locked lib sky130 git 4e1c2a9 {s}\n", .{&hash}),
    ) != null);
    var q = try newProject(fx.manifest, lock, 3);
    defer q.deinit(gpa);
    try std.testing.expect(try index(&q, "sky130", "4e1c2a9", &files) == .match);
    try std.testing.expect(try index(
        &q,
        "sky130",
        "4e1c2a9",
        &.{.{ .path = "nfet_01v8.shprim", .bytes = DEV }},
    ) == .mismatch);
    _ = try index(&q, "sky130", "4e1c2a9", &.{ files[1], files[0] });
    try std.testing.expectEqualStrings(&hash, &doc.index.hex(q.libs.rows.items(.hash)[1].?));
    try std.testing.expectEqual(1, q.cells.rows.len);
    try std.testing.expectEqual(doc.index.sha256(nfet), q.cells.rows.items(.hash)[0]);
    try std.testing.expectError(error.E001, index(&p, "nolib", "", &files));
    try std.testing.expectError(error.E043, p.lockLibrary(gpa, "core"));
    try std.testing.expectError(error.E001, p.lockLibrary(gpa, "mine"));
}

fn openDoc(p: *Project, path: []const u8, text: []const u8) !doc.open.DocHandle {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const o = try p.open(gpa, "", path, text, null, &diags);
    gpa.free(o.diags);
    return o.handle;
}

test "cell references resolve per netlist spec" {
    const fx = try Fx.load();
    defer fx.free();
    const nfet = try common.fixture("nfet_01v8.shprim");
    defer gpa.free(nfet);
    const ota = try common.fixture("ota5t.shcomp");
    defer gpa.free(ota);
    const bench = try common.fixture("ota_ac.shbench");
    defer gpa.free(bench);
    var p = try newProject(fx.manifest, fx.lock, 3);
    defer p.deinit(gpa);
    _ = try index(&p, "sky130", "r", &.{.{ .path = "nfet_01v8.shprim", .bytes = nfet }});
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    _ = try p.indexLibrary(gpa, "", "", &.{
        .{ .path = "bench/ota5t.shcomp", .bytes = ota },
        .{ .path = "bench/ota_ac.shbench", .bytes = bench },
        .{ .path = "bench/twin.shcomp", .bytes = "schemify 1 shcomp\n\nimpl sch schematic\n" },
        .{ .path = "bench/twin.shprim", .bytes = DEV },
        .{ .path = "bench/broken.shcomp", .bytes = "schemify 1 shcomp\n\npin A sideways 0 0\n" },
    }, &pd);
    var twin = false;
    var broken = false;
    for (pd.items) |x| {
        twin = twin or (std.mem.eql(u8, x.path, "bench/twin.shprim") and x.diag.code == .E020);
        broken = broken or (std.mem.eql(
            u8,
            x.path,
            "bench/broken.shcomp",
        ) and !x.diag.code.isWarning());
    }
    try std.testing.expect(twin);
    try std.testing.expect(broken);
    const h = try openDoc(&p, "bench/ota_ac.shbench", bench);
    const row = try p.resolve(h, "./ota5t");
    try std.testing.expectEqual(format.FileKind.shcomp, p.cells.rows.items(.kind)[row]);
    const iface = p.interface(row).?;
    try std.testing.expectEqual(6, iface.pins.len);
    try std.testing.expectEqual(0, iface.instances.len);
    var full = try common.Fixture.open(ota, "ota5t.shcomp");
    defer full.deinit();
    const ar = full.ar();
    try std.testing.expect(full.d().graphics.len > 0);
    try std.testing.expectEqual(full.d().graphics.len, iface.graphics.len);
    for (0..iface.graphics.len) |g| {
        const loc = doc.Loc.at(.graphics, @intCast(g));
        try std.testing.expect((try iface.record(ar, loc)).eql(&try full.d().record(ar, loc)));
    }
    try std.testing.expectEqual(null, p.openHandle(row));
    try std.testing.expectEqual(row, try p.resolveIn(row, "./ota5t"));
    try std.testing.expectEqual(try p.resolve(h, "./twin"), try p.resolveIn(row, "./twin"));
    const nrow = try p.resolve(h, "sky130:nfet_01v8");
    try std.testing.expectEqual(nrow, try p.resolveIn(row, "sky130:nfet_01v8"));
    try std.testing.expectEqual(nrow, try p.resolveIn(nrow, "./nfet_01v8"));
    try std.testing.expectError(error.E001, p.resolveIn(nrow, "./ota5t"));
    try std.testing.expectError(error.E001, p.resolveIn(row, "./ota_ac"));
    try std.testing.expectEqual(format.FileKind.shprim, p.cells.rows.items(.kind)[nrow]);
    try std.testing.expectEqual(
        format.FileKind.shcomp,
        p.cells.rows.items(.kind)[try p.resolve(h, "./twin")],
    );
    for ([_][]const u8{
        "./ota_ac",
        "nolib:x",
        "sky130:missing",
        "analog:x",
        "ota5t",
        "./bench/ota5t",
        ":x",
    }) |bad| {
        try std.testing.expectError(error.E001, p.resolve(h, bad));
    }
    const oh = try openDoc(&p, "bench/ota5t.shcomp", ota);
    try std.testing.expect(p.openHandle(row).?.eql(oh));
    try std.testing.expectEqual(null, p.openHandle(nrow));
    const del: Op = .{ .delete = .{ .kind = .pin, .key = "VSS" } };
    try std.testing.expect(try common.runOn(&p, ar, oh, try common.tx(ar, &.{del})) == .committed);
    try std.testing.expectEqual(5, p.interface(row).?.pins.len);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    try std.testing.expectError(
        error.AlreadyOpen,
        p.open(gpa, "", "bench/ota5t.shcomp", ota, null, &diags),
    );
    try std.testing.expectError(error.E001, p.open(gpa, "nolib", "x.shcomp", ota, null, &diags));
    try std.testing.expectError(error.E027, p.open(gpa, "", "x.lock", fx.lock, null, &diags));
}

const Bench = struct {
    p: Project,
    h: doc.open.DocHandle,
    a: std.heap.ArenaAllocator,

    fn init() !Bench {
        var p = try newProject(null, null, 5);
        errdefer p.deinit(gpa);
        _ = try index(&p, "", "", &.{.{ .path = "dev.shprim", .bytes = DEV }});
        const h = try openDoc(
            &p,
            "b.shbench",
            "schemify 1 shbench\n\ninst 0gsrp0 ./dev\n  at 0 0 R0\n  name M1\n  W 1\n",
        );
        return .{ .p = p, .h = h, .a = .init(gpa) };
    }
    fn deinit(b: *Bench) void {
        b.p.deinit(gpa);
        b.a.deinit();
    }
    fn attr(b: *Bench, key: []const u8) ?[]const u8 {
        const d = b.p.doc(b.h).?;
        const v = d.pool.findAttr(&d.strings, d.instances.items(.attrs)[0], key) orelse return null;
        return d.strings.get(v[0]);
    }
    fn set(b: *Bench, key: []const u8, value: []const u8) !doc.requests.Outcome {
        const ar = b.a.allocator();
        const op: Op = .{ .set_attr = .{
            .target = .{ .kind = .inst, .key = "0gsrp0" },
            .key = key,
            .values = try doc.record.dupeTexts(ar, &.{value}),
        } };
        return common.runOn(&b.p, ar, b.h, try common.tx(ar, &.{op}));
    }
};

test "plain number overrides snap to grid and step and are journaled snapped" {
    var b = try Bench.init();
    defer b.deinit();
    const ar = b.a.allocator();
    try std.testing.expect(try b.set("L", "0.1534") == .committed);
    try std.testing.expectEqualStrings("0.155", b.attr("L").?);
    try std.testing.expect(try b.set("W", "1.6") == .committed);
    try std.testing.expectEqualStrings("1.75", b.attr("W").?);
    try std.testing.expect(try b.set("L", "lmin*2") == .committed);
    try std.testing.expectEqualStrings("lmin*2", b.attr("L").?);
    const j = (try b.p.takeJournal(gpa, b.h)).?;
    defer gpa.free(j.text);
    try std.testing.expect(std.mem.indexOf(u8, j.text, "set_attr inst 0gsrp0 L 0.155") != null);
    try std.testing.expect(std.mem.indexOf(u8, j.text, "set_attr inst 0gsrp0 W 1.75") != null);
    var inst = try common.rec(ar, .inst, &.{ "1aaaaa", "./dev" });
    inst = try inst.attr(ar, "at", &.{ "10", "0", "R0" });
    inst = try inst.attr(ar, "name", &.{"M2"});
    inst = try inst.attr(ar, "L", &.{"0.151"});
    try std.testing.expect(try common.runOn(
        &b.p,
        ar,
        b.h,
        try common.tx(ar, &.{.{ .insert = .{ .rec = inst } }}),
    ) == .committed);
    const d = b.p.doc(b.h).?;
    for (d.instances.items(.name), d.instances.items(.attrs)) |n, sp| {
        if (!std.mem.eql(u8, d.strings.get(n), "M2")) continue;
        try std.testing.expectEqualStrings(
            "0.15",
            d.strings.get(d.pool.findAttr(&d.strings, sp, "L").?[0]),
        );
    }
    const mv: Op = .{ .set_attr = .{
        .target = .{ .kind = .inst, .key = "0gsrp0" },
        .key = "at",
        .values = try doc.record.dupeTexts(ar, &.{ "5", "5", "R0" }),
    } };
    try std.testing.expect(try common.runOn(
        &b.p,
        ar,
        b.h,
        try common.tx(ar, &.{mv}),
    ) == .committed);
    try std.testing.expectEqualStrings("1.75", b.attr("W").?);
}

test "computed params cannot be overridden" {
    var b = try Bench.init();
    defer b.deinit();
    const ar = b.a.allocator();
    try std.testing.expectEqual(doc.Code.E030, (try b.set("ad", "1")).rejected[0].code);
    const other = try std.mem.replaceOwned(u8, ar, DEV, "param W 1", "param W 1\n  computed 2");
    _ = try index(
        &b.p,
        "",
        "",
        &.{ .{ .path = "dev.shprim", .bytes = DEV }, .{ .path = "other.shprim", .bytes = other } },
    );
    const retarget: Op = .{ .set_field = .{
        .target = .{ .kind = .inst, .key = "0gsrp0" },
        .index = 1,
        .value = "./other",
    } };
    try std.testing.expectEqual(
        doc.Code.E030,
        (try common.runOn(&b.p, ar, b.h, try common.tx(ar, &.{retarget}))).rejected[0].code,
    );
    const unresolved: Op = .{ .set_field = .{
        .target = .{ .kind = .inst, .key = "0gsrp0" },
        .index = 1,
        .value = "./nowhere",
    } };
    const ad: Op = .{ .set_attr = .{
        .target = .{ .kind = .inst, .key = "0gsrp0" },
        .key = "ad",
        .values = try doc.record.dupeTexts(ar, &.{"1"}),
    } };
    try std.testing.expect(try common.runOn(
        &b.p,
        ar,
        b.h,
        try common.tx(ar, &.{ unresolved, ad }),
    ) == .committed);
}

test "overrides equal to defaults are kept but reported" {
    var b = try Bench.init();
    defer b.deinit();
    const ar = b.a.allocator();
    try std.testing.expectEqual(1, (try b.p.redundantOverrides(ar, b.h)).len);
    try std.testing.expectEqualStrings("1", b.attr("W").?);
    const t = try b.p.canonicalizeOverrides(ar, b.h);
    try std.testing.expectEqual(1, t.ops.len);
    try std.testing.expect(try common.runOn(&b.p, ar, b.h, .{ .tx = t }) == .committed);
    try std.testing.expectEqual(0, (try b.p.redundantOverrides(ar, b.h)).len);
    try std.testing.expectEqual(null, b.attr("W"));
}

test "dropping a library's cells keeps every other row in order" {
    var cells: doc.library.Cells = .{};
    defer cells.deinit(gpa);
    const libs = [_]u8{ 1, 2, 1, 3, 2, 1, 3 };
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    for (libs, 0..) |l, i| {
        // A real interface per row: dropped ones must be freed, moved and unmoved ones kept.
        var iface = try doc.Document.fromText(gpa, common.SEED_DOC, 1 + i, &why);
        errdefer iface.deinit(gpa);
        try cells.pushRow(gpa, .{
            .hash = @splat(0),
            .iface = iface,
            .dir = .none,
            .stem = @fromBackingInt(@intCast(@as(u32, @intCast(i)))),
            .lib = l,
            .kind = .shcomp,
        });
    }
    cells.retainNotLib(gpa, 9);
    try std.testing.expectEqual(libs.len, cells.rows.len);
    cells.retainNotLib(gpa, 1);
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 2, 3 }, cells.rows.items(.lib));
    for ([_]u32{ 1, 3, 4, 6 }, cells.rows.items(.stem)) |want, got| {
        try std.testing.expectEqual(want, @backingInt(got));
    }
    var fresh = try doc.Document.fromText(gpa, common.SEED_DOC, 99, &why);
    defer fresh.deinit(gpa);
    const want = try fresh.canonical(gpa);
    defer gpa.free(want);
    for (cells.rows.items(.iface)) |*iface| {
        const text = try iface.*.?.canonical(gpa);
        defer gpa.free(text);
        try std.testing.expectEqualStrings(want, text);
    }
    cells.retainNotLib(gpa, 2);
    cells.retainNotLib(gpa, 3);
    try std.testing.expectEqual(0, cells.rows.len);
}

test "an open document is found by kind among cells with the same stem" {
    var p = try newProject(null, null, 3);
    defer p.deinit(gpa);
    const prim = DEV;
    const comp = "schemify 1 shcomp\n\nimpl sch schematic\n";
    _ = try index(&p, "", "", &.{
        .{ .path = "twin.shcomp", .bytes = comp },
        .{ .path = "twin.shprim", .bytes = prim },
        .{ .path = "other.shcomp", .bytes = comp },
    });
    const h = try openDoc(&p, "twin.shcomp", comp);
    for (p.cells.rows.items(.kind), p.cells.rows.items(.stem), 0..) |kind, stem, row| {
        const open = p.openHandle(@intCast(row));
        const is_twin = std.mem.eql(u8, p.strings.get(stem), "twin");
        if (is_twin and kind == .shcomp) {
            try std.testing.expect(open.?.eql(h));
        } else try std.testing.expectEqual(null, open);
    }
}

test "same-stem findings match a scan for an earlier file of another kind" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const dirs = [_][]const u8{ "", "d/" };
    const stems = [_][]const u8{ "a", "b" };
    const exts = [_][]const u8{ "shprim", "shcomp", "shbench" };
    const bytes = [_][]const u8{ DEV, "schemify 1 shcomp\n\nimpl sch schematic\n", "x" };
    const Cell = struct { path: []const u8, dir: usize, stem: usize, kind: usize };
    var all: [12]Cell = undefined;
    var n: usize = 0;
    for (dirs, 0..) |d, di| for (stems, 0..) |s, si| for (exts, 0..) |e, ki| {
        const path = try std.fmt.allocPrint(ar, "{s}{s}.{s}", .{ d, s, e });
        all[n] = .{ .path = path, .dir = di, .stem = si, .kind = ki };
        n += 1;
    };
    var mix: common.Mix = .{ .s = 11 };
    for (0..24) |_| {
        var order = all;
        for (0..order.len) |i| {
            const j = i + @as(usize, @intCast(mix.below(order.len - i)));
            std.mem.swap(Cell, &order[i], &order[j]);
        }
        const take: usize = @intCast(mix.below(order.len + 1));
        const files = try ar.alloc(File, take);
        for (files, order[0..take]) |*f, c| f.* = .{ .path = c.path, .bytes = bytes[c.kind] };
        var p = try newProject(null, null, 1);
        defer p.deinit(gpa);
        var pd: std.ArrayList(doc.index.PathDiag) = .empty;
        defer pd.deinit(gpa);
        _ = try p.indexLibrary(gpa, "", "", files, &pd);
        var got: std.ArrayList([]const u8) = .empty;
        defer got.deinit(gpa);
        for (pd.items) |x| if (x.diag.code == .E020) try got.append(gpa, x.path);
        var want: std.ArrayList([]const u8) = .empty;
        defer want.deinit(gpa);
        for (order[0..take], 0..) |c, i| {
            const clash = for (order[0..i]) |b| {
                if (b.dir == c.dir and b.stem == c.stem and b.kind != c.kind) break true;
            } else false;
            if (clash) try want.append(gpa, c.path);
        }
        try std.testing.expectEqual(want.items.len, got.items.len);
        for (want.items, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
    }
}
