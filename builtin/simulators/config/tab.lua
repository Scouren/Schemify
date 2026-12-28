-- The Simulators page without its module: every program with core's own row. The module
-- (src/plugin.zig) draws the one a person sees.
---@type schemify.TabRow[]
return {
  { "style", "group", font = 11, face = "bold", fg = "@muted" },
  { "slot", "menu", "choose", "simulator", parent = "menu.simulation" },
  { "node", "title", "label", label = "Simulators", style = "tab-h1" },
  { "slot", "default", "choose", "simulator" },
  { "node", "simulator.h", "label", label = "SIMULATORS", style = "group" },
  { "node", "ngspice", "panel", style = "tab-card" },
  { "node", "ngspice.n", "label", parent = "ngspice", label = "ngspice", style = "tab-name" },
  {
    "node", "ngspice.s", "label", parent = "ngspice", label = "SPICE3 + XSPICE, OSDI models",
    style = "tab-muted",
  },
  { "slot", "ngspice.p", "program", "ngspice", parent = "ngspice" },
  { "node", "xyce", "panel", style = "tab-card" },
  { "node", "xyce.n", "label", parent = "xyce", label = "Xyce", style = "tab-name" },
  {
    "node", "xyce.s", "label", parent = "xyce", label = "Parallel SPICE from Sandia",
    style = "tab-muted",
  },
  { "slot", "xyce.p", "program", "xyce", parent = "xyce" },
  { "node", "vacask", "panel", style = "tab-card" },
  { "node", "vacask.n", "label", parent = "vacask", label = "VACASK", style = "tab-name" },
  {
    "node", "vacask.s", "label", parent = "vacask", label = "Verilog-A first, OSDI models only",
    style = "tab-muted",
  },
  { "slot", "vacask.p", "program", "vacask", parent = "vacask" },
  { "node", "espice", "panel", style = "tab-card" },
  { "node", "espice.n", "label", parent = "espice", label = "ESpice", style = "tab-name" },
  {
    "node", "espice.s", "label", parent = "espice", label = "Fast native engine",
    style = "tab-muted",
  },
  { "slot", "espice.p", "program", "espice", parent = "espice" },
  { "node", "ltspice", "panel", style = "tab-card" },
  { "node", "ltspice.n", "label", parent = "ltspice", label = "LTspice", style = "tab-name" },
  {
    "node", "ltspice.s", "label", parent = "ltspice",
    label = "Analog Devices. Point at your install", style = "tab-muted",
  },
  { "slot", "ltspice.p", "program", "ltspice", parent = "ltspice" },
  { "node", "spectre", "panel", style = "tab-card" },
  { "node", "spectre.n", "label", parent = "spectre", label = "Spectre", style = "tab-name" },
  {
    "node", "spectre.s", "label", parent = "spectre",
    label = "Cadence. Point at your licensed install", style = "tab-muted",
  },
  { "slot", "spectre.p", "program", "spectre", parent = "spectre" },
  { "node", "hspice", "panel", style = "tab-card" },
  { "node", "hspice.n", "label", parent = "hspice", label = "HSPICE", style = "tab-name" },
  {
    "node", "hspice.s", "label", parent = "hspice",
    label = "Synopsys. Point at your licensed install", style = "tab-muted",
  },
  { "slot", "hspice.p", "program", "hspice", parent = "hspice" },
  { "node", "compiler.h", "label", label = "VERILOG-A AND VERILOG COMPILERS", style = "group" },
  { "node", "openvaf", "panel", style = "tab-card" },
  { "node", "openvaf.n", "label", parent = "openvaf", label = "OpenVAF-r", style = "tab-name" },
  {
    "node", "openvaf.s", "label", parent = "openvaf", label = "Verilog-A to OSDI compiler",
    style = "tab-muted",
  },
  { "slot", "openvaf.p", "program", "openvaf", parent = "openvaf" },
  { "node", "iverilog", "panel", style = "tab-card" },
  {
    "node", "iverilog.n", "label", parent = "iverilog", label = "Icarus Verilog",
    style = "tab-name",
  },
  {
    "node", "iverilog.s", "label", parent = "iverilog",
    label = "Verilog for the digital half of a bench", style = "tab-muted",
  },
  { "slot", "iverilog.p", "program", "iverilog", parent = "iverilog" },
  { "node", "own.h", "label", label = "YOUR OWN", style = "group" },
  { "slot", "own", "add", "simulator" },
}
