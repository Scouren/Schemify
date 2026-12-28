//! A page of the marketplace over one `programs.records`: the programs in groups on the left, the
//! picked one on the right, the person's own under them. It draws words; what installs, starts or
//! decides something is core's, in the slots it leaves (`src/entity/store/tab.zig`).

const std = @import("std");
const schemify = @import("schemify");

/// What differs between two pages.
pub const Spec = struct {
    /// `programs.records`: the same file core installs from, so the page cannot differ.
    records: []const u8,
    title: []const u8,
    about: []const u8,
    /// The slot records under the title: what runs now.
    choose: []const u8,
    /// `(group, heading)` of the list.
    groups: []const [2][]const u8,
    /// The person's own: the row's text, its heading, what it says (Markdown), the slot that adds.
    own: struct { row: []const u8, title: []const u8, about: []const u8, slot: []const u8 },
    /// The group whose pages, and the person's own, end with `Page.foot`.
    foot_of: []const u8 = "",
};

/// A program of the records, as far as the page shows it.
const Program = struct {
    id: []const u8,
    group: []const u8 = "",
    title: []const u8 = "",
    maker: []const u8 = "",
    about: []const u8 = "",
    note: []const u8 = "",
    analyses: []const u8 = "",
};

/// The page of `spec`: `load` once, then `draw` after each change.
pub fn Page(comptime spec: Spec) type {
    return struct {
        var programs: [32]Program = undefined;
        var count: usize = 0;
        var texts: [16 << 10]u8 = undefined;
        var used: usize = 0;
        /// What the right side shows: a program, or the person's own.
        var picked: ?usize = 0;
        var body: [48 << 10]u8 = undefined;
        /// A line under the pages of `foot_of`, once it is known.
        pub var foot: []const u8 = "";

        /// The click on a row: `id` of a program, anything else the person's own.
        pub fn pick(id: []const u8) void {
            picked = find(id);
        }

        /// Reads the records.
        pub fn load() void {
            var it = std.mem.splitScalar(u8, spec.records, '\n');
            while (it.next()) |l| {
                if (std.mem.startsWith(u8, l, "program ")) {
                    if (count == programs.len) return;
                    programs[count] = .{ .id = l["program ".len..] };
                    count += 1;
                }
                if (count == 0 or !std.mem.startsWith(u8, l, "  ")) continue;
                const p = &programs[count - 1];
                const cut = std.mem.indexOfScalar(u8, l[2..], ' ') orelse continue;
                const key, const value = .{ l[2..][0..cut], l[2..][cut + 1 ..] };
                if (is(key, "group")) p.group = value;
                if (is(key, "title")) p.title = text(value);
                if (is(key, "publisher")) p.maker = text(value);
                if (is(key, "about")) p.about = text(value);
                if (is(key, "note")) p.note = text(value);
                if (is(key, "analyses")) p.analyses = value;
            }
        }

        /// The value as written, its quotes and escapes resolved, kept in `texts`.
        fn text(value: []const u8) []const u8 {
            var v = schemify.values(value);
            const got = (v.next(texts[used..]) catch null) orelse return value;
            if (got.ptr == texts[used..].ptr) used += got.len;
            return got;
        }

        fn find(id: []const u8) ?usize {
            for (programs[0..count], 0..) |p, i| if (is(id, p.id)) return i;
            return null;
        }

        pub fn draw(out: *schemify.Out) void {
            var o: schemify.Out = .init(&body);
            o.put("node title label\n  style tab-h1\n  label ");
            o.putValue(spec.title);
            o.put("\nnode about label\n  style tab-muted\n  label ");
            o.putValue(spec.about);
            o.put("\n" ++ spec.choose ++ "node split panel\n  style tab-split\n" ++
                "node side panel\n  parent split\n  style tab-side\n");
            for (spec.groups) |g| list(&o, g[0], g[1]);
            o.put("node own.h label\n  parent side\n  label \"YOUR OWN\"\n  style tab-group\n");
            o.print("node own panel\n  parent side\n  command pick.-\n  style {s}\n", .{tile(null)});
            o.put("node own.t panel\n  parent own\n  style tab-tile-text\n" ++
                "node own.n label\n  parent own.t\n  style tab-item-name\n  label ");
            o.putValue(spec.own.row);
            o.put("\nnode page panel\n  parent split\n  style tab-col\n");
            if (picked) |i| program(&o, &programs[i]) else mine(&o);
            if (o.overflow) return out.log(.@"error", "the page is too long");
            out.put("contribute tab\n"); // the SDK's `Kind` gets `tab` with its next release
            out.verbatim(o.slice());
        }

        /// The tiles of one group.
        fn list(o: *schemify.Out, group: []const u8, head: []const u8) void {
            o.print("node {s}.h label\n  parent side\n  style tab-group\n  label ", .{group});
            o.putValue(head);
            o.put("\n");
            for (programs[0..count], 0..) |p, i| if (is(p.group, group)) {
                o.print("node {s} panel\n  parent side\n  command pick.{s}\n  style {s}\n", .{
                    p.id, p.id, tile(i),
                });
                o.print("node {s}.t panel\n  parent {s}\n  style tab-tile-text\n", .{ p.id, p.id });
                o.print("node {s}.n label\n  parent {s}.t\n  style tab-item-name\n  label ", .{ p.id, p.id });
                o.putValue(p.title);
                o.print("\nslot {s}.is state {s}\n  parent {s}\n", .{ p.id, p.id, p.id });
            };
        }

        fn tile(i: ?usize) []const u8 {
            return if (i == picked) "tab-item-on" else "tab-item";
        }

        /// The page of one program.
        fn program(o: *schemify.Out, p: *const Program) void {
            o.put("node p.n label\n  parent page\n  style tab-h1\n  label ");
            o.putValue(p.title);
            o.put("\nnode p.m label\n  parent page\n  style tab-muted\n  label ");
            o.putValue(p.maker);
            o.put("\nnode p.a prose\n  parent page\n  style tab-prose\n  value ");
            o.putValue(p.about);
            o.put("\n");
            if (p.analyses.len > 0) {
                o.put("node p.c panel\n  parent page\n  style tab-row\n");
                var it = std.mem.tokenizeScalar(u8, p.analyses, ' ');
                var n: usize = 0;
                while (it.next()) |w| : (n += 1) {
                    o.print("node p.c{d} label\n  parent p.c\n  style tab-chip\n  label {s}\n", .{ n, w });
                }
            }
            o.put("node p.box panel\n  parent page\n  style tab-card\n");
            o.print("slot p.is program {s}\n  parent p.box\n", .{p.id});
            if (p.note.len > 0) note(o, "p.note", p.note);
            if (is(p.group, spec.foot_of) and foot.len > 0) note(o, "p.w", foot);
        }

        /// The person's own.
        fn mine(o: *schemify.Out) void {
            o.put("node p.n label\n  parent page\n  style tab-h1\n  label ");
            o.putValue(spec.own.title);
            o.put("\nnode p.a prose\n  parent page\n  style tab-prose\n  value ");
            o.putValue(spec.own.about);
            o.put("\n" ++ spec.own.slot);
            if (foot.len > 0) note(o, "p.w", foot);
        }

        fn note(o: *schemify.Out, id: []const u8, said: []const u8) void {
            o.print("node {s} prose\n  parent page\n  style tab-muted\n  value ", .{id});
            o.putValue(said);
            o.put("\n");
        }
    };
}

pub fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, a, "\" "), b);
}
