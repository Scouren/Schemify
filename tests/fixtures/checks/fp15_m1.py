"""Two FreePDK15 M1 lines (M1A, 15/0) 12 nm apart and a 10 nm stub, drawn by rla's core."""
from types import SimpleNamespace
import rla
from rla import nm, vec
T = SimpleNamespace(name="FreePDK15", grid=1, layers={"M1": (15, 0)}, colors={}, order={}, pins={}, view={})
c = rla.Cell("inv", T)
a = c.rect("a", 24*nm, 400*nm, layer="M1")
c.rect("b", 24*nm, 400*nm, at=a.lr + vec(12*nm, 0), layer="M1")
c.rect("s", 10*nm, 100*nm, at=a.ll + vec(200*nm, 0), layer="M1")
open("fp15_m1.gds", "wb").write(rla.gds_bytes(rla.flatten(c), T, "inv"))
