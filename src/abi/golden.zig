//! Test helper: reads a golden file (`tests/fixtures/abi/<name>`, see its PROVENANCE). One case per
//! line: `[prefix ]"<input>" -> <output>`, where a quoted string holds bytes 0x20..0x7e (but `"`
//! and `\`) literally and every other byte as `\xHH`, and `<output>` is either such a quoted string
//! or raw text. Paths are relative to the build root, the cwd `zig build` runs tests in.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// One case.
pub const Row = struct { prefix: []const u8, input: []const u8, output: []const u8 };

/// Every case of one file; `free` releases it.
pub const Cases = struct { arena: *std.heap.ArenaAllocator, rows: []const Row };

/// Loads `tests/fixtures/abi/<name>`; null when the file does not exist.
pub fn load(gpa: Allocator, name: []const u8) ?Cases {
    return loadOrError(gpa, name) catch |e| switch (e) {
        error.FileNotFound => null,
        else => std.debug.panic("golden {s}: {s}", .{ name, @errorName(e) }),
    };
}

/// Releases `cases`.
pub fn free(gpa: Allocator, cases: Cases) void {
    assert(cases.rows.len < 1 << 20);
    cases.arena.deinit();
    gpa.destroy(cases.arena);
}

fn loadOrError(gpa: Allocator, name: []const u8) !Cases {
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "tests/fixtures/abi/{s}", .{name});
    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    errdefer {
        arena.deinit();
        gpa.destroy(arena);
    }
    const a = arena.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    var rows: std.ArrayList(Row) = .empty;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try rows.append(a, try parseLine(a, line));
    }
    assert(rows.items.len > 0);
    return .{ .arena = arena, .rows = rows.items };
}

fn parseLine(a: Allocator, line: []const u8) !Row {
    const q = std.mem.indexOfScalar(u8, line, '"') orelse return error.BadGolden;
    const input = try quoted(a, line[q..]);
    const arrow = " -> ";
    const rest = line[q + input.used ..];
    if (!std.mem.startsWith(u8, rest, arrow)) return error.BadGolden;
    const rhs = rest[arrow.len..];
    const output = if (rhs.len > 0 and rhs[0] == '"') (try quoted(a, rhs)).bytes else rhs;
    const prefix = std.mem.trimEnd(u8, line[0..q], " ");
    assert(input.used >= 2);
    return .{ .prefix = prefix, .input = input.bytes, .output = output };
}

const Quoted = struct { bytes: []const u8, used: usize };

fn quoted(a: Allocator, s: []const u8) !Quoted {
    assert(s[0] == '"');
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < s.len) {
        switch (s[i]) {
            '"' => return .{ .bytes = out.items, .used = i + 1 },
            '\\' => {
                if (i + 3 >= s.len or s[i + 1] != 'x') return error.BadGolden;
                try out.append(a, try std.fmt.parseInt(u8, s[i + 2 .. i + 4], 16));
                i += 4;
            },
            else => {
                try out.append(a, s[i]);
                i += 1;
            },
        }
    }
    return error.BadGolden;
}
