//! Annotation requests in, the overlay out: one table of marks keyed by hierarchical path or object
//! id, fed by checks, plugins, OP back-annotation and LVS cross-probing. A request carries a
//! source's complete set, which replaces everything that source contributed before; a source that
//! knows what changed (the editor's live checks) patches its marks instead.
//!
//! Layout: one array of rows sorted by (target, source, severity, text), each row owning one
//! allocation for its three texts, with a count for equal marks; per-source counts beside it. A
//! batch of new marks is sorted and merged in one pass; a few are inserted in place. Change log for
//! presenters: `epoch` bumps on every write and `changed` lists the targets the last write touched.
//! Capacity `ANNOTATIONS_MAX` marks (the rest are dropped).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const violations = @import("violations.zig");
const Severity = violations.Severity;

/// Most marks the overlay holds.
const ANNOTATIONS_MAX: usize = 1 << 20;

/// Batches at or below this size are inserted in place instead of merged.
const MERGE_MIN = 32;

/// One mark (texts borrowed).
pub const Mark = struct {
    /// `/X1/M3` (a hierarchical path) or an object id (`0gsrp0`).
    target: []const u8,
    severity: Severity,
    /// Text shown beside the target.
    text: []const u8,
};

/// A source's complete set of marks.
const AnnotationRequest = struct {
    /// Who contributes: `checks`, `op`, `plugin:<name>:<scope>`, ...
    source: []const u8,
    marks: []const Mark,
};

/// One row of the overlay: a mark of one source, `count` times.
pub const Row = struct {
    target: []const u8,
    source: []const u8,
    text: []const u8,
    severity: Severity,
    count: u32,
    /// The allocation holding the three texts.
    mem: []u8,

    fn key(r: Row) Key {
        assert(r.count > 0);
        return .{ .target = r.target, .source = r.source, .severity = r.severity, .text = r.text };
    }
};

/// A row's identity: the order of the overlay.
const Key = struct {
    target: []const u8,
    source: []const u8,
    severity: Severity,
    text: []const u8,

    /// The key of mark `m` of `source`.
    fn of(source: []const u8, m: Mark) Key {
        return .{ .target = m.target, .source = source, .severity = m.severity, .text = m.text };
    }

    fn order(a: Key, b: Key) std.math.Order {
        var o = std.mem.order(u8, a.target, b.target);
        if (o == .eq) o = std.mem.order(u8, a.source, b.source);
        if (o == .eq) o = std.math.order(@backingInt(a.severity), @backingInt(b.severity));
        if (o == .eq) o = std.mem.order(u8, a.text, b.text);
        return o;
    }
};

/// The overlay.
pub const Annotations = struct {
    /// Sorted by (target, source, severity, text), unique.
    rows: std.ArrayList(Row) = .empty,
    /// Marks per source (counts included).
    sources: std.StringHashMapUnmanaged(usize) = .empty,
    /// Marks in all (counts included).
    len: usize = 0,
    /// Bumped by every write.
    epoch: u32 = 0,
    /// Targets the last write touched (texts in `changed_mem`).
    changed: std.ArrayList([]const u8) = .empty,
    changed_mem: std.heap.ArenaAllocator.State = .{},

    /// Frees everything.
    pub fn deinit(a: *Annotations, gpa: Allocator) void {
        assert(a.len <= ANNOTATIONS_MAX);
        assert(a.rows.items.len <= a.len);
        for (a.rows.items) |r| gpa.free(r.mem);
        a.rows.deinit(gpa);
        var it = a.sources.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        a.sources.deinit(gpa);
        a.changed.deinit(gpa);
        a.changed_mem.promote(gpa).deinit();
        a.* = undefined;
    }

    /// Replaces the marks of `req.source` by `req.marks` (copied). O(rows + m log m).
    pub fn replace(a: *Annotations, gpa: Allocator, req: AnnotationRequest) Allocator.Error!void {
        try a.begin(gpa);
        try a.removeSource(gpa, req.source);
        try a.addAll(gpa, req.source, req.marks);
        assert(a.countOf(req.source) <= req.marks.len);
        assert(a.len <= ANNOTATIONS_MAX);
    }

    /// Removes the marks `gone` of `source` (a missing one is ignored) and adds `new`: the
    /// incremental form of `replace`. O(changes * log rows) plus one merge for a big batch.
    pub fn patch(
        a: *Annotations,
        gpa: Allocator,
        source: []const u8,
        gone: []const Mark,
        new: []const Mark,
    ) Allocator.Error!void {
        const before = a.len;
        assert(before <= ANNOTATIONS_MAX);
        try a.begin(gpa);
        var len = a.len;
        errdefer a.len = len;
        for (gone) |m| {
            const k = Key.of(source, m);
            const at = a.lower(k);
            if (at >= a.rows.items.len or Key.order(a.rows.items[at].key(), k) != .eq) continue;
            try a.note(gpa, m.target);
            const r = &a.rows.items[at];
            r.count -= 1;
            len -= 1;
            const left = a.sources.getPtr(source).?; // a row's source is counted
            left.* -= 1;
            if (left.* == 0) {
                const kk = a.sources.getKey(source).?;
                _ = a.sources.remove(source);
                gpa.free(kk);
            }
            if (r.count == 0) gpa.free(a.rows.orderedRemove(at).mem);
        }
        a.len = len;
        try a.addAll(gpa, source, new);
        assert(a.len + gone.len >= before);
        assert(a.len <= before + new.len);
    }

    /// The rows on `target` (every source's), in order.
    pub fn on(a: *const Annotations, target: []const u8) []const Row {
        const lo = a.lower(.{ .target = target, .source = "", .severity = .err, .text = "" });
        var hi = lo;
        while (hi < a.rows.items.len and std.mem.eql(u8, a.rows.items[hi].target, target)) hi += 1;
        assert(lo <= hi);
        assert(hi <= a.rows.items.len);
        return a.rows.items[lo..hi];
    }

    /// How many marks `source` has.
    pub fn countOf(a: *const Annotations, source: []const u8) usize {
        const n = a.sources.get(source) orelse 0;
        assert(n <= a.len);
        return n;
    }

    /// The targets the write at `epoch` touched when `epoch` is the current one (a
    /// presenter at `epoch - 1` redoes only those); null means take all.
    pub fn changesSince(a: *const Annotations, epoch: u32) ?[]const []const u8 {
        if (epoch == a.epoch) return &.{};
        if (epoch +% 1 != a.epoch) return null;
        assert(a.changed.items.len <= a.changed.capacity);
        return a.changed.items;
    }

    fn begin(a: *Annotations, gpa: Allocator) Allocator.Error!void {
        a.epoch +%= 1;
        a.changed.clearRetainingCapacity();
        var arena = a.changed_mem.promote(gpa);
        _ = arena.reset(.retain_capacity);
        a.changed_mem = arena.state;
        assert(a.changed.items.len == 0);
    }

    fn note(a: *Annotations, gpa: Allocator, target: []const u8) Allocator.Error!void {
        var arena = a.changed_mem.promote(gpa);
        defer a.changed_mem = arena.state;
        const before = a.changed.items.len;
        try a.changed.append(gpa, try arena.allocator().dupe(u8, target));
        assert(a.changed.items.len == before + 1);
    }

    fn lower(a: *const Annotations, k: Key) usize {
        var lo: usize = 0;
        var hi: usize = a.rows.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (Key.order(a.rows.items[mid].key(), k) == .lt) lo = mid + 1 else hi = mid;
        }
        assert(lo <= a.rows.items.len);
        return lo;
    }

    fn removeSource(a: *Annotations, gpa: Allocator, source: []const u8) Allocator.Error!void {
        const n = a.sources.get(source) orelse return;
        assert(n > 0);
        assert(n <= a.len);
        var kept: usize = 0;
        for (a.rows.items) |r| {
            if (std.mem.eql(u8, r.source, source)) {
                try a.note(gpa, r.target);
                gpa.free(r.mem);
                continue;
            }
            a.rows.items[kept] = r;
            kept += 1;
        }
        a.rows.shrinkRetainingCapacity(kept);
        const kk = a.sources.getKey(source).?;
        _ = a.sources.remove(source);
        gpa.free(kk);
        a.len -= n;
        assert(!a.sources.contains(source));
    }

    /// Adds `marks` of `source` (up to the capacity): in place for a few, else one merge.
    fn addAll(
        a: *Annotations,
        gpa: Allocator,
        source: []const u8,
        marks: []const Mark,
    ) Allocator.Error!void {
        assert(a.len <= ANNOTATIONS_MAX);
        const room = @min(marks.len, ANNOTATIONS_MAX - a.len);
        const ms = marks[0..room];
        if (ms.len == 0) return;
        const g = try a.sources.getOrPut(gpa, source);
        if (!g.found_existing) {
            g.key_ptr.* = gpa.dupe(u8, source) catch |e| {
                _ = a.sources.remove(source);
                return e;
            };
            g.value_ptr.* = 0;
        }
        for (ms) |m| try a.note(gpa, m.target);
        if (ms.len <= MERGE_MIN) {
            // tidy: allow(allocation-in-loop) each new row owns one allocation for its texts
            for (ms) |m| try a.addOne(gpa, source, m);
        } else try a.merge(gpa, source, ms);
        a.sources.getPtr(source).?.* += ms.len;
        a.len += ms.len;
        assert(a.len <= ANNOTATIONS_MAX);
    }

    fn addOne(a: *Annotations, gpa: Allocator, source: []const u8, m: Mark) Allocator.Error!void {
        assert(a.sources.contains(source));
        assert(a.len < ANNOTATIONS_MAX); // `addAll` cut the batch to the room left
        const k = Key.of(source, m);
        const at = a.lower(k);
        if (at < a.rows.items.len and Key.order(a.rows.items[at].key(), k) == .eq) {
            a.rows.items[at].count += 1;
            return;
        }
        try a.rows.ensureUnusedCapacity(gpa, 1);
        a.rows.insertAssumeCapacity(at, try own(gpa, k));
        assert(Key.order(a.rows.items[at].key(), k) == .eq);
    }

    fn merge(
        a: *Annotations,
        gpa: Allocator,
        source: []const u8,
        ms: []const Mark,
    ) Allocator.Error!void {
        assert(ms.len > MERGE_MIN);
        assert(a.sources.contains(source));
        const keys = try gpa.alloc(Key, ms.len);
        defer gpa.free(keys);
        for (keys, ms) |*k, m| k.* = Key.of(source, m);
        std.mem.sortUnstable(Key, keys, {}, struct {
            fn less(_: void, x: Key, y: Key) bool {
                return Key.order(x, y) == .lt;
            }
        }.less);
        var out: std.ArrayList(Row) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, a.rows.items.len + keys.len);
        var i: usize = 0;
        var j: usize = 0;
        while (j < keys.len) {
            if (i < a.rows.items.len and Key.order(a.rows.items[i].key(), keys[j]) == .lt) {
                out.appendAssumeCapacity(a.rows.items[i]);
                i += 1;
                continue;
            }
            const same_old = i < a.rows.items.len and Key.order(
                a.rows.items[i].key(),
                keys[j],
            ) == .eq;
            const n = out.items.len;
            if (same_old) {
                out.appendAssumeCapacity(a.rows.items[i]);
                i += 1;
                out.items[n].count += 1;
            } else if (n > 0 and Key.order(out.items[n - 1].key(), keys[j]) == .eq) {
                out.items[n - 1].count += 1;
            } else out.appendAssumeCapacity(try own(gpa, keys[j]));
            j += 1;
        }
        out.appendSliceAssumeCapacity(a.rows.items[i..]);
        assert(out.items.len <= a.rows.items.len + keys.len);
        a.rows.deinit(gpa);
        a.rows = out;
    }
};

/// A row owning copies of `k`'s texts.
fn own(gpa: Allocator, k: Key) Allocator.Error!Row {
    const mem = try gpa.alloc(u8, k.target.len + k.source.len + k.text.len);
    @memcpy(mem[0..k.target.len], k.target);
    @memcpy(mem[k.target.len..][0..k.source.len], k.source);
    @memcpy(mem[k.target.len + k.source.len ..], k.text);
    const t = mem[0..k.target.len];
    const s = mem[k.target.len..][0..k.source.len];
    assert(t.len + s.len <= mem.len);
    return .{
        .target = t,
        .source = s,
        .text = mem[k.target.len + k.source.len ..],
        .severity = k.severity,
        .count = 1,
        .mem = mem,
    };
}

const testing = std.testing;

fn mk(t: []const u8, text: []const u8) Mark {
    assert(t.len > 0);
    return .{ .target = t, .severity = .warning, .text = text };
}

fn same(a: *const Annotations, b: *const Annotations) !void {
    try testing.expectEqual(a.len, b.len);
    try testing.expectEqual(a.rows.items.len, b.rows.items.len);
    for (a.rows.items, b.rows.items) |x, y| {
        try testing.expectEqual(Key.order(x.key(), y.key()), .eq);
        try testing.expectEqual(x.count, y.count);
    }
    try testing.expectEqual(a.sources.count(), b.sources.count());
}

test "requests replace their source only" {
    const gpa = testing.allocator;
    var a: Annotations = .{};
    defer a.deinit(gpa);
    try a.replace(gpa, .{ .source = "checks", .marks = &.{ mk("/X1", "a"), mk("0abcde", "b") } });
    try a.replace(gpa, .{ .source = "op", .marks = &.{mk("/X1", "1.2V")} });
    try testing.expectEqual(@as(usize, 3), a.len);
    try testing.expectEqual(@as(usize, 2), a.on("/X1").len);
    try a.replace(gpa, .{ .source = "checks", .marks = &.{mk("/X2", "c")} });
    try testing.expectEqual(@as(usize, 2), a.len);
    try testing.expectEqual(@as(usize, 1), a.on("/X1").len);
    try testing.expectEqualStrings("1.2V", a.on("/X1")[0].text);
    try a.replace(gpa, .{ .source = "op", .marks = &.{} });
    try testing.expect(a.countOf("checks") > 0);
    try testing.expectEqual(@as(usize, 0), a.countOf("op"));
    var b: Annotations = .{};
    defer b.deinit(gpa);
    try b.replace(gpa, .{ .source = "z", .marks = &.{mk("/A", "1")} });
    try b.replace(gpa, .{ .source = "a", .marks = &.{mk("/A", "1")} });
    var c: Annotations = .{};
    defer c.deinit(gpa);
    try c.replace(gpa, .{ .source = "a", .marks = &.{mk("/A", "1")} });
    try c.replace(gpa, .{ .source = "z", .marks = &.{mk("/A", "1")} });
    try same(&b, &c);
}

test "patch equals replace" {
    const gpa = testing.allocator;
    var rng: Xs = .{ .s = 0x2545_f491 };
    const targets = [_][]const u8{ "t0", "t1", "t2", "t3", "t4", "t5" };
    const texts = [_][]const u8{ "x0", "x1", "x2", "x3" };
    for (0..2000) |round| {
        var buf: [64]Mark = undefined;
        var n: usize = 0;
        const sevs = [_]Severity{ .err, .warning, .info };
        const draw = struct {
            fn f(
                r: *Xs,
                sv: []const Severity,
                ts: []const []const u8,
                xs: []const []const u8,
            ) Mark {
                const sev = sv[r.next(3)];
                return .{ .target = ts[r.next(6)], .severity = sev, .text = xs[r.next(4)] };
            }
        }.f;
        const nc = rng.next(12);
        for (0..nc) |_| {
            buf[n] = draw(&rng, &sevs, &targets, &texts);
            n += 1;
        }
        const checks = buf[0..n];
        var op: [8]Mark = undefined;
        const no = rng.next(6);
        for (op[0..no]) |*m| m.* = draw(&rng, &sevs, &targets, &texts);
        var a: Annotations = .{};
        defer a.deinit(gpa);
        try a.replace(gpa, .{ .source = "checks", .marks = checks });
        try a.replace(gpa, .{ .source = "op", .marks = op[0..no] });
        var kept: [64]Mark = undefined;
        @memcpy(kept[0..n], checks);
        var nk = n;
        var gone: [8]Mark = undefined;
        var ng: usize = 0;
        for (0..rng.next(4)) |_| if (nk > 0) {
            const at = rng.next(nk);
            gone[ng] = kept[at];
            ng += 1;
            std.mem.copyForwards(Mark, kept[at .. nk - 1], kept[at + 1 .. nk]);
            nk -= 1;
        };
        var new: [8]Mark = undefined;
        const nn = rng.next(4);
        for (new[0..nn]) |*m| m.* = draw(&rng, &sevs, &targets, &texts);
        @memcpy(kept[nk..][0..nn], new[0..nn]);
        nk += nn;
        var b: Annotations = .{};
        defer b.deinit(gpa);
        try b.replace(gpa, .{ .source = "checks", .marks = checks });
        try b.replace(gpa, .{ .source = "op", .marks = op[0..no] });
        try a.patch(gpa, "checks", gone[0..ng], new[0..nn]);
        try b.replace(gpa, .{ .source = "checks", .marks = kept[0..nk] });
        try same(&a, &b);
        for (targets) |t| {
            var on: usize = 0;
            for (a.rows.items) |r| on += if (std.mem.eql(u8, r.target, t)) r.count else 0;
            var got: usize = 0;
            for (a.on(t)) |r| got += r.count;
            try testing.expectEqual(on, got);
        }
        var cc: usize = 0;
        for (a.rows.items) |r| cc += if (std.mem.eql(u8, r.source, "checks")) r.count else 0;
        try testing.expectEqual(cc, a.countOf("checks"));
        _ = round;
    }
}

test "a big batch merges like single inserts" {
    const gpa = testing.allocator;
    var marks: [200]Mark = undefined;
    var names: [200][8]u8 = undefined;
    for (&marks, &names, 0..) |*m, *nm, i| {
        const t = std.fmt.bufPrint(nm, "t{d}", .{(i * 37) % 50}) catch unreachable;
        m.* = mk(t, "x");
    }
    var a: Annotations = .{};
    defer a.deinit(gpa);
    try a.replace(gpa, .{ .source = "s", .marks = &marks });
    var b: Annotations = .{};
    defer b.deinit(gpa);
    for (&marks) |m| try b.patch(gpa, "s", &.{}, &.{m});
    try same(&a, &b);
    try testing.expectEqual(@as(usize, 200), a.len);
}

const Xs = struct {
    s: u64,
    fn next(x: *Xs, n: u64) usize {
        x.s ^= x.s << 13;
        x.s ^= x.s >> 7;
        x.s ^= x.s << 17;
        return @intCast(x.s % n);
    }
};
