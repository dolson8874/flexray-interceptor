# Standalone diagnostic recorder implementation for area and timing checks.
set root [file normalize [file join [file dirname [info script]] ..]]
set output [file join $root builds diagnostic_recorder.sim]
file mkdir $output
cd $output

if {[catch {
  set_param general.maxThreads 4
  create_project -in_memory -part xa7s50csga324-1Q
  set_property XPM_LIBRARIES {XPM_CDC XPM_FIFO} [current_project]
  set sources [file join $root flexray-interceptor-vivado.srcs sources_1]
  read_vhdl [file join $sources imports flexray-interceptor-dolson8874 flexray_pkg.vhd]
  read_vhdl -vhdl2008 [file join $sources new flexray_can_queue.vhd]
  read_vhdl -vhdl2008 [file join $sources new flexray_log_can_diagnostics.vhd]
  set constraints [open diagnostic_ooc.xdc w]
  puts $constraints {create_clock -name event_clock -period 12.500 [get_ports src_clk]}
  puts $constraints {create_clock -name report_clock -period 156.250 [get_ports dst_clk]}
  close $constraints
  read_xdc diagnostic_ooc.xdc
  synth_design -top flexray_log_can_diagnostics -mode out_of_context -generic {ENABLED=true EXTENDED_DIAGNOSTICS=true}
  opt_design
  place_design
  route_design
  report_timing_summary -file timing.rpt
  report_cdc -details -file cdc.rpt
  report_utilization -file utilization.rpt
  set setup [get_timing_paths -delay_type max -max_paths 1]
  set hold [get_timing_paths -delay_type min -max_paths 1]
  if {[llength $setup] != 1 || [llength $hold] != 1} {error "Missing timing paths"}
  set wns [get_property SLACK $setup]
  set whs [get_property SLACK $hold]
  if {$wns < 0 || $whs < 0} {error "Diagnostic bench timing failed: WNS=$wns WHS=$whs"}
  write_checkpoint -force diagnostic_recorder_ooc.dcp
  puts "DIAGNOSTIC_BENCH_PASS WNS=$wns WHS=$whs"
} result options]} {
  puts stderr [dict get $options -errorinfo]
  exit 1
}
exit
