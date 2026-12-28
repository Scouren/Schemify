two stages and a testbench
.subckt rc in out
R1 in out 1k
C1 out 0 1p
.ends
.subckt inv in out vdd vss
*@ left in
M1 out in vdd vdd pmos w=2u l=0.18u
M2 out in vss vss nmos w=1u l=0.18u
X1 out o2 rc
.ends
.model nmos nmos
.model pmos pmos
V1 vdd 0 1.8
X2 a b vdd 0 inv
.tran 1n 1u
.end
