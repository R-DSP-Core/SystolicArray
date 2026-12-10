# Run from repository root: dc_shell -f synthesis/sram/synthesize_spm.tcl
# Generated SRAM .db files must already exist under build/sram_evaluation/compiler.
set root [file normalize [file join [file dirname [info script]] ../..]]
set out $root/build/sram_evaluation
set_svf $out/default.svf
set std /opt/eda/pdk/TSMC28/logic/tcbn28hpcplusbwp40p140_180b/AN61001_20180509/TSMCHOME/digital/Front_End/timing_power_noise/NLDM/tcbn28hpcplusbwp40p140_180a/tcbn28hpcplusbwp40p140tt0p9v25c.db
set macros [glob $out/compiler/*/NLDM/*tt0p9v25c.db]
if {[llength $macros]!=2} {error "Need generated width8/32 SRAM .db files"}
set_app_var target_library [list $std]
set_app_var link_library [concat {*} [list $std] $macros {dw_foundation.sldb}]
set_app_var synthetic_library {dw_foundation.sldb}
set_host_options -max_cores 4
set widths {8 32}
if {[info exists ::env(SRAM_WIDTH)]} {set widths [list $::env(SRAM_WIDTH)]}
foreach width $widths {
 remove_design -all
 file mkdir $out/dc_spm$width/work
 define_design_lib WORK -path $out/dc_spm$width/work
 if {![analyze -format sverilog -define SYNTHESIS [list $root/rtl/include/cv32e40x_pkg.sv $root/synthesis/sram/scratchpad_sram_tsmc28.sv]]} {error "Analyze failed"}
 if {![elaborate scratchpad_sram_tsmc28 -parameters DATA_WIDTH=$width]} {error "Elaborate failed"}
 if {![link]} {error "Macro linking failed"}
 create_clock -name core_clk -period 5 [get_ports clk]
 set_clock_uncertainty 0.1 [get_clocks core_clk]
 set_clock_transition 0.1 [get_clocks core_clk]
 set inputs [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
 set_input_delay 1 -clock core_clk $inputs
 set_input_transition 0.1 $inputs
 set_output_delay 1 -clock core_clk [all_outputs]
 set_load 0.01 [all_outputs]
 set_false_path -from [get_ports rst_n]
 compile_ultra -no_autoungroup -no_boundary_optimization
 redirect $out/dc_spm$width/area.rpt {report_area -hierarchy}
 redirect $out/dc_spm$width/qor.rpt {report_qor}
 redirect $out/dc_spm$width/timing.rpt {report_timing -max_paths 5}
 redirect $out/dc_spm$width/constraints.rpt {report_constraint -all_violators}
 redirect $out/dc_spm$width/check.rpt {check_design}
 set fp [open $out/dc_spm$width/summary.json w]
 puts $fp "{\"width\": $width, \"setup_slack_ns\": [get_attribute [get_timing_paths -max_paths 1] slack], \"latches\": [sizeof_collection [all_registers -level_sensitive]]}"
 close $fp
 write -format ddc -hierarchy -output $out/dc_spm$width/mapped.ddc
 write -format verilog -hierarchy -output $out/dc_spm$width/mapped.v
}
quit
