-- The `schemify` API surface (config spec §3), compiled once per state before the sandbox
-- strips `debug`: it keeps `debug.getinfo` as a private upvalue, so errors and notes name the
-- calling line the way `luaL_error` does in C Lua. `raw` holds the host (Zig) functions; each
-- returns nil (or its value) on success and an error string on failure, and the wrappers
-- below raise that error at the caller (`error(msg, 2)`). Nothing here is reachable by the
-- config except through the globals it sets.
local raw, getinfo = ...
-- One change from main: `pcall_native` is `raw.pcall`, which keeps a budget trip uncatchable
-- and turns a memory error into main's text (C Lua's own `pcall` catches both).
local error, setmetatable, select, type, pcall_native, tostring =
  error, setmetatable, select, type, raw.pcall, tostring
local concat = table.concat

-- `file:line: ` of the code that called the API function (stack level 3: here = 1, the
-- wrapper = 2).
local function where()
  local i = getinfo(3, "Sl")
  if i and i.currentline and i.currentline > 0 then
    return i.short_src .. ":" .. i.currentline .. ": "
  end
  return ""
end

local function check(err)
  if err then error(err, 3) end
end

local schemify = {}
schemify.opt = setmetatable({}, {
  __index = function(_, k)
    local v, err = raw.get_opt(k)
    if err then error(err, 2) end
    return v
  end,
  __newindex = function(_, k, v)
    local err = raw.set_opt(k, v)
    if err then error(err, 2) end
  end,
})
schemify.keymap = {
  set = function(chord, target, opts) check(raw.keymap_set(chord, target, opts)) end,
  del = function(chord, opts) check(raw.keymap_del(chord, opts)) end,
}
schemify.layout = {
  define = function(name, spec) check(raw.layout_define(name, spec)) end,
}
schemify.cmd = function(name, args) check(raw.cmd(name, args)) end
-- `v`, or the error raised at the API function's caller.
local function value(v, err)
  if err then error(err, 3) end
  return v
end
schemify.on = function(event, f) return (value(raw.on(event, f))) end

-- Editor reads (config spec §3.1): `raw.view` exists only while a hook, a keymap function or
-- a user command runs, lent the editor's snapshot for that call.
local function read(what, ...)
  local view = raw.view
  if not view then
    error("schemify.api." .. what .. ": the editor is readable only inside a hook, a keymap "
      .. "function or a user command", 3)
  end
  local v, err = view(what, ...)
  if err then error(err, 3) end
  return v
end
schemify.api = {
  list_docs = function() return (read("list_docs")) end,
  get_current_doc = function() return (read("get_current_doc")) end,
  get_selection = function() return (read("get_selection")) end,
  doc_get_info = function(doc) return (read("doc_get_info", doc)) end,
  doc_get_objects = function(doc, kind) return (read("doc_get_objects", doc, kind)) end,
  create_user_command = function(name, f, opts)
    return (value(raw.create_user_command(name, f, opts)))
  end,
  del_user_command = function(name) return (value(raw.del_user_command(name))) end,
  create_augroup = function(name, opts) return (value(raw.create_augroup(name, opts))) end,
  create_autocmd = function(event, opts) return (value(raw.create_autocmd(event, opts))) end,
  del_autocmd = function(id) return (value(raw.del_autocmd(id))) end,
}
schemify.sim = function(name, spec) check(raw.sim(name, spec)) end
schemify.pdk_root = function(roots) check(raw.pdk_root(roots)) end
schemify.tool = function(name, spec) check(raw.tool(name, spec)) end
schemify.step = function(check_, spec) check(raw.step(check_, spec)) end
schemify.notify = function(msg, level) check(raw.notify(msg, level)) end
schemify.pack = {
  add = function(specs) check(raw.pack_add(where(), specs)) end,
}

-- `print(...)`: an info notification (a config has no stdout).
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
  check(raw.notify(concat(parts, "\t")))
end

pcall = raw.pcall
xpcall = raw.xpcall

-- `require "a.b"`: `<root>/lua/a/b.lua` or `<root>/lua/a/b/init.lua`, once; a cycle fails
-- instead of recursing.
local loaded, loading = {}, {}
require = function(name)
  local v = loaded[name]
  if v == loading then error("loop requiring `" .. tostring(name) .. "`", 2) end
  if v ~= nil then return v end
  local chunk, err = raw.find_module(name)
  if not chunk then error(err, 2) end
  loaded[name] = loading
  -- The native pcall re-raises a tripped budget or memory cap: they stay uncatchable here.
  local ok, res = pcall_native(chunk, name)
  if not ok then
    loaded[name] = nil
    error(res, 0)
  end
  if res == nil then res = true end
  loaded[name] = res
  return res
end

_G.schemify = schemify
