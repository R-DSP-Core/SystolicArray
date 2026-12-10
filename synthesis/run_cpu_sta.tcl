set root_dir [file normalize [file join [file dirname [info script]] ..]]
set result_dir [file join $root_dir synthesis results cpu_sta]
file mkdir $result_dir

read_liberty [file join $root_dir synthesis lib NangateOpenCellLibrary_typical.lib]
read_verilog [file join $root_dir synthesis results cpu_sta netlist_opensta.v]
link_design cv32e40x_core

# OpenSTA 3.1 does not implement this Synopsys collection helper. OpenSTA
# collections are Tcl lists of object handles, so exact list subtraction is
# sufficient for the two uses in the official SDC.
proc remove_from_collection {collection remove} {
  set result {}
  foreach object $collection {
    if {[lsearch -exact $remove $object] < 0} {
      lappend result $object
    }
  }
  return $result
}

# This is generated mechanically from constraints/cv32e40x_core.sdc by the
# launcher. Only collection flattening and Yosys interface-port spelling are
# adapted; all timing values and constraint commands remain from the official
# file.
source [file join $result_dir cv32e40x_core_opensta.sdc]

# Pre-layout STA uses the ideal clock created by the supplied SDC.  Propagated
# clocks are only meaningful after CTS/parasitic extraction.
check_setup -verbose > [file join $result_dir check_setup.rpt]
report_checks -path_delay max -format full_clock_expanded -fields \
  {slew cap input_pin net fanout} -digits 4 -group_path_count 20 \
  > [file join $result_dir setup_paths.rpt]
report_checks -path_delay min -format full_clock_expanded -fields \
  {slew cap input_pin net fanout} -digits 4 -group_path_count 20 \
  > [file join $result_dir hold_paths.rpt]
report_worst_slack -max -digits 4 > [file join $result_dir worst_setup_slack.rpt]
report_worst_slack -min -digits 4 > [file join $result_dir worst_hold_slack.rpt]
report_tns -max -digits 4 > [file join $result_dir setup_tns.rpt]
report_tns -min -digits 4 > [file join $result_dir hold_tns.rpt]
report_clock_min_period -digits 4 > [file join $result_dir min_period.rpt]

puts "STA reports written to $result_dir"
exit
