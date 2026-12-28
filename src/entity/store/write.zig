//! The index's signature, expiry and rollback checks and its writers. The writers are exact
//! inverses of `parse`: `parse(body + signature)` gives the rows back, which the tests check over
//! the fixture and the sample.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const signed = @import("../signed/signed.zig");
const store = @import("store.zig");
const shown = @import("shown.zig");
const Error = store.Error;
const Refused = store.Refused;
const Writer = std.Io.Writer;

/// Verifies index `text` against `keys` at `now` (seconds since 1970, UTC). An index
/// without its `key` and `signature` lines is malformed: there is no unsigned index.
pub fn verify(
    a: Allocator,
    text: []const u8,
    keys: []const signed.Key,
    now: i64,
    out: *Error,
) Refused!store.Index {
    if (text.len > store.TEXT_MAX) return store.bad(out, 1, "an index of at most 4 MiB");
    const p = try store.parse(a, text, out);
    assert(p.body.len > 0);
    assert(p.body.len < text.len);
    signed.check(keys, p.index.key, p.body, &p.signature) catch |e| return switch (e) {
        error.UnknownKey => store.fail(out, .{ .unknown_key = p.index.key }),
        error.BadSignature => store.fail(out, .bad_signature),
    };
    if (signed.today(now) > p.index.expires_day) {
        return store.fail(out, .{ .expired = p.index.expires_day });
    }
    assert(p.index.published_day <= p.index.expires_day);
    return p.index;
}

/// Rollback: an index whose serial is below `mark` (the highest serial this machine
/// accepted) is refused. Returns the new mark.
pub fn decide(index: *const store.Index, mark: ?u64, out: *Error) error{Refused}!u64 {
    if (mark) |seen| {
        if (index.serial < seen) return store.fail(out, .{ .rollback = seen });
    }
    const next = @max(mark orelse index.serial, index.serial);
    assert(next >= index.serial);
    assert(mark == null or next >= mark.?);
    return next;
}

/// The signed body: every line before `signature`, as the signer writes it.
pub fn body(x: *const store.Index, w: *Writer) Writer.Error!void {
    assert(x.entries.len <= store.ENTRIES_MAX);
    assert(x.revoked.len <= store.REVOKED_MAX);
    assert(x.revoked_commits.len <= store.REVOKED_MAX);
    assert(x.published_day <= x.expires_day);
    try w.print("schemify-index {d}\nserial {d}\npublished {s}\nexpires {s}\n", .{
        store.VERSION, x.serial, &signed.ymd(x.published_day), &x.expires(),
    });
    for (x.entries) |*e| try entryText(e, w);
    for (x.revoked) |r| try w.print("revoked {s}\n", .{&std.fmt.bytesToHex(r, .lower)});
    for (x.revoked_commits) |r| {
        try w.print("revoked_commit {s}\n", .{&std.fmt.bytesToHex(r, .lower)});
    }
    try w.print("key {d}\n", .{x.key});
}

/// One entry's lines as the index holds them, from `entry` through its last release's
/// `tool` lines: the block `body` writes per entry, and the whole text of a
/// `packages/<name>` file of the index repository.
pub fn entryText(e: *const store.Entry, w: *Writer) Writer.Error!void {
    assert(e.releases.len > 0);
    assert(e.releases.len <= store.RELEASES_MAX);
    try w.print("entry {s}\npublisher {s}\nkind {s}\nlicense {s}\ncategories ", .{
        e.name, e.publisher, e.kind.name(), e.license,
    });
    for (e.categories, 0..) |c, i| try w.print("{s}{s}", .{ if (i == 0) "" else " ", c });
    try w.print("\nsummary {s}\nreadme", .{e.summary});
    if (e.readme) |r| try w.print(" {s}", .{r});
    try w.writeByte('\n');
    try shown.writeShown(w, &e.shown);
    for (e.releases) |r| {
        switch (r.fetch) {
            .url => |u| try w.print("release {f} url {s} {s}\n", .{
                r.version, u.url, &std.fmt.bytesToHex(u.sha256, .lower),
            }),
            .git => |g| try w.print("release {f} git {s} {s}\n", .{ r.version, g.url, g.commit }),
        }
        for (r.builds) |b| try w.print("build {s}-{s} {s} {s}\n", .{
            b.os, b.arch, b.url, &std.fmt.bytesToHex(b.sha256, .lower),
        });
        if (r.source) |s| {
            try w.print("source {s} {s}", .{ s.url, &std.fmt.bytesToHex(s.sha256, .lower) });
            for (s.needs) |n| try w.print(" {s}", .{n});
            try w.writeByte('\n');
        }
        try shown.writeAsset(w, r.asset);
        for (r.grants) |g| try w.print("grant {s} {s}\n", .{ g.word, g.reason });
        try shown.writeTools(w, r.tools);
    }
}

/// `entryText` into `a`.
pub fn entryTextAlloc(a: Allocator, e: *const store.Entry) Allocator.Error![]u8 {
    assert(e.releases.len > 0);
    var w: Writer.Allocating = .init(a);
    entryText(e, &w.writer) catch return error.OutOfMemory;
    const t = w.written();
    assert(t.len > 0);
    assert(t[t.len - 1] == '\n');
    return t;
}
