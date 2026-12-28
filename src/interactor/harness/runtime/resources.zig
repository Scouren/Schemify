//! Resource admission for external jobs, including jobs outliving a model call.
//!
//! Two different questions govern concurrency. A conflict lock answers whether
//! operations may touch the same semantic state together. A counted reservation
//! answers whether enough CPU, memory, license, and job capacity remains. Both
//! must succeed before dispatch. Calling two operations "read-only" is insufficient
//! if they also mutate the same backend session or share a non-reentrant cache.
//!
//! ## Semantic resources
//!
//! A trusted broker adapter assigns each `Claim`. `Key` represents a resource
//! family (`domain`), one owning object, and optionally a child. An object-wide
//! claim overlaps each of its child claims. Shared access overlaps other shared
//! access; an exclusive access conflicts with either mode. Aliases referring to
//! the same real backend state must resolve to the same key before admission.
//! An operation with unknown effects should claim a conservative owning object,
//! not an empty set. Model-supplied claims are not an authorization boundary.
//!
//! ## Job lifetime
//!
//! A model call can return a `JobId` immediately after submission. The reservation
//! remains attached to that job until the backend's effects settle. Sending a
//! cancellation signal does not establish settlement: `requestCancel` records
//! intent but retains all capacity and conflict locks. Only a trusted completion
//! or reconciliation path may call `finish`. A disconnected or timed-out writer
//! still owns its reservation until its outcome is known or fenced externally.
//!
//! ## Data, ownership, and scope
//!
//! One coordinator owns `Scheduler`; methods do not lock, spawn threads, wait, or
//! execute tools. `reserve` copies borrowed claims into owned cold storage and
//! commits capacity only after allocation succeeds. Callers must use the same
//! allocator for reserve, finish, and deinit, exactly as for `std.ArrayList`.
//! Each reservation is consumed as a complete record, so an array of structs is
//! appropriate here; the call scan in `calls.zig` uses a different layout.
//!
//! Admission scans existing claims directly. Its worst-case work is proportional
//! to requested claims times active claims; duplicate validation is quadratic in
//! the small request. This keeps the initial implementation inspectable. A queue,
//! priorities, fairness, and distributed leases belong in a higher-level scheduler
//! policy; this module makes no fairness or cross-process exclusion guarantee.
//!
//! Typical sequence: `reserve` -> durable submission -> backend execution ->
//! confirmed completion -> `finish`. If submission is uncertain, keep the
//! reservation while reconciling. Deinitialization frees memory only; it never
//! cancels external work or proves that effects stopped.
//!
//! ## Batching analog work
//!
//! Several PVT points can read one immutable source/model manifest concurrently
//! when their scratch directories, outputs, and mutable simulator state are
//! isolated. They still reserve CPU, memory, license seats, and job slots. Two
//! nominally read-only analyses that reuse one mutable simulator session may
//! require an exclusive session claim. Likewise, two Substrate generation jobs
//! must not publish into the same mutable output directory without isolation or
//! an exclusive claim. Semantic aliases must resolve before this module runs.
//!
//! Independence also requires prerequisites: extraction needs the selected
//! layout, and post-layout analysis needs the selected extraction. This scheduler
//! does not infer a dependency graph from tool names or arguments. The driver
//! resolves prerequisites, submits ready work, and applies these resource checks.
//! Backend batching is an adapter choice and does not merge per-scenario evidence
//! identities. Prefer bounded admission to submitting an entire campaign at once.
//!
//! Registry replacement and prompt updates affect future selection. They are
//! neither `finish` nor proof of cancellation for jobs already holding resources.
//! A future distributed worker pool also needs durable leases/fencing; these
//! in-process claims alone cannot exclude a worker in a different process.

const std = @import("std");
const ids = @import("../../../entity/harness/harness.zig").ids;
const Allocator = std.mem.Allocator;

/// Two-level semantic identity assigned by the trusted capability adapter.
///
/// This compact key is not a filename, OS lock, or security capability. Domain conventions must be
/// versioned by the adapter that maps real state to keys.
pub const Key = struct {
    /// Namespace separating design state, backend sessions, caches, and so on.
    domain: u32,
    /// Owning object within the namespace, such as a design database identity.
    object: u64,
    /// A child resource; null denotes the entire owning object and all children.
    child: ?u64 = null,

    /// Whether both keys identify exactly the same scope.
    pub fn eql(self: Key, other: Key) bool {
        return self.domain == other.domain and self.object == other.object and
            self.child == other.child;
    }

    /// Whether the scopes can refer to shared state, including parent/child overlap.
    pub fn overlaps(self: Key, other: Key) bool {
        if (self.domain != other.domain or self.object != other.object) return false;
        return self.child == null or other.child == null or self.child == other.child;
    }
};

/// Required access to one semantic resource for the whole external job lifetime.
pub const Access = enum(u8) {
    /// Can coexist with other shared access to overlapping scopes.
    shared,
    /// Must exclude all other access to overlapping scopes.
    exclusive,
};

/// One trusted semantic-state reservation request.
pub const Claim = struct {
    /// Normalized identity and scope of the affected backend state.
    key: Key,
    /// Read-sharing or exclusive ownership requirement.
    access: Access,

    /// Whether different jobs holding these claims would have conflicting access.
    pub fn conflicts(self: Claim, other: Claim) bool {
        return self.key.overlaps(other.key) and (self.access == .exclusive or
            other.access == .exclusive);
    }
};

/// Counted capacity expressed in adapter-defined accounting units.
///
/// Counts are reservations, not measured process usage or OS enforcement. A backend
/// must separately enforce limits where required. Zero means no units in that
/// dimension; it never means "unlimited". Omitted fields therefore default to zero.
pub const Capacity = struct {
    /// Reserved CPU slots; one slot's meaning is fixed by the run environment.
    cpu: u16 = 0,
    /// Conservative peak-memory reservation in bytes.
    memory_bytes: u64 = 0,
    /// Reserved seats in the configured license pool.
    licenses: u16 = 0,
    /// Number of external jobs counted against the configured concurrency limit.
    jobs: u16 = 0,

    /// Whether this use plus `need` fits `limit`, without overflowing integer sums.
    ///
    /// Subtraction occurs only after checking the current use against the limit.
    /// This also rejects an inconsistent use record rather than wrapping counters.
    pub fn canAdd(self: Capacity, need: Capacity, limit: Capacity) bool {
        if (self.cpu > limit.cpu or self.memory_bytes > limit.memory_bytes or
            self.licenses > limit.licenses or self.jobs > limit.jobs) return false;
        return need.cpu <= limit.cpu - self.cpu and
            need.memory_bytes <= limit.memory_bytes - self.memory_bytes and
            need.licenses <= limit.licenses - self.licenses and
            need.jobs <= limit.jobs - self.jobs;
    }
};

/// Admission/lifecycle errors distinct from a temporarily unavailable resource.
pub const Error = error{
    /// This job already owns a reservation; duplicate dispatch is not admission.
    DuplicateJob,
    /// The requested list names the same exact resource scope more than once.
    DuplicateClaim,
    /// The job has no active reservation, possibly because it already settled.
    UnknownJob,
};

const Reservation = struct {
    job: ids.JobId,
    claims: []Claim,
    need: Capacity,
    cancel_requested: bool = false,
};

/// Value snapshot of an active reservation, with no borrowed claim storage.
pub const View = struct {
    /// Persistent backend job identity.
    job: ids.JobId,
    /// Capacity retained until settlement, even after cancellation is requested.
    need: Capacity,
    /// Cancellation intent only; no acknowledgement is implied.
    cancel_requested: bool,
    /// Number of normalized semantic claims held by the job.
    claim_count: usize,
};

/// Single-owner admission state shared by jobs in one resource domain.
///
/// For multiple runs sharing a backend or license pool, place this state at their
/// common supervisor rather than constructing an independent copy per run. Fields
/// are implementation state; use methods to preserve usage and ownership invariants.
pub const Scheduler = struct {
    /// Maximum admitted capacity; immutable while jobs are reserved.
    limit: Capacity,
    /// Sum of active reservations, maintained atomically with each admission.
    used: Capacity = .{},
    /// Owned cold records, including owned claim arrays.
    reservations: std.ArrayList(Reservation) = .empty,

    /// Construct an empty admission domain; allocates no memory.
    pub fn init(capacity: Capacity) Scheduler {
        return .{ .limit = capacity };
    }

    /// Free bookkeeping with the allocator used for admission.
    ///
    /// This does not cancel jobs or establish settlement. The owning coordinator
    /// must first settle or durably preserve all outstanding external obligations.
    /// The empty scheduler retains its configured limit and may be reused.
    pub fn deinit(self: *Scheduler, allocator: Allocator) void {
        for (self.reservations.items) |reservation| allocator.free(reservation.claims);
        self.reservations.deinit(allocator);
        self.reservations = .empty;
        self.used = .{};
    }

    /// Acquire all claims and counted capacity together, or acquire nothing.
    ///
    /// Returns false for conflicts or insufficient capacity, with no allocation.
    /// Duplicate jobs/claims are errors. On allocation failure, existing claims
    /// and usage are unchanged. `claims` is borrowed only for this call; the
    /// successful reservation owns a copy. The caller must journal ownership and
    /// submission intent before performing the corresponding external effect.
    pub fn reserve(
        self: *Scheduler,
        allocator: Allocator,
        job: ids.JobId,
        claims: []const Claim,
        need: Capacity,
    ) (Allocator.Error || Error)!bool {
        if (self.findIndex(job) != null) return error.DuplicateJob;
        try validateClaims(claims);
        if (!self.used.canAdd(need, self.limit)) return false;

        for (self.reservations.items) |active| {
            for (claims) |requested| {
                for (active.claims) |held| {
                    if (requested.conflicts(held)) return false;
                }
            }
        }

        const owned_claims = try allocator.dupe(Claim, claims);
        errdefer allocator.free(owned_claims);
        try self.reservations.append(allocator, .{
            .job = job,
            .claims = owned_claims,
            .need = need,
        });
        // canAdd proved these sums are within their representable limits.
        self.used.cpu += need.cpu;
        self.used.memory_bytes += need.memory_bytes;
        self.used.licenses += need.licenses;
        self.used.jobs += need.jobs;
        return true;
    }

    /// Record cancellation intent without releasing any resource.
    ///
    /// Repeating the request for an active job is idempotent. Sending a backend
    /// cancel command is a separate coordinator intent, outside this module.
    pub fn requestCancel(self: *Scheduler, job: ids.JobId) Error!void {
        const index = self.findIndex(job) orelse return error.UnknownJob;
        self.reservations.items[index].cancel_requested = true;
    }

    /// Release a job after a trusted adapter confirms that its effects settled.
    ///
    /// Completion includes successful execution, settled failure, or acknowledged
    /// cancellation with output finalization. A timeout, a requested cancellation,
    /// or a disconnected transport alone is insufficient authority to call this.
    /// This function performs no backend check; the coordinator supplies that proof.
    /// Repeated completion is UnknownJob and cannot decrement capacity twice.
    pub fn finish(self: *Scheduler, allocator: Allocator, job: ids.JobId) Error!void {
        const index = self.findIndex(job) orelse return error.UnknownJob;
        const reservation = self.reservations.swapRemove(index);
        self.used.cpu -= reservation.need.cpu;
        self.used.memory_bytes -= reservation.need.memory_bytes;
        self.used.licenses -= reservation.need.licenses;
        self.used.jobs -= reservation.need.jobs;
        allocator.free(reservation.claims);
    }

    /// Whether this job currently holds its semantic and counted reservations.
    pub fn isReserved(self: *const Scheduler, job: ids.JobId) bool {
        return self.findIndex(job) != null;
    }

    /// Copy an active reservation's status without exposing reallocatable storage.
    pub fn get(self: *const Scheduler, job: ids.JobId) Error!View {
        const index = self.findIndex(job) orelse return error.UnknownJob;
        const reservation = self.reservations.items[index];
        return .{
            .job = reservation.job,
            .need = reservation.need,
            .cancel_requested = reservation.cancel_requested,
            .claim_count = reservation.claims.len,
        };
    }

    fn findIndex(self: *const Scheduler, job: ids.JobId) ?usize {
        for (self.reservations.items, 0..) |reservation, index| {
            if (reservation.job == job) return index;
        }
        return null;
    }
};

fn validateClaims(claims: []const Claim) Error!void {
    for (claims, 0..) |claim, index| {
        for (claims[index + 1 ..]) |other| {
            if (claim.key.eql(other.key)) return error.DuplicateClaim;
        }
    }
}

fn jobId(value: u64) ids.JobId {
    return @fromBackingInt(value);
}

const test_root: Key = .{ .domain = 1, .object = 42 };
const test_child: Key = .{ .domain = 1, .object = 42, .child = 3 };
const test_other_child: Key = .{ .domain = 1, .object = 42, .child = 4 };
const test_need: Capacity = .{ .cpu = 1, .jobs = 1 };

test "shared readers coexist while parent and child writers conflict" {
    const allocator = std.testing.allocator;
    var scheduler = Scheduler.init(.{ .cpu = 4, .jobs = 4 });
    defer scheduler.deinit(allocator);
    const root_read = [_]Claim{.{ .key = test_root, .access = .shared }};
    const child_read = [_]Claim{.{ .key = test_child, .access = .shared }};
    const child_write = [_]Claim{.{ .key = test_child, .access = .exclusive }};

    try std.testing.expect(try scheduler.reserve(allocator, jobId(1), &root_read, test_need));
    try std.testing.expect(try scheduler.reserve(allocator, jobId(2), &child_read, test_need));
    try std.testing.expect(!try scheduler.reserve(allocator, jobId(3), &child_write, test_need));
    try std.testing.expectEqual(@as(u16, 2), scheduler.used.jobs);
    try std.testing.expect(!scheduler.isReserved(jobId(3)));
}

test "sibling writes can coexist and a parent write excludes both" {
    const allocator = std.testing.allocator;
    var scheduler = Scheduler.init(.{ .cpu = 3, .jobs = 3 });
    defer scheduler.deinit(allocator);
    const first = [_]Claim{.{ .key = test_child, .access = .exclusive }};
    const second = [_]Claim{.{ .key = test_other_child, .access = .exclusive }};
    const parent = [_]Claim{.{ .key = test_root, .access = .exclusive }};

    try std.testing.expect(try scheduler.reserve(allocator, jobId(1), &first, test_need));
    try std.testing.expect(try scheduler.reserve(allocator, jobId(2), &second, test_need));
    try std.testing.expect(!try scheduler.reserve(allocator, jobId(3), &parent, test_need));
}

test "cancellation retains locks until confirmed settlement" {
    const allocator = std.testing.allocator;
    var scheduler = Scheduler.init(.{ .cpu = 2, .jobs = 2 });
    defer scheduler.deinit(allocator);
    const write = [_]Claim{.{ .key = test_root, .access = .exclusive }};

    try std.testing.expect(try scheduler.reserve(allocator, jobId(1), &write, test_need));
    try scheduler.requestCancel(jobId(1));
    try scheduler.requestCancel(jobId(1));
    try std.testing.expect((try scheduler.get(jobId(1))).cancel_requested);
    try std.testing.expect(scheduler.isReserved(jobId(1)));
    try std.testing.expect(!try scheduler.reserve(allocator, jobId(2), &write, test_need));
    try scheduler.finish(allocator, jobId(1));
    try std.testing.expectError(error.UnknownJob, scheduler.finish(allocator, jobId(1)));
    try std.testing.expect(try scheduler.reserve(allocator, jobId(2), &write, test_need));
}

test "capacity exhaustion cannot overflow accounting" {
    const allocator = std.testing.allocator;
    var scheduler = Scheduler.init(.{ .memory_bytes = std.math.maxInt(u64), .jobs = 2 });
    defer scheduler.deinit(allocator);
    try std.testing.expect(try scheduler.reserve(allocator, jobId(1), &.{}, .{
        .memory_bytes = std.math.maxInt(u64),
        .jobs = 1,
    }));
    try std.testing.expect(!try scheduler.reserve(allocator, jobId(2), &.{}, .{
        .memory_bytes = 1,
        .jobs = 1,
    }));
    try std.testing.expectEqual(std.math.maxInt(u64), scheduler.used.memory_bytes);
    try std.testing.expectEqual(@as(u16, 1), scheduler.used.jobs);
}

test "duplicate requests do not double reserve" {
    const allocator = std.testing.allocator;
    var scheduler = Scheduler.init(.{ .cpu = 2, .jobs = 2 });
    defer scheduler.deinit(allocator);
    const read = [_]Claim{.{ .key = test_root, .access = .shared }};
    const repeated = [_]Claim{ read[0], read[0] };

    try std.testing.expect(try scheduler.reserve(allocator, jobId(1), &read, test_need));
    try std.testing.expectError(
        error.DuplicateJob,
        scheduler.reserve(allocator, jobId(1), &read, test_need),
    );
    try std.testing.expectError(
        error.DuplicateClaim,
        scheduler.reserve(allocator, jobId(2), &repeated, test_need),
    );
    try std.testing.expectEqual(@as(u16, 1), scheduler.used.jobs);
}

test "allocation failure preserves previously admitted work" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = failing.allocator();
    var scheduler = Scheduler.init(.{ .cpu = 2, .jobs = 2 });
    defer scheduler.deinit(allocator);
    const read = [_]Claim{.{ .key = test_root, .access = .shared }};

    try std.testing.expect(try scheduler.reserve(allocator, jobId(1), &read, test_need));
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(
        error.OutOfMemory,
        scheduler.reserve(allocator, jobId(2), &read, test_need),
    );
    try std.testing.expect(scheduler.isReserved(jobId(1)));
    try std.testing.expect(!scheduler.isReserved(jobId(2)));
    try std.testing.expectEqual(@as(u16, 1), scheduler.used.jobs);
}

fn exerciseAllocationFailure(allocator: Allocator) !void {
    var scheduler = Scheduler.init(.{ .cpu = 24, .jobs = 24 });
    defer scheduler.deinit(allocator);
    const read = [_]Claim{.{ .key = test_root, .access = .shared }};
    for (1..24) |value| {
        if (!try scheduler.reserve(allocator, jobId(value), &read, test_need)) {
            return error.UnexpectedAdmissionFailure;
        }
    }
}

test "every reservation allocation failure releases owned claims" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseAllocationFailure,
        .{},
    );
}
