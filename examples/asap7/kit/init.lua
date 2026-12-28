-- The ASAP7 example's layout checks, for the user's init.lua (or `schemify -u kit/init.lua`).
-- Paths are project-relative; kits/orfs-asap7 links OpenROAD-flow-scripts' flow/platforms/asap7.
--
-- DRC: KLayout on ORFS's asap7.lydrc (BSD-2, after the ASAP7 DRM).
schemify.step("drc", { tool = "klayout", deck = "kit/klayout/asap7_drc.rb" })

-- LVS and PEX: OPEN STAND-INS, APPROXIMATE (kit/klayout/asap7_lvs.lvs, asap7_pex.lvs). The
-- official path is the ASU Calibre package, which replaces kits/asap7/calibre/ once downloaded
-- from asap.asu.edu. Then swap these two lines for the Calibre ones below: no code change.
schemify.step("lvs", { tool = "klayout", deck = "kit/klayout/asap7_lvs.lvs" })
schemify.step("pex", { tool = "klayout", deck = "kit/klayout/asap7_pex.lvs" })

-- ERC: no stand-in. The step stays unset, so layout.erc refuses and says why.

-- Calibre (lab1 has Calibre; ASAP7's decks must be installed there first):
-- schemify.step("drc", { tool = "calibre", host = "lab1", deck = "<PDK>/calibre/ruledirs/drc/drcRules_calibre_asap7.rul",
--   setup = "source /CMC/scripts/siemens.calibre.2026.1_17.11.aok.csh" })
-- schemify.step("lvs", { tool = "calibre", host = "lab1", deck = "<PDK>/calibre/ruledirs/lvs/lvsRules_calibre_asap7.rul",
--   setup = "source /CMC/scripts/siemens.calibre.2026.1_17.11.aok.csh" })
-- schemify.step("pex", { tool = "calibre", host = "lab1", deck = "<PDK>/calibre/ruledirs/rcx/rcxControl_calibre_asap7.rul",
--   setup = "source /CMC/scripts/siemens.calibre.2026.1_17.11.aok.csh" })
