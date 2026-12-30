-- A plugin's config file (`return { ... }`, see sheet.zig) as the record text the app reads. The
-- file runs in the config's sandbox: plain Lua, no files, no programs, a limit on time and memory.
-- `KIND` is what the file is, `HAVE` the config files beside a plugin.lua. Every key is checked:
-- a misspelled one is an error that names it.
---@diagnostic disable: undefined-global
local out = {}
local function put(s) out[#out + 1] = s end
local function fail(where, what) error(FILE .. ": " .. where .. ": " .. what, 0) end

-- A text over several lines ([[ ... ]]) is one line, its breaks and indents single spaces.
local function line(v) return (v:gsub("%s*\n%s*", " "):gsub("^%s+", ""):gsub("%s+$", "")) end

-- One value as a word of a record line: bare when it is plain, else quoted with escapes.
local function word(v, where)
  if type(v) == "boolean" then return v and "yes" or "no" end
  if type(v) == "number" then return ("%.15g"):format(v) end
  if type(v) ~= "string" then fail(where, "a " .. type(v) .. ", expected a text or a number") end
  v = line(v)
  if v:find("^[%w_./{-][%w_./:+*{}=%%?&~,-]*$") then return v end
  if v:find("%c") then fail(where, "a control character") end
  return '"' .. v:gsub('[\\"]', "\\%0") .. '"'
end

-- A value or a list of them, as words.
local function words(v, where)
  if type(v) ~= "table" then return word(v, where) end
  if #v == 0 then fail(where, "an empty list") end
  local w = {}
  for i, x in ipairs(v) do w[i] = word(x, where) end
  return table.concat(w, " ")
end

-- The keys of `t` that are texts, in an order that never changes.
local function keys(t, where)
  local k = {}
  for x in pairs(t) do
    if type(x) == "string" then k[#k + 1] = x
    elseif math.type(x) ~= "integer" or x < 1 or x > #t then fail(where, "a key that is no name") end
  end
  table.sort(k)
  return k
end

-- Refuses a key of `t` that is not among `known`.
local function only(t, known, where)
  for _, k in ipairs(keys(t, where)) do
    if not known[k] then fail(where, "unknown key `" .. k .. "`") end
  end
end

-- The table `t[key]` ({} without one); with `of`, a list of tables.
local function list(t, key, where, of)
  local v = t[key]
  if v == nil then return {} end
  local at = (where and where .. "." or "") .. key
  if type(v) ~= "table" then fail(at, "a " .. type(v) .. ", expected a table") end
  for i, x in ipairs(of and v or {}) do
    if type(x) ~= "table" then fail(at .. "[" .. i .. "]", "a " .. type(x) .. ", expected a table") end
  end
  return v
end

local function set(s)
  local r = {}
  for w in s:gmatch("%S+") do r[w] = true end
  return r
end

local function name(v, key, where)
  if type(v) ~= "string" or not v:find("^[%w_.-]+$") then
    fail(where, "`" .. key .. "` is a name of letters, digits, `_`, `.` and `-`")
  end
  return v
end

local kinds = {}

function kinds.plugin(t)
  local w = "plugin"
  only(t, set "name module prefix version tab child events grants python theme fuel", w)
  put("schemify 1 project")
  if t.theme then
    if t.theme ~= "dark" and t.theme ~= "light" then fail(w, "`theme` is \"dark\" or \"light\"") end
    if not HAVE.theme and not HAVE.themes then
      fail(w, "`theme` is the kind of config/theme.lua, or of those in config/themes/: neither is there")
    end
    put("theme " .. name(t.name, "name", w) .. " " .. t.theme .. " path " ..
      (HAVE.theme and "config/theme.lua" or "config/themes"))
    return
  end
  put("plugin " .. name(t.name, "name", w) .. (t.module and " path " .. word(t.module, w) or ""))
  for _, k in ipairs { "prefix", "version", "python", "child", "fuel" } do
    if t[k] then put("  " .. k .. " " .. words(t[k], w .. "." .. k)) end
  end
  if HAVE.tools then put "  tools config/tools.lua" end
  if HAVE.skill then put "  skill config/skill.md" end
  if HAVE.programs then put "  programs config/programs.lua" end
  if t.tab and not HAVE.tab then fail(w, "`tab` is the title of config/tab.lua, which is not there") end
  if t.tab then put('  tab "' .. t.tab .. '" config/tab.lua') end
  for _, e in ipairs(list(t, "events", w)) do put("  event " .. word(e, w .. ".events")) end
  for _, g in ipairs(list(t, "grants", w)) do put("  grant " .. word(g, w .. ".grants")) end
end

-- A text as a block of `| ` lines under `key`.
local function block(key, v, where)
  if type(v) ~= "string" then fail(where, "`" .. key .. "` is missing") end
  put("  " .. key)
  for l in (v:gsub("^\n", ""):gsub("%s+$", "") .. "\n"):gmatch("(.-)\n") do
    put("    | " .. l:gsub("^%s+", ""))
  end
end

-- The one of `path`, `git`, `url` and `map` that `l` has.
local SOURCES = { { "path" }, { "git", "rev" }, { "url", "sha256" }, { "map" } }

function kinds.project(t)
  only(t, set "root init place libs set", "project")
  put "schemify 1 project"
  for _, k in ipairs { "root", "init" } do
    if t[k] then put("  " .. k .. " " .. word(t[k], k)) end
  end
  for i, p in ipairs(list(t, "place", nil, true)) do put("  place " .. words(p, "place[" .. i .. "]")) end
  for i, l in ipairs(list(t, "libs", nil, true)) do
    local w = "libs[" .. i .. "] " .. tostring(l.name or "")
    only(l, set "name path git rev url sha256 map subdir", w)
    local got
    for _, s in ipairs(SOURCES) do
      if l[s[1]] then
        if got then fail(w, "`" .. got[1] .. "` and `" .. s[1] .. "`: it comes from one place") end
        got = s
      end
    end
    if not got then fail(w, "it needs a `path`, a `git` and `rev`, a `url` and `sha256`, or a `map`") end
    if got[2] and not l[got[2]] then fail(w, "`" .. got[1] .. "` needs `" .. got[2] .. "`") end
    put("lib " .. word(l.name or "", w) .. " " .. got[1] .. " " .. word(l[got[1]], w) ..
      (got[2] and " " .. word(l[got[2]], w) or ""))
    if l.subdir then put("  subdir " .. word(l.subdir, w)) end
  end
  for _, k in ipairs(keys(list(t, "set"), "set")) do
    local v = t.set[k]
    put("set " .. name(k, "set", "set") .. " " .. word(type(v) == "boolean" and tostring(v) or v, "set." .. k))
  end
end

local PROGRAM = set [[ id title group summary about publisher license color chips analyses home
  release program also probe here bring note grammar args raw raw_format op_vector seed veriloga
  verilog features keeps_names remote post get ]]
local WAY = set "os arch url sha256 script bytes bin needs with"

function kinds.programs(t)
  put "schemify 1 programs"
  for i, p in ipairs(t) do
    local w = "program " .. tostring(p.id or i)
    only(p, PROGRAM, w)
    put("program " .. name(p.id, "id", w))
    for _, k in ipairs(keys(p, w)) do
      if k == "post" then block(k, p[k], w)
      elseif k ~= "id" and k ~= "get" then put("  " .. k .. " " .. words(p[k], w .. "." .. k)) end
    end
    for j, g in ipairs(list(p, "get", w, true)) do
      local at = w .. ".get[" .. j .. "]"
      only(g, WAY, at)
      local l = { "  " .. words(g[1], at), words(g.os, at), words(g.arch or "any", at) }
      for _, k in ipairs { "url", "sha256" } do
        if g[k] then l[#l + 1] = word(g[k], at) end
      end
      -- `needs` and `with` take the rest of the line.
      for _, k in ipairs { "script", "bytes", "bin", "needs", "with" } do
        if g[k] then l[#l + 1] = k .. " " .. words(g[k], at) end
      end
      put(table.concat(l, " "))
    end
  end
end

-- A quoted text of tools.records: one line, no escapes.
local function quoted(v, where)
  if type(v) ~= "string" then fail(where, "a text is missing") end
  return '"' .. line(v) .. '"'
end

local TOOL = set "name group effect runs provides long tier admit ui fields doc example"

-- What the command line does, a row of the app's own list.
local function verb(d)
  local w = "verb " .. tostring(d.verb)
  only(d, set "verb group doc argv same", w)
  put("verb " .. name(d.verb, "verb", w))
  for _, k in ipairs { "group", "same" } do
    if d[k] then put("  " .. k .. " " .. words(d[k], w)) end
  end
  for _, k in ipairs { "doc", "argv" } do
    if d[k] then put("  " .. k .. " " .. quoted(d[k], w)) end
  end
end

local function tool(d, i)
  local w = "tool " .. tostring(d.name or i)
  only(d, TOOL, w)
  put("tool " .. name(d.name, "name", w))
  put("  runs " .. words(d.runs or "plugin", w))
  for _, k in ipairs { "group", "effect", "provides", "tier", "admit" } do
    if d[k] then put("  " .. k .. " " .. words(d[k], w)) end
  end
  if d.long then put "  long" end
  local ui = list(d, "ui", w)
  only(ui, set "verb target sum show", w .. ".ui")
  if ui.verb then put("  ui verb " .. quoted(ui.verb[1], w) .. " " .. quoted(ui.verb[2], w)) end
  if ui.target then put("  ui target " .. words(ui.target, w)) end
  if ui.sum then put("  ui sum " .. quoted(ui.sum, w)) end
  if ui.show then put("  ui show " .. words(ui.show, w)) end
  for j, f in ipairs(list(d, "fields", w, true)) do
    local at = w .. ".fields[" .. j .. "]"
    only(f, set "one_of min max required", at)
    local ty = f.one_of and "enum " .. words(f.one_of, at) or words(f[2], at)
    if f.min then ty = ty .. " " .. word(f.min, at) .. " " .. word(f.max, at) end
    put("  field " .. name(f[1], "field", at) .. " " .. ty ..
      (f.required and " required " or " ") .. quoted(f[#f], at))
  end
  block("doc", d.doc, w)
  block("example", d.example, w)
end

function kinds.tools(t)
  put "schemify 1 tools"
  for i, d in ipairs(t) do
    if d.verb then verb(d) else tool(d, i) end
  end
end

-- Rows of the window: `{ "node", "title", "label", label = "Layout" }`, a kind and its words, then what
-- it says of itself. A `-` in a key is written `_`: `pad_y`.
-- A colour's own name as a key is its token: `wire = "7aa7ff"` is { "color", "wire", "7aa7ff" }.
local function colours(t)
  for _, k in ipairs(keys(t, "row")) do
    local v = type(t[k]) == "string" and t[k]:gsub("^#", "") or ""
    if not v:find("^%x+$") or (#v ~= 6 and #v ~= 8) then fail(k, "a colour is six hex digits, as \"7aa7ff\"") end
    put("color " .. name(k, "colour", "row") .. " " .. v:lower())
  end
end

local function uiRows(t, what)
  for i, n in ipairs(t) do
    local w = what .. "[" .. i .. "] " .. tostring(n[2] or "")
    if #n < 2 then fail(w, 'a row starts with its kind and name, as { "node", "title", "label" }') end
    put(words({ table.unpack(n) }, w))
    for _, k in ipairs(keys(n, w)) do put("  " .. k:gsub("_", "-") .. " " .. words(n[k], w .. "." .. k)) end
  end
end

-- The page of a package's own programs, which `groups` in its tab.lua asks for: the list on the left,
-- the one picked (`PICK`, first the first) on the right, the person's own under them. What installs,
-- starts or decides something is the app's, in the slots.
local function programsPage(t)
  only(t, set "title about choose groups own", "tab")
  local found, programs = pcall(require, "programs.lua")
  if not found or type(programs) ~= "table" then fail("tab.groups", "config/programs.lua: " .. tostring(programs)) end
  local rows, own = {}, t.own or {}
  local function row(kind, id, more, ...)
    more = more or {}
    more[1], more[2] = "node", id
    for i, v in ipairs { kind, ... } do more[i + 2] = v end
    if kind == "slot" then more[1] = table.remove(more, 3) end
    rows[#rows + 1] = more
  end
  local shown = PICK == "" and programs[1] or nil
  for _, p in ipairs(programs) do if p.id == PICK then shown = p end end
  local function tile(p) return p == shown and "tab-item-on" or "tab-item" end
  local function entry(id, name, p)
    row("panel", id, { parent = "side", command = "pick." .. (p and id or "-"), style = tile(p) })
    row("panel", id .. ".t", { parent = id, style = "tab-tile-text" })
    row("label", id .. ".n", { parent = id .. ".t", style = "tab-item-name", label = name })
  end
  row("label", "title", { style = "tab-h1", label = t.title })
  row("label", "about", { style = "tab-muted", label = t.about })
  if t.choose == "simulator" then row("slot", "menu", { parent = "menu.simulation" }, "choose", "simulator") end
  row("slot", "chosen", {}, "choose", t.choose)
  row("panel", "split", { style = "tab-split" })
  row("panel", "side", { parent = "split", style = "tab-side" })
  for _, g in ipairs(list(t, "groups", "tab", true)) do
    row("label", g[1] .. ".h", { parent = "side", style = "tab-group", label = g[2] })
    for _, p in ipairs(programs) do if p.group == g[1] then
      entry(p.id, p.title, p)
      row("slot", p.id .. ".is", { parent = p.id }, "state", p.id)
    end end
  end
  row("label", "own.h", { parent = "side", style = "tab-group", label = "YOUR OWN" })
  entry("own", own.row, nil)
  row("panel", "page", { parent = "split", style = "tab-col" })
  local p = shown or { title = own.title, about = own.about }
  row("label", "p.n", { parent = "page", style = "tab-h1", label = p.title })
  if p.publisher then row("label", "p.m", { parent = "page", style = "tab-muted", label = p.publisher }) end
  row("prose", "p.a", { parent = "page", style = "tab-prose", value = p.about })
  if not shown then row("slot", "p.own", { parent = "page" }, "add", t.choose) return uiRows(rows, "tab") end
  if p.analyses then row("panel", "p.c", { parent = "page", style = "tab-row" }) end
  for i, a in ipairs(p.analyses or {}) do
    row("label", "p.c" .. i, { parent = "p.c", style = "tab-chip", label = a })
  end
  row("panel", "p.box", { parent = "page", style = "tab-card" })
  row("slot", "p.is", { parent = "p.box" }, "program", p.id)
  if p.note then row("prose", "p.note", { parent = "page", style = "tab-muted", value = p.note }) end
  uiRows(rows, "tab")
end

function kinds.tab(t)
  put "schemify 1 tab"
  if t.groups then put "# programs" programsPage(t) else uiRows(t, "tab") end
end

function kinds.ui(t) colours(t) uiRows(t, "row") end

local ok, t = pcall(require, FILE)
if not ok then error((tostring(t):gsub("^sheet:%d+: ", "")), 0) end
if type(t) ~= "table" then error(FILE .. ": it does not `return { ... }`", 0) end
if KIND ~= "plugin" and KIND ~= "project" and KIND ~= "ui" and not (KIND == "tab" and t.groups) then list({ row = t }, "row", nil, true) end
kinds[KIND](t)
schemify.notify(table.concat(out, "\n") .. "\n")
