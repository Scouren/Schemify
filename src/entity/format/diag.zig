//! Diagnostics: reader findings as codes with positions. Owns the code table (text and meaning per
//! `Code`, in declaration order). A diagnostic's `detail` is static text. Nothing here fails; `has`
//! asserts a non-empty list (a failed parse carries one).

const std = @import("std");
const assert = std.debug.assert;

/// Format-level codes. `E020` and `E030` need more than one file and belong to later layers.
/// Declaration order is the diagnostic sort order after (line, col).
pub const Code = enum(u8) {
    E021,
    E022,
    E023,
    E024,
    E025,
    E026,
    E027,
    E028,
    E029,
    W001,

    /// Returns the code as written in diagnostics and the spec (`"E022"`).
    pub fn asStr(c: Code) []const u8 {
        assert(@backingInt(c) < meanings.len);
        const text = @tagName(c);
        assert(text.len == 4);
        return text;
    }

    /// Returns the meaning.
    pub fn meaning(c: Code) []const u8 {
        assert(@backingInt(c) < meanings.len);
        const m = meanings[@backingInt(c)];
        assert(m.len > 0);
        return m;
    }

    /// Returns whether the code is a warning; warnings never fail a parse.
    pub fn isWarning(c: Code) bool {
        const warning = c == .W001;
        assert(warning == (c.asStr()[0] == 'W'));
        assert(warning or c.asStr()[0] == 'E');
        return warning;
    }

    /// Writes the code text (`{f}`).
    pub fn format(c: Code, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(@backingInt(c) < meanings.len);
        assert(c.asStr().len == 4);
        try w.writeAll(c.asStr());
    }
};

const meanings = [_][]const u8{
    "file too large",
    "coordinate not representable",
    "record out of rank order",
    "duplicate name within a kind",
    "kind rule violated",
    "zero-length wire",
    "unknown record",
    "malformed line",
    "wrong arity or value form",
    "duplicate id",
};

comptime {
    assert(meanings.len == @typeInfo(Code).@"enum".field_names.len);
}

/// Sentinel for `Diagnostic.record` when no record is involved (lexical errors).
pub const NO_RECORD: u32 = std.math.maxInt(u32);

/// One error or warning with its position.
pub const Diagnostic = struct {
    /// Which rule was broken, beyond the code's meaning (static text).
    detail: []const u8,
    /// 1-based line.
    line: u32,
    /// 1-based byte column; 0 when the value has no single column (unescaped or rewritten).
    col: u32,
    /// The record involved, or `NO_RECORD`. For `W001` the later duplicate.
    record: u32,
    /// What went wrong.
    code: Code,

    /// Writes `line:col: CODE meaning: detail` (`{f}`), the text users see.
    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(d.line >= 1);
        assert(d.detail.len > 0);
        try w.print(
            "{d}:{d}: {s} {s}: {s}",
            .{ d.line, d.col, d.code.asStr(), d.code.meaning(), d.detail },
        );
    }
};

/// Returns whether any diagnostic of a failed parse has `code`. Asserts `diags` is non-empty.
pub fn has(diags: []const Diagnostic, code: Code) bool {
    assert(diags[0].detail.len > 0);
    assert(diags.len > 0);
    for (diags) |d| {
        if (d.code == code) return true;
    }
    return false;
}

/// Writes every diagnostic, joined by `\n` (Rust's `ParseError` Display).
pub fn formatAll(diags: []const Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
    assert(diags[0].detail.len > 0);
    assert(diags.len > 0);
    for (diags, 0..) |d, i| {
        if (i > 0) try w.writeByte('\n');
        try d.format(w);
    }
}

test "codes match the spec table" {
    const all = [_]struct { Code, []const u8, []const u8 }{
        .{ .E021, "E021", "file too large" },
        .{ .E022, "E022", "coordinate not representable" },
        .{ .E026, "E026", "zero-length wire" },
        .{ .E029, "E029", "wrong arity or value form" },
        .{ .W001, "W001", "duplicate id" },
    };
    for (all) |row| {
        try std.testing.expectEqualStrings(row[1], row[0].asStr());
        try std.testing.expectEqualStrings(row[2], row[0].meaning());
        try std.testing.expectEqual(row[0] == .W001, row[0].isWarning());
    }
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const d: Diagnostic = .{ .code = .E026, .line = 2, .col = 1, .record = 1, .detail = "x" };
    try formatAll(&.{ d, d }, &w);
    try std.testing.expectEqualStrings(
        "2:1: E026 zero-length wire: x\n2:1: E026 zero-length wire: x",
        w.buffered(),
    );
}
