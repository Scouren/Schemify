* draw pinned redraw: a five-transistor OTA with its bias and load, core cells only
.subckt ota inp inn out vdd vss vb
M1 n1 inp tail vss nch
M2 out inn tail vss nch
M3 n1 n1 vdd vdd pch
M4 out n1 vdd vdd pch
M5 tail vb vss vss nch
CL out vss 1p
RB vdd vb 50k
*@ class M1 s_core_nmos4
*@ class M2 s_core_nmos4
*@ class M3 s_core_pmos4
*@ class M4 s_core_pmos4
*@ class M5 s_core_nmos4
*@ class CL s_core_cap
*@ class RB s_core_res
.ends
.model nch nmos
.model pch pmos
.end
