//! One model file of a corner kit: which names it defines and which files it pulls in, given the
//! wanted `.lib` section (null: read whole, outside every section). Pure; the walk that reads the
//! files is `interactor/import/annotate_kit.zig`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const lines = @import("scan.zig").lines;

/// A file to read next: its path as written (unquoted, not yet joined) and its section.
pub const Pull = struct { path: []const u8, section: ?[]const u8 };

/// Appends the names `text` defines (lowercase; a binned `nch.3` also adds `nch`) to `names`
/// and the files it includes to `pulls`, in line order.
pub fn file(
    a: Allocator,
    text: []const u8,
    section: ?[]const u8,
    names: *std.ArrayList([]const u8),
    pulls: *std.ArrayList(Pull),
) Allocator.Error!void {
    assert(section == null or section.?.len > 0);
    // null outside every `.lib` section, else whether it is the wanted one.
    var inside: ?bool = null;
    const before = pulls.items.len;
    for (try lines(a, text)) |line| {
        var w = std.mem.tokenizeAny(u8, line, &std.ascii.whitespace);
        const word = w.next() orelse continue;
        const active = if (section != null) inside == true else inside == null;
        const is = std.ascii.eqlIgnoreCase;
        if (is(word, ".lib")) {
            const x = w.next();
            const y = w.next();
            if (x != null and y != null) {
                if (active) try pulls.append(a, .{ .path = unquote(x.?), .section = y.? });
            } else if (x) |name| {
                inside = section != null and std.ascii.eqlIgnoreCase(section.?, name);
            }
        } else if (is(word, ".endl")) {
            inside = null;
        } else if (active and (is(word, ".include") or is(word, ".inc"))) {
            if (w.next()) |f| try pulls.append(a, .{ .path = unquote(f), .section = null });
        } else if (active and (is(word, ".subckt") or is(word, ".model"))) {
            const n = try std.ascii.allocLowerString(a, w.next() orelse continue);
            if (std.mem.lastIndexOfScalar(u8, n, '.')) |dot| {
                const bin = n[dot + 1 ..];
                if (bin.len > 0 and allDigits(bin)) try names.append(a, n[0..dot]);
            }
            try names.append(a, n);
        }
    }
    assert(pulls.items.len >= before);
}

fn allDigits(s: []const u8) bool {
    assert(s.len < 1 << 16);
    assert(s.len > 0);
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// `w` without surrounding `"` and `'` characters.
fn unquote(w: []const u8) []const u8 {
    assert(w.len > 0);
    const t = std.mem.trim(u8, w, "\"'");
    assert(t.len <= w.len);
    return t;
}
