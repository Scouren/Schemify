//! `gds`: GDSII stream reading and writing (GDSII Stream Format manual, release 6.0). Stream bytes
//! in, a `Library` of tables out (`read`); the tables back to stream bytes (`write`),
//! byte-identical to the. Error
//!
//! A translation of BSD-3-Clause code, copyright 2023 Substrate Labs: `LICENSE` and
//! `PROVENANCE` in this directory stay with it, and the shipped third-party notices
//! reproduce the licence.
//!
//! Reading takes untrusted bytes: every malformed stream is an error, never a crash, in
//! O(bytes) time; the tree takes at most a few times the stream's size. No I/O, no clock:
//! the caller passes bytes and a writer, and dates through `DateTime.fromUnixSeconds`.

const std = @import("std");
const assert = std.debug.assert;
const err = @import("err.zig");
const tree = @import("tree.zig");
const date = @import("date.zig");
const record = @import("record.zig");

/// Reads stream bytes into an empty `Library` (`parse.zig`).
pub const read = @import("parse.zig").read;
/// Writes a `Library` as stream bytes (`write.zig`).
pub const write = @import("write.zig").write;
/// The text for an error's `Diag`.
pub const formatError = err.formatError;

pub const Error = err.Error;
pub const Diag = err.Diag;
pub const Context = err.Context;
pub const Library = tree.Library;
pub const Struct = tree.Struct;
pub const Elem = tree.Elem;
pub const Kind = tree.Kind;
pub const Opts = tree.Opts;
pub const Strans = tree.Strans;
pub const Prop = tree.Prop;
pub const Point = tree.Point;
pub const Str = tree.Str;
pub const no_opts = tree.no_opts;
pub const default_units = tree.default_units;
pub const DateTime = date.DateTime;
pub const encodePair = date.encodePair;
pub const RecordType = record.RecordType;
pub const real8Encode = record.real8Encode;
pub const real8Decode = record.real8Decode;

test {
    _ = @import("test_upstream.zig");
    _ = @import("test_hostile.zig");
    _ = @import("test_golden.zig");
    _ = @import("test_build.zig");
    assert(@sizeOf(Point) == 8);
}
