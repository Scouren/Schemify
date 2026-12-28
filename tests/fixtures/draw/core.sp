* draw round trip: one instance of every core cell with two or more pins
B1 a 0 V=1
C1 a b 1p
F1 b 0 V1 2
H1 c 0 V1 2
D1 c d dmod
L1 d e 1n
I1 e 0 1u
M1 f g 0 0 nch
Q1 f g h qn
C2 h 0 1f
M2 i g vdd vdd pch
Q2 i j k qp
R1 k l 1k
W1 l m V1 sw
T1 m 0 n 0 z0=50 td=1n
G1 n 0 a b 1m
E1 o 0 a b 2
V1 o 0 1
S1 p 0 a b sm
.model nch nmos
.model pch pmos
.model qn npn
.model qp pnp
.model dmod d
.model sw csw
.model sm sw
*@ class B1 s_core_bsource
*@ class C1 s_core_cap
*@ class F1 s_core_cccs
*@ class H1 s_core_ccvs
*@ class D1 s_core_diode
*@ class L1 s_core_ind
*@ class I1 s_core_isource
*@ class M1 s_core_nmos4
*@ class Q1 s_core_npn
*@ class C2 s_core_parax_cap
*@ class M2 s_core_pmos4
*@ class Q2 s_core_pnp
*@ class R1 s_core_res
*@ class W1 s_core_switch
*@ class T1 s_core_tline
*@ class G1 s_core_vccs
*@ class E1 s_core_vcvs
*@ class V1 s_core_vsource
*@ class S1 s_core_vswitch
.end
