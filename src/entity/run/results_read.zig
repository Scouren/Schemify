//! The results-file reader: `read`, and the state under it: header, column records, then one job
//! record at a time, flushed into the tables when the next starts. Errors are `line {n}: …` texts
//! in the scratch arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const expr = @import("../expr/expr.zig");
const text = @import("../text/text.zig");
const limits = @import("limits.zig");
const plan_mod = @import("plan.zig");
const jobs_mod = @import("jobs.zig");
const results_mod = @import("results.zig");

const Jobs = jobs_mod.Jobs;
const State = jobs_mod.State;
const Results = results_mod.Results;
const Err = Allocator.Error!?[]const u8;

const Field = struct { line: usize, values: []const []const u8 };

const Record = struct {
    state: State,
    config: ?[]const u8 = null,
    corner: ?[]const u8 = null,
    sample: u32 = limits.NO_SAMPLE,
    seed: u32 = 0,
    sets: std.ArrayList(plan_mod.Assignment) = .empty,
    fields: std.ArrayList(Field) = .empty,
};

/// What `read` returns: the tables, or the refusal text (`line {n}: …`, in `a`).
pub const Read = union(enum) { ok: struct { jobs: Jobs, results: Results }, err: []const u8 };

/// Reads a results file into fresh tables (`gpa`-owned). `a` is scratch for the reader.
pub fn read(gpa: Allocator, a: Allocator, src: []const u8) !Read {
    assert(src.len < 1 << 40);
    var it = std.mem.splitScalar(u8, src, '\n');
    const first = trimCr(it.first());
    if (!std.mem.eql(
        u8,
        first,
        "schemify 1 results",
    )) return .{ .err = try bad(a, 0, "not a results file") };
    var st: ReadState = .{ .gpa = gpa, .a = a };
    errdefer st.deinit();
    var n: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        const line = trimCr(raw);
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) continue;
        if (try st.line(n, line)) |e| {
            st.deinit();
            return .{ .err = e };
        }
    }
    if (try st.finish()) |e| {
        st.deinit();
        return .{ .err = e };
    }
    assert(st.results.?.rows == st.jobs.?.len());
    return .{ .ok = .{ .jobs = st.jobs.?, .results = st.results.? } };
}

fn trimCr(l: []const u8) []const u8 {
    assert(l.len < 1 << 40);
    assert(l.len == 0 or l.len < std.math.maxInt(usize));
    return if (l.len > 0 and l[l.len - 1] == '\r') l[0 .. l.len - 1] else l;
}

/// `line {n+1}: why` in `a`.
fn bad(a: Allocator, n: usize, why: []const u8) Allocator.Error![]const u8 {
    assert(n < std.math.maxInt(usize));
    assert(why.len > 0);
    return std.fmt.allocPrint(a, "line {d}: {s}", .{ n + 1, why });
}

/// The reader between lines.
pub const ReadState = struct {
    gpa: Allocator,
    a: Allocator,
    design: results_mod.Digest = @splat(0),
    outputs: std.ArrayList([]const u8) = .empty,
    specs: std.ArrayList(u16) = .empty,
    vars: std.ArrayList([]const u8) = .empty,
    header: bool = true,
    jobs: ?Jobs = null,
    results: ?Results = null,
    current: ?Record = null,

    /// Frees the tables (when not handed out).
    pub fn deinit(st: *ReadState) void {
        assert(st.vars.items.len <= limits.TABLE_MAX * 16);
        assert(st.outputs.items.len <= limits.TABLE_MAX * 16);
        if (st.jobs) |*j| j.deinit(st.gpa);
        if (st.results) |*r| r.deinit(st.gpa);
        st.jobs = null;
        st.results = null;
    }

    /// Reads one non-blank line `n` (0-based); an error text or null.
    pub fn line(st: *ReadState, n: usize, l: []const u8) Err {
        assert(n > 0);
        assert(l.len > 0);
        const f = (try split(st.a, l)) orelse return try bad(st.a, n, "malformed value");
        if (l[0] == ' ' and st.header) return st.designLine(n, f);
        if (l[0] == ' ') {
            const rec = if (st.current) |*c| c else return try bad(
                st.a,
                n,
                "attribute outside a job",
            );
            return st.attr(rec, n, f);
        }
        st.header = false;
        const k = f[0];
        if (f.len == 2 and st.jobs == null) {
            if (eq(k, "output")) return st.push(&st.outputs, f[1]);
            if (eq(k, "var")) return st.push(&st.vars, f[1]);
            if (eq(k, "spec")) {
                const o = Results.find(st.outputs.items, f[1]) orelse return try bad(
                    st.a,
                    n,
                    "spec of no output",
                );
                try st.specs.append(st.a, @intCast(o));
                return null;
            }
        }
        if (!(eq(k, "job") and f.len == 3)) return try bad(st.a, n, "unexpected record");
        try st.table();
        if (try st.flush()) |e| return e;
        const want = st.jobs.?.len();
        const got = text.int.parse(u32, f[1], 10) catch (want +% 1);
        if (got != want) return try bad(st.a, n, "jobs must be numbered 0, 1, 2, …");
        const state = State.parse(f[2]) orelse return try bad(st.a, n, "unknown state");
        st.current = .{ .state = state };
        return null;
    }

    fn push(st: *ReadState, list: *std.ArrayList([]const u8), name: []const u8) Err {
        assert(list.items.len < limits.TABLE_MAX * 16);
        try list.append(st.a, name);
        assert(list.items.len > 0);
        return null;
    }

    fn designLine(st: *ReadState, n: usize, f: []const []const u8) Err {
        assert(n > 0);
        assert(f.len > 0);
        if (f.len != 2 or !eq(f[0], "design") or f[1].len != 64)
            return try bad(st.a, n, "expected `design <64 hex digits>`");
        _ = std.fmt.hexToBytes(&st.design, f[1]) catch return try bad(st.a, n, "bad hex");
        for (f[1]) |c| if (c == '+' or c == '-') return try bad(st.a, n, "bad hex");
        return null;
    }

    fn table(st: *ReadState) Allocator.Error!void {
        assert((st.jobs == null) == (st.results == null));
        if (st.jobs != null) return;
        var r = try Results.fromColumns(
            st.gpa,
            st.design,
            st.outputs.items.len,
            st.specs.items.len,
            st.vars.items.len,
        );
        const a = r.arena.allocator();
        for (st.outputs.items, r.outputs) |x, *o| o.* = try a.dupe(u8, x);
        for (st.vars.items, r.vars) |x, *o| o.* = try a.dupe(u8, x);
        @memcpy(r.specs, st.specs.items);
        st.results = r;
        st.jobs = Jobs.init(st.gpa);
        assert(st.results.?.rows == 0);
    }

    /// Flushes the last record and makes the tables exist; an error text or null.
    pub fn finish(st: *ReadState) Err {
        assert(st.specs.items.len <= limits.TABLE_MAX * 16);
        try st.table();
        if (try st.flush()) |e| return e;
        assert(st.results.?.rows == st.jobs.?.len());
        return null;
    }

    fn attr(st: *ReadState, rec: *Record, n: usize, f: []const []const u8) Err {
        assert(n > 0);
        assert(f.len > 0);
        const k = f[0];
        if (f.len == 2 and eq(k, "config")) {
            rec.config = f[1];
        } else if (f.len == 2 and eq(k, "corner")) {
            rec.corner = f[1];
        } else if (f.len == 2 and eq(k, "sample")) {
            rec.sample = text.int.parse(u32, f[1], 10) catch return try bad(
                st.a,
                n,
                "bad sample",
            );
        } else if (f.len == 2 and eq(k, "seed")) {
            const s = text.int.parse(u32, f[1], 10) catch 0;
            if (s == 0) return try bad(st.a, n, "bad seed");
            rec.seed = s;
        } else if (f.len == 3 and eq(k, "set")) {
            try rec.sets.append(st.a, .{ .name = f[1], .value = f[2] });
        } else try rec.fields.append(st.a, .{ .line = n, .values = f });
        return null;
    }

    fn flush(st: *ReadState) Err {
        const rec = st.current orelse return null;
        st.current = null;
        const jobs = &st.jobs.?;
        const r = &st.results.?;
        assert(r.rows == jobs.len());
        var pe: plan_mod.PlanError = .{};
        const j = jobs.pushRow(st.gpa, .{
            .config = rec.config,
            .corner = rec.corner,
            .sample = rec.sample,
            .seed = rec.seed,
            .assigns = rec.sets.items,
        }, &pe) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Plan => return try std.fmt.allocPrint(
                st.a,
                "{s}: {s}",
                .{ pe.record, pe.detail },
            ),
        };
        try r.ensure(st.gpa, j);
        for (rec.fields.items) |fl| if (try st.field(r, j, fl)) |e| return e;
        try jobs.setState(st.gpa, j, rec.state);
        assert(r.rows == jobs.len());
        return null;
    }

    fn field(st: *ReadState, r: *Results, j: u32, fl: Field) Err {
        const f = fl.values;
        const n = fl.line;
        assert(f.len > 0);
        assert(j < r.rows);
        if (f.len != 3) return try bad(st.a, n, "unexpected attribute");
        const k = f[0];
        if (eq(k, "var") or eq(k, "value")) {
            const names = if (eq(k, "var")) r.vars else r.outputs;
            const i = Results.find(names, f[1]) orelse return try st.unknownName(n, f[1]);
            var d = expr.Diag.init(st.a);
            const x = expr.num_text.parseNumDiag(f[2], &d) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Expr => return try bad(st.a, n, try std.fmt.allocPrint(st.a, "{f}", .{d})),
            };
            if (eq(k, "var")) r.setVar(j, i, x) else r.setValue(j, i, x);
        } else if (eq(k, "pass")) {
            const o = Results.find(r.outputs, f[1]) orelse return try st.unknownName(n, f[1]);
            const s = std.mem.indexOfScalar(
                u16,
                r.specs,
                @intCast(o),
            ) orelse return try bad(st.a, n, "no such spec");
            const p: results_mod.Pass = if (eq(
                f[2],
                "pass",
            )) .pass else if (eq(f[2], "fail")) .fail else return try bad(
                st.a,
                n,
                "expected pass|fail",
            );
            r.setPass(j, s, p);
        } else if (eq(k, "error")) {
            const o: u16 = if (eq(f[1], "-")) limits.JOB_LEVEL else @intCast(Results.find(
                r.outputs,
                f[1],
            ) orelse return try st.unknownName(n, f[1]));
            try r.addError(st.gpa, j, o, f[2]);
        } else return try bad(st.a, n, "unexpected attribute");
        return null;
    }

    fn unknownName(st: *ReadState, n: usize, x: []const u8) Allocator.Error![]const u8 {
        assert(x.len < 1 << 32);
        assert(n < std.math.maxInt(usize));
        return bad(st.a, n, try std.fmt.allocPrint(st.a, "unknown name `{s}`", .{x}));
    }
};

fn eq(x: []const u8, y: []const u8) bool {
    assert(x.len < 1 << 32);
    assert(y.len < 1 << 32);
    return std.mem.eql(u8, x, y);
}

/// The values of a line, or null when one does not lex (or there are none).
pub fn split(a: Allocator, l: []const u8) Allocator.Error!?[]const []const u8 {
    assert(l.len < 1 << 32);
    assert(std.mem.indexOfScalar(u8, l, '\n') == null);
    var it = abi.text.values(l);
    var out: std.ArrayList([]const u8) = .empty;
    // Bounded by the line: each pass consumes one value or ends.
    while (true) {
        const got = it.next(a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => return null,
        };
        const v = got orelse break;
        try out.append(a, v.bytes);
    }
    if (out.items.len == 0) return null;
    return out.items;
}

test "values quote and split back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const vals = [_][]const u8{
        "a",
        "(1k)+(50)*(-0.5)",
        "two words",
        "q\"b\\s",
        "#x",
        "|y",
        "tab\there",
        "nl\n",
        "\x07",
    };
    var line: std.ArrayList(u8) = .empty;
    for (vals) |v| {
        try abi.text.pushValue(&line, a, v);
        try line.append(a, ' ');
    }
    const back = (try split(a, line.items)).?;
    try std.testing.expectEqual(vals.len, back.len);
    for (vals, back) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expect(try split(a, "\"open") == null);
    try std.testing.expect(try split(a, "\"bad \\q\"") == null);
    try std.testing.expect(try split(a, "#x") == null);
    try std.testing.expect(try split(a, "a |x") == null);
}
