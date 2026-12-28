//! The identities of long work. A `JobId` names a job before it is submitted and as long as anyone
//! asks for it; a `Handle` names one use of a table slot, and its generation tells a late result
//! from the slot's next owner. They are 64-bit integers of their own types, so one is never taken
//! for another, and never reused in a run: a counter that runs out is an error, not a wrap.

/// One external job, whose lifetime may exceed the submitting model call.
pub const JobId = enum(u64) { _ };

/// One published design revision in an artifact lineage.
pub const RevisionId = enum(u64) { _ };

/// One immutable verification record in its run's evidence ledger.
pub const EvidenceId = enum(u64) { _ };

/// One named checker contract in the versioned capability/task registry.
pub const CheckId = enum(u64) { _ };

/// Ephemeral reference into a coordinator-owned slot table.
///
/// Rebuild handles during recovery; persist the corresponding durable IDs.
/// Every dereference must validate both fields against the owning table.
pub const Handle = struct {
    /// Index into the owning table; meaningless without that table.
    slot: u32,
    /// Occupancy version, advanced when the table recycles the slot.
    generation: u32,

    /// Compares handle identity only; it does not validate table membership.
    pub fn eql(a: Handle, b: Handle) bool {
        return a.slot == b.slot and a.generation == b.generation;
    }
};
