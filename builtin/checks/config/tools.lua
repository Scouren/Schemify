---@type schemify.Tool[]
return {
  {
    name = "checks.run",
    group = "layout",
    effect = "spawn",
    long = true,
    provides = "layout.check",
    fields = {
      { "tool", "str", "klayout, magic (netgen for LVS) or calibre: the check's step row." },
      { "stage", one_of = { "drc", "erc", "lvs", "pex" }, required = true, "The check." },
      { "layout", "str", required = true, "Project-relative GDS." },
      { "top", "str", "Top cell (the GDS file's stem when null)." },
      { "netlist", "str", "Project-relative netlist of the cell (LVS, PEX)." },
      { "pdk", "str", "The kit's name." },
      { "kit_dir", "str", "The kit's directory (its libs.tech/<tool>/ decks are the default)." },
      { "deck", "str", "The step's deck for this check (else the kit's own, libs.tech/<tool>/)." },
    },
    doc = [[
      One layout check of a GDS with the step's tool, its deck (else the kit's own,
      libs.tech/<tool>/) run unchanged: klayout -b -r <script>; magic -dnull with the kit's
      magicrc (DRC, extraction, PEX) and netgen with its setup.tcl (LVS); calibre over ssh on
      the step's `host` after its `setup` script. A tool refuses a check it cannot run, naming
      which can. The core's layout.drc, layout.lvs, layout.erc and layout.pex call this; the
      answer is the check's evidence (verdict, counts, report and log paths).]],
    example = [[
      {"tool":"magic","stage":"drc","layout":".schemify/tools/layout/ota/ota.gds","top":"ota","netlist":null,"pdk":"sky130A","kit_dir":null,"deck":null}]],
  },
  {
    name = "checks.view",
    group = "layout",
    effect = "spawn",
    provides = "layout.view",
    fields = {
      { "layout", "str", required = true, "Project-relative GDS." },
      { "top", "str", "Top cell." },
      { "markers", "str", "Project-relative marker database (.lyrdb)." },
      { "nets", "str_list", "Nets whose labels are marked." },
      { "pdk", "str", "The kit's name." },
      { "kit_dir", "str", "The kit's directory (its layer properties are used)." },
    },
    doc = [[
      Open KLayout's editor on a GDS for the person, with the kit's layer properties and a
      marker database when given. The core's layout.open calls this.]],
    example = [[
      {"layout":".schemify/tools/layout/ota/ota.gds","top":"ota","markers":null,"pdk":"sky130A","kit_dir":null}]],
  },
  {
    name = "checks.compare",
    group = "layout",
    effect = "spawn",
    provides = "layout.compare",
    fields = {
      { "job", "str", required = true, "A private layout review job with the two GDS snapshots." },
    },
    doc = [[
      Compare filled physical geometry by layer and datatype with local KLayout.]],
    example = [[{"job":".schemify/reviews/0123456789abcdef0123456789abcdef"}]],
  },
}
