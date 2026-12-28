import pya
# src and out come from -rd
def dump(ly, path):
    top = ly.top_cells()[0]
    rows = []
    for li in ly.layer_indexes():
        i = ly.get_info(li)
        it = top.begin_shapes_rec(li)
        while not it.at_end():
            s = it.shape()
            if s.is_text():
                p = it.trans() * pya.Point(s.text.x, s.text.y)
                rows.append("text %d/%d %s %d %d" % (i.layer, i.datatype, s.text.string, p.x, p.y))
            else:
                poly = s.polygon.transformed(it.trans())
                b = poly.bbox()
                rows.append("poly %d/%d %d %d %d %d area %d" % (i.layer, i.datatype, b.left, b.bottom, b.right, b.top, poly.area()))
            it.next()
    rows.sort()
    open(path, "w").write("\n".join(rows) + "\n")
if src == "make":
    ly = pya.Layout(); ly.dbu = 0.001
    m1, m2, tx = ly.layer(68, 20), ly.layer(69, 20), ly.layer(68, 5)
    leaf = ly.create_cell("leaf")
    leaf.shapes(m1).insert(pya.Polygon([pya.Point(0,0), pya.Point(0,300), pya.Point(100,300), pya.Point(100,100), pya.Point(400,100), pya.Point(400,0)]))
    leaf.shapes(tx).insert(pya.Text("A", pya.Trans(pya.Point(50, 250))))
    leaf.shapes(m2).insert(pya.Path([pya.Point(0,0), pya.Point(1000,0), pya.Point(1000,600)], 140))
    leaf.shapes(m2).insert(pya.Path([pya.Point(0,2000), pya.Point(500,2000), pya.Point(900,2400)], 100, 50, 50))
    mid = ly.create_cell("mid")
    mid.insert(pya.CellInstArray(leaf.cell_index(), pya.Trans(1, True, 5000, 0)))
    mid.insert(pya.CellInstArray(leaf.cell_index(), pya.Trans(3, False, 0, 7000), pya.Vector(3000, 0), pya.Vector(0, 4000), 3, 2))
    top = ly.create_cell("placed")
    top.insert(pya.CellInstArray(mid.cell_index(), pya.Trans(2, True, 100, 200)))
    top.insert(pya.DCellInstArray(leaf.cell_index(), pya.DCplxTrans(2.0, 90, True, 30.0, 0.0)))
    top.insert(pya.DCellInstArray(leaf.cell_index(), pya.DCplxTrans(1.0, 45, False, 0.0, 30.0)))
    o = pya.SaveLayoutOptions(); o.gds2_write_timestamps = False
    ly.write(out, o)
else:
    ly = pya.Layout(); ly.read(src); dump(ly, out)
