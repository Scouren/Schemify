//! `schemify annotate`: an extracted netlist becomes a `spice` impl of its cell, its ports checked
//! against the cell's pins by name, and every bench that reaches the cell gets a config selecting
//! it.
//!
//! Spine: open the cell -> read and scan the netlist -> pick its `.subckt` -> match ports
//! to pins -> plan the impl -> ops on the cell -> per bench reaching the cell: its config
//! rule, its kit check -> commit every transaction in memory -> print (`--dry-run`) or
//! write. The front end prints `Report.out` on stdout and `Report.err` on stderr and exits
//! with `Report.code`: 0 annotated (warnings included), 1 refused with nothing written, 2
//! usage or I/O. Paths on the command line resolve against the caller's `cwd`; texts live
//! in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../platform/platform.zig");
const spines = @import("../spines/spines.zig");
const annotate = @import("../../entity/annotate/annotate.zig");
const kit = @import("annotate_kit.zig");
const ops_mod = @import("annotate_ops.zig");
const scan = annotate.scan;
const paths = platform.paths;
const Op = doc.Op;

pub const USAGE = "usage: schemify annotate <cell> <extracted.spice> [--impl NAME] " ++
    "[--subckt NAME] [--config NAME] [--dry-run]";

/// The command line.
pub const Args = struct {
    cell: []const u8,
    netlist: []const u8,
    imp: []const u8 = "pex",
    subckt: ?[]const u8 = null,
    config: []const u8 = "post",
    dry_run: bool = false,
};

/// One file's op text, the file as given or as the project lists it.
const FileOps = struct { path: []const u8, ops: []const u8 };

/// What a run printed and its exit code.
pub const Report = struct {
    out: std.ArrayList(u8) = .empty,
    err: std.ArrayList(u8) = .empty,
    code: platform.Code = .ok,
};

/// Parses the arguments after `annotate`; null for a usage error. `--impl` and `--config`
/// must be identifiers, so the wrapper's name (`<cell>__<impl>`) is one too.
pub fn parseArgs(argv: []const []const u8) ?Args {
    assert(argv.len < 1 << 16);
    var files: [2][]const u8 = undefined;
    var n: usize = 0;
    var a: Args = .{ .cell = "", .netlist = "" };
    var i: usize = 0;
    // Bounded by `argv`: every pass consumes at least one argument.
    while (i < argv.len) : (i += 1) {
        const w = argv[i];
        const value = if (i + 1 < argv.len) argv[i + 1] else null;
        if (std.mem.eql(u8, w, "--impl")) {
            a.imp = value orelse return null;
            i += 1;
        } else if (std.mem.eql(u8, w, "--config")) {
            a.config = value orelse return null;
            i += 1;
        } else if (std.mem.eql(u8, w, "--subckt")) {
            a.subckt = value orelse return null;
            i += 1;
        } else if (std.mem.eql(u8, w, "--dry-run")) {
            a.dry_run = true;
        } else if (w.len > 0 and w[0] == '-') {
            return null;
        } else {
            if (n == 2) return null;
            files[n] = w;
            n += 1;
        }
    }
    if (n != 2 or !ident(a.imp) or !ident(a.config)) return null;
    a.cell = files[0];
    a.netlist = files[1];
    assert(a.cell.len == 0 or a.cell[0] != '-');
    return a;
}

fn ident(s: []const u8) bool {
    assert(s.len < 1 << 16);
    if (s.len == 0 or !(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s) |b| if (!(std.ascii.isAlphanumeric(b) or b == '_')) return false;
    assert(s.len > 0);
    return true;
}

pub fn run(
    ctx: *const platform.Context,
    a: Allocator,
    cwd: []const u8,
    argv: []const []const u8,
    seed: u64,
    r: *Report,
) Allocator.Error!void {
    assert(argv.len < 1 << 16);
    assert(cwd.len > 0);
    const args = parseArgs(argv) orelse {
        try r.err.print(a, "{s}\n", .{USAGE});
        r.code = .usage;
        return;
    };
    var files: std.ArrayList(FileOps) = .empty;
    try spine(.{ .ctx = ctx, .a = a, .cwd = cwd, .args = args, .seed = seed }, r, &files);
    if (r.code != .ok or !args.dry_run) return;
    for (files.items) |f| {
        try r.out.print(a, "== {s}\n{s}", .{ try ops_mod.shown(a, cwd, f.path), f.ops });
    }
}

/// The op text `annotate <cell> <netlist>` would apply, per file (a dry run with impl
/// `pex` and config `post`): the editor stages each file's ops for the person to accept.
pub fn ops(
    ctx: *const platform.Context,
    a: Allocator,
    cwd: []const u8,
    cell: []const u8,
    netlist: []const u8,
    seed: u64,
) Allocator.Error!platform.Res([]const FileOps) {
    assert(netlist.len > 0);
    assert(cell.len > 0);
    var r: Report = .{};
    var files: std.ArrayList(FileOps) = .empty;
    const args: Args = .{ .cell = cell, .netlist = netlist, .dry_run = true };
    try spine(.{ .ctx = ctx, .a = a, .cwd = cwd, .args = args, .seed = seed }, &r, &files);
    if (r.code != .ok) return .{ .err = std.mem.trimEnd(u8, r.err.items, "\n") };
    assert(files.items.len > 0); // the cell's own ops come first
    return .{ .ok = files.items };
}

// ---- private ----

/// One planned transaction.
const Tx = struct { h: doc.open.DocHandle, path: []const u8, ops: []Op };

/// One run of the spine: its inputs, the open design, what it planned and printed.
const State = struct {
    ctx: *const platform.Context,
    a: Allocator,
    cwd: []const u8,
    args: Args,
    o: *spines.Opened,
    r: *Report,
    env: []const doc.Assignment = &.{},
    txs: std.ArrayList(Tx) = .empty,
    /// What a real run prints on stdout once every file is written.
    lines: std.ArrayList([]const u8) = .empty,
    /// The annotated cell's row and stem, and the devices the text calls.
    row: u32 = 0,
    stem: []const u8 = "",
    needs: []const []const u8 = &.{},

    fn line(s: *State, comptime f: []const u8, args: anytype) Allocator.Error!void {
        assert(f.len > 0);
        try s.lines.append(s.a, try std.fmt.allocPrint(s.a, f, args));
        assert(s.lines.items.len > 0);
    }

    /// Records a refusal (exit 1); returns false for the caller to stop.
    fn refuse(s: *State, comptime f: []const u8, args: anytype) Allocator.Error!bool {
        assert(s.r.code == .ok);
        try fail(s.a, s.r, .design, f, args);
        assert(s.r.code == .design);
        return false;
    }
};

fn fail(
    a: Allocator,
    r: *Report,
    code: platform.Code,
    comptime f: []const u8,
    args: anytype,
) Allocator.Error!void {
    assert(code != .ok);
    try r.err.print(a, f ++ "\n", args);
    r.code = code;
    assert(r.err.items.len > 0);
}

/// One command's inputs.
const In = struct {
    ctx: *const platform.Context,
    a: Allocator,
    cwd: []const u8,
    args: Args,
    seed: u64,
};

fn spine(in: In, r: *Report, files: *std.ArrayList(FileOps)) Allocator.Error!void {
    assert(in.cwd.len > 0);
    assert(r.code == .ok);
    const ctx = in.ctx;
    const a = in.a;
    const cwd = in.cwd;
    const args = in.args;
    var o = switch (try spines.open.openFile(ctx, a, cwd, args.cell, in.seed)) {
        .ok => |o| o,
        .io => |m| return fail(a, r, .usage, "{s}: {s}", .{ args.cell, m }),
        .design => |m| return fail(a, r, .design, "{s}: {s}", .{ args.cell, m }),
    };
    defer o.deinit();
    for (o.notes) |n| try r.err.print(a, "note: {s}\n", .{n});
    if (o.project.doc(o.top).?.kind == .shbench) {
        return fail(a, r, .usage, "{s}: a bench has no pins to annotate", .{args.cell});
    }
    const abs = try paths.absolute(a, cwd, args.netlist);
    const text = switch (try platform.fs.read(ctx.io, a, abs)) {
        .ok => |b| b,
        .err => |e| return fail(a, r, .usage, "{s}{s}", .{ args.netlist, e[abs.len..] }),
    };
    if (!std.unicode.utf8ValidateSlice(text)) {
        return fail(a, r, .design, "{s}: not UTF-8 text", .{args.netlist});
    }
    const scanned = switch (try scan.scan(a, text)) {
        .ok => |x| x,
        .err => |m| return fail(a, r, .design, "{s}: {s}", .{ args.netlist, m }),
    };
    var s: State = .{ .ctx = ctx, .a = a, .cwd = cwd, .args = args, .o = &o, .r = r };
    s.env = try spines.envPairs(a, ctx.environ);
    if (!try planCell(&s, text, scanned)) return;
    try reachBenches(&s);
    try commitAll(&s, files);
}

/// Elaborates the cell, matches the picked `.subckt` to its pins and plans its ops (the
/// first transaction). False after a refusal.
fn planCell(s: *State, text: []const u8, scanned: scan.Scan) Allocator.Error!bool {
    assert(s.txs.items.len == 0);
    const a = s.a;
    const o = s.o;
    const req: elab.Request = .{ .env = s.env, .dialect = .ngspice };
    var e = try elab.elaborateTop(o.gpa, &o.project, o.top, req, elab.no_funcs);
    defer e.deinit(o.gpa);
    s.row = e.cells.items[0].row;
    assert(s.row < o.project.cells.rows.len); // openFile opens an indexed cell
    s.stem = try a.dupe(u8, e.names.get(e.cells.items[0].stem));
    s.needs = scanned.needs;
    const nl = s.args.netlist;
    const picked = switch (try scan.pick(a, scanned, s.args.subckt orelse s.stem)) {
        .ok => |p| p,
        .err => |m| return s.refuse("{s}: {s}", .{ nl, m }),
    };
    const ports = switch (try elab.implPorts(a, "spice", text[picked.at..])) {
        .ok => |p| p,
        .err => |pe| {
            const at = pe.line - 1 + picked.line;
            return s.refuse("{s}: line {d}: {s}", .{ nl, at, pe.why });
        },
    };
    const names = try a.alloc([]const u8, ports.len);
    for (names, ports) |*n, p| n.* = p.name;
    const pins = try annotate.ports.portBits(a, &e);
    if (try scan.matchPorts(a, pins, names)) |m| {
        const f = "{s}: .subckt {s} does not match {s}'s pins: {s}";
        return s.refuse(f, .{ nl, picked.name, s.stem, m });
    }
    const defined = try a.alloc([]const u8, scanned.subckts.len);
    for (defined, scanned.subckts) |*d, x| d.* = x.name;
    const plan = try scan.plan(a, .{
        .stem = s.stem,
        .imp = s.args.imp,
        .pins = pins,
        .ports = names,
        .pname = picked.name,
        .defined = defined,
        .text = text,
    });
    const co = switch (try ops_mod.cellOps(a, o.project.doc(o.top).?, s.args.imp, plan)) {
        .ok => |c| c,
        .err => |m| return s.refuse("{s}: {s}", .{ s.args.cell, m }),
    };
    const how = if (plan.wrapper) |w|
        try std.fmt.allocPrint(a, "ports reordered by the wrapper {s}", .{w})
    else
        "in pin order, used as is";
    try s.line("{s}: impl {s} {s} from {s} (.subckt {s}, {s})", .{
        try ops_mod.shown(a, s.cwd, s.args.cell),
        s.args.imp,
        if (co.replaced) "replaced" else "added",
        nl,
        picked.name,
        how,
    });
    try s.txs.append(a, .{ .h = o.top, .path = s.args.cell, .ops = co.ops });
    return true;
}

/// Per bench reaching the cell: its config rule (a transaction, or kept) and its kit
/// check. A bench that cannot be opened or elaborated is skipped with a warning.
fn reachBenches(s: *State) Allocator.Error!void {
    assert(s.txs.items.len == 1);
    const a = s.a;
    const o = s.o;
    const root = try spines.load.projectRoot(s.ctx, a, s.cwd, s.args.cell);
    var memo: kit.Memo = .empty;
    const list = try ops_mod.benches(a, o);
    for (list) |b| {
        if (o.project.openHandle(b.row) == null) {
            if (try o.openRow(b.row)) |m| {
                try s.r.err.print(a, "warning: {s}: skipped\n", .{m});
                continue;
            }
        }
        const h = o.project.openHandle(b.row).?; // just opened
        const shown = try ops_mod.shown(a, s.cwd, b.path);
        if (!try reaches(s, h, shown)) continue;
        const cref = try ops_mod.cellref(a, &o.project, h, s.row) orelse {
            const f = "warning: {s}: reaches {s} but cannot name it (neither lib:{s} nor " ++
                "./{s} resolves from there): add `config {s}` by hand\n";
            try s.r.err.print(a, f, .{ shown, s.stem, s.stem, s.stem, s.args.config });
            continue;
        };
        const rule: ops_mod.Rule = .{
            .config = s.args.config,
            .cref = cref,
            .imp = s.args.imp,
            .row = s.row,
        };
        switch (try ops_mod.configOp(a, &o.project, h, rule)) {
            .add => |op| {
                const f = "{s}: config {s}: cell {s} {s}";
                try s.line(f, .{ shown, rule.config, cref, rule.imp });
                const one = try a.dupe(Op, &.{op});
                try s.txs.append(a, .{ .h = h, .path = b.path, .ops = one });
            },
            .kept => |k| try s.line("{s}: config {s} kept: {s}", .{ shown, rule.config, k }),
        }
        if (s.needs.len > 0) try checkBench(s, h, b.path, root, shown, &memo);
    }
    assert(s.txs.items.len <= list.len + 1);
}

/// Whether the cells config `args.config` selects in bench `h` include the annotated
/// cell (a config the bench lacks elaborates with no rules, its E035 aside).
fn reaches(s: *State, h: doc.open.DocHandle, shown: []const u8) Allocator.Error!bool {
    assert(s.row < s.o.project.cells.rows.len);
    assert(shown.len > 0);
    const req: elab.Request = .{ .config = s.args.config, .env = s.env, .dialect = .ngspice };
    var e = switch (try spines.elaborateAll(s.o.gpa, s.o, h, req, elab.no_funcs)) {
        .ok => |e| e,
        .err => |m| {
            try s.r.err.print(s.a, "warning: {s}: {s}: skipped\n", .{ shown, m });
            return false;
        },
    };
    defer e.deinit(s.o.gpa);
    for (e.cells.items) |f| if (f.row == s.row) return true;
    return false;
}

fn checkBench(
    s: *State,
    h: doc.open.DocHandle,
    path: []const u8,
    root: []const u8,
    shown: []const u8,
    memo: *kit.Memo,
) Allocator.Error!void {
    assert(path.len > 0);
    assert(s.needs.len > 0);
    var found: std.ArrayList(kit.Finding) = .empty;
    try kit.checkKit(s.ctx, s.a, .{
        .project = &s.o.project,
        .bench = h,
        .config = s.args.config,
        .env = s.env,
        .needs = s.needs,
        .bench_dir = std.fs.path.dirname(path) orelse root,
        .root = root,
    }, memo, &found);
    for (found.items) |f| try s.r.err.print(s.a, "{s}: {s}: {s}\n", .{ f.level, shown, f.msg });
}

/// Commits every transaction in memory (op text taken first), then, unless a dry run,
/// writes each changed file and prints the lines. A refusal writes nothing; a failed
/// write leaves the earlier files written (exit 2).
fn commitAll(s: *State, files: *std.ArrayList(FileOps)) Allocator.Error!void {
    assert(s.txs.items.len > 0);
    const a = s.a;
    var writes: std.ArrayList(FileOps) = .empty;
    for (s.txs.items) |t| {
        var text: std.ArrayList(u8) = .empty;
        try doc.optext.opsToText(a, t.ops, &text);
        try files.append(a, .{ .path = t.path, .ops = text.items });
        const shown = try ops_mod.shown(a, s.cwd, t.path);
        switch (try ops_mod.commit(a, s.o.gpa, &s.o.project, t.h, t.ops)) {
            .ok => |b| if (b) |bytes| try writes.append(a, .{ .path = t.path, .ops = bytes }),
            .err => |m| return fail(a, s.r, .design, "{s}: {s}", .{ shown, m }),
        }
    }
    if (s.args.dry_run) return;
    for (writes.items) |w| {
        const abs = try paths.absolute(a, s.cwd, w.path);
        if (try platform.fs.writeAtomic(s.ctx.io, a, abs, w.ops)) |m| {
            return fail(a, s.r, .usage, "{s}", .{m});
        }
    }
    for (s.lines.items) |l| try s.r.out.print(a, "{s}\n", .{l});
    assert(files.items.len == s.txs.items.len);
}
