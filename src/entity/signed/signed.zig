//! signed: the pieces every offline-signed line file shares. A file is `name value` lines, LF only,
//! printable ASCII, in a fixed order, ending `key <id>` and `signature <128 hex>`: a strict ed25519
//! signature over every byte before the signature line, checked against public keys the caller
//! trusts. Each format owns its fields and keys; this module owns the line reader, the signature
//! check, UTC days and the hex/base64 encodings signers share.
//!
//! Pure: no I/O, no allocation, no globals; every output goes into a caller buffer. A verify costs
//! one pass over the bytes, one key lookup (O(keys)) and one strict ed25519 check (SHA-512 over the
//! body plus a double-scalar multiplication). Verification is variable-time over public data, as
//! the dalek `verify_strict` is; no secret enters it.

const std = @import("std");
const assert = std.debug.assert;
const Ed25519 = std.crypto.sign.Ed25519;
const Curve = std.crypto.ecc.Edwards25519;

/// A public key the binary trusts, by the id a file names (two ids let a key rotate).
pub const Key = struct {
    id: u8,
    public: [32]u8,
};

/// Line `line` (1-based) is not what the format says: `what` names the field expected there
/// (a static string; the error texts print it verbatim).
pub const Malformed = struct {
    line: u32,
    what: []const u8,
};

/// A signed file's last two lines: the key id, the signed body (every byte before the
/// `signature` line, borrowed from the text) and the signature bytes.
pub const Tail = struct {
    key: u8,
    body: []const u8,
    signature: [64]u8,
};

/// Which RFC 4648 base64 `b64` writes.
pub const Base64 = enum(u1) {
    /// Standard: `+/`, padded with `=` to a multiple of 4 (data URLs, MIME).
    standard_padded,
    /// URL-safe: `-_`, no padding (URLs, PKCE's S256).
    url_unpadded,
};

/// A strict reader over a signed file's lines, one `field` call per line in format order.
/// On `error.Malformed`, `bad` names the line and the field.
pub const Lines = struct {
    text: []const u8,
    /// Bytes consumed.
    at: usize,
    /// Lines consumed: the number of the last line `field` read.
    line: u32,
    /// Set whenever a method returns `error.Malformed`.
    bad: Malformed,

    /// A reader at the first line of `text`.
    pub fn init(text: []const u8) Lines {
        const l: Lines = .{ .text = text, .at = 0, .line = 0, .bad = .{ .line = 0, .what = "" } };
        assert(l.at <= l.text.len);
        assert(l.line == 0);
        return l;
    }

    /// Consumes the next line, which must be `name value` (or `name` alone, value `""`), end
    /// with LF and hold only bytes in `' '..'~'`; returns the value, borrowed from the text.
    /// The line count advances even when the line is refused. `name` is one word.
    pub fn field(l: *Lines, name: []const u8) error{Malformed}![]const u8 {
        assert(name.len > 0);
        assert(std.mem.indexOfScalar(u8, name, ' ') == null);
        l.line += 1;
        const rest = l.text[l.at..];
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return l.fail(l.line, name);
        const row = rest[0..end];
        if (!std.mem.startsWith(u8, row, name)) return l.fail(l.line, name);
        const after = row[name.len..];
        if (after.len > 0 and after[0] != ' ') return l.fail(l.line, name);
        const value = after[@min(after.len, 1)..];
        for (value) |b| {
            if (b < ' ' or b > '~') return l.fail(l.line, name);
        }
        l.at += end + 1;
        assert(l.at <= l.text.len);
        return value;
    }

    /// `field` for each of `names` in order: the values, or the first refusal.
    pub fn fields(
        l: *Lines,
        comptime names: []const []const u8,
    ) error{Malformed}![names.len][]const u8 {
        comptime assert(names.len > 0);
        var out: [names.len][]const u8 = undefined;
        inline for (names, 0..) |name, i| out[i] = try l.field(name);
        assert(l.at <= l.text.len);
        return out;
    }

    /// Whether the next line is a `name` field (for repeated lines).
    pub fn peek(l: *const Lines, name: []const u8) bool {
        assert(name.len > 0);
        assert(l.at <= l.text.len);
        const rest = l.text[l.at..];
        if (!std.mem.startsWith(u8, rest, name) or rest.len == name.len) return false;
        return rest[name.len] == ' ' or rest[name.len] == '\n';
    }

    /// Reads the last two lines, `key <0..255>` and `signature <128 lowercase hex>`, and
    /// checks nothing follows. Refusals, in this order: either line missing or wrong, the
    /// key (its line), the signature (its line), trailing bytes (`end of file`, the next).
    pub fn signedTail(l: *Lines) error{Malformed}!Tail {
        const key_text = try l.field("key");
        const key_line = l.line;
        const body_end = l.at;
        const signature_text = try l.field("signature");
        const at_end = l.at == l.text.len;
        const key = parseDec(u8, key_text) orelse return l.fail(key_line, "key");
        const signature = unhex(64, signature_text) orelse return l.fail(l.line, "signature");
        if (!at_end) return l.fail(l.line + 1, "end of file");
        assert(body_end < l.text.len);
        assert(key_line + 1 == l.line);
        return .{ .key = key, .body = l.text[0..body_end], .signature = signature };
    }

    fn fail(l: *Lines, line: u32, what: []const u8) error{Malformed} {
        @branchHint(.cold);
        assert(line > 0);
        assert(what.len > 0);
        l.bad = .{ .line = line, .what = what };
        return error.Malformed;
    }
};

/// Checks `signature` over `body` with the key `id` names among `keys`, as strictly as dalek's
/// `verify_strict`: `UnknownKey` when no key has that id or its bytes are no curve point;
/// `BadSignature` for a small-order key or R, a non-canonical key, R or S, or a signature that does
/// not match. `body` is never empty.
pub fn check(
    keys: []const Key,
    id: u8,
    body: []const u8,
    signature: *const [64]u8,
) error{ UnknownKey, BadSignature }!void {
    assert(body.len > 0);
    const key = for (keys) |k| {
        if (k.id == id) break k;
    } else return error.UnknownKey;
    assert(key.id == id);
    const a = point(key.public) orelse return error.UnknownKey;
    strict(a, key.public, body, signature) catch return error.BadSignature;
}

/// `body` (ending with its `key` line and LF) followed by `signature <hex>` and LF, written
/// to `out` (at least `body.len + 139` bytes); returns the written prefix of `out`.
pub fn assemble(body: []const u8, signature: *const [64]u8, out: []u8) []const u8 {
    assert(body.len > 0);
    assert(body[body.len - 1] == '\n');
    assert(out.len >= body.len + 139);
    @memcpy(out[0..body.len], body);
    @memcpy(out[body.len..][0..10], "signature ");
    _ = hex(signature, out[body.len + 10 ..][0..128]);
    out[body.len + 138] = '\n';
    return out[0 .. body.len + 139];
}

/// `body` signed with `pair` and assembled into `out` (`assemble`): the whole signed file.
/// For tests and signers; a verifier never needs it.
pub fn sign(pair: Ed25519.KeyPair, body: []const u8, out: []u8) []const u8 {
    assert(body.len > 0);
    // A pair from `generateDeterministic` always signs: an error here is a bug.
    const sig = pair.sign(body, null) catch |e| std.debug.panic("ed25519 sign: {t}", .{e});
    const text = assemble(body, &sig.toBytes(), out);
    assert(std.mem.startsWith(u8, text, body));
    return text;
}

/// Lowercase hex digits of `bytes` into `out` (exactly `2 * bytes.len`); returns `out`.
pub fn hex(bytes: []const u8, out: []u8) []const u8 {
    const digits = "0123456789abcdef";
    assert(out.len == 2 * bytes.len);
    for (bytes, 0..) |b, i| {
        out[2 * i] = digits[b >> 4];
        out[2 * i + 1] = digits[b & 15];
    }
    assert(out.len % 2 == 0);
    return out;
}

/// `2n` lowercase hex digits to `n` bytes; anything else (uppercase too) is null.
pub fn unhex(comptime n: usize, s: []const u8) ?[n]u8 {
    if (s.len != 2 * n) return null;
    assert(s.len % 2 == 0);
    var out: [n]u8 = undefined;
    for (&out, 0..) |*o, i| {
        const hi = nibble(s[2 * i]) orelse return null;
        const lo = nibble(s[2 * i + 1]) orelse return null;
        o.* = (@as(u8, hi) << 4) | lo;
    }
    assert(s.len == 2 * out.len);
    return out;
}

/// The length `b64` writes for `n` bytes.
pub fn b64Len(n: usize, kind: Base64) usize {
    const len = switch (kind) {
        .standard_padded => std.base64.standard.Encoder.calcSize(n),
        .url_unpadded => std.base64.url_safe_no_pad.Encoder.calcSize(n),
    };
    assert(len >= n);
    if (kind == .standard_padded) assert(len % 4 == 0);
    return len;
}

/// `bytes` in RFC 4648 base64 (`kind`) into `out` (exactly `b64Len`); returns `out`.
pub fn b64(bytes: []const u8, kind: Base64, out: []u8) []const u8 {
    assert(out.len == b64Len(bytes.len, kind));
    const text = switch (kind) {
        .standard_padded => std.base64.standard.Encoder.encode(out, bytes),
        .url_unpadded => std.base64.url_safe_no_pad.Encoder.encode(out, bytes),
    };
    assert(text.len == out.len);
    return text;
}

/// `YYYY-MM-DD` (years 1970..9999, Gregorian) to days since 1970-01-01 UTC; else null.
pub fn day(s: []const u8) ?i32 {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    const y = decimal(s[0..4]) orelse return null;
    const m = decimal(s[5..7]) orelse return null;
    const d = decimal(s[8..10]) orelse return null;
    const leap = (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
    const days_in = [12]i32{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (y < 1970 or y > 9999 or m < 1 or m > 12) return null;
    assert(m >= 1);
    if (d < 1 or d > days_in[@intCast(m - 1)]) return null;
    // Days from civil (H. Hinnant's algorithm, public domain).
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divTrunc(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    const z = era * 146_097 + doe - 719_468;
    assert(z >= 0);
    assert(z <= day_max);
    return z;
}

/// The last day `day` accepts, 9999-12-31.
pub const day_max: i32 = 2_932_896;

/// Days since 1970-01-01 (0..`day_max`) to `YYYY-MM-DD`: the inverse of `day`.
pub fn ymd(z: i32) [10]u8 {
    assert(z >= 0);
    assert(z <= day_max);
    const zz = z + 719_468;
    const era = @divFloor(zz, 146_097);
    const doe = zz - era * 146_097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36_524) -
        @divTrunc(doe, 146_096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const d = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @intFromBool(m <= 2);
    var out: [10]u8 = "0000-00-00".*;
    putDigits(out[0..4], @intCast(y));
    putDigits(out[5..7], @intCast(m));
    putDigits(out[8..10], @intCast(d));
    assert(out[4] == '-');
    return out;
}

/// `v` as exactly `out.len` decimal digits, zero-padded.
fn putDigits(out: []u8, v: u32) void {
    assert(out.len > 0);
    var x = v;
    var i = out.len;
    while (i > 0) {
        i -= 1;
        out[i] = '0' + @as(u8, @intCast(x % 10));
        x /= 10;
    }
    assert(x == 0);
}

/// The UTC day of `now` (seconds since 1970), saturating outside i32.
pub fn today(now: i64) i32 {
    const z = @divFloor(now, 86_400);
    const saturated: i32 = if (z < 0) std.math.minInt(i32) else std.math.maxInt(i32);
    const d: i32 = std.math.cast(i32, z) orelse saturated;
    assert((d < 0) == (now < 0));
    assert(std.math.sign(d) == std.math.sign(z));
    return d;
}

/// Rust's `str::parse` for integers: an optional `+` (or `-` for a signed `T`), then one or
/// more decimal digits, nothing else (no `_`, no spaces, no `0x`); null when out of range.
pub fn parseDec(comptime T: type, s: []const u8) ?T {
    const signs: []const u8 = if (@typeInfo(T).int.signedness == .signed) "+-" else "+";
    const start: usize = @intFromBool(s.len > 0 and std.mem.indexOfScalar(u8, signs, s[0]) != null);
    if (start == s.len) return null;
    assert(start <= 1);
    for (s[start..]) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    assert(s.len > start);
    return std.fmt.parseInt(T, s, 10) catch null;
}

fn nibble(c: u8) ?u4 {
    const v: u8 = switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => return null,
    };
    assert(v < 16);
    return @intCast(v);
}

fn decimal(s: []const u8) ?i32 {
    assert(s.len <= 4);
    var v: i32 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        v = v * 10 + (c - '0');
    }
    assert(v >= 0);
    return v;
}

/// dalek's point decompression: Zig refuses x = 0 with the sign bit set ("negative zero"),
/// dalek accepts it as the same point; both are small order, so `strict` refuses them later.
fn point(bytes: [32]u8) ?Curve {
    return Curve.fromBytes(bytes) catch {
        var cleared = bytes;
        cleared[31] &= 0x7f;
        const p = Curve.fromBytes(cleared) catch return null;
        assert(p.x.isZero());
        return p;
    };
}

fn strict(a: Curve, public: [32]u8, body: []const u8, signature: *const [64]u8) !void {
    assert(body.len > 0);
    try a.rejectLowOrder();
    const r = point(signature[0..32].*) orelse return error.BadSignature;
    try r.rejectLowOrder();
    const pk = try Ed25519.PublicKey.fromBytes(public);
    try Ed25519.Signature.fromBytes(signature.*).verifyStrict(body, pk);
}
