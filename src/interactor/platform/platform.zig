//! `platform`: the OS boundary of the native build. Files, processes, the clipboard programs, the
//! environment and the clock, all through the caller's `std.Io`; no globals: the process context is
//! a `Context` value that `main` builds once and lends to every call.
//!
//! Failure: an expected failure is a `Res(T).err` text for the status line, allocated in the
//! caller's allocator; the `"{path}: {io error}"` shape, with the OS part from `osText`. Allocation
//! failure is the only error union.

const std = @import("std");
const assert = std.debug.assert;

/// Files `listFiles` returns at most.
pub const LIST_FILES_MAX: u32 = 1 << 16;
/// Directory depth `listFiles` walks.
pub const LIST_DEPTH_MAX: u32 = 8;
/// Bytes read from the system clipboard at most.
pub const CLIPBOARD_BYTES_MAX: usize = 64 << 20;
/// Plugin-ABI `E_GONE`: `spawn` returns its negation when a program cannot start.
pub const E_GONE: i32 = 2;

/// The process context `main` builds once and lends to every platform call.
pub const Context = struct {
    io: std.Io,
    /// Thread-safe; owns what outlives one call (the writer's jobs, a stream's lines).
    gpa: std.mem.Allocator,
    /// The process environment (`std.process.Init.environ_map`).
    environ: *const std.process.Environ.Map,
    /// `--project <dir>` (absolute; first set wins), passed to every project-root lookup.
    project_override: ?[]const u8 = null,
};

/// The CLI's exit codes; the final code is asserted ≤ 2.
pub const Code = enum(u8) { ok = 0, design = 1, usage = 2 };

/// The startup flag (`--clean` | `-u <file>` | the user's init) is `config.cli.Startup`.
/// A value or the refusal text.
pub fn Res(comptime T: type) type {
    comptime assert(@sizeOf(T) > 0);
    return union(enum) { ok: T, err: []const u8 };
}

/// The OS part of an error text: Rust's wording for the common errors, else Zig's name.
pub fn osText(e: anyerror) []const u8 {
    assert(@errorName(e).len > 0);
    return switch (e) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.IsDir => "Is a directory",
        error.NotDir => "Not a directory",
        error.PathAlreadyExists => "File exists",
        error.DirNotEmpty => "Directory not empty",
        error.NoSpaceLeft => "No space left on device",
        error.FileTooBig => "File too large",
        error.NameTooLong => "File name too long",
        error.SymLinkLoop => "Too many levels of symbolic links",
        else => @errorName(e),
    };
}

/// `"{subject}: {os text}"` in `a`.
pub fn fail(a: std.mem.Allocator, subject: []const u8, e: anyerror) error{OutOfMemory}![]const u8 {
    assert(subject.len > 0);
    const text = try std.fmt.allocPrint(a, "{s}: {s}", .{ subject, osText(e) });
    assert(text.len > subject.len);
    return text;
}

pub const fs = @import("fs.zig");
pub const config_files = @import("config_files.zig");
pub const env = @import("env.zig");
pub const local_time = @import("local_time.zig");
pub const toolpath = @import("toolpath.zig");
pub const process = @import("process.zig");
pub const child = @import("child.zig");
pub const sandbox = @import("sandbox.zig");
pub const clipboard = @import("clipboard.zig");
pub const Writer = @import("writer.zig").Writer;
pub const writer = @import("writer.zig");
pub const http = @import("http.zig");
pub const project = @import("project.zig");
pub const paths = @import("paths.zig");
