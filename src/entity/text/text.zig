//! Rust-compatible text behaviour the port must reproduce byte for byte. Each file has one owner
//! during the port and a golden.

/// Digits-only integer parsing (no `_`, no sign on unsigned), as Rust's `str::parse`.
/// Owner: format.
pub const int = @import("int.zig");
/// Rust's `str::lines` (`\n` and `\r\n`). Owner: format.
pub const lines = @import("lines.zig");
/// UTF-8 validation with Rust's error offsets; lossy decoding. Owner: format.
pub const utf8 = @import("utf8.zig");
/// Rust's shortest (`{}`) and exact float formatting. Owner: expr.
pub const float = @import("float.zig");
/// Unicode classes (alphanumeric, whitespace) generated from Rust 1.95. Owner: expr.
pub const unicode = @import("unicode.zig");
