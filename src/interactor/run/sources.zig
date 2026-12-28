//! A job's files outside its deck: the Verilog-A and Verilog sources its leaf impls need, and its
//! relative corner `.lib`/`.include` paths made absolute before the deck is written (the deck step
//! runs in the job directory). Pure (elab + doc); text in the caller's arena.
//!
//! Deviations: the tool comes from the simulator's `veriloga`/`verilog` declaration instead of the
//! ESPice-or-not match, and a resolved path is interned into the elaboration's corner row, so
//! SPRack writes it (SPRack's writer owns the quoting now).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const netlist = @import("../netlist/netlist.zig");
const run_entity = @import("../../entity/run/run.zig");

const Elab = elab.Elab;
const SimDesc = run_entity.simulator.SimDesc;
const Project = doc.project.Project;
const NONE: u32 = std.math.maxInt(u32);

/// How a source becomes what the simulator loads.
pub const Tool = enum(u8) {
    /// The simulator reads the source itself (`veriloga hdl`, `verilog native`).
    copy,
    openvaf,
    iverilog,
};

/// Where a source's text is: an impl `body`, or `path` in project library `lib`.
pub const Origin = union(enum) { body: []const u8, file: struct { lib: u8, path: []const u8 } };

/// One source to build into the job: `out` is the built file's name (`<stem>.<ext>`), the one the
/// netlist loads. Two different sources may ask for one `out`: each is built apart, and a job that
/// needs both is refused (`cache.Cache.place`).
pub const Source = struct {
    tool: Tool,
    origin: Origin,
    out: []const u8,
    /// The cell and impl it is of, for a message (`lib:amp beh`).
    of: []const u8 = "",

    /// Whether both are built alike from one text.
    pub fn eql(x: Source, y: Source) bool {
        if (x.tool != y.tool or !std.mem.eql(u8, x.out, y.out)) return false;
        return switch (x.origin) {
            .body => |b| y.origin == .body and std.mem.eql(u8, b, y.origin.body),
            .file => |f| y.origin == .file and f.lib == y.origin.file.lib and
                std.mem.eql(u8, f.path, y.origin.file.path),
        };
    }

    /// By `out` (bytewise), then by origin: a job's sources have one order.
    fn lessThan(_: void, x: Source, y: Source) bool {
        const n = std.mem.order(u8, x.out, y.out);
        if (n != .eq) return n == .lt;
        if (std.meta.activeTag(x.origin) != std.meta.activeTag(y.origin)) return x.origin == .body;
        return switch (x.origin) {
            .body => |b| std.mem.lessThan(u8, b, y.origin.body),
            .file => |f| if (f.lib != y.origin.file.lib)
                f.lib < y.origin.file.lib
            else
                std.mem.lessThan(u8, f.path, y.origin.file.path),
        };
    }
};

/// The tool for `lang` under `sim`, null when the simulator cannot take it (netlist refused
/// the job already, E013).
fn sourceTool(lang: []const u8, sim: *const SimDesc) ?Tool {
    assert(lang.len > 0);
    assert(sim.name.len > 0);
    if (std.mem.eql(u8, lang, "veriloga")) return switch (sim.veriloga) {
        .none => null,
        .hdl => .copy,
        .osdi => .openvaf,
    };
    return switch (sim.verilog) {
        .none => null,
        .native => .copy,
        .d_cosim => .iverilog,
    };
}

/// The compiled sources of the leaf impls `e` uses, each once, sorted by `out` (bytewise). A
/// `file` of a cell outside the project is skipped (no directory to resolve it against); a derived
/// `tech` cell's `file` is relative to its PDK cell.
pub fn sources(
    a: Allocator,
    project: *const Project,
    e: *const Elab,
    sim: *const SimDesc,
) ![]const Source {
    const impls = &e.impls;
    assert(impls.body_start.items.len == impls.cell.items.len + 1);
    var out: std.ArrayList(Source) = .empty;
    const rows = project.cells.rows.slice();
    for (0..impls.cell.items.len) |iu| {
        const i: u32 = @intCast(iu);
        if (!netlist.deck.compiledSource(e, i)) continue;
        const iface = &e.cells.items[impls.cell.items[i]];
        const k = impls.index.items[i];
        const lang = e.names.get(iface.impl_lang.items[k]);
        const tool = sourceTool(lang, sim) orelse continue;
        const va = std.mem.eql(u8, lang, "veriloga");
        const ext = switch (tool) {
            .copy => if (va) "va" else netlist.deck.verilogExt(e, i),
            .openvaf => "osdi",
            .iverilog => "vvp",
        };
        var origin: Origin = undefined;
        var stem: []const u8 = undefined;
        if (iface.impl_file.items[k] == NONE) {
            var text: std.ArrayList(u8) = .empty;
            const lo = impls.body_start.items[i];
            const body = impls.body.items[lo..impls.body_start.items[i + 1]];
            for (body) |l| try text.print(a, "{s}\n", .{e.names.get(l)});
            origin = .{ .body = text.items };
            stem = e.names.get(iface.stem);
        } else {
            if (iface.row == NONE) continue;
            const file = e.names.get(iface.impl_file.items[k]);
            const row = project.techSource(iface.row) orelse iface.row;
            const dir = project.strings.get(rows.items(.dir)[row]);
            // A copy: `file` is the elaboration's, which the caller frees before the source is
            // compiled (a cell at its library's root has no `dir` to join it with).
            const path = if (dir.len == 0)
                try a.dupe(u8, file)
            else
                try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, file });
            origin = .{ .file = .{ .lib = rows.items(.lib)[row], .path = path } };
            stem = fileStem(file);
        }
        const s: Source = .{
            .tool = tool,
            .origin = origin,
            .out = try std.fmt.allocPrint(a, "{s}.{s}", .{ stem, ext }),
            .of = try std.fmt.allocPrint(a, "{s} {s}", .{
                e.names.get(iface.cell), e.names.get(iface.impl_name.items[k]),
            }),
        };
        for (out.items) |o| {
            if (o.eql(s)) break;
        } else try out.append(a, s);
    }
    std.sort.block(Source, out.items, {}, Source.lessThan);
    for (1..@max(1, out.items.len)) |i| assert(!out.items[i].eql(out.items[i - 1]));
    return out.items;
}

/// The file name after the last `/` or `\`, before its last `.`.
fn fileStem(file: []const u8) []const u8 {
    assert(file.len > 0);
    const base = file[if (std.mem.lastIndexOfAny(u8, file, "/\\")) |p| p + 1 else 0..];
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |d| base[0..d] else base;
    assert(stem.len <= file.len);
    return stem;
}

/// The directories a relative corner path resolves against: the bench's own directory, the
/// project root, and the user's home for a project path beside the manifest (`.schemify/…`).
pub const Dirs = struct {
    base: []const u8,
    project: []const u8,
    home: []const u8,

    /// The directories of the bench file at absolute path `bench` in the project rooted at
    /// absolute `root`: a job runs in its own directory, so every run passes these.
    pub fn ofBench(bench: []const u8, root: []const u8) Dirs {
        assert(std.fs.path.isAbsolute(bench));
        assert(std.fs.path.isAbsolute(root));
        return .{ .base = std.fs.path.dirname(bench) orelse root, .project = root, .home = root };
    }
};

/// The `relative`: non-empty, not `X:`, not starting with `/ \ ~ $ "`.
pub fn relative(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path.len >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0])) return false;
    assert(path.len > 0);
    return std.mem.indexOfScalar(u8, "/\\~$\"", path[0]) == null;
}

/// Makes every relative `lib`/`include` corner path of `e` absolute under `dirs` (bench
/// rows against `dirs.base`; project rows against `dirs.home` beside the manifest, else
/// `dirs.project`). Returns how many it rewrote.
pub fn resolveCorners(gpa: Allocator, a: Allocator, e: *Elab, dirs: Dirs) !u32 {
    const b = &e.bench;
    const n = b.corner_kind.items.len;
    if (n == 0) return 0;
    assert(b.corner_start.items.len == n + 1);
    assert(b.corner_project.items.len == n);
    var done: u32 = 0;
    for (0..n) |k| {
        if (b.corner_kind.items[k] == .temp) continue;
        const at = b.corner_start.items[k];
        if (at == b.corner_start.items[k + 1]) continue;
        const rel = e.names.get(b.corner_args.items[at]);
        if (!relative(rel)) continue;
        const dir = if (!b.corner_project.items[k])
            dirs.base
        else if (doc.paths.besideManifest(rel)) dirs.home else dirs.project;
        const abs = try std.fs.path.join(a, &.{ dir, rel });
        b.corner_args.items[at] = try e.names.intern(gpa, abs);
        done += 1;
    }
    assert(done <= n);
    return done;
}
