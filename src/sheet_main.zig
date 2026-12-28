//! `sheet <plugin|programs|tools|tab> <file.lua>`: the records of a plugin's config file on stdout
//! (`entity/config/sheet.zig`). The build runs it for the pages that hold their programs compiled
//! in.

const std = @import("std");
const sheet = @import("entity/config/sheet.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len != 3) return error.Usage;
    const kind = std.meta.stringToEnum(sheet.Kind, argv[1]) orelse return error.Usage;
    const src = try std.Io.Dir.cwd().readFileAlloc(io, argv[2], a, .limited(sheet.TEXT_MAX));
    const name = std.fs.path.basename(argv[2]);
    switch (try sheet.records(a, kind, name, src, .{})) {
        .ok => |text| try std.Io.File.stdout().writeStreamingAll(io, text),
        .err => |why| {
            std.log.err("{s}", .{why});
            return 1;
        },
    }
    return 0;
}
