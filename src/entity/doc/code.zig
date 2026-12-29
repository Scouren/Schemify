//! Codes this module reports (`Code`), one finding (`Diag`) and one `name = value` pair
//! (`Assignment`). Shared codes keep format's meaning; `E040`-`E044` and `W002` are doc-level.
//! Internally a code also travels as a Zig error (`CodeError`, same names) so `try` propagates it;
//! `Code.fromError` turns it back into data.

const std = @import("std");
const assert = std.debug.assert;
const format = @import("../format/format.zig");

/// Error and warning codes; declaration order is the `Ord`.
pub const Code = enum(u8) {
    E001,
    E020,
    E021,
    E022,
    E023,
    E024,
    E025,
    E026,
    E027,
    E028,
    E029,
    E030,
    E040,
    E041,
    E042,
    E043,
    E044,
    W001,
    W002,

    /// Returns the spec meaning.
    pub fn meaning(c: Code) []const u8 {
        const texts = [_][]const u8{
            "missing lib or cell, or a bench instantiated",
            "same cell stem with two kinds in one library",
            "file too large",
            "coordinate not representable",
            "record out of rank order",
            "duplicate name within a kind",
            "kind rule violated",
            "zero-length wire",
            "unknown record",
            "malformed line",
            "wrong arity or value form",
            "override of a computed param",
            "edit target not found",
            "id already in use",
            "reference to a record that does not exist",
            "operation not allowed on this record",
            "document is read-only or in conflict",
            "duplicate id re-assigned",
            "override equals the default",
        };
        comptime assert(texts.len == @typeInfo(Code).@"enum".field_names.len);
        assert(@backingInt(c) < texts.len);
        return texts[@backingInt(c)];
    }

    /// Returns the code text (`"E040"`), the `Display`.
    pub fn asStr(c: Code) []const u8 {
        const s = @tagName(c);
        assert(s.len == 4);
        return s;
    }

    /// Returns whether the code is a warning.
    pub fn isWarning(c: Code) bool {
        assert(@backingInt(c) <= @backingInt(Code.W002));
        return c == .W001 or c == .W002;
    }

    /// Maps a format code one to one.
    pub fn fromFormat(c: format.Code) Code {
        const out: Code = switch (c) {
            .E021 => .E021,
            .E022 => .E022,
            .E023 => .E023,
            .E024 => .E024,
            .E025 => .E025,
            .E026 => .E026,
            .E027 => .E027,
            .E028 => .E028,
            .E029 => .E029,
            .W001 => .W001,
        };
        assert(std.mem.eql(u8, out.asStr(), c.asStr()));
        return out;
    }

    /// Returns the code an error of `CodeError` names.
    pub fn fromError(e: CodeError) Code {
        const c = switch (e) {
            inline else => |x| @field(Code, @errorName(x)),
        };
        assert(std.mem.eql(u8, c.asStr(), @errorName(e)));
        return c;
    }

    /// Returns the error naming this code.
    pub fn toError(c: Code) CodeError {
        const e: CodeError = switch (c) {
            inline else => |x| @field(CodeError, @tagName(x)),
        };
        assert(std.mem.eql(u8, @errorName(e), c.asStr()));
        return e;
    }
};

/// Every code as a Zig error, so row primitives and resolution propagate with `try`.
pub const CodeError = error{
    E001,
    E020,
    E021,
    E022,
    E023,
    E024,
    E025,
    E026,
    E027,
    E028,
    E029,
    E030,
    E040,
    E041,
    E042,
    E043,
    E044,
    W001,
    W002,
};

/// One finding about a loaded file or library.
pub const Diag = struct {
    code: Code,
    /// 1-based source line, or 0 when not tied to one line.
    line: u32,
    /// Which rule, beyond the code's meaning (static text).
    detail: []const u8,
};

/// Why the cell file `bytes`, whose first finding is `d`, does not open, in words for a person: what
/// happened to it before what the reader met. In `a`.
pub fn explain(a: std.mem.Allocator, bytes: []const u8, d: Diag) ![]const u8 {
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return "the file is empty";
    var it = std.mem.splitScalar(u8, bytes, '\n');
    var n: usize = 1;
    while (it.next()) |line| : (n += 1) if (std.mem.startsWith(u8, line, "<<<<<<<")) {
        const why = "line {d} has the marks of a merge conflict: settle it in a text editor";
        return std.fmt.allocPrint(a, why, .{n});
    };
    if (!std.mem.startsWith(u8, bytes, "schemify ")) return "it is not a Schemify file";
    return std.fmt.allocPrint(a, "line {d}: {s}: {s}", .{ d.line, d.code.meaning(), d.detail });
}

/// One `name = value` pair (a project `set` entry, a corner's `set` line, a job var).
/// The texts are borrowed from whoever owns the pair.
pub const Assignment = struct {
    name: []const u8,
    value: []const u8,
};

test "a damaged file is explained by what happened to it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d: Diag = .{ .code = .E028, .line = 3, .detail = "expected a word" };
    const ours = "schemify 1 shcomp\n<<<<<<< HEAD\n";
    for ([_][2][]const u8{
        .{ "\n", "the file is empty" },
        .{ ours, "line 2 has the marks of a merge conflict: settle it in a text editor" },
        .{ "\x7fELF", "it is not a Schemify file" },
        .{ "schemify 1 shcomp\n", "line 3: malformed line: expected a word" },
    }) |x| try std.testing.expectEqualStrings(x[1], try explain(a, x[0], d));
}

test "codes round trip through errors and format" {
    for (std.enums.values(Code)) |c| {
        try std.testing.expectEqual(c, Code.fromError(c.toError()));
        try std.testing.expect(c.meaning().len > 0);
    }
    try std.testing.expectEqual(Code.E022, Code.fromFormat(.E022));
    try std.testing.expect(Code.W002.isWarning());
    try std.testing.expect(!Code.E044.isWarning());
    try std.testing.expectEqualStrings("E040", Code.E040.asStr());
}
