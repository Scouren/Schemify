//! # Evidence is scoped, revision-bound, and independent of model prose
//!
//! A checker establishes a property of specific inputs under a specific setup.
//! It does not establish a permanent "verified" flag on a filename. `Target`
//! binds the artifact revision, specification, and environment. `Requirement`
//! binds a checker contract, configuration, and scope. Together they describe
//! the full key a verification record must match before it can satisfy a task.
//!
//! For an IC task, separate requirements might describe geometry rules,
//! connectivity against the intended schematic, and extracted performance at
//! each required corner. The core deliberately does not interpret electrical
//! units or rule decks. A trusted domain adapter creates those requirements and
//! records; model-generated statements cannot create authoritative evidence.
//! Hidden benchmark graders remain outside the live agent's feedback loop.
//!
//! `assess` is a pure, allocation-free completion gate used by the coordinator.
//! It borrows immutable slices, selects the greatest recorded sequence for each
//! exact current requirement, and counts its status. Newer failures supersede
//! earlier passes. Stale records remain useful history but do not satisfy the
//! current target. Duplicate delivery of an identical record is harmless; two
//! different records at the same latest sequence are rejected as ambiguous.
//!
//! The statuses separate a failed design check from missing or inconclusive
//! evidence. A successful process exit or successful report parse is not itself
//! a passed check. Backend adapters must preserve this distinction when they
//! interpret reports. A task with no declared requirements is rejected instead
//! of being vacuously certified; tasks needing no verification must use a
//! different explicit completion policy.
//!
//! The records contain only fixed-size value data. Reports stay in immutable
//! artifact storage. `artifacts.zig` defines their content identity; the journal
//! supplies trustworthy sequence ordering. Sharing these records for reads is
//! safe, but the coordinator exclusively owns any ledger mutation. Complexity
//! is O(requirements² + requirements × records), suitable for a small task
//! contract. Add an index only after measurement, without changing semantics.
//!
//! ## Pre-layout, post-layout, and freshness
//!
//! Pre-layout and post-layout are separate experiment stages. Their measurements
//! may use the same metric names, but a passing schematic gain cannot establish
//! extracted gain. Include stage, view bindings, scenario coverage, and any PEX
//! inputs in the domain contract described by `eda/experiment.zig`. Corner
//! coverage and statistical mismatch/yield are also different requirements.
//!
//! Freshness is equality of relevant inputs, not elapsed wall time. A current
//! failure is fresh evidence of failure; an old pass is historical evidence.
//! `eda/component.zig` tracks the finer pre/post-layout dependency keys used by a
//! component notebook. This core gate deliberately matches the full Target:
//! changing its revision makes prior records ineligible, even if a domain key
//! still permits reusing some raw measurements. A trusted domain adapter must
//! establish and record any reassessment for a new target; never rewrite an old
//! record's provenance or infer freshness from the notebook's displayed text.
//!
//! Threshold changes require a new specification/check assessment, though the
//! underlying waveform may remain reusable when its acquisition inputs match.
//! A new explanatory paragraph or prompt phrasing does not itself change a
//! measured circuit. Changed numerical tolerances, measurement algorithms, bias
//! behavior, or extracted networks do. Neither prompt policy nor an optimizer
//! may turn incomplete required coverage into a passing completion verdict.

const std = @import("std");
const ids = @import("ids.zig");
const artifacts = @import("artifacts.zig");
const Digest = artifacts.Digest;

/// The immutable subject and non-check-specific inputs of verification.
pub const Target = struct {
    /// Exact design publication, including its transitive artifact manifest.
    revision: artifacts.Revision,
    /// Task specification and permitted transformation-space identity.
    specification: Digest,
    /// Technology, libraries, toolchain, and other shared verification inputs.
    environment: Digest,

    /// Matches every input here; no check can silently ignore a changed input.
    pub fn eql(a: Target, b: Target) bool {
        return a.revision.eql(b.revision) and
            a.specification.eql(b.specification) and
            a.environment.eql(b.environment);
    }
};

/// One required property of a target, declared by the trusted task package.
pub const Requirement = struct {
    /// Named, versioned checker contract in the task/capability registry.
    check: ids.CheckId,
    /// Checker version, settings, reference inputs, tolerances, and seed.
    config: Digest,
    /// Relevant region, corner, object set, or other coverage definition.
    scope: Digest,

    /// Equality requires the same checker, setup, and coverage.
    pub fn eql(a: Requirement, b: Requirement) bool {
        return a.check == b.check and a.config.eql(b.config) and a.scope.eql(b.scope);
    }
};

/// Meaning of a parsed check outcome, separate from process/job completion.
pub const Status = enum {
    /// The declared property holds for the complete declared scope.
    passed,
    /// The checker completed and found an unmet required property.
    failed,
    /// The available observations cannot establish pass or failure.
    inconclusive,
    /// The required checking capability or input was unavailable.
    unavailable,
    /// Execution or parsing failed, so the design property is not established.
    tool_error,
};

/// Immutable, provenance-bearing check result produced by a trusted adapter.
pub const Record = struct {
    /// Ledger identity; identical redelivery retains this identity.
    id: ids.EvidenceId,
    /// Journal ordering assigned by the coordinator, never a wall-clock guess.
    sequence: u64,
    /// Exact artifact/specification/environment inputs examined.
    target: Target,
    /// Exact checker configuration and scope examined.
    requirement: Requirement,
    /// Parsed domain outcome, not merely a successful tool exit code.
    status: Status,
    /// Digest of the complete report, including details omitted from context.
    report: Digest,
};

/// Aggregate coverage of the task's required checks against one current target.
pub const Assessment = struct {
    /// Number of distinct requirements declared by the task.
    required: usize,
    /// Requirements whose latest matching record explicitly passed.
    passed: usize,
    /// Requirements whose latest matching record explicitly failed.
    failed: usize,
    /// Requirements with no record for the current complete input key.
    missing: usize,
    /// Requirements with inconclusive, unavailable, or tool-error outcomes.
    inconclusive: usize,
    /// True only when every required check explicitly passed.
    complete: bool,
};

/// Contract/ledger errors; no partially trusted assessment is returned.
pub const AssessError = error{
    /// This completion policy requires at least one explicit requirement.
    NoRequirements,
    /// The same checker/configuration/scope was declared more than once.
    DuplicateRequirement,
    /// Different latest records claim the same authoritative journal sequence.
    AmbiguousEvidence,
};

/// Evaluates current evidence without allocating or changing the ledger.
///
/// `requirements` and `records` are borrowed until return. Their order does not
/// change the result. Sequence numbers must come from the authoritative journal;
/// the caller must not let a model select a sequence or write ledger records.
/// Missing and non-passing evidence returns an incomplete assessment, whereas
/// invalid contracts or ambiguous latest records return an error.
pub fn assess(
    target: Target,
    requirements: []const Requirement,
    records: []const Record,
) AssessError!Assessment {
    if (requirements.len == 0) return error.NoRequirements;
    for (requirements, 0..) |requirement, i| {
        for (requirements[0..i]) |earlier| {
            if (requirement.eql(earlier)) return error.DuplicateRequirement;
        }
    }

    var result: Assessment = .{
        .required = requirements.len,
        .passed = 0,
        .failed = 0,
        .missing = 0,
        .inconclusive = 0,
        .complete = false,
    };
    for (requirements) |requirement| {
        const latest = try latestMatching(target, requirement, records);
        if (latest) |record| {
            switch (record.status) {
                .passed => result.passed += 1,
                .failed => result.failed += 1,
                .inconclusive, .unavailable, .tool_error => result.inconclusive += 1,
            }
        } else {
            result.missing += 1;
        }
    }
    result.complete = result.passed == result.required;
    return result;
}

fn latestMatching(
    target: Target,
    requirement: Requirement,
    records: []const Record,
) AssessError!?Record {
    var latest: ?Record = null;
    for (records) |record| {
        if (!record.target.eql(target) or !record.requirement.eql(requirement)) continue;
        if (latest == null or record.sequence > latest.?.sequence) latest = record;
    }
    // Check ambiguity only at the greatest sequence. Rejecting an earlier tie
    // while scanning would make the answer depend on input-array order.
    if (latest) |selected| {
        for (records) |record| {
            if (record.sequence != selected.sequence) continue;
            if (!record.target.eql(target) or !record.requirement.eql(requirement)) continue;
            if (!sameRecord(record, selected)) return error.AmbiguousEvidence;
        }
    }
    return latest;
}

fn sameRecord(a: Record, b: Record) bool {
    return a.id == b.id and a.sequence == b.sequence and a.target.eql(b.target) and
        a.requirement.eql(b.requirement) and a.status == b.status and a.report.eql(b.report);
}

fn fixtureTarget() Target {
    return .{
        .revision = .{ .id = @fromBackingInt(7), .manifest = Digest.hash("design R7") },
        .specification = Digest.hash("specification"),
        .environment = Digest.hash("technology and tool versions"),
    };
}

fn fixtureRequirement() Requirement {
    return .{
        .check = @fromBackingInt(1),
        .config = Digest.hash("checker settings"),
        .scope = Digest.hash("all required conditions"),
    };
}

fn fixtureRecord(status: Status, sequence: u64) Record {
    return .{
        .id = @fromBackingInt(sequence),
        .sequence = sequence,
        .target = fixtureTarget(),
        .requirement = fixtureRequirement(),
        .status = status,
        .report = Digest.hash("complete checker report"),
    };
}

test "a current pass satisfies exactly its requirement" {
    const requirements = [_]Requirement{fixtureRequirement()};
    const records = [_]Record{fixtureRecord(.passed, 1)};
    const result = try assess(fixtureTarget(), &requirements, &records);
    try std.testing.expect(result.complete);
    try std.testing.expectEqual(@as(usize, 1), result.passed);
}

test "new revision or changed transitive inputs invalidate prior evidence" {
    const requirements = [_]Requirement{fixtureRequirement()};
    const records = [_]Record{fixtureRecord(.passed, 1)};
    var target = fixtureTarget();
    target.revision.id = @fromBackingInt(8);
    try std.testing.expectEqual(
        @as(usize, 1),
        (try assess(target, &requirements, &records)).missing,
    );

    target = fixtureTarget();
    target.revision.manifest = Digest.hash("referenced cell changed");
    try std.testing.expect(!(try assess(target, &requirements, &records)).complete);
    target = fixtureTarget();
    target.environment = Digest.hash("new rule deck");
    try std.testing.expect(!(try assess(target, &requirements, &records)).complete);
    target = fixtureTarget();
    target.specification = Digest.hash("stricter requirement");
    try std.testing.expect(!(try assess(target, &requirements, &records)).complete);
}

test "setup and coverage changes require new checks" {
    var requirements = [_]Requirement{fixtureRequirement()};
    const records = [_]Record{fixtureRecord(.passed, 1)};
    requirements[0].config = Digest.hash("different seed or tolerance");
    try std.testing.expect(!(try assess(fixtureTarget(), &requirements, &records)).complete);
    requirements[0] = fixtureRequirement();
    requirements[0].scope = Digest.hash("additional operating corner");
    try std.testing.expect(!(try assess(fixtureTarget(), &requirements, &records)).complete);
}

test "latest failure supersedes pass regardless of arrival order" {
    const requirements = [_]Requirement{fixtureRequirement()};
    const records = [_]Record{ fixtureRecord(.failed, 2), fixtureRecord(.passed, 1) };
    const result = try assess(fixtureTarget(), &requirements, &records);
    try std.testing.expect(!result.complete);
    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expectEqual(@as(usize, 0), result.passed);
}

test "missing and non-passing outcomes never certify completion" {
    const requirements = [_]Requirement{fixtureRequirement()};
    const missing = try assess(fixtureTarget(), &requirements, &.{});
    try std.testing.expectEqual(@as(usize, 1), missing.missing);
    try std.testing.expect(!missing.complete);
    for ([_]Status{ .failed, .inconclusive, .unavailable, .tool_error }) |status| {
        const records = [_]Record{fixtureRecord(status, 1)};
        const result = try assess(fixtureTarget(), &requirements, &records);
        try std.testing.expect(!result.complete);
        try std.testing.expectEqual(@as(usize, 0), result.passed);
    }
}

test "empty and duplicate contracts are errors" {
    try std.testing.expectError(error.NoRequirements, assess(fixtureTarget(), &.{}, &.{}));
    const duplicate = [_]Requirement{ fixtureRequirement(), fixtureRequirement() };
    try std.testing.expectError(
        error.DuplicateRequirement,
        assess(fixtureTarget(), &duplicate, &.{}),
    );
}

test "same checker can require different scopes" {
    var requirements = [_]Requirement{ fixtureRequirement(), fixtureRequirement() };
    requirements[1].scope = Digest.hash("different corner");
    const records = [_]Record{fixtureRecord(.passed, 1)};
    const result = try assess(fixtureTarget(), &requirements, &records);
    try std.testing.expectEqual(@as(usize, 1), result.passed);
    try std.testing.expectEqual(@as(usize, 1), result.missing);
    try std.testing.expect(!result.complete);
}

test "identical redelivery is idempotent but conflicting latest records fail" {
    const requirements = [_]Requirement{fixtureRequirement()};
    var records = [_]Record{ fixtureRecord(.passed, 3), fixtureRecord(.passed, 3) };
    try std.testing.expect((try assess(fixtureTarget(), &requirements, &records)).complete);
    records[1].status = .failed;
    try std.testing.expectError(
        error.AmbiguousEvidence,
        assess(fixtureTarget(), &requirements, &records),
    );
}

test "an earlier tie cannot make latest selection depend on array order" {
    const requirements = [_]Requirement{fixtureRequirement()};
    const records = [_]Record{
        fixtureRecord(.passed, 1),
        fixtureRecord(.failed, 1),
        fixtureRecord(.passed, 2),
    };
    try std.testing.expect((try assess(fixtureTarget(), &requirements, &records)).complete);
}
