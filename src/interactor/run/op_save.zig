//! The operating-point parameters a run saves for every MOS device of a bench with `.op`
//! (waves.op reads them back), or one that implies it (`implied`): one elaboration and its name
//! map in, the devices by schematic path and simulator name out, and their `.save` cards.
//!
//! A MOS device is an emitted row that is an `M` element, or an `X` element whose model word
//! names one (`fet`, `mos`, `nch`, `pch`; not a `cap`), or an `N` element (a compact model) whose
//! model word does: a kit's device is a subcircuit around
//! one element, and its name there is the kit's (`inners`). A kit this module does not know
//! gets every usual name asked, one `Device` row each; the one the simulator knows answers. A
//! name it does not know costs a warning line, never a value (waves.op drops it).
//!
//! Only ngspice: it warns and goes on when it does not know a saved vector, where espice fails the
//! run.
//!
//! Bounds: `DEVICES_MAX` rows, `DEVICES_TRAN_MAX` when the bench also has a `.tran` (a saved
//! vector is written at every point of every analysis), the first in depth-first order, and
//! `ROWS_MAX` instance rows looked at.
// ponytail: the inner name is the kits' convention; read the model library's `.subckt` when a
// kit breaks it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const netlist = @import("../netlist/netlist.zig");
const tools = @import("tools.zig");

/// Device rows saved by a bench with no transient analysis: `PARAMS.len` vectors each.
pub const DEVICES_MAX = 512;
/// Device rows saved by a bench with a `.tran`: each vector is written at every time point.
pub const DEVICES_TRAN_MAX = 64;
const ROWS_MAX = 1 << 16;
/// Bytes one device's path and simulator name take, about (the reserve).
const DEVICE_BYTES = 96;

/// The parameters asked of every device, as a BSIM model names them.
pub const PARAMS = [_][]const u8{ "id", "gm", "gds", "vgs", "vds", "vbs", "vth", "vdsat", "cgg" };
/// The same of a PSP compact model (OSDI): its source-bulk voltage has the other sign.
pub const PSP = [PARAMS.len][]const u8{
    "ids", "gm", "gds", "vgs", "vds", "vsb", "vth", "vdss", "cgg",
};
/// The saturation voltage's name in BSIM-CMG, which has the other names of `PSP` (but no terminal
/// voltages); asked of `N` elements only.
pub const VDSSAT = "vdssat";
/// The threshold's name in the old MOS models (levels 1 to 6), which have no `vth`; asked of
/// plain `M` elements only.
pub const VON = "von";

/// How ngspice's log names a saved vector it does not know; its value in the raw file is 0.
pub const UNKNOWN = "Warning: unrecognized variable - ";

/// How a row's device is written: an `M` element, one in a kit's subcircuit, a compact model
/// (OSDI, `N` element) in one or by itself.
const Kind = enum(u8) { plain, wrapped, psp, compact };

/// One device: its schematic path (`X1/M2`) and its simulator name (`m.x1.mm2`), as ranges of
/// `Devices.text`. Rows of one path are guesses at one device's name.
pub const Device = struct {
    path_at: u32,
    path_len: u32,
    name_len: u32,
    kind: Kind,
};

/// The devices of one job, in depth-first row order; `a`-owned.
pub const Devices = struct {
    text: std.ArrayList(u8) = .empty,
    rows: std.ArrayList(Device) = .empty,
    /// The bound left devices out.
    cut: bool = false,

    /// Device `i`'s path from the bench, `/` between levels.
    pub fn path(d: *const Devices, i: usize) []const u8 {
        const r = d.rows.items[i];
        assert(r.path_len > 0);
        return d.text.items[r.path_at..][0..r.path_len];
    }

    /// Device `i`'s name in a `@name[param]` vector, lowercase.
    pub fn name(d: *const Devices, i: usize) []const u8 {
        const r = d.rows.items[i];
        assert(r.name_len > 0);
        return d.text.items[r.path_at + r.path_len ..][0..r.name_len];
    }
};

/// Whether a run on `sim` saves device parameters (file header).
pub fn supports(sim: *const tools.SimDesc) bool {
    assert(sim.name.len > 0);
    return sim.op_vector.len > 0 and sim.flags.keeps_names and std.mem.eql(u8, sim.name, "ngspice");
}

/// Whether log line `l` only says that the simulator does not know a parameter this module
/// asked for: noise in a log someone reads.
pub fn asked(l: []const u8) bool {
    const t = std.mem.trim(u8, l, " \t\r");
    if (!std.mem.startsWith(u8, t, UNKNOWN ++ "@")) return false;
    const at = std.mem.lastIndexOfScalar(u8, t, '[') orelse return false;
    const p = std.mem.trimEnd(u8, t[at + 1 ..], "]");
    for (PARAMS, PSP) |x, y| if (std.mem.eql(u8, x, p) or std.mem.eql(u8, y, p)) return true;
    return std.mem.eql(u8, VON, p) or std.mem.eql(u8, VDSSAT, p);
}

/// Whether the bench of `e` has the dot card `card` (`.op`, `.tran`, `.save`) in its code.
pub fn hasCard(e: *const elab.Elab, card: []const u8) bool {
    assert(card.len > 1);
    assert(card[0] == '.');
    for (e.bench.code_lines.items) |n| {
        const l = std.mem.trimStart(u8, e.names.get(n), " \t");
        if (!std.ascii.startsWithIgnoreCase(l, card)) continue;
        if (l.len == card.len or std.ascii.isWhitespace(l[card.len])) return true;
    }
    return false;
}

/// Whether a run of the bench of `e` adds an operating point of its own for its devices: it asks
/// for an AC or noise analysis, which solve for the very same one anyway (a `.dc` sweep does not,
/// and may converge where its sources' own values do not), and for none. Deck text only: the
/// bench, its hash, and what the bench asks for (`op.region`) are unchanged. Not with a `.tran`
/// (every saved vector would be written at every time point) or a `.control` script.
pub fn implied(e: *const elab.Elab) bool {
    for ([_][]const u8{ ".op", ".tran", ".control" }) |x| if (hasCard(e, x)) return false;
    for ([_][]const u8{ ".ac", ".noise" }) |x| if (hasCard(e, x)) return true;
    return false;
}

/// One open definition of the walk: its next row, the map's definition and the length of its
/// path prefix.
const Frame = struct { row: usize, end: usize, map_def: u32, base: usize };

/// The MOS devices under the top of `e`; `map` is the name map `e` was emitted with. Texts
/// and scratch in `a`.
pub fn collect(
    a: Allocator,
    e: *const elab.Elab,
    map: *const netlist.NameMap,
    dialect: elab.Dialect,
) !Devices {
    var out: Devices = .{};
    if (e.top == elab.values.NONE or map.def_rows.items.len < 2) return out;
    const max: usize = if (hasCard(e, ".tran")) DEVICES_TRAN_MAX else DEVICES_MAX;
    var w: Wrapped = try .init(a, e, dialect);
    try out.rows.ensureTotalCapacity(a, max);
    try out.text.ensureTotalCapacity(a, max * DEVICE_BYTES);
    var path: std.ArrayList(u8) = .empty;
    var stack: std.ArrayList(Frame) = .empty;
    const top = e.instsOf(e.top);
    try stack.append(a, .{ .row = top[0], .end = top[1], .map_def = 0, .base = 0 });
    var seen: usize = 0;
    // Each pass looks at one row or closes a definition: `ROWS_MAX` rows at most.
    while (stack.items.len > 0) {
        const f = &stack.items[stack.items.len - 1];
        path.shrinkRetainingCapacity(f.base);
        if (f.row == f.end) {
            _ = stack.pop();
            continue;
        }
        const r = f.row;
        f.row += 1;
        seen += 1;
        if (seen > ROWS_MAX) {
            out.cut = true;
            break;
        }
        if (e.insts.ignore.items[r] != .no) continue;
        const local = e.names.get(e.insts.name.items[r]);
        const at = map.findLocal(f.map_def, local) orelse continue; // renders nothing
        try path.appendSlice(a, local);
        switch (e.insts.target.items[r]) {
            .def => |d| {
                const child = map.row_child.items[at];
                if (child == elab.values.NONE) continue;
                assert(stack.items.len <= netlist.dialect.DEPTH_MAX);
                try path.append(a, '/');
                const rows = e.instsOf(d);
                try stack.append(a, .{
                    .row = rows[0],
                    .end = rows[1],
                    .map_def = child,
                    .base = path.items.len,
                });
            },
            .leaf => {
                const el = map.spanText(map.row_emitted.items[at]);
                const compact = el.len > 0 and std.ascii.toLower(el[0]) == 'n';
                const guesses = try w.elements(r, local, el);
                if (out.rows.items.len + guesses.len > max) {
                    out.cut = true;
                    break;
                }
                for (guesses) |g| {
                    try push(a, &out, map, path.items, g, if (compact) .compact else null);
                }
            },
        }
    }
    assert(out.rows.items.len <= max);
    return out;
}

/// Adds the device at `path` (`inner`: the element inside its subcircuit, "" none; `kind`: what it
/// is when `inner` does not say).
fn push(
    a: Allocator,
    out: *Devices,
    map: *const netlist.NameMap,
    path: []const u8,
    inner: []const u8,
    kind: ?Kind,
) !void {
    assert(path.len > 0);
    const at = out.text.items.len;
    try out.text.appendSlice(a, path);
    const whole = out.text.items.len;
    if (inner.len > 0) try out.text.print(a, "/{s}", .{inner});
    // `spiceDevice` reads the path while it writes the name: they may not share a buffer.
    var name: std.ArrayList(u8) = try .initCapacity(a, DEVICE_BYTES);
    map.spiceDevice(a, out.text.items[at..], &name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return out.text.shrinkRetainingCapacity(at), // a name with a `/` in it
    };
    out.text.shrinkRetainingCapacity(whole);
    try out.text.appendSlice(a, name.items);
    try out.rows.append(a, .{
        .path_at = @intCast(at),
        .path_len = @intCast(path.len),
        .name_len = @intCast(name.items.len),
        .kind = kind orelse if (inner.len == 0) .plain else if (inner[0] == 'n') .psp else .wrapped,
    });
}

/// Appends the `.save` line of every device, in `sim`'s vector spelling, with a `.save all`
/// before them when `all` (nothing else asked for vectors).
pub fn cards(
    a: Allocator,
    d: *const Devices,
    sim: *const tools.SimDesc,
    all: bool,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(supports(sim));
    if (d.rows.items.len == 0) return;
    const per = (PARAMS.len + 1) * (sim.op_vector.len + DEVICE_BYTES / 2);
    try out.ensureUnusedCapacity(a, 16 + d.rows.items.len * per);
    if (all) try out.appendSlice(a, ".save all\n");
    for (d.rows.items, 0..) |row, i| {
        try out.appendSlice(a, ".save");
        const osdi = row.kind == .psp or row.kind == .compact;
        for (if (osdi) &PSP else &PARAMS) |p| try vector(a, sim, d.name(i), p, out);
        if (row.kind == .plain) try vector(a, sim, d.name(i), VON, out);
        if (row.kind == .compact) try vector(a, sim, d.name(i), VDSSAT, out);
        try out.append(a, '\n');
    }
}

/// Appends ` @name[param]` as `sim` spells it.
fn vector(
    a: Allocator,
    sim: *const tools.SimDesc,
    name: []const u8,
    param: []const u8,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(name.len > 0);
    assert(param.len > 0);
    try out.append(a, ' ');
    var rest: []const u8 = sim.op_vector;
    // Each pass moves past one brace: bounded by the template.
    while (std.mem.indexOfScalar(u8, rest, '{')) |i| {
        try out.appendSlice(a, rest[0..i]);
        rest = rest[i..];
        const hole = for ([_][2][]const u8{ .{ "{dev}", name }, .{ "{param}", param } }) |h| {
            if (std.mem.startsWith(u8, rest, h[0])) break h;
        } else {
            try out.append(a, '{');
            rest = rest[1..];
            continue;
        };
        try out.appendSlice(a, hole[1]);
        rest = rest[hole[0].len..];
    }
    try out.appendSlice(a, rest);
}

/// The elements a MOS device may be inside its model subcircuit `model`, as the kit names them
/// (texts in `a`): `m<model>` in sky130, `n<model>` (PSP) in IHP, `m0` in gf180, else every
/// usual one; none when `model` is no MOS device.
fn inners(a: Allocator, model: []const u8) Allocator.Error![]const []const u8 {
    if (!isMos(model)) return &.{};
    const starts = std.ascii.startsWithIgnoreCase;
    const out = try a.alloc([]const u8, 4);
    const self = try std.fmt.allocPrint(a, "m{s}", .{model});
    if (starts(model, "sky130_fd_pr__")) {
        out[0] = self;
    } else if (starts(model, "sg13_")) {
        out[0] = try std.fmt.allocPrint(a, "n{s}", .{model});
    } else if (starts(model, "nfet_0") or starts(model, "pfet_0")) {
        out[0] = "m0";
    } else {
        out[0..4].* = .{ "m0", "m1", "main", self };
        return out;
    }
    return out[0..1];
}

/// Whether model word `model` names a MOS device.
fn isMos(model: []const u8) bool {
    assert(model.len > 0);
    if (std.ascii.findIgnoreCase(model, "cap") != null) return false;
    for ([_][]const u8{ "fet", "mos", "nch", "pch" }) |w| {
        if (std.ascii.findIgnoreCase(model, w) != null) return true;
    }
    return false;
}

/// Reads the model word of a subcircuit row off its element line, which the row renders again.
const Wrapped = struct {
    a: Allocator,
    e: *const elab.Elab,
    dialect: elab.Dialect,
    /// Built at the first `X` row: a bench of plain elements needs none.
    plans: ?netlist.plan.Plans = null,
    scratch: netlist.inst.RowScratch,
    line: std.ArrayList(u8) = .empty,

    fn init(a: Allocator, e: *const elab.Elab, dialect: elab.Dialect) !Wrapped {
        return .{ .a = a, .e = e, .dialect = dialect, .scratch = try .init(a, e) };
    }

    /// The elements the MOS device of row `r`, written as `el`, may be inside it (`inners`): itself
    /// for an `M` element or a compact model; none when it is no MOS device.
    fn elements(w: *Wrapped, r: usize, local: []const u8, el: []const u8) ![]const []const u8 {
        const own = &[_][]const u8{""};
        return switch (if (el.len > 0) std.ascii.toLower(el[0]) else 0) {
            'm' => own,
            'n' => if (isMos(try w.model(r, local) orelse return &.{})) own else &.{},
            'x' => inners(w.a, try w.model(r, local) orelse return &.{}),
            else => &.{},
        };
    }

    /// The model word of row `r`; null when it does not render or has none.
    fn model(w: *Wrapped, r: usize, local: []const u8) !?[]const u8 {
        assert(local.len > 0);
        if (w.plans == null) w.plans = try .init(w.a, w.e, w.dialect);
        w.line.clearRetainingCapacity();
        const cx: netlist.inst.Context = .{
            .elab = w.e,
            .dialect = w.dialect,
            .plans = &w.plans.?,
        };
        const nets: netlist.inst.Nets = .{ .hier = .{ .elab = w.e, .respellings = &.{} } };
        if (try netlist.inst.line(cx, r, local, nets, &w.line, &w.scratch) != null) return null;
        const word = modelWord(w.line.items);
        return if (word.len > 0) word else null;
    }
};

/// The model word of an element line: the last word before its parameters (`w=1u`, `w = 1u`,
/// `params:`); "" without one.
fn modelWord(line: []const u8) []const u8 {
    var last: []const u8 = "";
    var before: []const u8 = "";
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n+");
    while (words.next()) |w| {
        if (w[0] == '=') return before;
        if (std.mem.indexOfScalar(u8, w, '=') != null) return last;
        if (std.ascii.eqlIgnoreCase(w, "params:")) return last;
        before = last;
        last = w;
    }
    return last;
}

test "the model word ends where the parameters start" {
    for ([_][2][]const u8{
        .{ "XM1 d g 0 0 sky130_fd_pr__nfet_01v8 L=0.5 W=1", "sky130_fd_pr__nfet_01v8" },
        .{ "XM1 d g 0 0 nfet_03v3 w = 1u l=2u\n", "nfet_03v3" },
        .{ "X1 a b\n+ rnwell params: r=1", "rnwell" },
        .{ "X1 a b amp", "amp" },
        .{ "", "" },
    }) |c| try std.testing.expectEqualStrings(c[1], modelWord(c[0]));
}

test "a log line about a parameter the run asked for is noise; any other stays" {
    try std.testing.expect(asked("Warning: unrecognized variable - @m.x1.m0[von]"));
    try std.testing.expect(!asked("Warning: unrecognized variable - @m1[foo]"));
    try std.testing.expect(!asked("Warning: singular matrix"));
}

test "a kit's device is asked by the names the kit may give it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, usize, []const u8 }{
        .{ "sky130_fd_pr__pfet_01v8_lvt", 1, "msky130_fd_pr__pfet_01v8_lvt" },
        .{ "sg13_lv_nmos", 1, "nsg13_lv_nmos" },
        .{ "nfet_03v3", 1, "m0" },
        .{ "nch_lvt_mac", 4, "m0" },
        .{ "cap_nmos_03v3", 0, "" },
        .{ "rnwell", 0, "" },
    }) |c| {
        const got = try inners(arena.allocator(), c[0]);
        try std.testing.expectEqual(c[1], got.len);
        if (got.len > 0) try std.testing.expectEqualStrings(c[2], got[0]);
    }
}
