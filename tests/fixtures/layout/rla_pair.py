"""A tiny sky130 met1 pair drawn with rla, with a clean gap and two violations."""
import rla
from rla import um, nm, vec
from rla.sky130 import SKY130 as SKY

c = rla.Cell("pair", SKY)
a = c.rect("a", 1.2*um, 0.8*um, layer="met1")
c.rect("b", 1.2*um, 0.8*um, at=a.lr + vec(140*nm, 0), layer="met1")      # met1.2: 140 nm, clean
c.rect("c", 1.2*um, 0.8*um, at=a.ul + vec(0, 100*nm), layer="met1")      # 100 nm: a met1.2 violation
c.rect("d", 0.1*um, 0.8*um, at=a.ll + vec(0, -1.5*um), layer="met1")     # 100 nm wide: met1.1 (140)
open("rla_pair.gds", "wb").write(rla.gds_bytes(rla.flatten(c), SKY, "pair"))
