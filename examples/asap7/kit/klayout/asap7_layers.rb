# ASAP7 device extraction for KLayout's LVS DSL, shared by asap7_lvs.lvs and asap7_pex.lvs.
#
# OPEN STAND-IN, APPROXIMATE. The official ASAP7 LVS and extraction are the ASU Calibre package
# (calibre/ruledirs/lvs/lvsRules_calibre_asap7.rul, calibre/ruledirs/rcx/rcxControl_calibre_asap7.rul);
# once it is installed, point the lvs and pex steps at it: no code change.
#
# Layers are the ASAP7 GDS numbers (ASAP7 DRM; as in OpenROAD-flow-scripts' asap7.lydrc).
# A transistor is a gate finger (GATE minus GCUT) over ACTIVE; its class comes from the implant
# (NSELECT/PSELECT) and the threshold layers (SLVT, LVT, SRAMVT; none = RVT). W is the gate's
# width over ACTIVE, which is nfin x 27 nm (the fin pitch), so W / 27 nm counts fins; L is the
# drawn 20 nm. Bulk is not extracted (mos3): ASAP7 cells have no body contacts of their own
# (taps are separate cells), nmos bulk is VSS and pmos bulk VDD by construction.

deep

nwell   = input(1, 0)
active  = input(11, 0)
gate    = input(7, 0)
gcut    = input(10, 0)
nselect = input(12, 0)
pselect = input(13, 0)
lig     = input(16, 0)
lisd    = input(17, 0)
v0      = input(18, 0)
m1      = input(19, 0)
v1      = input(21, 0)
m2      = input(20, 0)
v2      = input(25, 0)
m3      = input(30, 0)
v3      = input(35, 0)
m4      = input(40, 0)
sdt     = input(88, 0)
slvt    = input(97, 0)
lvt     = input(98, 0)
sramvt  = input(110, 0)

poly   = gate - gcut
gates  = poly & active
sd     = active - poly
low_vt = slvt + lvt + sramvt

{ "NMOS" => nselect, "PMOS" => pselect }.each do |ch, implant|
  g = gates & implant
  s = sd & implant
  { "RVT" => g - low_vt, "LVT" => g & lvt, "SLVT" => g & slvt, "SRAM" => g & sramvt }.each do |vt, gv|
    extract_devices(mos3("#{ch}_#{vt}"), { "SD" => s, "G" => gv, "tS" => sd, "tD" => sd, "tG" => poly })
  end
end

# Conductors, bottom up: S/D trench contact and local interconnect, gate contact, V0, metals.
connect(sd, sdt)
connect(sdt, lisd)
connect(poly, lig)
connect(lig, lisd)
connect(lisd, v0)
connect(lig, v0)
connect(v0, m1)
connect(m1, v1)
connect(v1, m2)
connect(m2, v2)
connect(v2, m3)
connect(m3, v3)
connect(v3, m4)
[[19, 0, m1], [19, 251, m1], [20, 0, m2], [20, 251, m2], [30, 0, m3], [30, 251, m3]].each do |l, d, m|
  connect(m, labels(l, d))
end

# The routing conductors by name, for asap7_pex.lvs (an included file's locals stay here).
@conductors = { "LISD" => lisd, "LIG" => lig, "M1" => m1, "M2" => m2, "M3" => m3, "M4" => m4 }

# The reference netlist: Schemify's own (CDL or ngspice: N-prefixed BSIM-CMG instances with
# nfin, nf, m) or a plain one (M elements with w, l or nfin). Each becomes a mos3 device of the
# model's class with W = fins x 27 nm, so both sides count fins the same way.
class Asap7Reader < RBA::NetlistSpiceReaderDelegate
  FIN = 0.027  # um, the fin pitch

  def parse_element(s, element)
    super(s, element == "N" ? "M" : element)
  end

  def element(circuit, el, name, model, value, nets, params)
    return super unless el == "M" || el == "N"
    cls = model.upcase
    dc = circuit.netlist.device_class_by_name(cls)
    unless dc
      dc = RBA::DeviceClassMOS3Transistor.new
      dc.name = cls
      circuit.netlist.add(dc)
    end
    dev = circuit.create_device(dc, name)
    %w[D G S].each_with_index { |t, i| dev.connect_terminal(t, nets[i]) }
    m = params["M"] || 1.0
    fins = params["NFIN"] ? params["NFIN"] * (params["NF"] || 1.0) : (params["W"] || 0.0) * 1e6 / FIN
    dev.set_parameter("W", fins * m * FIN)
    dev.set_parameter("L", 0.02)
    true
  end
end
