# PicoRV32 menu RM — DFX build script (child of the M2M Wukong thin shell).
#
# Links the PicoRV32 SoC RM against the already-locked static checkpoint of
# the mega65-shell repo (boundary v5).  Override with STATIC_LOCKED=<path>
# after the stage argument for a different static.
#
# Usage (run from picorv32-menu/ or via the Makefile):
#   vivado -mode batch -source scripts/build.tcl -tclargs rm_elab
#   vivado -mode batch -source scripts/build.tcl -tclargs rm_synth
#   vivado -mode batch -source scripts/build.tcl -tclargs impl
#   vivado -mode batch -source scripts/build.tcl -tclargs verify

set part xc7a100tfgg676-2

set script_dir  [file dirname [file normalize [info script]]]
set root        [file normalize "$script_dir/.."]
set build_dir   [file normalize "$root/build"]
set static_locked [file normalize "$root/../mega65-shell/build/wukong/static_locked.dcp"]
set picorv32_v  [file normalize "$root/ext/picorv32/picorv32.v"]

set stage "rm_elab"
if { $argc > 0 } { set stage [lindex $argv 0] }
foreach a [lrange $argv 1 end] {
   if { [regexp {^STATIC_LOCKED=(.*)$} $a -> v] } {
      set static_locked [file normalize $v]
   }
}

file mkdir $build_dir

# ---------------------------------------------------------------------------
# RM sources: picorv32 Verilog core + VHDL SoC wrapper + VHDL rm_top entity.
# firmware_pkg.vhd is generated from the compiled firmware binary.
# ---------------------------------------------------------------------------
proc read_rm_sources {} {
   global picorv32_v root build_dir
   read_verilog $picorv32_v
   read_vhdl -vhdl2008 "$build_dir/firmware_pkg.vhd"
   read_vhdl -vhdl2008 "$root/src/video_timing.vhd"
   read_vhdl -vhdl2008 "$root/src/tmds_encoder.vhd"
   read_vhdl -vhdl2008 "$root/src/chargen_rom.vhd"
   read_vhdl -vhdl2008 "$root/src/vdp.vhd"
   read_vhdl -vhdl2008 "$root/src/screen_ram.vhd"
   read_vhdl -vhdl2008 "$root/src/color_ram.vhd"
   read_vhdl -vhdl2008 "$root/src/sd_spi_ctrl.vhd"
   read_vhdl -vhdl2008 "$root/src/c64kbd_to_matrix.vhd"
   read_vhdl -vhdl2008 "$root/src/kbd_ctrl.vhd"
   read_vhdl -vhdl2008 "$root/src/qspi_flash_s25flxxxl.vhdl"
   read_vhdl -vhdl2008 "$root/src/picosoc_top.vhd"
   read_vhdl -vhdl2008 "$root/src/rm_top.vhd"
}

# ---------------------------------------------------------------------------
# rm_elab: quick elaboration check (no synthesis, no XDC)
# ---------------------------------------------------------------------------
if { $stage == "rm_elab" } {
   read_rm_sources
   synth_design -rtl -top rm_top -part $part
   puts "== RM elaboration OK =="
   exit 0
}

# ---------------------------------------------------------------------------
# rm_synth: out-of-context synthesis.
# firmware_pkg.vhd must exist in build/ before this stage (Makefile ensures).
# ---------------------------------------------------------------------------
if { $stage == "rm_synth" } {
   read_rm_sources
   synth_design -top rm_top -part $part -mode out_of_context
   write_checkpoint -force "$build_dir/rm_picorv32_synth.dcp"
   report_utilization -file "$build_dir/rm_picorv32_synth_util.rpt"
   puts "== RM synthesis OK — $build_dir/rm_picorv32_synth.dcp =="
   exit 0
}

# ---------------------------------------------------------------------------
# impl: implement against the locked M2M Wukong static design.
# The pblock and static timing constraints are already baked into
# static_locked.dcp.  RM-internal CDC synchronizers (ASYNC_REG 2-FF chains)
# need datapath-only exceptions, applied in-memory below: hdmi_clk and
# sys_clk_100 are unrelated, so their worst-case alignment leaves a ~34 ps
# inter-clock requirement that is impossible to meet and, worse, distorts
# the router's effort on legitimate paths.  The synchronizers tolerate any
# skew by design (stability filter / quasi-static data).
# ---------------------------------------------------------------------------
if { $stage == "impl" } {
   if { ![file exists $static_locked] } {
      puts "ERROR: static_locked.dcp not found at $static_locked"
      puts "       Run the mega65-shell link stage first (make BOARD=wukong link)."
      exit 1
   }
   open_checkpoint $static_locked
   read_checkpoint -cell RM "$build_dir/rm_picorv32_synth.dcp"

   # raster line, hdmi_clk → sys_clk (picosoc_top raster_meta)
   set_max_delay -datapath_only 10.000 \
      -from [get_clocks hdmi_clk] \
      -to   [get_cells {RM/i_soc/raster_meta_reg[*]}]
   # colour registers, sys_clk → hdmi_clk (vdp *_color_meta; may be partly
   # trimmed while the palette is unimplemented, hence the guard)
   set color_meta [get_cells -quiet {RM/i_vdp/*_color_meta_reg[*]}]
   if { [llength $color_meta] > 0 } {
      set_max_delay -datapath_only 13.468 \
         -from [get_clocks sys_clk_100] -to $color_meta
   }

   opt_design
   place_design
   route_design

   write_checkpoint -force "$build_dir/config_picorv32_routed.dcp"
   report_timing_summary -file "$build_dir/config_picorv32_timing.rpt"
   report_utilization     -file "$build_dir/config_picorv32_util.rpt"
   write_bitstream -force -bin_file "$build_dir/config_picorv32"
   puts "== Implementation OK — $build_dir/config_picorv32_pblock_RM_partial.bin =="
   exit 0
}

# ---------------------------------------------------------------------------
# verify: pr_verify against the democore as the reference configuration.
# ---------------------------------------------------------------------------
if { $stage == "verify" } {
   set ref [file normalize "$root/../MiSTer2MEGA65/CORE/build-wukong-dfx/config_democore_routed.dcp"]
   pr_verify -initial $ref -additional "$build_dir/config_picorv32_routed.dcp"
   puts "== pr_verify OK =="
   exit 0
}

puts "ERROR: unknown stage '$stage' — valid: rm_elab rm_synth impl verify"
exit 1
