//! What `pdk.info` adds to the tech map: the kit's recipe (model corners, model files, device
//! cells), the project's active installs of the family, and which of the layout tools' kit files
//! (decks, rule files) the kit directory holds. Facts only: a path shows as `<kit>/...` and a
//! file's text is never read. A map naming a family no recipe knows (a kit of the person's own)
//! answers `"recipe":false` and the map's rows stand alone.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, arena-backed, one call's rows

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const pdk = @import("../../pdk/pdk.zig");
const layout = @import("../../layout/layout.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const Harness = call_mod.Harness;
const Out = std.ArrayList(u8);

/// The corner names of `r`'s model layout.
fn corners(a: Allocator, r: *const pdk.recipe.Recipe) Allocator.Error![]const []const u8 {
    return switch (r.models) {
        .sections => |s| try a.dupe([]const u8, &s.corners),
        .files => |cs| blk: {
            const names = try a.alloc([]const u8, cs.len);
            for (names, cs) |*n, c| n.* = c.name;
            break :blk names;
        },
    };
}

/// Appends `,"recipe":…` and the keys after it to the open object `out`.
pub fn append(h: *Harness, a: Allocator, out: *Out, family: []const u8) Allocator.Error!void {
    assert(out.items.len > 0);
    const r = pdk.recipe.recipe(family);
    try reply.flag(a, out, "recipe", r != null);
    if (r) |x| {
        try out.appendSlice(a, ",\"corners\":");
        try reply.writeStrs(a, out, try corners(a, x));
        const files = try pdk.recipe.modelEntries(a, x);
        const shown = try a.alloc([]const u8, files.len);
        for (shown, files) |*s, f| s.* = try std.fmt.allocPrint(a, "<kit>/{s}", .{f});
        try out.appendSlice(a, ",\"model_files\":");
        try reply.writeStrs(a, out, shown);
        try out.appendSlice(a, ",\"devices\":[");
        const cells = x.devices.cells() orelse &.{};
        for (cells, 0..) |c, i| {
            if (i > 0) try out.append(a, ',');
            try out.appendSlice(a, "{\"cell\":");
            try json.writeStr(c.cell, a, out);
            try reply.field(a, out, "model", c.model);
            try reply.field(a, out, "channel", if (c.pmos) "p" else "n");
            try out.append(a, '}');
        }
        try out.append(a, ']');
        // An imported family's cells come from the kit's own symbols: its documented list.
        for (try pdk.facts.facts(a, family)) |f| {
            if (cells.len == 0 and std.mem.eql(u8, f.key, "devices")) {
                try reply.field(a, out, "devices_note", f.value);
            }
        }
    }
    try installs(h, a, out, family);
    try decks(h, a, out);
}

/// `"installs"`: the active versions of `family` in the project's PDK store.
fn installs(h: *Harness, a: Allocator, out: *Out, family: []const u8) Allocator.Error!void {
    const ctx = h.ports.ctx orelse return;
    const root = std.Io.Dir.cwd().realPathFileAlloc(ctx.io, h.ports.root, a) catch h.ports.root;
    const st = try pdk.status(ctx, a, root, null);
    try out.appendSlice(a, ",\"installs\":[");
    var n: usize = 0;
    for (st.active) |fv| {
        if (!std.mem.eql(u8, fv.family, family)) continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try json.writeStr(fv.version, a, out);
    }
    try out.append(a, ']');
}

/// `"decks"`: the layout programs the kit ships files for, by their words.
fn decks(h: *Harness, a: Allocator, out: *Out) Allocator.Error!void {
    if (h.ports.ctx == null) return;
    const at = try @import("layout_check.zig").where(h, a);
    try out.appendSlice(a, ",\"decks\":[");
    var n: usize = 0;
    for ([_][]const u8{ "klayout", "magic", "netgen", "calibre" }) |word| {
        if (!try layout.setup.kitHas(a, at, word)) continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try json.writeStr(word, a, out);
    }
    try out.append(a, ']');
}
