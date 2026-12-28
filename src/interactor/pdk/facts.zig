//! The open kits' key facts: the same `key value` rows a PDK's store-index entry carries, written
//! here for the built-in recipes, which have no index entry. Taken from each kit's public
//! documentation (cited per row below), never from a kit's files.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");

/// The store index's fact keys, in order: the index owns them.
pub const FACT_KEYS = store.FACT_KEYS;

/// `(family, key, value)`, per family in `FACT_KEYS` order.
pub const FACTS = [_][3][]const u8{
    // SkyWater SKY130 PDK documentation, skywater-pdk.readthedocs.io/en/main/rules/.
    // background.html: "The technology is the 8th generation SONOS technology node (130nm)".
    .{ "sky130", "node", "130 nm" },
    // periphery.html x.1b: 0.005 (the page prints the unit as mm; every other rule is in um).
    .{ "sky130", "grid", "0.005 um" },
    // background.html: "5 levels of metal"; periphery.html x.22: interconnects li1, met1-met5.
    .{ "sky130", "metals", "5 (met1-met5) plus local interconnect li1" },
    // periphery.html poly.1a (width of poly 0.150) and hvpoly.13 (poly over diff in Hvi 0.500).
    .{ "sky130", "lmin", "nfet_01v8 0.15 um, nfet_g5v0d10v5 0.5 um" },
    // periphery.html difftap.2: minimum channel width, FETs outside areaid.sc, 0.420.
    .{ "sky130", "wmin", "nfet_01v8 0.42 um" },
    // device-details.html: "1.8V NMOS FET" (01v8), "5.0V/10.5V NMOS FET" (g5v0d10v5).
    .{ "sky130", "supply", "1.8 V (01v8 FETs), 5.0 V gate / 10.5 V drain (g5v0d10v5 FETs)" },
    // device-details.html: nfet/pfet_01v8, _01v8_lvt, pfet_01v8_hvt, nfet/pfet_g5v0d10v5,
    // MiM capacitors, P+ and P- poly precision resistors.
    .{
        "sky130",
        "devices",
        "01v8 nfet and pfet (lvt; hvt pfet), g5v0d10v5 nfet and pfet, MIM caps, poly resistors",
    },
    // device-details.html: every FET table's model columns TT FF SS FS SF.
    .{ "sky130", "corners", "tt ss ff sf fs" },
    // GlobalFoundries GF180MCU PDK documentation, gf180mcu-pdk.readthedocs.io/en/main/
    // physical_verification/design_manual/: drm_01 "0.18um 3.3V/(5V)6V dual-gate MCU".
    .{ "gf180mcu", "node", "180 nm" },
    // drm_03 3.4: "all designs on a 0.005um grid".
    .{ "gf180mcu", "grid", "0.005 um" },
    // drm_02 2.10 BEOL the PDK supports: 1P2M to 1P6M.
    .{ "gf180mcu", "metals", "2 to 6 (metal stack option)" },
    // drm_07_08 7.7 Poly2, PL.2: 3.3 V 0.28; 5 V 0.6 (N) / 0.5 (P); 6 V 0.7 (N) / 0.55 (P).
    .{ "gf180mcu", "lmin", "nfet_03v3 0.28 um, nfet_05v0 0.6 um, nfet_06v0 0.7 um" },
    // drm_07_06 7.5 Comp, DF.2a min channel width: 3.3 V 0.22, 5V/6V 0.3.
    .{ "gf180mcu", "wmin", "nfet_03v3 0.22 um, nfet_06v0 0.3 um" },
    // drm_02 2.7 process identification: "LV=3.3V, HV=5V or 6V".
    .{ "gf180mcu", "supply", "3.3 V LV, 5.0 V or 6.0 V HV" },
    // drm device list (tables_clear/69_Device_List_184.csv): nfet/pfet_03v3, _05v0, _06v0,
    // cap_mim_*, npolyf_*/ppolyf_* poly resistors.
    .{ "gf180mcu", "devices", "3.3 V, 5 V and 6 V nfet and pfet, MIM caps, poly resistors" },
    // analog/model_parameters/LV corner table: typical ff ss fs sf.
    .{ "gf180mcu", "corners", "typical ff ss fs sf" },
    // IHP SG13G2 Open PDK, github.com/IHP-GmbH/IHP-Open-PDK, ihp-sg13g2/libs.doc/doc/
    // SG13G2_os_process_spec.pdf: "BiCMOS technology with a 0.13 um CMOS process".
    .{ "ihp-sg13g2", "node", "130 nm SiGe BiCMOS" },
    // SG13G2_os_layout_rules.pdf 3.1: "All features are on a drawing grid of 5 nm (0.005 um)".
    .{ "ihp-sg13g2", "grid", "0.005 um" },
    // process: "5 thin Al metal layers, two thick Al metal layers"; Metal1-Metal5, TopMetal1,
    // TopMetal2.
    .{ "ihp-sg13g2", "metals", "7 (Metal1-Metal5, TopMetal1, TopMetal2)" },
    // layout rules Gat.a1 (1.2 V NFET 0.13) and Gat.a3 (3.3 V NFET 0.45); model names from
    // libs.tech/ngspice/models/sg13g2_moslv_mod.lib and sg13g2_moshv_mod.lib.
    .{ "ihp-sg13g2", "lmin", "sg13_lv_nmos 0.13 um, sg13_hv_nmos 0.45 um" },
    // layout rules Act.a min Activ width 0.15 (a gate is Activ AND GatPoly); process spec A.h1
    // measures LV transistors of gate width 0.15 um.
    .{ "ihp-sg13g2", "wmin", "sg13_lv_nmos 0.15 um" },
    // process: "thin gate oxide for the 1.2 V digital logic and a thick oxide for a 3.3 V supply
    // voltage".
    .{ "ihp-sg13g2", "supply", "1.2 V (thin oxide), 3.3 V (thick oxide)" },
    // process: NMOS, PMOS and isolated NMOS per oxide, SiGe:C npn HBTs, poly resistors, MIM
    // capacitors.
    .{ "ihp-sg13g2", "devices", "LV and HV nmos and pmos, SiGe HBTs, MIM caps, poly resistors" },
    // libs.tech/ngspice/models/cornerMOSlv.lib and cornerMOShv.lib: mos_tt ss ff sf fs.
    .{ "ihp-sg13g2", "corners", "tt ss ff sf fs" },
};

/// One fact row: its key and value.
pub const Fact = struct { key: []const u8, value: []const u8 };

/// Family `family`'s facts in key order; empty for a kit with none.
pub fn facts(a: Allocator, family: []const u8) Allocator.Error![]const Fact {
    var out: std.ArrayList(Fact) = .empty;
    for (FACTS) |r| if (std.mem.eql(u8, r[0], family)) try out.append(
        a,
        .{ .key = r[1], .value = r[2] },
    );
    assert(out.items.len <= FACT_KEYS.len);
    return out.items;
}

test "every row is a fact line the index parser accepts" {
    for (FACTS) |r| {
        if (store.factRefusal(r[1], r[2])) |why| {
            std.debug.print("{s} {s}: {s}\n", .{ r[0], r[1], why });
            return error.TestUnexpectedResult;
        }
    }
}
