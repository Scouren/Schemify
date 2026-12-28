---@type schemify.Plugin
return {
  name = "checks",
  module = "checks.wasm",
  prefix = "checks",
  tab = "Layout",
  child = { "python3", "src/plugin.py" },
  grants = {
    "spawn:python3", "spawn:klayout", "spawn:magic", "spawn:netgen", "spawn:gpurify", "spawn:ssh",
    "read_project", "write_project", "read:PDK_ROOT", "read:DISPLAY", "read:SSH_AUTH_SOCK",
    "network",
  },
}
