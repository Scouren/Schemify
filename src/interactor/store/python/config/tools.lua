-- The tools the agent can call; src/plugin.py answers them.
---@type schemify.Tool[]
return {
  {
    name = "hello.greet",
    group = "netlist",
    effect = "read",
    fields = {
      { "name", "str", required = true, "Who to greet." },
    },
    doc = [[
      Greet a device by its name. Replace this with what your tool does: the agent reads it to
      choose the tool.]],
    example = [[{"name":"M1"}]],
  },
}
