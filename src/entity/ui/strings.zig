//! Session string interner: text in, `Sym` handles out. Every id, label and command name in the UI
//! tables is a `Sym`.
//!
//! Two regions. The **permanent** region is append-only: ids, commands, style classes and
//! every string of a plugin contribution, interned once per session. The **live** region
//! holds the free text of the app's state contribution: each `records.parseLive` call is one
//! generation, a string still used keeps its handle, and the strings the previous generation
//! used but this one does not are freed, so text that changes every frame does not grow the
//! table. Capacities: `CAPACITY` permanent strings, `LIVE_CAPACITY` live per generation; a
//! full region is `error.CapacityExceeded`. Allocation failure leaves the interner as it was.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Handle bit of the live region. Permanent handles stay below `Strings.CAPACITY`.
const LIVE: u32 = 1 << 31;

/// Handle to an interned string. `none` is the empty string and doubles as "absent" in
/// every column that holds a `Sym`. A permanent handle is stable for the life of its
/// `Strings`; a live one until the generation after the last one that used its text.
pub const Sym = enum(u32) {
    none = 0,
    _,

    /// The raw handle; stable for the session for permanent strings (node ids).
    pub fn raw(s: Sym) u32 {
        const v = @backingInt(s);
        assert(@sizeOf(Sym) == 4);
        assert(v & LIVE != 0 or v < Strings.CAPACITY);
        return v;
    }

    /// True for a handle of the live region (state-contribution text).
    pub fn isLive(s: Sym) bool {
        assert(@sizeOf(Sym) == 4);
        const live = @backingInt(s) & LIVE != 0;
        assert(!live or s != .none);
        return live;
    }
};

/// What a full region returns.
pub const Error = Allocator.Error || error{CapacityExceeded};

/// The interner: an append-only permanent region plus a generational live region.
pub const Strings = struct {
    /// Permanent text of `Sym` `i + 1` (index 0, the empty string, is implicit). Owned.
    names: std.ArrayList([]const u8) = .empty,
    /// Text → permanent handle; keys are the `names` slices.
    lookup: std.StringHashMapUnmanaged(Sym) = .empty,
    /// Live strings of the generation being built (or the last one built): text → handle.
    live: std.StringHashMapUnmanaged(Sym) = .empty,
    /// The previous generation's live strings, while a generation is open.
    live_old: std.StringHashMapUnmanaged(Sym) = .empty,
    /// Handle → text (owned) for every live string of the current and open previous
    /// generation; `live` and `live_old` keys share these slices.
    live_text: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    /// Next live index to try (31 bits, wraps).
    live_next: u32 = 0,

    /// Maximum number of distinct permanent strings in one session.
    pub const CAPACITY: usize = 1 << 20;
    /// Maximum number of distinct live strings in one generation.
    pub const LIVE_CAPACITY: usize = 1 << 20;

    comptime {
        assert(CAPACITY < LIVE);
        assert(LIVE_CAPACITY < LIVE);
    }

    /// Frees every string.
    pub fn deinit(s: *Strings, gpa: Allocator) void {
        assert(s.live_old.count() == 0); // no generation open
        assert(s.lookup.count() == s.names.items.len);
        for (s.names.items) |n| gpa.free(n);
        var it = s.live_text.valueIterator();
        while (it.next()) |t| gpa.free(t.*);
        s.names.deinit(gpa);
        s.lookup.deinit(gpa);
        s.live.deinit(gpa);
        s.live_old.deinit(gpa);
        s.live_text.deinit(gpa);
        s.* = undefined;
    }

    /// Returns the permanent handle for `text`, interning it on first sight.
    pub fn intern(s: *Strings, gpa: Allocator, text: []const u8) Error!Sym {
        if (text.len == 0) return .none;
        if (s.lookup.get(text)) |sym| return sym;
        if (s.len() >= CAPACITY) return error.CapacityExceeded;
        try s.names.ensureUnusedCapacity(gpa, 1);
        try s.lookup.ensureUnusedCapacity(gpa, 1);
        const owned = try gpa.dupe(u8, text);
        const sym: Sym = @fromBackingInt(@intCast(s.len()));
        s.names.appendAssumeCapacity(owned);
        s.lookup.putAssumeCapacityNoClobber(owned, sym);
        assert(std.mem.eql(u8, s.get(sym), text));
        assert(!sym.isLive());
        return sym;
    }

    /// Returns the handle for `text` without interning it (permanent, or live in the
    /// current generation).
    pub fn find(s: *const Strings, text: []const u8) ?Sym {
        assert(s.live_text.count() >= s.live.count());
        if (text.len == 0) return .none;
        const sym = s.lookup.get(text) orelse s.live.get(text) orelse return null;
        assert(std.mem.eql(u8, s.get(sym), text));
        return sym;
    }

    /// Returns the text of `sym`; a dead live handle reads as the empty string (and fails an
    /// assertion: tables must be recomposed after every live generation).
    pub fn get(s: *const Strings, sym: Sym) []const u8 {
        if (sym.isLive()) {
            const text = s.live_text.get(@backingInt(sym));
            assert(text != null); // dead live string handle
            return text orelse "";
        }
        const i = @backingInt(sym);
        assert(i < s.len()); // a handle from another interner
        return if (i == 0) "" else s.names.items[i - 1];
    }

    /// Number of permanent strings, including the empty string.
    pub fn len(s: *const Strings) usize {
        assert(s.lookup.count() == s.names.items.len);
        assert(s.names.items.len < CAPACITY);
        return s.names.items.len + 1;
    }

    /// Number of live strings held (the current generation's).
    pub fn liveLen(s: *const Strings) usize {
        assert(s.live.count() <= s.live_text.count());
        assert(s.live_text.count() <= 2 * LIVE_CAPACITY);
        return s.live_text.count();
    }

    /// Opens a live generation: until `endLive`, `internLive` reuses the handles of the
    /// previous generation's strings and allocates new ones for new text.
    pub fn beginLive(s: *Strings) void {
        assert(s.live_old.count() == 0); // a generation already open
        std.mem.swap(std.StringHashMapUnmanaged(Sym), &s.live, &s.live_old);
        assert(s.live.count() == 0);
    }

    /// Returns a handle for `text` in the open live generation: the permanent handle when
    /// `text` is permanent, else its live handle (the previous generation's when it had it).
    pub fn internLive(s: *Strings, gpa: Allocator, text: []const u8) Error!Sym {
        if (text.len == 0) return .none;
        if (s.lookup.get(text)) |sym| return sym;
        if (s.live.get(text)) |sym| return sym;
        try s.live.ensureUnusedCapacity(gpa, 1);
        if (s.live_old.fetchRemove(text)) |kv| {
            assert(s.live_text.contains(@backingInt(kv.value))); // a reused handle is held
            s.live.putAssumeCapacityNoClobber(kv.key, kv.value);
            return kv.value;
        }
        if (s.live.count() >= LIVE_CAPACITY) return error.CapacityExceeded;
        try s.live_text.ensureUnusedCapacity(gpa, 1);
        const owned = try gpa.dupe(u8, text);
        // ponytail: indices are never reused until the 31-bit counter wraps (2^31 new live
        // strings), so a cache keyed by handle never sees a recycled one; a wrapped index
        // skips handles still alive. A generation tag in the cache key if a session nears it.
        var idx = s.live_next;
        assert(idx & LIVE == 0);
        for (0..s.live_text.count() + 1) |_| {
            if (!s.live_text.contains(LIVE | idx)) break;
            idx = (idx + 1) & ~LIVE;
        }
        s.live_next = (idx + 1) & ~LIVE;
        const sym: Sym = @fromBackingInt(LIVE | idx);
        s.live.putAssumeCapacityNoClobber(owned, sym);
        s.live_text.putAssumeCapacityNoClobber(@backingInt(sym), owned);
        assert(sym.isLive());
        return sym;
    }

    /// Closes the live generation opened by `beginLive`: the previous generation's strings
    /// it did not reuse are freed, and their handles die.
    pub fn endLive(s: *Strings, gpa: Allocator) void {
        const held = s.live_text.count();
        assert(s.live_old.count() <= held);
        var it = s.live_old.valueIterator();
        while (it.next()) |sym| {
            const kv = s.live_text.fetchRemove(@backingInt(sym.*)) orelse unreachable;
            gpa.free(kv.value);
        }
        s.live_old.clearRetainingCapacity();
        assert(s.live.count() == s.live_text.count());
        assert(s.live_text.count() <= held);
    }
};
