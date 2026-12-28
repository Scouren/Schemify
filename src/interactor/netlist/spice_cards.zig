//! SPICE dot cards → `sprack` builder calls (the other half of spice_read.zig): `.model`
//! (SPICE type and level → SPRack family and polarity), `.param`, `.include`, `.lib`,
//! `.temp`, `.options`, `.global`, `.save`, `.ic`, `.nodeset`, `.hdl`, `.subckt`/`.ends`,
//! and the analyses and `.control` blocks, which go to the analyses list the run appends.
//! Any other card is a gap line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const py = @import("py.zig");
const rd = @import("spice_read.zig");
const Reader = rd.Reader;
const Arg = py.Arg;
const Kw = py.Kw;

/// SPICE `.model` type words → SPRack family and polarity (MOS types go through `level`).
const Family = struct { word: []const u8, family: []const u8, polarity: []const u8 = "" };
const families = [_]Family{
    .{ .word = "d", .family = "diode" },
    .{
        .word = "npn",
        .family = "bjt",
        .polarity = "npn",
    },
    .{ .word = "pnp", .family = "bjt", .polarity = "pnp" },
    .{ .word = "r", .family = "resistor" },
    .{
        .word = "res",
        .family = "resistor",
    },
    .{ .word = "c", .family = "capacitor" },
    .{ .word = "l", .family = "inductor" },
    .{ .word = "sw", .family = "vswitch" },
    .{ .word = "csw", .family = "cswitch" },
    .{
        .word = "njf",
        .family = "jfet",
        .polarity = "n",
    },
    .{ .word = "pjf", .family = "jfet", .polarity = "p" },
    .{
        .word = "nmf",
        .family = "mesfet",
        .polarity = "n",
    },
    .{ .word = "pmf", .family = "mesfet", .polarity = "p" },
};

/// ngspice MOS `level` → SPRack family (no level: level 1).
const mos_levels = [_]struct { []const u8, []const u8 }{
    .{ "1", "mos1" },   .{ "2", "mos2" },   .{ "3", "mos3" },   .{ "8", "bsim3" },
    .{ "49", "bsim3" }, .{ "14", "bsim4" }, .{ "54", "bsim4" },
};

/// Analyses: their cards go to the analyses list, positional values in order.
const analyses = [_][]const u8{
    "tran",
    "op",
    "ac",
    "dc",
    "noise",
    "tf",
    "sens",
    "pz",
    "disto",
    "four",
    "sp",
};

/// One dot card `toks[0]` of line `l`.
pub fn card(r: *Reader, l: []const u8, toks: []const []const u8) !void {
    assert(toks.len > 0);
    assert(toks[0][0] == '.');
    const a = r.a;
    const word = try std.ascii.allocLowerString(a, toks[0][1..]);
    const eql = std.mem.eql;
    const sp = try rd.split(a, toks[1..], false);
    if (eql(u8, word, "end")) return;
    if (eql(u8, word, "model")) return model(r, l, toks);
    if (eql(u8, word, "subckt")) return subckt(r, l, toks);
    if (eql(u8, word, "ends")) return if (r.depth == 0 or r.script)
        r.gap(l, "`.ends` with no open `.subckt`", .{})
    else
        r.close(null);
    if (eql(u8, word, "control")) {
        if (r.script) return r.gap(l, "nested `.control`", .{});
        try r.openWith(.analyses, .{ .method = "script" });
        r.script = true;
        return;
    }
    if (eql(u8, word, "endc")) return if (r.script)
        r.close(null)
    else
        r.gap(l, "`.endc` with no open `.control`", .{});
    if (eql(u8, word, "param")) {
        if (sp.pos.len > 0) return r.gap(l, "a `.param` word that is not `k=v`", .{});
        return r.emit(.netlist, .{ .method = "param", .kws = sp.kws });
    }
    if (eql(u8, word, "include") or eql(u8, word, "inc") or eql(u8, word, "hdl")) {
        if (sp.pos.len != 1) return r.gap(l, "one path expected", .{});
        const m = if (eql(u8, word, "hdl")) "hdl" else "include";
        return r.emit(.netlist, .{ .method = m, .args = &.{.{ .str = unquote(sp.pos[0]) }} });
    }
    if (eql(u8, word, "lib")) {
        if (sp.pos.len != 2) return r.gap(l, "`.lib <path> <section>` expected", .{});
        return r.emit(
            .netlist,
            .{ .method = "lib", .args = try args2(a, unquote(sp.pos[0]), sp.pos[1]) },
        );
    }
    if (eql(u8, word, "temp")) {
        if (sp.pos.len != 1) return r.gap(l, "one temperature expected", .{});
        return r.emit(.netlist, .{ .method = "temp", .args = &.{try rd.val(a, sp.pos[0])} });
    }
    if (eql(u8, word, "global")) {
        const nodes = try a.alloc(Arg, sp.pos.len);
        for (nodes, sp.pos) |*n, p| n.* = .{ .str = p };
        return r.emit(.netlist, .{ .method = "global_", .args = nodes });
    }
    if (eql(
        u8,
        word,
        "options",
    ) or eql(u8, word, "option") or eql(u8, word, "opt")) return options(r, l, sp);
    if (eql(u8, word, "save")) return save(r, l, sp);
    if (eql(u8, word, "ic") or eql(u8, word, "nodeset")) return initial(r, l, toks[1..], word);
    for (analyses) |an| if (eql(u8, word, an)) return analysis(r, l, sp, an);
    return r.gap(l, "card `.{s}` has no builder", .{word});
}

fn unquote(t: []const u8) []const u8 {
    assert(t.len < std.math.maxInt(u32));
    const q = t[0] == '"' or t[0] == '\'';
    if (t.len >= 2 and q and t[t.len - 1] == t[0]) return t[1 .. t.len - 1];
    assert(t.len > 0);
    return t;
}

fn args2(a: Allocator, x: []const u8, y: []const u8) ![]const Arg {
    assert(x.len > 0);
    assert(y.len > 0);
    const out = try a.alloc(Arg, 2);
    out[0] = .{ .str = x };
    out[1] = .{ .str = y };
    return out;
}

/// `.model name type [(]k=v …[)]`.
fn model(r: *Reader, l: []const u8, toks: []const []const u8) !void {
    assert(toks.len > 0);
    assert(l.len > 0);
    const a = r.a;
    if (toks.len < 3) return r.gap(l, "`.model <name> <type>` expected", .{});
    var rest: std.ArrayList([]const u8) = .empty;
    for (toks[3..]) |t| {
        // `(k=v k=v)`: the parameter list in parentheses.
        if (t[0] == '(' and t[t.len - 1] == ')') {
            const g = try rd.tokenize(a, t[1 .. t.len - 1]);
            try rest.appendSlice(a, g);
        } else try rest.append(a, t);
    }
    var type_word = toks[2];
    if (std.mem.indexOfScalar(u8, type_word, '(')) |i| { // `nmos(level=1 …)`
        try rest.appendSlice(a, try rd.tokenize(a, type_word[i + 1 .. type_word.len - 1]));
        type_word = type_word[0..i];
    }
    const sp = try rd.split(a, rest.items, false);
    if (sp.pos.len > 0) return r.gap(l, "a model word that is not `k=v`", .{});
    const ty = try std.ascii.allocLowerString(a, type_word);
    var args: std.ArrayList(Arg) = .empty;
    try args.append(a, .{ .str = toks[1] });
    var kws: std.ArrayList(Kw) = .empty;
    if (std.mem.eql(u8, ty, "nmos") or std.mem.eql(u8, ty, "pmos")) {
        var level: []const u8 = "1";
        for (sp.kws) |k| {
            if (std.ascii.eqlIgnoreCase(k.k, "level") and k.v == .str) {
                level = k.v.str;
            } else try kws.append(a, k);
        }
        const fam = for (mos_levels) |m| {
            if (std.mem.eql(u8, m[0], level)) break m[1];
        } else return r.gap(l, "MOS level {s} has no SPRack family here", .{level});
        try args.append(a, .{ .str = fam });
        try args.append(a, .{ .str = ty[0..1] });
        return r.emit(.netlist, .{ .method = "model", .args = args.items, .kws = kws.items });
    }
    for (families) |f| {
        if (!std.mem.eql(u8, f.word, ty)) continue;
        try args.append(a, .{ .str = f.family });
        if (f.polarity.len > 0) try args.append(a, .{ .str = f.polarity });
        return r.emit(.netlist, .{ .method = "model", .args = args.items, .kws = sp.kws });
    }
    // Any other type is a module (Verilog-A, OSDI, XSPICE's d_cosim): `type=`.
    try kws.append(a, .{ .k = "type", .v = .{ .str = type_word } });
    try kws.appendSlice(a, sp.kws);
    return r.emit(.netlist, .{ .method = "model", .args = args.items, .kws = kws.items });
}

/// `.subckt name ports… [params:] k=v…`: opens a block.
fn subckt(r: *Reader, l: []const u8, toks: []const []const u8) !void {
    assert(l.len > 0);
    const a = r.a;
    if (toks.len < 2) return r.gap(l, "`.subckt` without a name", .{});
    if (r.script or r.depth == r.open.len) return r.gap(l, "a `.subckt` nested too deep", .{});
    var words: std.ArrayList([]const u8) = .empty;
    for (toks[1..]) |t| if (!std.ascii.eqlIgnoreCase(t, "params:")) try words.append(a, t);
    const sp = try rd.split(a, words.items, false);
    const args = try a.alloc(Arg, sp.pos.len);
    for (args, sp.pos) |*x, p| x.* = .{ .str = p };
    try r.openWith(.netlist, .{ .method = "subckt", .args = args, .kws = sp.kws });
    assert(r.depth > 0);
}

/// Known `options` slots; any other name goes in `params`.
const option_slots = [_][]const u8{
    "reltol", "abstol", "vntol",  "gmin",   "temp", "tnom", "scale", "method", "maxord", "chgtol",
    "trtol",  "gshunt", "cshunt", "delmax",
};

fn options(r: *Reader, l: []const u8, sp: rd.Split) !void {
    assert(l.len > 0);
    assert(sp.pos.len + sp.kws.len < std.math.maxInt(u32));
    const a = r.a;
    if (sp.pos.len > 0) return r.gap(l, "a flag option (no `=`) has no builder", .{});
    var kws: std.ArrayList(Kw) = .empty;
    var rest: std.ArrayList(u8) = .empty;
    for (sp.kws) |k| {
        const low = try std.ascii.allocLowerString(a, k.k);
        const slot = for (option_slots) |o| {
            if (std.mem.eql(u8, o, low)) break true;
        } else false;
        if (slot) {
            try kws.append(a, .{ .k = low, .v = k.v });
            continue;
        }
        try rest.appendSlice(a, if (rest.items.len == 0) "{" else ", ");
        try py.quoted(a, &rest, k.k);
        try rest.appendSlice(a, ": ");
        if (k.v == .str) try py.quoted(a, &rest, k.v.str) else try rest.appendSlice(a, k.v.raw);
    }
    if (rest.items.len > 0) {
        try rest.append(a, '}');
        try kws.append(a, .{ .k = "params", .v = .{ .raw = rest.items } });
    }
    return r.emit(.netlist, .{ .method = "options", .kws = kws.items });
}

/// `.save v(a) i(V1) …`: signals as written, spaces dropped.
fn save(r: *Reader, l: []const u8, sp: rd.Split) !void {
    assert(l.len > 0);
    assert(sp.pos.len < std.math.maxInt(u32));
    const a = r.a;
    if (sp.kws.len > 0 or sp.pos.len == 0) return r.gap(l, "`.save <signals>` expected", .{});
    const sigs = try a.alloc(Arg, sp.pos.len);
    for (sigs, sp.pos) |*s, p| {
        if (p[0] == '@') {
            const dp = try deviceParam(a, p);
            s.* = dp orelse return r.gap(l, "`@<device>[<param>]` expected", .{});
            continue;
        }
        if (std.ascii.eqlIgnoreCase(p, "all")) {
            s.* = .{ .str = "all" }; // every node and branch (`.save all`, run's op() jobs)
            continue;
        }
        if (std.mem.indexOfScalar(u8, p, '(') == null) {
            return r.gap(l, "signal `{s}` has no builder (a bare name)", .{p});
        }
        var t: std.ArrayList(u8) = .empty;
        for (p) |c| if (c != ' ' and c != '\t') try t.append(a, c);
        s.* = .{ .str = t.items };
    }
    return r.emit(.netlist, .{ .method = "save", .args = sigs });
}

/// ngspice's `@dev[param]` (a device's own parameter, `op()` and probe saves) as
/// `sprack.p("dev", "param")`; null when the token is not of that shape.
fn deviceParam(a: Allocator, t: []const u8) !?Arg {
    assert(t.len > 0);
    assert(t[0] == '@');
    const open = std.mem.indexOfScalar(u8, t, '[') orelse return null;
    if (open < 2 or t[t.len - 1] != ']' or open + 2 > t.len - 1) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "sprack.p(");
    try py.quoted(a, &out, t[1..open]);
    try out.appendSlice(a, ", ");
    try py.quoted(a, &out, t[open + 1 .. t.len - 1]);
    try out.append(a, ')');
    return .{ .raw = out.items };
}

/// `.ic v(a)=1 …` and `.nodeset`: `c.ic({"a": "1"})`.
fn initial(r: *Reader, l: []const u8, toks: []const []const u8, word: []const u8) !void {
    assert(word.len > 0);
    assert(l.len > 0);
    const a = r.a;
    var d: std.ArrayList(u8) = .empty;
    try d.append(a, '{');
    for (toks, 0..) |t, i| {
        const kv = rd.pair(t) orelse return r.gap(l, "`v(<node>)=<value>` expected", .{});
        const g = (try rd.group(a, kv[0])) orelse return r.gap(
            l,
            "`v(<node>)=<value>` expected",
            .{},
        );
        if (!std.mem.eql(u8, g[0], "v") or g[1].len != 1) return r.gap(
            l,
            "only node voltages",
            .{},
        );
        if (i > 0) try d.appendSlice(a, ", ");
        try py.quoted(a, &d, g[1][0]);
        try d.appendSlice(a, ": ");
        const v = try rd.val(a, kv[1]);
        if (v == .str) try py.quoted(a, &d, v.str) else try d.appendSlice(a, v.raw);
    }
    try d.append(a, '}');
    return r.emit(.netlist, .{ .method = word, .args = &.{.{ .raw = d.items }} });
}

/// The output of `.noise` and `.tf` as SPRack takes it: `v(a)` and `v(a,b)` are the node `a` and
/// `ref=b`, `i(Vx)` (`.tf` only) is `iout=Vx` and the source by its name; a bare node as it is.
fn output(
    a: Allocator,
    name: []const u8,
    args: *std.ArrayList(Arg),
    kws: *std.ArrayList(Kw),
) !void {
    const eql = std.mem.eql;
    assert(name.len > 0);
    assert(args.items.len < std.math.maxInt(u16));
    const first = if (args.items.len > 0) args.items[0] else return;
    if (first != .str) return;
    const g = try rd.group(a, first.str) orelse return;
    if (eql(u8, g[0], "v") and (g[1].len == 1 or g[1].len == 2)) {
        args.items[0] = .{ .str = g[1][0] };
        if (g[1].len == 2) try kws.append(a, .{ .k = "ref", .v = .{ .str = g[1][1] } });
        return;
    }
    const current = eql(u8, name, "tf") and eql(u8, g[0], "i") and g[1].len == 1;
    if (current and args.items.len == 2) {
        try kws.append(a, .{ .k = "src", .v = args.items[1] });
        try kws.append(a, .{ .k = "iout", .v = .{ .str = g[1][0] } });
        args.clearRetainingCapacity();
    }
}

/// A number of a card with its scale suffix in SPRack's case: SPICE's `1g` is `1G`, `1U` is `1u`.
/// `M` stays, and SPRack refuses it: SPICE reads milli there and a person often means mega.
fn suffixed(a: Allocator, t: []const u8) Allocator.Error![]const u8 {
    assert(t.len > 0);
    assert(t.len < std.math.maxInt(u32));
    if (t.len < 2) return t;
    const c: u8 = switch (t[t.len - 1]) {
        'g' => 'G',
        't' => 'T',
        'U' => 'u',
        'N' => 'n',
        'P' => 'p',
        'F' => 'f',
        else => return t,
    };
    for (t[0 .. t.len - 1]) |d| if (!std.ascii.isDigit(d) and d != '.' and d != '-') return t;
    const out = try a.dupe(u8, t);
    out[t.len - 1] = c;
    return out;
}

/// An analysis card: its positional values in order; `uic` → `uic=True`, the point count that
/// ends a `.noise` → `interval`.
fn analysis(r: *Reader, l: []const u8, sp: rd.Split, name: []const u8) !void {
    assert(name.len > 0);
    assert(l.len > 0);
    const a = r.a;
    if (r.depth > 0 and r.open[r.depth - 1].sink == .netlist) {
        return r.gap(l, "an analysis inside a subcircuit", .{});
    }
    var args: std.ArrayList(Arg) = .empty;
    var kws: std.ArrayList(Kw) = .empty;
    for (sp.pos) |p| {
        if (std.ascii.eqlIgnoreCase(p, "uic")) {
            try kws.append(a, .{ .k = "uic", .v = .{ .raw = "True" } });
        } else try args.append(a, try rd.val(a, try suffixed(a, p)));
    }
    try kws.appendSlice(a, sp.kws);
    const noise = std.mem.eql(u8, name, "noise");
    if (noise or std.mem.eql(u8, name, "tf")) try output(a, name, &args, &kws);
    if (noise and args.items.len == 7) try kws.append(a, .{ .k = "interval", .v = args.pop().? });
    return r.emit(.analyses, .{ .method = name, .args = args.items, .kws = kws.items });
}

/// A line inside `.control` … `.endc`: `pre_osdi f` → `hdl(f)`, else `simctl(cmd, args)`.
pub fn control(r: *Reader, l: []const u8, toks: []const []const u8) !void {
    assert(toks.len > 0);
    const a = r.a;
    assert(r.script);
    const cmd = try std.ascii.allocLowerString(a, toks[0]);
    if (std.mem.eql(u8, cmd, ".endc")) return r.close(null);
    if (std.mem.eql(u8, cmd, "pre_osdi") and toks.len == 2) {
        return r.emit(.analyses, .{ .method = "hdl", .args = &.{.{ .str = unquote(toks[1]) }} });
    }
    const rest = std.mem.trim(u8, l[toks[0].len..], " \t");
    if (rest.len == 0) return r.emit(
        .analyses,
        .{ .method = "simctl", .args = &.{.{ .str = toks[0] }} },
    );
    return r.emit(.analyses, .{ .method = "simctl", .args = try args2(a, toks[0], rest) });
}
