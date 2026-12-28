---@type schemify.Tool[]
return {
  {
    name = "sprack.netlist",
    group = "netlist",
    effect = "exec",
    long = true,
    provides = "netlist.emit",
    fields = {
      { "dir", "str", required = true,
        "A job directory under the project's .schemify (absolute) holding deck.py." },
      { "python_path", "str_list",
        "Module directories put first on sys.path for the deck (simulator wrappers)." },
    },
    doc = [[
      Run the deck of a job: deck.py (SPRack's script of the netlist) in `dir`, in this warm process,
      writing netlist.cir there; its output goes to deck.log. The runner calls this itself for every
      Simulate; it is not meant to be called by hand. The answer is {"exit": 0|1, "why": last output line}.]],
    example = [[{"dir":"/project/.schemify/runs/0123456789abcdef/0","python_path":[]}]],
  },
  {
    name = "sprack.translate",
    group = "netlist",
    effect = "read",
    long = true,
    provides = "netlist.translate",
    fields = {
      { "path", "str", required = true, "Absolute path of a SPICE file inside the project." },
      { "from", "str", required = true, "The file's dialect (or a .spgrammar path)." },
      { "to", "str", required = true, "The dialect to write (or a .spgrammar path)." },
      { "strict", one_of = { "no", "yes" }, "Refuse what cannot be translated exactly (no)." },
    },
    doc = [[
      A SPICE file in another dialect, with the translation report (sprack.translate). netlist.translate
      calls this itself.]],
    example = [[{"path":"/project/models/opamp.sp","from":"hspice","to":"ngspice","strict":null}]],
  },
  {
    name = "sprack.to_script",
    group = "netlist",
    effect = "read",
    long = true,
    provides = "netlist.to_script",
    fields = {
      { "path", "str", required = true, "Absolute path of a SPICE file inside the project." },
      { "from", "str", required = true, "The file's dialect (or a .spgrammar path)." },
    },
    doc = [[
      A SPICE file as a sprack builder script (sprack.to_python). netlist.to_script calls this itself.]],
    example = [[{"path":"/project/models/opamp.sp","from":"ngspice"}]],
  },
  {
    name = "sprack.catalogue",
    group = "netlist",
    effect = "read",
    provides = "sim.catalogue",
    fields = {
      { "grammars", "str_list", "User .spgrammar paths to check and name." },
    },
    doc = [[
      The simulators SPRack knows: its dialects, the ones it can plan and run, which dialect writes
      which statement kind, and for each given grammar file whether it compiles.]],
    example = [[{"grammars":["/project/sim/mini.spgrammar"]}]],
  },
  {
    name = "sprack.run",
    group = "netlist",
    effect = "exec",
    long = true,
    provides = "sim.run",
    fields = {
      { "deck", "str", required = true,
        "Absolute path of a deck.py inside the project that defines the circuit `c`." },
      { "dialect", "str", required = true, "ngspice, xyce, vacask, spectre or hspice." },
      { "workdir", "str", required = true,
        "Absolute directory under the project for the run's files." },
      { "timeout_s", "int", min = 1, max = 3600, "Seconds before the simulator is stopped (600)." },
    },
    doc = [[
      Plan, run and collect one simulation through SPRack (Circuit.job, run, collect): the deck's circuit
      is written for the dialect, the simulator runs, and its raw file is made. The answer names the
      program and its version, the exit code and the files (deck, raw, log).]],
    example = [[
      {"deck":"/project/.schemify/runs/x/0/deck.py","dialect":"ngspice","workdir":"/project/.schemify/runs/x/0/sim","timeout_s":600}]],
  },
  {
    name = "sprack.script",
    group = "netlist",
    effect = "exec",
    long = true,
    provides = "script.run",
    fields = {
      { "path", "str", required = true,
        "Absolute path of a .py script inside the project (scripts live in sim/scripts/)." },
      { "simulator", "str",
        [[The script's SCHEMIFY_SIMULATOR: the dialect its jobs run in (sim.active names the
        picked one).]] },
      { "timeout_s", "int", min = 1, max = 3600, "Seconds before the script is stopped (600)." },
    },
    doc = [[
      Run a project Python script in the warm netlist engine (sprack already imported), in the script's
      directory; its output goes to <stem>.log beside it. The answer is {"exit": 0|1, "why": the log's
      last line, "log": its path, "files": project paths the script wrote (hidden directories aside)}.]],
    example = [[{"path":"/project/sim/scripts/inverter.py","simulator":"ngspice","timeout_s":600}]],
  },
  {
    name = "sprack.read",
    group = "netlist",
    effect = "read",
    long = true,
    provides = "netlist.read",
    fields = {
      { "path", "str", required = true, "Absolute path of a SPICE file inside the project." },
      { "from", "str", required = true, "The file's dialect (or a .spgrammar path)." },
      { "out_file", "str", required = true,
        "Absolute path under the project's .schemify the reading is written to." },
    },
    doc = [[
      A SPICE file read by SPRack, written to out_file as JSON {"circuit": the statements in
      SPRack's core form, "top": the cards outside every .subckt as written, "gaps": what the
      reader reported}. netlist.import calls this itself.]],
    example = [[
      {"path":"/project/amps.sp","from":"ngspice","out_file":"/project/.schemify/import/read.json"}]],
  },
}
