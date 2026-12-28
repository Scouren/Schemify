# ASAP7 DRC for Schemify's layout checks plugin (KLayout): runs OpenROAD-flow-scripts'
# asap7.lydrc (BSD-2, laurentc2, after the ASAP7 DRM) on the plugin's GDS. The plugin passes
# -rd input=<gds> -rd report=<lyrdb> -rd topcell=<cell>; the deck reads $in_gds and
# $report_file and takes the layout's only top cell, so a GDS with several top cells (a cell
# library) is cut down to $topcell first. The deck is read where it is, never copied:
# -rd lydrc=<path>, else kits/orfs-asap7/drc/asap7.lydrc in the project (a link to ORFS's
# flow/platforms/asap7).
deck = ($lydrc && !$lydrc.empty?) ? $lydrc :
  File.expand_path("../../kits/orfs-asap7/drc/asap7.lydrc", File.dirname(__FILE__))
raise "ASAP7 DRC deck not found: #{deck} (link kits/orfs-asap7, or pass -rd lydrc=...)" unless File.file?(deck)

gds = $input
if $topcell && !$topcell.empty?
  ly = RBA::Layout.new
  ly.read(gds)
  if ly.top_cells.size > 1
    cell = ly.cell($topcell) or raise "no cell #{$topcell} in #{gds}"
    opt = RBA::SaveLayoutOptions.new
    opt.select_cell(cell.cell_index)
    gds = File.join(Dir.pwd, "#{$topcell}.drc_in.gds")
    ly.write(gds, opt)
  end
end
$in_gds = gds
$report_file = $report
RBA::Macro.new(deck).run
