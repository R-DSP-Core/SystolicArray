# Shared report stage. Input clocks and mapped logic remain unchanged.
set_app_var power_handle_clock_network_power_as_ideal true
redirect $out/check_post.rpt {check_design}
redirect $out/check_timing.rpt {check_timing}
redirect $out/area.rpt {report_area -hierarchy}
redirect $out/qor.rpt {report_qor}
set macro_cells [get_cells -hierarchical -filter {ref_name =~ TS6N28HPCPSVTA*}]
set fp [open $out/macro_audit.tsv w]
puts $fp "instance\treference\tarea_um2"
foreach_in_collection cell $macro_cells {
 puts $fp "[get_object_name $cell]\t[get_attribute $cell ref_name]\t[get_attribute $cell area]"
}
close $fp
if {[env_default DC_SPM_SRAM 0] eq "1" && [sizeof_collection $macro_cells] != 32} {
 error "Expected 32 real SPM macros (8 A + 16 B + 8 C); inspect macro_audit.tsv"
}
# Preserve a mapped checkpoint before potentially expensive activity reports.
write -format ddc -hierarchy -output $out/mapped.ddc
set latch_cells [all_registers -level_sensitive]
set ff_cells [all_registers -edge_triggered]
set fp [open $out/sequential_audit.json w]
puts $fp "{\"latch_cells\": [sizeof_collection $latch_cells], \"edge_triggered_cells\": [sizeof_collection $ff_cells]}"
close $fp
redirect $out/latches.rpt {foreach_in_collection cell $latch_cells {puts [get_object_name $cell]}}
set worst [get_timing_paths -max_paths 1]
set regworst [get_timing_paths -from [all_registers -clock_pins] -to [all_registers -data_pins] -max_paths 1]
set fp [open $out/timing.json w]
puts $fp "{\"period_ns\": $period, \"worst_setup_slack_ns\": [get_attribute $worst slack], \"worst_register_slack_ns\": [get_attribute $regworst slack]}"
close $fp
redirect $out/timing.rpt {report_timing -max_paths 20 -transition_time -capacitance -nets}
redirect $out/register_timing.rpt {report_timing -from [all_registers -clock_pins] -to [all_registers -data_pins] -max_paths 10}
redirect $out/constraints.rpt {report_constraint -all_violators}
if {$block eq "system"} {
 set all_starts [all_registers -clock_pins]
 set all_ends [all_registers -data_pins]
 set cpu_starts [filter_collection $all_starts {full_name =~ core/*}]
 set cpu_ends [filter_collection $all_ends {full_name =~ core/*}]
 set npu_starts [remove_from_collection $all_starts $cpu_starts]
 set npu_ends [remove_from_collection $all_ends $cpu_ends]
 set df [open $out/domain_timing.json w]
 puts $df "\173"
 set separator ""
 foreach {name start_group end_group} [list cpu $cpu_starts $cpu_ends npu $npu_starts $npu_ends cpu_to_npu $cpu_starts $npu_ends npu_to_cpu $npu_starts $cpu_ends] {
  set paths [get_timing_paths -from $start_group -to $end_group -max_paths 1]
  set slack null
  if {[sizeof_collection $paths] > 0} {set slack [get_attribute $paths slack]}
  puts $df "$separator\"$name\": $slack"
  set separator ,
  redirect $out/domain_${name}_timing.rpt {report_timing -from $start_group -to $end_group -max_paths 3}
 }
 puts $df "\175"
 close $df
}
if {[info exists ::env(DC_SAIF)]} {
 set strip [env_default DC_SAIF_INSTANCE cv32e40x_verilator_top]
 if {![read_saif -input $::env(DC_SAIF) -instance_name $strip]} {error "SAIF annotation failed"}
}
redirect $out/power.rpt {report_power -hierarchy}
# Deep report_saif can be disproportionately slow for FF-mapped SPMs.
# PPA reports are complete either way; default records top-level activity only.
if {[env_default DC_ACTIVITY_HIERARCHY 0] eq "1"} {
 redirect $out/activity.rpt {report_saif -hierarchy}
} else {
 redirect $out/activity.rpt {report_saif}
 set af [open $out/activity_scope.txt w]
 puts $af "Top-level activity only. No workload SAIF was supplied unless DC_SAIF was set. Set DC_ACTIVITY_HIERARCHY=1 for the optional expensive full-hierarchy coverage report."
 close $af
}
redirect $out/resources.rpt {report_resources -hierarchy}
redirect $out/clocks.rpt {report_clock}
redirect $out/library.rpt {report_lib [get_object_name [get_libs *tcbn*]]}
write -format ddc -hierarchy -output $out/mapped.ddc
write -format verilog -hierarchy -output $out/mapped.v
write_sdc $out/constraints.sdc
set fp [open $out/SUCCESS w]; puts $fp "DC completed: $block at $period ns; inspect check/timing reports for violations"; close $fp
