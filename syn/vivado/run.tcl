# Out-of-context synthesis + place & route of kz_core for an fmax / area
# estimate (no board, no I/O).  Run from the unpacked package directory:
#   vivado -mode batch -source run.tcl -tclargs [CFG] [PART] [PERIOD_NS]
# defaults: CFG=2W, PART=xcvu9p-flga2104-2L-e (VCU118), PERIOD_NS=20 (50 MHz)
# output: reports/  (timing summary, 50 worst paths, utilisation per module)
set cfg    [expr {[llength $argv] > 0 ? [lindex $argv 0] : "2W"}]
set part   [expr {[llength $argv] > 1 ? [lindex $argv 1] : "xcvu9p-flga2104-2L-e"}]
set period [expr {[llength $argv] > 2 ? [lindex $argv 2] : 20.0}]
set top kz_core
file mkdir reports
set_part $part
set fh [open filelist.txt r]
set srcs [split [string trim [read $fh]] "\n"]
close $fh
read_verilog -sv $srcs
synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt \
  -include_dirs {third_party/cvfpu/common_cells/include} -verilog_define KZ_CFG_$cfg
create_clock -name clk -period $period [get_ports clk]
report_utilization -hierarchical -hierarchical_depth 3 -file reports/util_synth_hier.txt
report_timing_summary -file reports/timing_synth.txt
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -max_paths 10 -file reports/timing_summary.txt
report_timing -max_paths 50 -nworst 1 -sort_by group -file reports/timing_paths.txt
report_utilization -file reports/util.txt
report_utilization -hierarchical -hierarchical_depth 3 -file reports/util_hier.txt
report_ram_utilization -file reports/ram.txt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set fmax [expr {1000.0 / ($period - $wns)}]
set fh [open reports/fmax.txt w]
puts $fh [format "cfg=%s part=%s period=%.2f ns WNS=%.3f ns -> fmax ~ %.1f MHz" $cfg $part $period $wns $fmax]
close $fh
puts [format "fmax ~ %.1f MHz (WNS %.3f ns at %.2f ns)" $fmax $wns $period]
