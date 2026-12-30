//! Imports from Virtuoso, and exports to xschem and Virtuoso, through the editor's frame spine on a
//! real directory, with a stand-in for `schemify-interop` that writes what it was asked.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const files_test = @import("files_test.zig");
const frame = @import("../frame.zig");
const saving = @import("../saving.zig");
const Fix = files_test.Fix;
const gpa = t.allocator;

/// Appends its words to `asked`, and leaves a report of one row beside what it was told to write.
const FAKE =
    \\#!/bin/sh
    \\echo "$*" >> asked
    \\case "$1" in
    \\  virtuoso-pull) echo "schemify-interop: virtuoso-pull: no such library"; exit 1 ;;
    \\  virtuoso-export) printf 'off-grid\ta.shcomp\t2 points\n' > "$5.report.txt"
    \\    echo "wrote it (a.sfyx.report.md)" ;;
    \\esac
    \\
;

fn init(f: *Fix) !void {
    try f.init(null);
    errdefer f.deinit();
    var file = try f.tmp.dir.createFile(t.io, "schemify-interop", .{
        .permissions = .executable_file,
    });
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, FAKE);
    try f.env.put("PATH", f.root);
}

/// Runs `command`, then the pump until the program has ended.
fn through(f: *Fix, command: []const u8, arg: []const u8) !void {
    try f.run(command, arg);
    try t.expect(f.e.saves.pending.transfer != null);
    for (0..2000) |_| {
        try t.io.sleep(.fromMilliseconds(5), .awake);
        try saving.pump(&f.e, t.io, &f.w);
        if (f.e.saves.pending.transfer == null) break;
    }
    try t.expect(f.e.saves.pending.transfer == null);
    _ = try frame.step(&f.e, .{}, 2);
}

fn asked(f: *Fix, words: []const u8) !void {
    const got = try f.read("asked");
    defer gpa.free(got);
    const want = try std.mem.replaceOwned(u8, gpa, words, "@", f.root);
    defer gpa.free(want);
    try t.expectEqualStrings(want, got);
}

test "an export waits for what is not saved, then says what did not cross" {
    var f: Fix = undefined;
    try init(&f);
    defer f.deinit();
    try f.edit(f.h);
    try f.run("file.export_virtuoso", "");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "Save a.shcomp first"));
    try t.expect(f.e.dialogs.open == .none);
    try f.run("file.save", "");
    try through(&f, "file.export_virtuoso", "a.sfyx");
    try t.expectEqualStrings(
        "exported a.sfyx: the report lists what did not cross one to one (1)",
        f.e.status(),
    );
    const report = f.e.session.tabs.textView().?;
    try t.expectEqualStrings("a.sfyx (report)", report.title);
    try asked(&f, "virtuoso-export @ a.shcomp -o @/a.sfyx\ninstall-skill @\n");
}

test "an export to xschem asks before it writes into a folder that holds files" {
    var f: Fix = undefined;
    try init(&f);
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "drawn");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "drawn/mine.sch", .data = "x" });
    try f.run("file.export_xschem", "");
    try f.run("dialog.enter_text.ok", "drawn");
    try t.expect(f.e.dialogs.open == .ask);
    try through(&f, "dialog.ask.no", "");
    try t.expectEqualStrings("exported drawn", f.e.status());
    try asked(&f, "xschem-export @ a.shcomp -o @/drawn\n");
}

test "a library of a server is asked for by its fields, and why it did not come is said" {
    var f: Fix = undefined;
    try init(&f);
    defer f.deinit();
    try f.run("file.pull_virtuoso", "");
    const fields = f.e.dialogs.open.props.fields;
    fields[0].value = "-oProxyCommand=x"; // an option of ssh, not a server
    fields[1].value = "lib";
    try f.run("props.ok", "");
    try t.expect(f.e.dialogs.open == .props);
    try t.expectEqualStrings("-oProxyCommand=x is no name", f.e.status());
    f.e.dialogs.open.props.fields[0].value = "host";
    f.e.dialogs.open.props.fields[2].value = "a, b";
    try through(&f, "props.ok", "");
    try t.expectEqualStrings(
        "lib was not imported: virtuoso-pull: no such library",
        f.e.status(),
    );
    try t.expect(!f.e.saves.project_reload);
    try asked(&f, "virtuoso-pull @ --host host --vlib lib --pins --analoglib --cell a --cell b\n");
}
