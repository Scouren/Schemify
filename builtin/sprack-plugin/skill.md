SpiceRack scripts: write a project script in sim/scripts/<name>.py and run it with
sprack.script ({"path": absolute path}); its output is sim/scripts/<name>.log.

    import sprack
    c = sprack.Circuit("rc")
    c.param(r="1k")
    c.V("in", "in", 0, 1)
    c.R("1", "in", "out", "r")
    c.C("1", "out", 0, "1u")
    c.tran("10u", "5m")
    job = c.job("ngspice", "rc")   # dialect, work directory beside the script
    p = sprack.run(job, timeout=600)       # runs the simulator
    print(p.returncode, job.outputs["raw"])

c.netlist(dialect) gives the text without running. Dialects: sprack.dialects();
runnable: ngspice, xyce, vacask, spectre, hspice. Read the raw file the job names
(job.outputs["raw"]) with waves.read or your own parser. The answer lists the files
the script wrote; a failed script's last log line is its "why".
