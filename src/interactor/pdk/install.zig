//! An install as data, then run: `installSteps` lists every step of `pdk.install F V [path]`,
//! `runSteps` runs them in order in the project directory, and a failing step stops the chain
//! before `STATE` is written. The files an install generates are pure functions: device cells
//! (`deviceShprim`), the corner library (`cornersLib`) and BSIM-CMG cards for ngspice's OSDI
//! (`deriveCmg`).
//!
//! Kit bytes an install reads (a downloaded archive's sha256, level-72 cards) never reach a
//! message: failures name the file and the line number only. Texts live in the arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const Res = platform.Res;
const core_lib = @import("../../entity/doc/doc.zig").core_lib;
const recipe_mod = @import("recipe.zig");
const store = @import("store.zig");
const remote = @import("remote.zig");
const RustLines = @import("../../abi/abi.zig").text.RustLines;
const pdk = @import("pdk.zig");
const Recipe = recipe_mod.Recipe;
const Device = recipe_mod.Device;
const Fv = store.Fv;
const CORNERS_LIB = @import("manifest.zig").CORNERS_LIB;

/// Most steps one install has (the longest recipe has about 30).
pub const STEPS_MAX = 64;
/// The archive a `url` install downloads, relative to the kit root.
const ARCHIVE = "source.tar.gz";

/// One step; paths are relative to the project directory.
pub const Step = union(enum) {
    /// Remove a store path (file or tree); nothing there is fine.
    remove: []const u8,
    /// Rewrite the install index with this install added.
    index,
    /// Run the argv; a non-zero exit fails the install.
    spawn: struct { label: []const u8, argv: []const []const u8 },
    /// Ask the plugin that provides capability `tool` (`pdk.fetch`, `pdk.import_kit`) with the
    /// JSON `args`; its progress lines are the panel's step line, a refusal fails the install.
    job: struct { label: []const u8, tool: []const u8, args: []const u8 },
    /// Refused unless the file's sha256 is `sha` (lowercase hex).
    verify: struct { path: []const u8, sha: []const u8 },
    /// Read a kit's level-72 card file, then write `deriveCmg` of it.
    derive: struct { from: []const u8, to: []const u8 },
    /// Write generated text.
    write: struct { label: []const u8, path: []const u8, bytes: []const u8 },

    /// The panel's name for the step.
    pub fn label(s: Step) []const u8 {
        return switch (s) {
            .remove, .index => "prepare",
            .spawn => |x| x.label,
            .job => |x| x.label,
            .write => |x| x.label,
            .verify => "verify (sha256)",
            .derive => "models (OSDI cards)",
        };
    }
};

/// The step an install has reached, and the output tail of the step before it.
pub const Progress = struct { step: []const u8, tail: []const []const u8 };

/// Where `runSteps` reports each step as it starts (the editor's worker sets it).
pub const Watch = struct {
    ctx: ?*anyopaque = null,
    call: ?*const fn (?*anyopaque, Progress) void = null,

    fn tell(w: Watch, p: Progress) void {
        if (w.call) |f| f(w.ctx, p);
    }
};

/// A plugin job's progress lines as the step line (`<label>: <line>`), on the job's thread.
const Relay = struct {
    watch: Watch,
    label: []const u8,

    fn sink(r: *Relay) pdk.Sink {
        return .{ .ctx = r, .call = line };
    }

    fn line(ctx: ?*anyopaque, text: []const u8) void {
        const r: *Relay = @ptrCast(@alignCast(ctx.?));
        var buf: [pdk_line_max]u8 = undefined;
        const shown = std.fmt.bufPrint(&buf, "{s}: {s}", .{ r.label, text }) catch buf[0..0];
        r.watch.tell(.{ .step = shown, .tail = &.{} });
    }
};
const pdk_line_max = 200;

/// Why an install stopped: the step's name, what failed, the program's output tail.
pub const Failure = struct { step: []const u8, what: []const u8, tail: []const []const u8 };

/// The size label of the core MOS drawing, replaced for cells without `w`/`l`.
const WL_LABEL = "{eng(w)}/{eng(l)}";

/// A step list being built.
const Steps = struct {
    a: Allocator,
    list: std.ArrayList(Step) = .empty,

    fn add(s: *Steps, step: Step) Allocator.Error!void {
        try s.list.append(s.a, step);
    }
    fn remove(s: *Steps, comptime f: []const u8, args: anytype) Allocator.Error!void {
        try s.add(.{ .remove = try std.fmt.allocPrint(s.a, f, args) });
    }
    fn spawn(s: *Steps, label: []const u8, argv: []const []const u8) Allocator.Error!void {
        try s.add(.{ .spawn = .{ .label = label, .argv = try s.a.dupe([]const u8, argv) } });
    }
    fn job(s: *Steps, label: []const u8, tool: []const u8, args: []const u8) Allocator.Error!void {
        try s.add(.{ .job = .{ .label = label, .tool = tool, .args = args } });
    }
    fn write(
        s: *Steps,
        label: []const u8,
        path: []const u8,
        bytes: []const u8,
    ) Allocator.Error!void {
        try s.add(.{ .write = .{ .label = label, .path = path, .bytes = bytes } });
    }
    fn git(s: *Steps, url: []const u8, rev: []const u8, to: []const u8) Allocator.Error!void {
        assert(recipe_mod.validVersion(rev));
        try s.spawn("fetch (git)", &.{ "git", "clone", "--quiet", "--no-checkout", url, to });
        try s.spawn("checkout (git)", &.{ "git", "-C", to, "checkout", "--quiet", rev });
    }
};

/// The steps of `pdk.install <family> <version> [local]`.
pub fn installSteps(
    a: Allocator,
    r: *const Recipe,
    version: []const u8,
    local: ?[]const u8,
) Allocator.Error![]const Step {
    assert(local == null or recipe_mod.localRefusal(r, local.?) == null);
    assert(local != null or recipe_mod.pinnedVersion(r) == null or
        std.mem.eql(u8, recipe_mod.pinnedVersion(r).?, version));
    const dir = try store.versionDir(a, .{ .family = r.family, .version = version });
    const root = local orelse try std.fmt.allocPrint(a, "{s}/root", .{dir});
    var s: Steps = .{ .a = a };
    try s.remove("{s}/STATE", .{dir});
    try s.add(.index);
    if (local) |path| {
        try s.remove("{s}/root", .{dir});
        const at = try std.fmt.allocPrint(a, "{s}/ROOT", .{dir});
        try s.write("prepare", at, try std.fmt.allocPrint(a, "{s}\n", .{path}));
    } else switch (r.source) {
        .ciel => {
            try s.remove("{s}/ROOT", .{dir});
            try s.job("fetch (ciel)", "pdk.fetch", try recipe_mod.fetchArgs(a, r, dir, version));
        },
        .git => |g| {
            try s.remove("{s}/ROOT", .{dir});
            try s.add(.{ .remove = root });
            try s.git(g.url, g.rev, root);
        },
        .url => |u| {
            const archive = try std.fmt.allocPrint(a, "{s}/" ++ ARCHIVE, .{root});
            try s.remove("{s}/ROOT", .{dir});
            try s.add(.{ .remove = root });
            try s.spawn(
                "download (curl)",
                &.{ "curl", "-fsSL", "--create-dirs", "-o", archive, u.url },
            );
            try s.add(.{ .verify = .{ .path = archive, .sha = u.sha256 } });
            try s.spawn(
                "unpack (tar)",
                &.{ "tar", "-xzf", archive, "-C", root, "--strip-components=1" },
            );
            try s.add(.{ .remove = archive });
        },
    }
    if (r.devices.cells()) |cells| {
        try generated(&s, r, dir, root, local, cells);
    } else {
        try s.job("import (interop)", "pdk.import_kit", try recipe_mod.importArgs(a, r, dir, root));
    }
    try s.write("tech.map", try std.fmt.allocPrint(a, "{s}/tech.map", .{dir}), r.map);
    try s.write("state", try std.fmt.allocPrint(a, "{s}/STATE", .{dir}), "ok\n");
    assert(s.list.items.len <= STEPS_MAX);
    return s.list.items;
}

/// The generated-device steps: the VA checkout and derived cards (FinOsdi), the corner
/// library, one cell per device, the library manifest.
fn generated(
    s: *Steps,
    r: *const Recipe,
    dir: []const u8,
    root: []const u8,
    local: ?[]const u8,
    cells: []const Device,
) Allocator.Error!void {
    const a = s.a;
    try s.remove("{s}/lib", .{dir});
    try s.remove("{s}/models", .{dir});
    if (r.devices == .fin_osdi) {
        const va = r.devices.fin_osdi.va;
        const to = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, va.dir });
        try s.add(.{ .remove = to });
        try s.git(va.url, va.rev, to);
        for (r.models.files) |c| for (c.files) |file| try s.add(.{ .derive = .{
            .from = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, file }),
            .to = try std.fmt.allocPrint(a, "{s}/models/{s}", .{ dir, recipe_mod.basename(file) }),
        } });
    }
    const up = try modelsToRoot(a, local);
    const lib = try std.fmt.allocPrint(a, "{s}/" ++ CORNERS_LIB, .{dir});
    try s.write("models", lib, try cornersLib(a, r, up));
    for (cells) |*d| {
        const path = try std.fmt.allocPrint(
            a,
            "{s}/lib/{s}/{s}.shprim",
            .{ dir, r.family, d.cell },
        );
        try s.write("devices", path, try deviceShprim(a, r, d));
    }
    const m = try std.fmt.allocPrint(a, "---@type schemify.Project\nreturn {{\n  libs = {{\n" ++
        "    {{ name = \"{0s}\", path = \"{0s}\" }},\n  }},\n}}\n", .{r.family});
    try s.write("devices", try std.fmt.allocPrint(a, "{s}/lib/schemify.lua", .{dir}), m);
    assert(s.list.items.len <= STEPS_MAX);
}

/// The steps of `pdk.remote.sync <family> <version> <[user@]host:/path>`: only
/// `<variant>/libs.tech/xschem` is copied (rsync over batch-mode ssh), the models stay on the host,
/// and `tech.map` names the host.
pub fn syncSteps(
    a: Allocator,
    r: *const Recipe,
    version: []const u8,
    dest: []const u8,
) Allocator.Error![]const Step {
    assert(remote.destRefusal(dest) == null);
    const variant = r.source.ciel.variant;
    const colon = std.mem.indexOfScalar(u8, dest, ':').?;
    const login = dest[0..colon];
    const dir = try store.versionDir(a, .{ .family = r.family, .version = version });
    const root = try std.fmt.allocPrint(a, "{s}/root", .{dir});
    const ssh = "ssh -T -x -a -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes";
    const from = try std.fmt.allocPrint(
        a,
        "{s}:{s}/./{s}/libs.tech/xschem",
        .{ login, dest[colon + 1 ..], variant },
    );
    var map: std.ArrayList(u8) = .empty;
    var it = RustLines{ .rest = r.map };
    while (it.next()) |l| {
        try map.print(a, "{s}\n", .{l});
        const t = std.mem.trimStart(u8, l, " \t");
        if (std.mem.startsWith(u8, t, "pdk ")) try map.print(a, "  host {s}\n", .{login});
    }
    var s: Steps = .{ .a = a };
    try s.remove("{s}/STATE", .{dir});
    try s.add(.index);
    try s.remove("{s}/ROOT", .{dir});
    try s.add(.{ .remove = root });
    const host = try std.fmt.allocPrint(a, "{s}/HOST", .{dir});
    try s.write("prepare", host, try std.fmt.allocPrint(a, "{s}\n", .{dest}));
    const to = try std.fmt.allocPrint(a, "{s}/", .{root});
    try s.spawn("fetch (rsync)", &.{ "rsync", "-a", "-R", "-e", ssh, "--", from, to });
    try s.job("import (interop)", "pdk.import_kit", try recipe_mod.importArgs(a, r, dir, root));
    try s.write("tech.map", try std.fmt.allocPrint(a, "{s}/tech.map", .{dir}), map.items);
    try s.write("state", try std.fmt.allocPrint(a, "{s}/STATE", .{dir}), "ok\n");
    assert(s.list.items.len == 9);
    return s.list.items;
}

/// Runs `steps` of install `fv` in `c.root`, telling `watch` each step as it starts.
/// Stops at the first failing step; null on success.
pub fn runSteps(
    c: *const pdk.Ctx,
    a: Allocator,
    fv: Fv,
    steps: []const Step,
    watch: Watch,
) Allocator.Error!?Failure {
    assert(steps.len <= STEPS_MAX);
    const dir = try store.versionDir(a, fv);
    var shown: []const []const u8 = &.{};
    for (steps) |step| {
        watch.tell(.{ .step = step.label(), .tail = shown });
        shown = &.{};
        const what: ?[]const u8 = switch (step) {
            .remove => |p| blk: {
                assert(std.mem.startsWith(u8, p, dir));
                assert(p.len > dir.len);
                assert(p[dir.len] == '/');
                break :blk try removeAll(c, a, try c.path(a, p));
            },
            .index => blk: {
                var rows: std.ArrayList(Fv) = .empty;
                try rows.appendSlice(
                    a,
                    try store.parseIndex(a, try store.readOr(c.p, a, c.root, store.INDEX)),
                );
                try rows.append(a, fv);
                const t = try store.writeIndex(a, rows.items);
                break :blk try platform.fs.writeAtomic(c.p.io, a, try c.path(a, store.INDEX), t);
            },
            .spawn => |x| {
                const out = try c.spawn(a, x.argv, "");
                if (out.status != 0) return .{
                    .step = step.label(),
                    .what = try std.fmt.allocPrint(a, "{s} exit {d}", .{ out.argv0, out.status }),
                    .tail = try store.tail(a, out.bytes),
                };
                shown = try store.tail(a, out.bytes);
                continue;
            },
            .job => |x| {
                var relay: Relay = .{ .watch = watch, .label = step.label() };
                switch (try c.job(a, x.tool, x.args, relay.sink())) {
                    .ok => |done| shown = try store.tail(a, done.output),
                    .err => |why| return .{
                        .step = step.label(),
                        .what = x.tool,
                        .tail = try a.dupe([]const u8, &.{why}),
                    },
                }
                continue;
            },
            .verify => |x| try verify(c, a, x.path, x.sha),
            .derive => |x| try derive(c, a, x.from, x.to),
            .write => |x| try platform.fs.writeAtomic(c.p.io, a, try c.path(a, x.path), x.bytes),
        };
        if (what) |w| return .{ .step = step.label(), .what = w, .tail = &.{} };
    }
    return null;
}

/// Removes `at` (file or tree); only a path that stays is a failure (its error text).
pub fn removeAll(c: *const pdk.Ctx, a: Allocator, at: []const u8) Allocator.Error!?[]const u8 {
    const e = try platform.fs.removeTree(c.p.io, a, at) orelse return null;
    return if (platform.fs.exists(c.p.io, at)) e else null;
}

fn verify(
    c: *const pdk.Ctx,
    a: Allocator,
    p: []const u8,
    want: []const u8,
) Allocator.Error!?[]const u8 {
    const bytes = switch (try platform.fs.read(c.p.io, a, try c.path(a, p))) {
        .ok => |b| b,
        .err => return try std.fmt.allocPrint(a, "cannot read {s}", .{p}),
    };
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    const got = std.fmt.bytesToHex(d, .lower);
    if (std.mem.eql(u8, &got, want)) return null;
    return try std.fmt.allocPrint(a, "sha256 mismatch: got {s}, want {s}", .{ &got, want });
}

fn derive(
    c: *const pdk.Ctx,
    a: Allocator,
    from: []const u8,
    to: []const u8,
) Allocator.Error!?[]const u8 {
    const bytes = switch (try platform.fs.read(c.p.io, a, try c.path(a, from))) {
        .ok => |b| b,
        .err => return try std.fmt.allocPrint(a, "cannot read {s}", .{from}),
    };
    const card = switch (try deriveCmg(a, bytes)) {
        .ok => |t| t,
        .err => |e| return try std.fmt.allocPrint(a, "{s}: {s}", .{ from, e }),
    };
    return platform.fs.writeAtomic(c.p.io, a, try c.path(a, to), card);
}

/// The generated corner library: one `.lib <corner>` … `.endl <corner>` section per corner, each
/// including that corner's files under `up` (or, for FinOsdi, the derived cards beside the
/// library). Paths are quoted.
pub fn cornersLib(a: Allocator, r: *const Recipe, up: []const u8) Allocator.Error![]const u8 {
    const corners = r.models.files;
    const derived = r.devices == .fin_osdi;
    var t: std.ArrayList(u8) = .empty;
    try t.print(a, "* {s}: model corners as .lib sections (pdk spec §7)\n", .{r.family});
    for (corners) |c| {
        try t.print(a, "\n.lib {s}\n", .{c.name});
        for (c.files) |f| {
            if (derived) {
                try t.print(a, ".include \"{s}\"\n", .{recipe_mod.basename(f)});
            } else try t.print(a, ".include \"{s}/{s}\"\n", .{ up, f });
        }
        try t.print(a, ".endl {s}\n", .{c.name});
    }
    assert(std.mem.count(u8, t.items, ".endl ") == corners.len);
    return t.items;
}

/// The `.shprim` of a generated device cell: `core:nmos4`/`core:pmos4`'s pins and drawing exactly,
/// the kit's model name and size params, and its instance formats.
pub fn deviceShprim(a: Allocator, r: *const Recipe, d: *const Device) Allocator.Error![]const u8 {
    const core = core_lib.coreFile(if (d.pmos) "pmos4" else "nmos4").?;
    var t: std.ArrayList(u8) = .empty;
    const ch: []const u8 = if (d.pmos) "P" else "N";
    try t.print(a, "schemify 1 shprim\n  doc \"{s} {s} ({s}-channel), generated by the Schemify " ++
        "PDK store (pdk spec §2.2)\"\n  prefix M\n  category {s}\n\n", .{
        r.family,
        d.model,
        ch,
        // The device's class with its polarity, as the xschem importer writes a kit's: what
        // the drawing reads (netlist/draw/symbols.zig `classOf`).
        if (d.pmos) "pmos" else "nmos",
    });
    var it = RustLines{ .rest = core };
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "pin ")) try t.print(a, "{s}\n", .{l});
    try t.print(
        a,
        "\nparam model {s}\n  kind string\n  doc \"the kit's .model name\"\n",
        .{d.model},
    );
    const impl_at = std.mem.indexOf(u8, core, "\nimpl ").?;
    const draw_at = impl_at + std.mem.indexOf(u8, core[impl_at..], "\n\n").? + 2;
    const drawing = core[draw_at..];
    switch (r.devices) {
        .mos => |m| {
            try t.print(a, MOS_PARAMS, .{ m.w, m.l });
            try t.appendSlice(a, drawing);
        },
        .fin_osdi => |f| {
            try t.print(a, FIN_PARAMS, .{ f.va.dir, f.va.source });
            const n = std.mem.replacementSize(u8, drawing, WL_LABEL, "nfin={nfin}");
            const out = try t.addManyAsSlice(a, n);
            _ = std.mem.replace(u8, drawing, WL_LABEL, "nfin={nfin}", out);
        },
        .import => unreachable,
    }
    assert(t.items[t.items.len - 1] == '\n');
    assert(std.mem.count(u8, t.items, "\npin ") == 4);
    return t.items;
}

const MOS_PARAMS = "param w {s}\n  unit m\n  doc \"total channel width\"\n" ++
    "param l {s}\n  unit m\n" ++
    "  doc \"channel length\"\nparam nf 1\n  doc \"number of fingers\"\nparam m 1\n" ++
    "  doc \"parallel multiplier\"\n\nimpl spice spice\n" ++
    "  format spice \"M{{name}} {{d}} {{g}} {{s}} {{b}} {{model}} w={{w}} l={{l}} nf={{nf}} " ++
    "m={{m}}\"\n" ++
    "  format spectre \"{{name}} ({{d}} {{g}} {{s}} {{b}}) {{model}} w={{w}} l={{l}} nf={{nf}} " ++
    "m={{m}}\"\n\n";

const FIN_PARAMS = "param nfin 1\n  doc \"fins per finger\"\nparam nf 1\n  doc \"number of fing" ++
    "ers\"\n" ++
    "param m 1\n  doc \"parallel multiplier\"\n\nimpl osdi veriloga\n" ++
    "  format spice \"N{{name}} {{d}} {{g}} {{s}} {{b}} {{model}} nfin={{nfin}} nf={{nf}} m={{m" ++
    "}}\"\n" ++
    "  format espice \"N{{name}} {{d}} {{g}} {{s}} {{b}} 0 {{model}} nfin={{nfin}} nf={{nf}} " ++
    "mfactor={{m}}\"\n  file ../../{s}/{s}\n\n";

/// A kit's BSIM-CMG cards made loadable by ngspice's OSDI: each `.model <n> nmos|pmos
/// level = 72` line becomes `.model <n> bsimcmg_va type=1|-1`; every other line is kept.
/// Errors name a line number only, never the card's text.
pub fn deriveCmg(a: Allocator, src: []const u8) Allocator.Error!Res([]const u8) {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "* derived by the Schemify PDK store for ngspice OSDI (bsimcmg_va); " ++
        "the kit's card follows\n");
    var models: usize = 0;
    var lines: usize = 0;
    var it = RustLines{ .rest = src };
    while (it.next()) |line| : (lines += 1) {
        var w = std.mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
        const w0 = w.next() orelse "";
        const w1 = w.next() orelse "";
        const w2 = w.next() orelse "";
        const nmos = std.ascii.eqlIgnoreCase(w2, "nmos");
        if (!std.ascii.eqlIgnoreCase(
            w0,
            ".model",
        ) or !(nmos or std.ascii.eqlIgnoreCase(w2, "pmos"))) {
            try out.print(a, "{s}\n", .{line});
            continue;
        }
        var level: [32]u8 = undefined;
        var n: usize = 0;
        while (w.next()) |x| {
            if (n + x.len > level.len) break;
            @memcpy(level[n..][0..x.len], x);
            n += x.len;
        } else if (std.ascii.eqlIgnoreCase(level[0..n], "level=72")) {
            try out.print(a, ".model {s} bsimcmg_va type={s}\n", .{ w1, if (nmos) "1" else "-1" });
            models += 1;
            continue;
        }
        return .{ .err = try std.fmt.allocPrint(a, "line {d}: not a level-72 card", .{lines + 1}) };
    }
    if (models == 0) return .{ .err = "no level-72 .model card" };
    assert(std.mem.count(u8, out.items, "\n") == lines + 1);
    return .{ .ok = out.items };
}

/// The kit root as seen from `<dir>/models/`: `../root` for a fetched kit, an absolute
/// `local` path as is, a relative one climbing the five store levels.
pub fn modelsToRoot(a: Allocator, local: ?[]const u8) Allocator.Error![]const u8 {
    const p = local orelse return "../root";
    const trimmed = std.mem.trimEnd(u8, p, "/");
    const abs = (p.len > 0 and (p[0] == '/' or p[0] == '\\' or p[0] == '~')) or
        (p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':');
    const up = if (abs) trimmed else try std.fmt.allocPrint(a, "../../../../../{s}", .{trimmed});
    assert(up.len > 0);
    return up;
}
