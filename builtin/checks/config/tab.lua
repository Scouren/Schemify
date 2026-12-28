-- The Layout page without the plugin's module: what runs each check and every program with core's
-- own row. The module (src/plugin.zig) draws the one a person sees.
---@type schemify.TabRow[]
return {
  { "node", "title", "label", label = "Layout", style = "tab-h1" },
  { "slot", "checks", "choose", "layout" },
  { "slot", "klayout.p", "program", "klayout" },
  { "slot", "magic.p", "program", "magic" },
  { "slot", "netgen.p", "program", "netgen" },
  { "slot", "gpurify.p", "program", "gpurify" },
  { "slot", "calibre.p", "program", "calibre" },
  { "slot", "pegasus.p", "program", "pegasus" },
  { "slot", "assura.p", "program", "assura" },
  { "slot", "icv.p", "program", "icv" },
  { "slot", "own", "add", "layout" },
}
