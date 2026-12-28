//! Test support: a plugin module assembled byte by byte (no toolchain), so the app's tests
//! can load a real wasm plugin that serves gm/Id functions. It exports the ABI v1 entry points
//! (`schemify_abi`, `schemify_alloc`, `schemify_on_event`, `schemify_call`); on every event it
//! contributes `commands` (`gmid.hello`) and `functions` (`gmid.vgs`, `jd`, `gain`, `ft`
//! with 3 arguments; `w`, `gm`, `gds` with 4) and logs `hi`; `schemify_call` answers each
//! function with its fixed number (the fixture table: row `gm/Id = 10, L = 0.5 um`).
// tidy: allow-file(missing-assertion) test support: the callers' expects are the checks

const std = @import("std");
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const plugin = @import("../plugin.zig");

/// One function the guest serves and the text it answers.
pub const Row = struct { name: []const u8, arity: u8, answer: []const u8 };

/// The fixture table, in `fn_id` order.
pub const rows = [_]Row{
    .{ .name = "gmid.vgs", .arity = 3, .answer = "0.62" },
    .{ .name = "gmid.jd", .arity = 3, .answer = "12.5" },
    .{ .name = "gmid.gain", .arity = 3, .answer = "45" },
    .{ .name = "gmid.ft", .arity = 3, .answer = "2e9" },
    .{ .name = "gmid.w", .arity = 4, .answer = "1.5e-6" },
    .{ .name = "gmid.gm", .arity = 4, .answer = "1e-4" },
    .{ .name = "gmid.gds", .arity = 4, .answer = "1e-6" },
};

const OUT_AT = 2048;
const ANSWERS_AT = 4096;
const SLOT = 16;

/// Loads the guest into `p` as plugin `gmid` (its `load` event waits for the next delivery).
pub fn install(gpa: Allocator, p: *plugin.Plugins) !u32 {
    const wasm = try build(gpa);
    defer gpa.free(wasm);
    return p.load("gmid", wasm, &.{}, abi.fuel_default);
}

/// The module's bytes (the caller frees them).
pub fn build(gpa: Allocator) Allocator.Error![]u8 {
    return buildWith(gpa, "");
}

/// `build`, its output records followed by `extra` on every event (`run`, `text`, `state`...).
pub fn buildWith(gpa: Allocator, extra: []const u8) Allocator.Error![]u8 {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    try output.appendSlice(gpa, "log info hi\ncontribute commands\n");
    try output.appendSlice(gpa, "  | command gmid.hello \"Hello\"\ncontribute functions\n");
    for (rows, 0..) |r, i| {
        try output.print(gpa, "  | function {s} {d} {d}\n", .{ r.name, i, r.arity });
    }
    try output.appendSlice(gpa, extra);
    var answers: std.ArrayList(u8) = .empty;
    defer answers.deinit(gpa);
    for (rows) |r| {
        try answers.appendSlice(gpa, r.answer);
        try answers.appendNTimes(gpa, ' ', SLOT - r.answer.len);
    }

    var m: std.ArrayList(u8) = .empty;
    errdefer m.deinit(gpa);
    try m.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");
    try section(gpa, &m, 1, "\x04" ++ "\x60\x00\x01\x7f" ++ "\x60\x01\x7f\x01\x7f" ++
        "\x60\x02\x7f\x7f\x01\x7e" ++ "\x60\x03\x7f\x7f\x7f\x01\x7e");
    try section(gpa, &m, 3, "\x04\x00\x01\x02\x03");
    try section(gpa, &m, 5, "\x01\x00\x01");
    try section(gpa, &m, 7, "\x05" ++ "\x06memory\x02\x00" ++ "\x0cschemify_abi\x00\x00" ++
        "\x0eschemify_alloc\x00\x01" ++ "\x11schemify_on_event\x00\x02" ++
        "\x0dschemify_call\x00\x03");
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(gpa);
    try code.append(gpa, 4);
    try body(gpa, &code, "\x41\x01"); // abi 1
    try body(gpa, &code, "\x41\x80\x08"); // alloc: 1024
    var on_event: std.ArrayList(u8) = .empty;
    defer on_event.deinit(gpa);
    try on_event.appendSlice(gpa, "\x42");
    try sleb(gpa, &on_event, OUT_AT);
    try on_event.appendSlice(gpa, "\x42\x20\x86\x42"); // << 32
    try sleb(gpa, &on_event, @intCast(output.items.len));
    try on_event.append(gpa, 0x84); // | len
    try body(gpa, &code, on_event.items);
    var call: std.ArrayList(u8) = .empty; // ((ANSWERS_AT + fn_id * SLOT) << 32) | 8
    defer call.deinit(gpa);
    try call.appendSlice(gpa, "\x20\x00\xad\x42");
    try sleb(gpa, &call, SLOT);
    try call.appendSlice(gpa, "\x7e\x42");
    try sleb(gpa, &call, ANSWERS_AT);
    try call.appendSlice(gpa, "\x7c\x42\x20\x86\x42\x08\x84");
    try body(gpa, &code, call.items);
    try section(gpa, &m, 10, code.items);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    try data.append(gpa, 2);
    try segment(gpa, &data, OUT_AT, output.items);
    try segment(gpa, &data, ANSWERS_AT, answers.items);
    try section(gpa, &m, 11, data.items);
    return m.toOwnedSlice(gpa);
}

fn section(gpa: Allocator, m: *std.ArrayList(u8), id: u8, content: []const u8) !void {
    try m.append(gpa, id);
    try leb(gpa, m, content.len);
    try m.appendSlice(gpa, content);
}

/// A function body: no locals, `expr`, `end`.
fn body(gpa: Allocator, code: *std.ArrayList(u8), expr: []const u8) !void {
    try leb(gpa, code, expr.len + 2);
    try code.append(gpa, 0);
    try code.appendSlice(gpa, expr);
    try code.append(gpa, 0x0b);
}

fn segment(gpa: Allocator, data: *std.ArrayList(u8), at: i64, bytes: []const u8) !void {
    try data.appendSlice(gpa, "\x00\x41");
    try sleb(gpa, data, at);
    try data.append(gpa, 0x0b);
    try leb(gpa, data, bytes.len);
    try data.appendSlice(gpa, bytes);
}

fn leb(gpa: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    var v = n;
    while (true) { // until the value is drained: at most ten bytes
        const byte: u8 = @intCast(v & 0x7f);
        v >>= 7;
        try out.append(gpa, if (v == 0) byte else byte | 0x80);
        if (v == 0) return;
    }
}

fn sleb(gpa: Allocator, out: *std.ArrayList(u8), n: i64) !void {
    var v = n;
    while (true) { // until the sign is all that is left: at most ten bytes
        const byte: u8 = @intCast(v & 0x7f);
        v >>= 7;
        const done = (v == 0 and byte & 0x40 == 0) or (v == -1 and byte & 0x40 != 0);
        try out.append(gpa, if (done) byte else byte | 0x80);
        if (done) return;
    }
}
