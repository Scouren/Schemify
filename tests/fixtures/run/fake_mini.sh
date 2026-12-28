# A stand-in simulator for the `mini` dialect: ignores the netlist ($1), writes v(out) = t / 5 ms to $2.
printf 'Title: fake\nPlotname: Transient Analysis\nFlags: real\nNo. Variables: 2\nNo. Points: 3\nVariables:\n 0 time time\n 1 v(out) voltage\nValues:\n0 0\n 0\n1 0.005\n 0.5\n2 0.01\n 1\n' > "$2"
