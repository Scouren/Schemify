//! The cell settings panel's commands: one transaction per submitted field, added, deleted and
//! moved row, and the pending "Sync pins from ports" (`State.sync`, which never reaches the
//! document and is dropped by any edit). The ops are `cell_ops.zig`'s; this file reads the node id,
//! commits and says why a refusal refuses. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const draw = @import("../netlist/draw/draw.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const ops_mod = @import("cell_ops.zig");
const sync_ops = @import("sync_ops.zig");
const bench_ops = @import("bench_ops.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;
const Port = sync_ops.Port;
const Err = Allocator.Error;
const Reqs = apply.Reqs;

/// A "Sync pins from ports" waiting for Apply or Cancel: the ports parsed from impl
/// `impl_row`'s body, valid for the document and edit epoch it was made at.
pub const PortSync = struct {
    doc: DocHandle,
    epoch: u32,
    impl_row: u32,
    /// `gpa`-owned names.
    ports: []Port,
};

/// The panel's editor state.
pub const State = struct {
    sync: ?PortSync = null,
    /// What Simulate leaves out in this window: `<bench file>\n<corner|config|sweep|mc>=<name>`,
    /// `gpa`-owned.
    left_out: std.ArrayList([]const u8) = .empty,

    /// Frees the state.
    pub fn deinit(s: *State, gpa: Allocator) void {
        s.clear(gpa);
        for (s.left_out.items) |x| gpa.free(x);
        s.left_out.deinit(gpa);
        s.* = undefined;
    }

    /// Whether Simulate runs `word` (`corner=ss`) of the bench at `path`.
    pub fn simulates(s: *const State, path: []const u8, word: []const u8) bool {
        return s.leftOut(path, word) == null;
    }

    fn leftOut(s: *const State, path: []const u8, word: []const u8) ?usize {
        assert(std.mem.indexOfScalar(u8, word, '=') != null);
        for (s.left_out.items, 0..) |x, i| {
            const p, const w = std.mem.cutScalar(u8, x, '\n').?;
            if (std.mem.eql(u8, p, path) and std.mem.eql(u8, w, word)) return i;
        }
        return null;
    }

    /// Ticks or unticks `word` of the bench at `path`.
    fn tick(s: *State, gpa: Allocator, path: []const u8, word: []const u8) Err!void {
        if (s.leftOut(path, word)) |i| return gpa.free(s.left_out.swapRemove(i));
        try s.left_out.ensureUnusedCapacity(gpa, 1);
        const x = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ path, word });
        s.left_out.appendAssumeCapacity(x);
    }

    /// Frees a pending sync.
    pub fn clear(s: *State, gpa: Allocator) void {
        const p = s.sync orelse return;
        for (p.ports) |x| gpa.free(x.name);
        gpa.free(p.ports);
        s.sync = null;
        assert(s.sync == null);
    }

    /// The pending sync, when it is still for `h` at its current edit epoch.
    pub fn pending(s: *const State, e: *const Editor, h: DocHandle) ?PortSync {
        const p = s.sync orelse return null;
        if (!p.doc.eql(h) or p.epoch != e.session.docs.epochOf(h)) return null;
        return p;
    }
};

/// Whether `cmd` is one of the cell panel's (the others of the panel family are the docs').
pub fn owns(cmd: Cmd) bool {
    return switch (cmd) {
        .cell_add_bench, .cell_add_impl, .cell_add_param, .cell_delete, .cell_pin_down => true,
        .cell_pin_up, .cell_set, .cell_symbol_from_ports, .cell_sync_apply => true,
        .cell_sync_cancel, .cell_sync_ports => true,
        else => false,
    };
}

/// Runs cell command `cmd`. Returns whether anything visible changed.
pub fn run(e: *Editor, reqs: *Reqs, cmd: Cmd, arg: []const u8, node: []const u8) Err!bool {
    assert(owns(cmd));
    const h, _ = e.active() orelse return false;
    const d = e.project.doc(h) orelse return false;
    const a = e.frame.allocator();
    // From the panel the node names the target; from a script the argument does.
    const from = if (node.len > 0) node else arg;
    switch (cmd) {
        .cell_set => {
            const n, const v = if (node.len == 0) split(arg) else .{ node, arg };
            const p = ops_mod.parseField(n) orelse return false;
            if (p.field == .bench) if (std.mem.eql(u8, p.field.bench[2], "run")) {
                return tickRun(e, h, d, p.field.bench[0], p.field.bench[1]);
            };
            const res = try ops_mod.setOps(a, d, p.field, p.choice orelse v);
            try commitRes(e, reqs, h, "edit cell", res);
        },
        .cell_add_bench => {
            const pre = "cell.add.";
            // `code.tran`: the table, and which of its blocks.
            const word = if (std.mem.startsWith(u8, node, pre)) node[pre.len..] else arg;
            const table, const which = std.mem.cutScalar(u8, word, '.') orelse .{ word, "" };
            const b = ops_mod.Bench.parse(table) orelse {
                try e.sayf("cell.add_bench: unknown table {s}", .{table});
                return true;
            };
            try commitRes(e, reqs, h, "add bench record", try bench_ops.addOps(a, d, b, which));
        },
        .cell_add_param => {
            try apply.commit(e, reqs, h, "add parameter", try ops_mod.addParamOps(a, d));
        },
        .cell_add_impl => {
            const pre = "cell.add_impl.";
            const lang = if (std.mem.startsWith(u8, node, pre)) node[pre.len..] else arg;
            if (lang.len == 0) {
                try e.say("cell.add_impl: needs a language");
                return true;
            }
            try commitRes(e, reqs, h, "add implementation", try ops_mod.addImplOps(a, d, lang));
        },
        .cell_delete => try deleteRow(e, reqs, h, d, from),
        .cell_pin_up, .cell_pin_down => {
            const up = cmd == .cell_pin_up;
            const r = ops_mod.buttonRow(from, "pin", if (up) "up" else "down") orelse return false;
            try apply.commit(e, reqs, h, "reorder pins", try ops_mod.movePinOps(a, d, r, !up));
        },
        .cell_sync_ports, .cell_symbol_from_ports => return syncOrSymbol(e, reqs, h, d, cmd, from),
        .cell_sync_apply => try syncApply(e, reqs, h, d),
        .cell_sync_cancel => e.cell.clear(e.gpa),
        else => unreachable,
    }
    return true;
}

/// The "simulate" box of row `row` of `b`: whether Simulate runs it, a choice of this window.
fn tickRun(
    e: *Editor,
    h: DocHandle,
    d: *const doc.Document,
    b: ops_mod.Bench,
    row: u32,
) Err!bool {
    const a = e.frame.allocator();
    const path = e.session.docs.pathOf(h) orelse return false;
    const rec = try ops_mod.record(a, d, b.table(), row) orelse return false;
    const word = try std.fmt.allocPrint(a, "{s}={s}", .{ b.word(), rec.fields[0] });
    try e.cell.tick(e.gpa, path, word);
    return true;
}

fn split(arg: []const u8) struct { []const u8, []const u8 } {
    const i = std.mem.indexOfScalar(u8, arg, ' ') orelse return .{ arg, "" };
    return .{ arg[0..i], arg[i + 1 ..] };
}

/// Commits `res`'s ops as one transaction, or says the refusal.
fn commitRes(e: *Editor, reqs: *Reqs, h: DocHandle, label: []const u8, res: ops_mod.Res) Err!void {
    switch (res) {
        .ops => |ops| try apply.commit(e, reqs, h, label, ops),
        .err => |why| try e.say(why),
    }
}

fn deleteRow(
    e: *Editor,
    reqs: *Reqs,
    h: DocHandle,
    d: *const doc.Document,
    node: []const u8,
) Err!void {
    const a = e.frame.allocator();
    var ops: []doc.Op = &.{};
    if (ops_mod.buttonRow(node, "param", "del")) |r| {
        ops = try ops_mod.deleteParamOps(a, d, r);
    } else if (ops_mod.buttonRow(node, "impl", "del")) |r| {
        ops = try ops_mod.deleteImplOps(a, d, r);
    } else for (std.enums.values(ops_mod.Bench)) |b| {
        const r = ops_mod.buttonRow(node, b.word(), "del") orelse continue;
        ops = try bench_ops.deleteOps(a, d, b, r);
    }
    try apply.commit(e, reqs, h, "delete", ops);
}

/// `cell.sync_ports` (read the body's ports, show the diff) and `cell.symbol_from_ports`
/// (redraw the symbol from them).
fn syncOrSymbol(
    e: *Editor,
    reqs: *Reqs,
    h: DocHandle,
    d: *const doc.Document,
    cmd: Cmd,
    node: []const u8,
) Err!bool {
    assert(cmd == .cell_sync_ports or cmd == .cell_symbol_from_ports);
    const sync = cmd == .cell_sync_ports;
    const r = ops_mod.buttonRow(node, "impl", if (sync) "sync" else "symbol") orelse return false;
    e.cell.clear(e.gpa);
    const ports = switch (try sync_ops.implPorts(e.frame.allocator(), d, r)) {
        .ok => |p| p,
        .err => |why| {
            try e.say(why);
            return true;
        },
    };
    if (!sync) {
        try symbolFromPorts(e, reqs, h, d, ports);
        return true;
    }
    const own = try e.gpa.alloc(Port, ports.len);
    var done: usize = 0;
    errdefer {
        for (own[0..done]) |x| e.gpa.free(x.name);
        e.gpa.free(own);
    }
    for (own, ports) |*o, p| {
        o.* = .{ .name = try e.gpa.dupe(u8, p.name), .dir = p.dir };
        done += 1;
    }
    const epoch = e.session.docs.epochOf(h);
    e.cell.sync = .{ .doc = h, .epoch = epoch, .impl_row = r, .ports = own };
    try e.say("sync pins: review the changes, then Apply");
    return true;
}

fn symbolFromPorts(
    e: *Editor,
    reqs: *Reqs,
    h: DocHandle,
    d: *const doc.Document,
    ports: []const Port,
) Err!void {
    if (ports.len == 0) return e.say("symbol from ports: the body declares no ports");
    const a = e.frame.allocator();
    const pairs = try a.alloc([2][]const u8, ports.len);
    for (pairs, ports) |*pr, p| pr.* = .{ p.name, p.dir.asStr() };
    if (try draw.symbol_gen.check(a, pairs)) |why| {
        return e.sayf("symbol from ports: {s}", .{why});
    }
    var text: std.ArrayList(u8) = .empty;
    const width = @divTrunc(e.opts.symbol_width, 1000);
    try draw.symbol_gen.ops(a, d, pairs, width, &text);
    switch (try doc.optext.opsFromText(a, text.items, d.kind)) {
        .ok => |ops| try apply.commit(e, reqs, h, "symbol from ports", ops),
        .err => |errs| try e.sayf("symbol from ports: {s}", .{errs[0].code.asStr()}),
    }
}

fn syncApply(e: *Editor, reqs: *Reqs, h: DocHandle, d: *const doc.Document) Err!void {
    const p = e.cell.pending(e, h) orelse {
        e.cell.clear(e.gpa);
        return e.say("sync pins: nothing pending");
    };
    const a = e.frame.allocator(); // the ops outlive the pending sync's own names
    const ports = try a.alloc(Port, p.ports.len);
    for (ports, p.ports) |*o, x| o.* = .{ .name = try a.dupe(u8, x.name), .dir = x.dir };
    const s = try sync_ops.syncOps(a, d, ports);
    e.cell.clear(e.gpa);
    if (s.ops.len == 0) try e.say("pins already match the ports");
    try apply.commit(e, reqs, h, "sync pins from ports", s.ops);
}
