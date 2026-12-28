-- What the plugin is and what it may do. `.luarc.json` lets a Lua language server complete and check
-- these files. The other files of config/ need no mention here: being there is enough.
---@type schemify.Plugin
return {
  name = "hello",
  -- The app's own module, which starts `child` and passes its calls on.
  module = "pyshim.wasm",
  child = { "python3", "src/plugin.py" },
  -- In front of the names of its functions and tools.
  prefix = "hello",
  -- What the person is asked for: also "read_project", "write_project", "network", "spawn:ngspice",
  -- "read:PDK_ROOT" (an environment variable).
  grants = { "spawn:python3" },
}
