//! `schemify.api` reads over a fixed `View`, user commands and autocommands, and their negative
//! space.
// tidy: allow-file(line-too-long) the Lua inputs and expected texts are test literals

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;
const Cell = config.view.Cell;
const NONE = &config.view.NONE;

const DUMP =
    \\local api = schemify.api
    \\local function objs(kind)
    \\  local keys = { instance = {"id","x","y","orient","cell","name"},
    \\                 wire = {"id","x1","y1","x2","y2","net"}, label = {"id","x","y","net","text"} }
    \\  local out = {}
    \\  for _, o in ipairs(api.doc_get_objects(nil, kind)) do
    \\    local f = { o.kind }
    \\    for _, k in ipairs(keys[o.kind]) do f[#f + 1] = tostring(o[k]) end
    \\    out[#out + 1] = table.concat(f, ":")
    \\  end
    \\  return table.concat(out, ";")
    \\end
    \\local function dump()
    \\  local i = api.doc_get_info(api.get_current_doc())
    \\  local all = api.doc_get_objects()
    \\  return "docs=" .. table.concat(api.list_docs(), ",")
    \\    .. " cur=" .. tostring(api.get_current_doc())
    \\    .. " sel=" .. table.concat(api.get_selection(), ",")
    \\    .. " info=" .. table.concat({ i.id, i.kind, tostring(i.dirty), i.path, i.cell }, ":")
    \\    .. " objs=" .. objs("instance") .. ";" .. objs("wire") .. ";" .. objs("label")
    \\    .. " n=" .. #all
    \\end
    \\
;

const no_net: i64 = std.math.maxInt(u32);
const docs_rows = [_][]const Cell{
    &.{
        .{ .int = 7 },
        .{ .int = 1 },
        .{ .int = 0 },
        .{ .text = "top.shcomp" },
        .{ .text = "inverter" },
    },
    &.{
        .{ .int = 65543 },
        .{ .int = 2 },
        .{ .int = 1 },
        .{ .text = "tb.shbench" },
        .{ .text = "tb" },
    },
};
const sel_rows = [_][]const Cell{&.{ .{ .int = 7 }, .{ .int = 3 } }};
const inst_rows = [_][]const Cell{&.{
    .{ .int = 7 },
    .{ .int = 3 },
    .{ .int = 100 },
    .{ .int = -200 },
    .{ .int = 2 },
    .{ .text = "nmos" },
    .{ .text = "M1" },
}};
const wire_rows = [_][]const Cell{&.{
    .{ .int = 7 },
    .{ .int = 4 },
    .{ .int = 0 },
    .{ .int = 0 },
    .{ .int = 10 },
    .{ .int = 0 },
    .{ .int = no_net },
}};
const label_rows = [_][]const Cell{&.{
    .{ .int = 7 },
    .{ .int = 5 },
    .{ .int = 10 },
    .{ .int = 0 },
    .{ .int = 2 },
    .{ .text = "out" },
}};

/// Two open documents; the first (id 7) is active, with one instance, wire and label.
const editor: config.View = .{
    .current = 7,
    .docs = .{ .rows = &docs_rows },
    .selection = .{ .rows = &sel_rows },
    .instances = .{ .rows = &inst_rows },
    .wires = .{ .rows = &wire_rows },
    .labels = .{ .rows = &label_rows },
};

fn call(r: *h.Run, f: config.FnId, v: *const config.View) ![]const config.Request {
    const out = r.fresh();
    try r.cfg.call(f, v, r.scratch(), out);
    return out.items;
}

fn fire(r: *h.Run, ev: config.Event, doc: ?i64, v: *const config.View) ![]const config.Request {
    const out = r.fresh();
    const fields: []const config.Field = if (doc) |d| &.{.{ .name = "doc", .value = d }} else &.{};
    try r.cfg.fire(ev, fields, v, r.scratch(), out);
    return out.items;
}

fn command(r: *h.Run, name: []const u8, args: []const u8) !?[]const config.Request {
    const out = r.fresh();
    if (!try r.cfg.runCommand(name, args, NONE, r.scratch(), out)) return null;
    return out.items;
}

test "reads return the snapshot rows" {
    var r = try h.run(
        DUMP ++ "\nschemify.keymap.set('F1', function() schemify.notify(dump()) end)",
    );
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    try h.expectTexts(&.{"docs=7,65543 cur=7 sel=3 info=7:1:false:top.shcomp:inverter " ++
        "objs=instance:3:100:-200:2:nmos:M1;wire:4:0:0:10:0:nil;label:5:10:0:2:out n=3"}, try h.notes(
        r.scratch(),
        try call(&r, 0, &editor),
    ));
    var r2 = try h.run("schemify.keymap.set('F1', function()\n" ++
        "           local i = schemify.api.doc_get_info(65543)\n" ++
        "           schemify.notify(i.cell .. ' ' .. tostring(i.dirty) .. ' ' .. i.kind)\n" ++
        "           schemify.api.doc_get_objects(65543)\n" ++
        "         end)");
    defer r2.deinit();
    const out = try call(&r2, 0, &editor);
    try h.expectTexts(&.{"tb true 2"}, try h.notes(r2.scratch(), out));
    try h.expectTexts(
        &.{
            "init.lua:4: doc_get_objects: document 65543 is not the active one (only " ++
                "its objects are in the snapshot)",
        },
        try h.errors(r2.scratch(), out),
    );
}

fn oneCall(
    body: []const u8,
    v: *const config.View,
    want_err: ?[]const u8,
    want_note: ?[]const u8,
) !void {
    var a = std.heap.ArenaAllocator.init(h.gpa);
    defer a.deinit();
    var r = try h.run(
        try std.fmt.allocPrint(
            a.allocator(),
            "schemify.keymap.set('F1', function() {s} end)",
            .{body},
        ),
    );
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const out = try call(&r, 0, v);
    if (want_err) |e| try h.expectTexts(&.{e}, try h.errors(r.scratch(), out));
    if (want_note) |n| try h.expectTexts(&.{n}, try h.notes(r.scratch(), out));
}

test "reads refuse what the snapshot does not hold" {
    {
        var r = try h.run("schemify.api.list_docs()");
        defer r.deinit();
        try h.expectTexts(
            &.{
                "init.lua:1: schemify.api.list_docs: the editor is readable only " ++
                    "inside a hook, a keymap function or a user command",
            },
            try h.errors(r.scratch(), r.out.items),
        );
    }
    try oneCall(
        "schemify.api.doc_get_info(99)",
        &editor,
        "init.lua:1: doc_get_info: invalid document id 99",
        null,
    );
    try oneCall(
        "schemify.api.doc_get_info('x')",
        &editor,
        "init.lua:1: bad argument #1 to 'doc_get_info' (document id expected, got string)",
        null,
    );
    try oneCall(
        "schemify.api.doc_get_objects(nil, 'pin')",
        &editor,
        "init.lua:1: doc_get_objects: unknown kind `pin` (instance, wire, label)",
        null,
    );
    try oneCall(
        "schemify.api.doc_get_objects()",
        NONE,
        "init.lua:1: doc_get_objects: no document is open",
        null,
    );
    try oneCall("schemify.notify(#schemify.api.list_docs() .. ' ' .. " ++
        "#schemify.api.get_selection() .. ' ' " ++
        ".. tostring(schemify.api.get_current_doc()))", NONE, null, "0 0 nil");
}

test "user commands run with neovim arguments" {
    var r = try h.run("local function show(o) schemify.notify(o.name .. '|' .. o.args .. '|' .. " ++
        "#o.fargs .. '|' \n" ++
        "           .. table.concat(o.fargs, '/')) end\n" ++
        "         schemify.api.create_user_command('Many', show, { nargs = '*', desc " ++
        "= 'any' })\n" ++
        "         schemify.api.create_user_command('One', show, { nargs = 1 })\n" ++
        "         schemify.api.create_user_command('Zero', show)");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    try t.expectEqualDeep(&[_]config.table.UserCommand{
        .{ .name = "Many", .function = 0, .description = "any", .nargs = .any },
        .{ .name = "One", .function = 1, .description = "", .nargs = .one },
        .{ .name = "Zero", .function = 2, .description = "", .nargs = .zero },
    }, r.cfg.table.commands.items);
    const s = r.scratch();
    try h.expectTexts(&.{"Many|a  b|2|a/b"}, try h.notes(s, (try command(&r, "Many", "a  b")).?));
    try h.expectTexts(&.{"One|a b|1|a b"}, try h.notes(s, (try command(&r, "One", "a b")).?));
    try h.expectTexts(&.{"Zero||0|"}, try h.notes(s, (try command(&r, "Zero", "")).?));
    try h.expectTexts(
        &.{"Zero: arguments `x` do not fit its nargs (Zero)"},
        try h.errors(s, (try command(&r, "Zero", "x")).?),
    );
    try h.expectTexts(
        &.{"One: arguments `` do not fit its nargs (One)"},
        try h.errors(s, (try command(&r, "One", "")).?),
    );
    try t.expect(try command(&r, "Nope", "") == null);
}

test "user command names never shadow the command table" {
    for ([_][]const u8{ "core.trust.ok", "edit.undo", "netlist", "Bad.Name", "", "9Lives" }) |bad| {
        var a = std.heap.ArenaAllocator.init(h.gpa);
        defer a.deinit();
        var r = try h.run(
            try std.fmt.allocPrint(
                a.allocator(),
                "schemify.api.create_user_command('{s}', function() end)",
                .{bad},
            ),
        );
        defer r.deinit();
        const e = try h.errors(r.scratch(), r.out.items);
        try t.expectEqual(1, e.len);
        try t.expect(std.mem.indexOf(u8, e[0], "bad name") != null);
        try t.expectEqual(0, r.cfg.table.commands.items.len);
    }
    var r = try h.run("schemify.api.create_user_command('A', function() schemify.notify('first') " ++
        "end)\n" ++
        "         schemify.api.create_user_command('A', function() " ++
        "schemify.notify('second') end)\n" ++
        "         schemify.api.create_user_command('A', function() end, { force = false })");
    defer r.deinit();
    try h.expectTexts(
        &.{"init.lua:3: create_user_command: `A` exists (pass force = true to replace it)"},
        try h.errors(r.scratch(), r.out.items),
    );
    try t.expectEqual(1, r.cfg.table.commands.items.len);
    try h.expectTexts(&.{"second"}, try h.notes(r.scratch(), (try command(&r, "A", "")).?));
    var r1 = try h.run("schemify.api.create_user_command('A', function() end, { bang = true })\n" ++
        "         schemify.api.create_user_command('B', function() end)\n" ++
        "         schemify.api.del_user_command('B')\n" ++
        "         schemify.api.del_user_command('B')");
    defer r1.deinit();
    try h.expectTexts(
        &.{"init.lua:1: create_user_command: unknown option `bang` (desc, nargs, force)"},
        try h.errors(r1.scratch(), r1.out.items),
    );
    var r2 = try h.run("schemify.api.create_user_command('B', function() end)\n" ++
        "         schemify.api.del_user_command('B')\n" ++
        "         schemify.api.del_user_command('B')");
    defer r2.deinit();
    try h.expectTexts(
        &.{"init.lua:3: del_user_command: no user command `B`"},
        try h.errors(r2.scratch(), r2.out.items),
    );
    try t.expect(r1.cfg.table.commands.items.len == 0 and r2.cfg.table.commands.items.len == 0);
}

test "autocommands follow groups patterns and once" {
    var r = try h.run("local g = schemify.api.create_augroup('mine', {})\n" ++
        "         local id = schemify.api.create_autocmd({ 'saved', 'doc_opened' }, { " ++
        "group = g,\n" ++
        "           pattern = { 'inv*', 'buf?' }, desc = 'x',\n" ++
        "           callback = function(ev) schemify.notify(ev.event .. ' ' .. ev.id " ++
        ".. ' ' .. ev.match\n" ++
        "             .. ' ' .. ev.doc) end })\n" ++
        "         schemify.api.create_autocmd('saved', { once = true,\n" ++
        "           callback = function(ev) schemify.notify('once ' .. ev.id) end })\n" ++
        "         schemify.notify('ids ' .. g .. ' ' .. id .. ' ' .. " ++
        "schemify.on('run_done', function() end))");
    defer r.deinit();
    const s = r.scratch();
    try h.expectTexts(&.{"ids 1 1 3"}, try h.notes(s, r.out.items));
    const pat: []const []const u8 = &.{ "inv*", "buf?" };
    try t.expectEqualDeep(&[_]config.table.Hook{
        .{ .id = 1, .event = .saved, .function = 0, .group = 1, .pattern = pat },
        .{ .id = 1, .event = .doc_opened, .function = 0, .group = 1, .pattern = pat },
        .{ .id = 2, .event = .saved, .function = 1, .once = true },
        .{ .id = 3, .event = .run_done, .function = 2 },
    }, r.cfg.table.hooks.items);
    try h.expectTexts(&.{"mine"}, r.cfg.table.groups.items);
    try h.expectTexts(
        &.{ "saved 1 inverter 7", "once 2" },
        try h.notes(s, try fire(&r, .saved, 7, &editor)),
    );
    try h.expectTexts(&.{}, try h.notes(s, try fire(&r, .saved, 65543, &editor)));
    try h.expectTexts(&.{"saved 1 inverter 7"}, try h.notes(s, try fire(&r, .saved, 7, &editor)));
    try t.expectEqual(0, (try fire(&r, .saved, null, NONE)).len);
    var r2 = try h.run("local id = schemify.api.create_autocmd({ 'saved', 'doc_opened' }, {\n" ++
        "           callback = function() schemify.notify('ran') end })\n" ++
        "         schemify.api.del_autocmd(id)\n" ++
        "         schemify.api.del_autocmd(id)");
    defer r2.deinit();
    try h.expectTexts(
        &.{"init.lua:4: del_autocmd: invalid autocommand id 1"},
        try h.errors(r2.scratch(), r2.out.items),
    );
    try t.expectEqual(0, r2.cfg.table.hooks.items.len);
    try t.expectEqual(0, (try fire(&r2, .saved, 7, &editor)).len);
}

test "groups clear and deleted hooks do not run" {
    {
        var r = try h.run("local g = schemify.api.create_augroup('a')\n" ++
            "         schemify.api.create_autocmd('saved', { group = 'a', callback = " ++
            "function() end })\n" ++
            "         schemify.api.create_augroup('a', { clear = false })\n" ++
            "         schemify.api.create_autocmd('saved', { group = g, callback = " ++
            "function() end })\n" ++
            "         schemify.notify(tostring(schemify.api.create_augroup('b')))");
        defer r.deinit();
        try h.expectTexts(&.{"2"}, try h.notes(r.scratch(), r.out.items));
        try t.expectEqual(2, r.cfg.table.hooks.items.len);
    }
    {
        var r = try h.run("schemify.api.create_augroup('a')\n" ++
            "         schemify.api.create_autocmd('saved', { group = 'a', callback = " ++
            "function() end })\n" ++
            "         schemify.api.create_augroup('a')");
        defer r.deinit();
        try t.expectEqual(0, r.cfg.table.hooks.items.len);
    }
    {
        var r = try h.run("local later\n" ++
            "         schemify.on('saved', function() schemify.api.del_autocmd(later) end)\n" ++
            "         later = schemify.on('saved', function() schemify.notify('should " ++
            "not run') end)");
        defer r.deinit();
        try h.expectNoRequests(r.out.items);
        try t.expectEqual(0, (try fire(&r, .saved, 7, &editor)).len);
    }
    var r = try h.run("local cases = {\n" ++
        "           function() schemify.api.create_autocmd('saved', { callback = " ++
        "function() end, buffer = 1 }) end,\n" ++
        "           function() schemify.api.create_autocmd('nope', { callback = " ++
        "function() end }) end,\n" ++
        "           function() schemify.api.create_autocmd('saved', { group = 'none', " ++
        "callback = function() end }) end,\n" ++
        "           function() schemify.api.create_autocmd('saved', {}) end,\n" ++
        "         }\n" ++
        "         for _, f in ipairs(cases) do local _, e = pcall(f); schemify.notify(e) end");
    defer r.deinit();
    try h.expectTexts(&.{
        "init.lua:2: create_autocmd: unknown option `buffer` (callback, group, " ++
            "pattern, once, desc)",
        "init.lua:3: unknown event `nope`",
        "init.lua:4: create_autocmd: no such group (create_augroup first)",
        "init.lua:5: create_autocmd: `callback` must be a function",
    }, try h.notes(r.scratch(), r.out.items));
}
