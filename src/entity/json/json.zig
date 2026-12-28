//! `json`: the command stream's JSON value and codec: an SoA `Tree` with `u32` node handles, an
//! iterative decoder bounded at `DEPTH_MAX`, the compact encoder with the number forms, and the
//! JSON-RPC 2.0 wire (`wire`). Pure: bytes in, bytes out; the caller owns every tree and buffer
//! (one tree per request or response).
//!
//! Failure: decode errors are rows (`parse.Error`, the wire's reply line); allocation failure is
//! the only error union.

const std = @import("std");

pub const Tree = @import("tree.zig").Tree;
pub const Node = @import("tree.zig").Node;
pub const Tag = @import("tree.zig").Tag;
pub const Member = @import("tree.zig").Member;

const parse_ = @import("parse.zig");
/// Decodes one JSON text into a tree (`parse.zig`).
pub const parse = parse_.parse;
pub const DEPTH_MAX = parse_.DEPTH_MAX;
pub const Error = parse_.Error;
pub const What = parse_.What;
pub const Result = parse_.Result;

const write_ = @import("write.zig");
/// Appends a node as compact JSON (`write.zig`).
pub const write = write_.write;
/// Appends bytes as a JSON string.
pub const writeStr = write_.writeStr;
/// A number in the form.
pub const number = write_.number;
pub const number_max = write_.number_max;

/// The JSON-RPC 2.0 envelope and framing.
pub const wire = @import("wire.zig");
