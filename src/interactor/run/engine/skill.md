Python testbenches: write sim/scripts/<name>.py and run it with sprack.script
({"path": absolute path, "simulator": the one sim.active names}); its output is
sim/scripts/<name>.log. The script names no simulator: it reads the one picked at run time.

    import os, sprack
    c = sprack.Circuit("rc")
    c.param(r="1k")
    c.V("in", "in", 0, 1)
    c.R("1", "in", "out", "r")
    c.C("1", "out", 0, "1u")
    c.tran("10u", "5m")
    job = c.job(os.environ["SCHEMIFY_SIMULATOR"], "rc")  # work directory beside the script
    p = sprack.run(job, timeout=600)
    print(p.returncode, job.outputs["raw"])

c.netlist(dialect) gives the text without running. sprack.run knows ngspice, xyce, vacask,
spectre and hspice. Read job.outputs["raw"] with waves.read. The answer lists the files the
script wrote; a failed script's last log line is its "why".
