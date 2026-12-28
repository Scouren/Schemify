//! The plugin host's PDK jobs as `schemify-interop plugin` answers them, for the store's tests:
//! each capability becomes the argv the plugin builds and runs on the world's fakes (`ciel`,
//! `schemify-interop`), with its failure text (`<command> exit N: <last lines>`), a progress line,
//! and the files `pdk.scan` reads and writes.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const pdk = @import("pdk.zig");
const World = @import("test_world.zig").World;

const io = std.testing.io;
const cwd = std.Io.Dir.cwd();

/// One call's JSON arguments.
const Args = struct {
    t: json.Tree,
    root: json.Node,

    fn str(x: *const Args, k: []const u8) ?[]const u8 {
        return if (x.t.get(x.root, k)) |n| x.t.asStr(n) else null;
    }

    fn list(x: *const Args, k: []const u8) []const json.Node {
        return if (x.t.get(x.root, k)) |n| x.t.items(n) else &.{};
    }

    /// Appends the strings of list `k`, each after `flag` when there is one.
    fn push(x: *const Args, a: Allocator, to: *Argv, k: []const u8, flag: ?[]const u8) !void {
        for (x.list(k)) |n| {
            if (flag) |f| try to.list.append(a, f);
            try to.list.append(a, x.t.asStr(n).?);
        }
    }
};

/// What the plugin would run: the words, the stdin text, the file the output goes to, and
/// whether exit 1 is "written with notes".
const Argv = struct {
    list: std.ArrayList([]const u8) = .empty,
    stdin: []const u8 = "",
    out_file: ?[]const u8 = null,
    notes_ok: bool = false,
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// `pdk.Jobs.run`: capability `name` with `args` on world `ctx`.
pub fn run(
    ctx: *anyopaque,
    a: Allocator,
    name: []const u8,
    args: []const u8,
    sink: pdk.Sink,
) Allocator.Error!pdk.platform.Res([]const u8) {
    const w: *World = @ptrCast(@alignCast(ctx));
    var x: Args = .{ .t = .empty, .root = undefined };
    x.root = switch (try json.parse(&x.t, a, args)) {
        .ok => |n| n,
        .err => return .{ .err = "the arguments are not JSON" },
    };
    var argv: Argv = .{};
    if (try build(w, a, &x, name, &argv)) |why| return .{ .err = why };
    const env = try w.jobEnv();
    var out = try pdk.platform.process.spawn(&w.pctx, w.dir, argv.list.items, argv.stdin, env);
    defer out.deinit(w.pctx.gpa);
    if (sink.call) |f| f(sink.ctx, "fake plugin started");
    return answer(w, a, &argv, out.status, out.bytes);
}

/// The plugin's answer to a run that ended with `status` and `bytes`.
fn answer(
    w: *World,
    a: Allocator,
    argv: *const Argv,
    status: i32,
    bytes: []const u8,
) Allocator.Error!pdk.platform.Res([]const u8) {
    assert(argv.list.items.len > 0);
    const notes = status == 1 and argv.notes_ok;
    if (status != 0 and !notes and argv.out_file == null) {
        const first = argv.list.items[0];
        const sub = if (eq(first, "ciel")) first else argv.list.items[1];
        const tail = try std.mem.join(a, "; ", try pdk.store.tail(a, bytes));
        return .{ .err = try std.fmt.allocPrint(a, "{s} exit {d}: {s}", .{ sub, status, tail }) };
    }
    if (argv.out_file) |f| {
        const p = try std.fs.path.join(a, &.{ w.dir, f });
        cwd.createDirPath(io, std.fs.path.dirname(p).?) catch return .{ .err = "no scratch dir" };
        cwd.writeFile(io, .{ .sub_path = p, .data = bytes }) catch return .{ .err = "no output" };
    }
    var res: std.ArrayList(u8) = .empty;
    try res.appendSlice(a, "{\"output\":");
    try json.writeStr(if (argv.out_file == null) bytes else "", a, &res);
    try res.print(a, ",\"status\":{d}{s}}}", .{ status, if (notes) ",\"notes\":true" else "" });
    return .{ .ok = res.items };
}

/// Fills `argv` for capability `name`; why not, or null.
fn build(w: *World, a: Allocator, x: *const Args, name: []const u8, v: *Argv) !?[]const u8 {
    const l = &v.list;
    if (eq(name, "pdk.fetch")) {
        try l.appendSlice(a, &.{ "ciel", x.str("action") orelse "enable" });
        try l.appendSlice(a, &.{ "--pdk-family", x.str("family").? });
        if (x.str("root")) |r| try l.appendSlice(a, &.{ "--pdk-root", r });
        try x.push(a, v, "libs", "-l");
        if (x.str("version")) |ver| try l.append(a, ver);
        return null;
    }
    try l.append(a, "schemify-interop");
    if (eq(name, "pdk.import_kit")) {
        try l.append(a, "xschem-import");
        try x.push(a, v, "libs", null);
        try x.push(a, v, "xschemrc", "--xschemrc");
        try l.appendSlice(a, &.{ "-o", x.str("out").? });
    } else if (eq(name, "pdk.export_xschem") or eq(name, "pdk.export_virtuoso")) {
        const sub = if (eq(name, "pdk.export_xschem")) "xschem-export" else "virtuoso-export";
        const project = try std.fs.path.join(a, &.{ w.dir, x.str("project").? });
        try l.appendSlice(a, &.{ sub, project });
        try x.push(a, v, "cells", null);
        if (x.str("bench")) |b| try l.append(a, b);
        try l.appendSlice(a, &.{ "-o", x.str("out").? });
    } else if (eq(name, "pdk.models")) {
        try l.appendSlice(a, &.{ "pdk-models", "--root", x.str("root").? });
        try x.push(a, v, "entries", "--entry");
        try l.appendSlice(a, &.{ "--from", x.str("from").?, "--to", x.str("to").? });
        try l.appendSlice(a, &.{ "-o", x.str("out").? });
        v.notes_ok = true;
    } else if (eq(name, "pdk.scan")) {
        return buildScan(w, a, x, v);
    } else {
        assert(eq(name, "pdk.remote_models"));
        try l.appendSlice(a, &.{ "pdk-remote-models", w.dir, "--host", x.str("host").? });
        v.notes_ok = true;
    }
    return null;
}

/// `pdk.scan`: the remote script, or the scan of the frames in `stdin_file`.
fn buildScan(w: *World, a: Allocator, x: *const Args, v: *Argv) !?[]const u8 {
    const l = &v.list;
    try l.append(a, "pdk-scan");
    v.out_file = x.str("out_file").?;
    if (eq(x.str("action").?, "remote_script")) {
        try l.append(a, "--remote-script");
        return null;
    }
    try l.appendSlice(a, &.{ "--stdin", "--dialect", x.str("dialect").? });
    try l.appendSlice(a, &.{ "--entry", x.str("entry").? });
    if (x.str("section")) |s| try l.appendSlice(a, &.{ "--section", s });
    if (x.str("lib")) |lib| try l.appendSlice(a, &.{ "--lib", lib });
    const p = try std.fs.path.join(a, &.{ w.dir, x.str("stdin_file").? });
    v.stdin = cwd.readFileAlloc(io, p, a, .unlimited) catch return "no scan input";
    return null;
}
