//! A package with a marketplace tab of its own (docs/plugins/tabs.md): the module draws the page,
//! a filter table, and answers its buttons and its text field. The page it came with
//! (`tab.records`) shows until then. `fastsim` is a program the package offers: the page says where
//! its slot is, core draws what is in it.
const std = @import("std");
const schemify = @import("schemify");

comptime {
    schemify.exportPlugin(@This());
}

const Shape = struct { word: []const u8, name: []const u8, about: []const u8, loss: f32, ripple: f32 };

const SHAPES = [_]Shape{
    .{ .word = "butter", .name = "Butterworth", .about = "Flat in the band, the gentlest edge.", .loss = 0.0, .ripple = 0.0 },
    .{ .word = "cheby", .name = "Chebyshev", .about = "A steeper edge for a ripple you choose.", .loss = 0.1, .ripple = 0.5 },
    .{ .word = "bessel", .name = "Bessel", .about = "The straightest phase, for pulses.", .loss = 0.0, .ripple = 0.0 },
    .{ .word = "ellip", .name = "Elliptic", .about = "The steepest edge, with zeros beyond it.", .loss = 0.1, .ripple = 0.5 },
};

var picked: usize = 1;
var order: u32 = 5;
var name_buf: [64]u8 = undefined;
var name: []const u8 = "";
var opened: u32 = 0;
var body: [32 << 10]u8 = undefined;

pub fn onEvent(ev: schemify.Event, out: *schemify.Out) void {
    switch (ev) {
        .load => {}, // the packaged page shows until the tab opens
        .command => |c| {
            if (is(c.name, "tab.open")) {
                opened += 1;
            } else if (is(c.name, "tab.close")) {
                return;
            } else if (is(c.name, "pick")) {
                for (SHAPES, 0..) |s, i| if (is(c.args, s.word)) {
                    picked = i;
                };
            } else if (is(c.name, "order")) {
                order = if (is(c.args, "up")) @min(order + 1, 11) else @max(order -| 1, 2);
            } else if (is(c.name, "name")) {
                var it = schemify.values(c.args);
                const v = (it.next(&name_buf) catch null) orelse "";
                name = v;
            } else return;
            draw(out);
        },
        .rejected => |r| out.log(.warn, r.record),
        else => {},
    }
}

/// Writes the whole page: it replaces the one before.
fn draw(out: *schemify.Out) void {
    var o: schemify.Out = .init(&body);
    o.put("node title label\n  label \"Filter lab\"\n  style tab-h1\n" ++
        "node about label\n  label \"Pick a shape and an order; the table follows.\"\n  style tab-muted\n" ++
        "node split panel\n  style tab-split\n" ++
        "node shapes panel\n  parent split\n  style tab-side\n");
    for (SHAPES, 0..) |s, i| {
        o.print("node s{d} panel\n  parent shapes\n  style {s}\n  command pick.{s}\n", .{
            i, if (i == picked) "tab-tile-on" else "tab-tile", s.word,
        });
        o.print("node s{d}.t panel\n  parent s{d}\n  style tab-tile-text\n", .{ i, i });
        o.print("node s{d}.n label\n  parent s{d}.t\n  label \"{s}\"\n  style tab-name\n", .{ i, i, s.name });
        o.print("node s{d}.a label\n  parent s{d}.t\n  label \"{s}\"\n  style tab-muted\n", .{ i, i, s.about });
    }
    const s = SHAPES[picked];
    o.put("node page panel\n  parent split\n  style tab-col\n" ++
        "node head panel\n  parent page\n  style tab-row\n");
    o.print("node h label\n  parent head\n  label \"{s}, order {d}\"\n  style tab-name\n", .{ s.name, order });
    o.put("node less button\n  parent head\n  label \"-\"\n  command order.down\n  style tab-button\n" ++
        "node more button\n  parent head\n  label \"+\"\n  command order.up\n  style tab-button\n" ++
        "style cell\n  width 86\n  font 12\n  face mono\n  fg @text\n" ++
        "style bar\n  height 8\n  radius 4\n  bg @acc\n" ++
        "node table panel\n  parent page\n  style tab-card\n" ++
        "node names panel\n  parent table\n  style tab-row\n");
    for ([_][]const u8{ "f / fc", "loss, dB", "phase" }, 0..) |t, i| {
        o.print("node n{d} label\n  parent names\n  label \"{s}\"\n  style cell\n", .{ i, t });
    }
    for ([_]f32{ 0.5, 1, 2, 4 }, 0..) |f, i| {
        const loss = attenuation(s, f);
        o.print("node r{d} panel\n  parent table\n  style tab-row\n", .{i});
        o.print("node r{d}.f label\n  parent r{d}\n  label \"{d:.1}\"\n  style cell\n", .{ i, i, f });
        o.print("node r{d}.l label\n  parent r{d}\n  label \"{d:.1}\"\n  style cell\n", .{ i, i, loss });
        const deg = @as(u32, @intFromFloat(@min(f * 45, 90))) * order;
        o.print("node r{d}.p label\n  parent r{d}\n  label \"-{d}\"\n  style cell\n", .{ i, i, deg });
        const px: u32 = @intFromFloat(@min(4 + loss * 1.6, 240));
        o.print("style bar{d}\n  height 8\n  radius 4\n  width {d}\n  bg @acc\n", .{ i, px });
        o.print("node r{d}.b label\n  parent r{d}\n  style bar{d}\n", .{ i, i, i });
    }
    o.put("node save panel\n  parent page\n  style tab-row\n" ++
        "node field text_input\n  parent save\n  input name\n  label \"Name this filter\"\n  style tab-field\n  value ");
    o.putValue(if (name.len > 0) name else "my filter");
    o.put("\nnode said label\n  parent save\n  style tab-muted\n  label ");
    var line: [96]u8 = undefined;
    o.putValue(std.fmt.bufPrint(&line, "{s}: order {d}, opened {d} times", .{
        if (name.len > 0) name else "Not named yet", order, opened,
    }) catch "");
    o.put("\nnode run label\n  parent page\n  label \"FAST SIMULATOR\"\n  style tab-h2\n" ++
        "slot sim program fastsim\n  parent page\n");
    if (o.overflow) return out.log(.@"error", "the page is too long");
    out.put("contribute tab\n"); // the SDK's `Kind` gets `tab` with its next release
    out.verbatim(o.slice());
}

/// Loss of shape `s` at `f` times its corner, dB (Butterworth's, and the Chebyshev one's).
fn attenuation(s: Shape, f: f32) f32 {
    var p: f32 = 1;
    for (0..2 * order) |_| p *= f;
    const steep: f32 = if (s.ripple > 0 and f > 1) 1 + @as(f32, @floatFromInt(order)) * 4 else 0;
    return 10 * std.math.log10(1 + p) + steep + s.loss;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, a, "\" "), b);
}
