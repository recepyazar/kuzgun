# Out-of-context synthesis + place & route of kz_core for an fmax / area
# estimate (no board, no I/O).  Run from the unpacked package directory:
#   vivado -mode batch -source run.tcl -tclargs [CFG] [PART] [PERIOD_NS] [DEFINES]
# defaults: CFG=2W, PART=xcvu9p-flga2104-2L-e (VCU118), PERIOD_NS=20 (50 MHz)
# DEFINES: knob overrides, e.g. "KZ_BP_DIR=1 KZ_HAS_ITTAGE=0"
# output: reports_<tag>/ (timing summary, 50 worst paths, the worst paths
#         ending in each unit, utilisation per module), routed checkpoint
set cfg    [expr {[llength $argv] > 0 ? [lindex $argv 0] : "2W"}]
set part   [expr {[llength $argv] > 1 ? [lindex $argv 1] : "xcvu9p-flga2104-2L-e"}]
set period [expr {[llength $argv] > 2 ? [lindex $argv 2] : 20.0}]
set defs   [expr {[llength $argv] > 3 ? [lindex $argv 3] : ""}]
set top kz_core
set tag $cfg
foreach d $defs { append tag "_" [string map {KZ_ "" = ""} $d] }
set rep reports_$tag
file mkdir $rep
set_part $part
set fh [open filelist.txt r]
set srcs [split [string trim [read $fh]] "\n"]
close $fh
read_verilog -sv $srcs
set vdefs [list KZ_CFG_$cfg]
foreach d $defs { lappend vdefs $d }
synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt \
  -include_dirs {third_party/cvfpu/common_cells/include} -verilog_define $vdefs
create_clock -name clk -period $period [get_ports clk]
report_utilization -hierarchical -hierarchical_depth 3 -file $rep/util_synth_hier.txt
report_timing_summary -file $rep/timing_synth.txt
opt_design
place_design
phys_opt_design
route_design
write_checkpoint -force $rep/routed.dcp
report_timing_summary -max_paths 10 -file $rep/timing_summary.txt
report_timing -max_paths 50 -nworst 1 -sort_by group -file $rep/timing_paths.txt
# the worst paths that end in each top-level unit of the core
set fh [open $rep/timing_per_unit.txt w]
close $fh
foreach u [lsort [get_cells -filter {IS_PRIMITIVE == 0}]] {
  set ends [get_cells -quiet -hierarchical -filter "IS_SEQUENTIAL && NAME =~ $u/*"]
  if {[llength $ends] == 0} continue
  report_timing -to $ends -max_paths 3 -nworst 1 -name $u -append -file $rep/timing_per_unit.txt
}
check_timing -file $rep/check_timing.txt
report_drc -file $rep/drc.txt
report_utilization -file $rep/util.txt
report_utilization -hierarchical -hierarchical_depth 3 -file $rep/util_hier.txt
report_ram_utilization -file $rep/ram.txt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set fmax [expr {1000.0 / ($period - $wns)}]
set fh [open $rep/fmax.txt w]
puts $fh [format "cfg=%s defines=%s part=%s period=%.2f ns WNS=%.3f ns -> fmax ~ %.1f MHz" $cfg $defs $part $period $wns $fmax]
close $fh
puts [format "fmax ~ %.1f MHz (WNS %.3f ns at %.2f ns)" $fmax $wns $period]
