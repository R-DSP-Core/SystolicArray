# Run through run.sh. Logical, non-topographical synthesis; no SRAM substitution.
proc env_default {name value} { if {[info exists ::env($name)]} {return $::env($name)}; return $value }
proc run_synthesis {} {
set root $::env(PROJECT_ROOT)
set out $::env(DC_OUT)
set block [env_default DC_BLOCK system]
set period [env_default DC_PERIOD_NS 5.0]
set libfile $::env(DC_LIBRARY)
file mkdir $out
set_app_var search_path [concat [list $root/rtl/include [file dirname $libfile]] [get_app_var search_path]]
set_app_var target_library [list $libfile]
set macro_libraries {}
set use_sram [env_default DC_SPM_SRAM 0]
if {$use_sram eq "1"} {
 if {![string match *tt0p9v25c.db [file tail $libfile]]} {
  error "Generated SRAM databases currently cover TT0.9V25C only; use a matching standard-cell corner"
 }
 set macro_dir [env_default DC_SRAM_DIR $root/build/dc_dma2d_20261118/sram_compiler]
 set macro_libraries [glob -nocomplain $macro_dir/*/NLDM/*tt0p9v25c.db]
 if {[llength $macro_libraries] != 3} {error "SRAM mode needs three generated TT macro databases"}
}
set_app_var link_library [concat {*} [get_app_var target_library] $macro_libraries {dw_foundation.sldb}]
set_app_var synthetic_library {dw_foundation.sldb}
set_host_options -max_cores 4
# Pre-CTS: do not treat the ideal gated clock's artificial load as a clock tree.
set_app_var power_handle_clock_network_power_as_ideal true
define_design_lib WORK -path $out/work
set sources [list $root/rtl/include/cv32e40x_pkg.sv]
set top $block
set clk clk
set rst rst_n
switch $block {
 system {
  set top cv32e40x_verilator_top
  set clk clk_i
  set rst rst_ni
  set f [open $root/tb/verilator/cv32e40x_verilator.flist r]
  set sources {}
  foreach line [split [read $f] \n] {
   set line [string trim $line]
   if {$line eq "" || [string match +* $line] || [string match bhv/* $line] || [string match *npu_v5_protocol_checks* $line]} {continue}
   lappend sources $root/$line
  }
  close $f
  lappend sources $root/synthesis/dc/clock_gate_tsmc28.sv
 }
 cpu {
  set top cv32e40x_core
  set clk clk_i
  set rst rst_ni
  lappend sources $root/rtl/cv32e40x_if_c_obi.sv $root/rtl/cv32e40x_if_xif.sv
  set f [open $root/tb/verilator/cv32e40x_verilator.flist r]
  foreach line [split [read $f] \n] {
   set line [string trim $line]
   if {[string match rtl/cv32e40x*.sv $line] && ![string match rtl/cv32e40x_if_c_obi.sv $line] && ![string match rtl/cv32e40x_if_xif.sv $line]} {lappend sources $root/$line}
  }
  close $f
  lappend sources $root/synthesis/dc/clock_gate_tsmc28.sv
 }
 pe {lappend sources $root/rtl/pe.sv}
 systolic_array {lappend sources $root/rtl/pe.sv $root/rtl/systolic_array.sv}
 systolic_scheduler {lappend sources $root/rtl/sync_fifo.sv $root/rtl/systolic_scheduler.sv}
 acc_adapter {lappend sources $root/rtl/acc_adapter.sv}
 dma {lappend sources $root/rtl/cv32e40x_if_c_obi.sv $root/rtl/axi4.sv $root/rtl/dma.sv}
 accelerator_ctl {lappend sources $root/rtl/cv32e40x_if_xif.sv $root/rtl/accelerator_ctl.sv}
 spm_adapter - spm_write_router {lappend sources $root/rtl/${block}.sv}
 npu_perf_counter {lappend sources $root/rtl/axi4.sv $root/rtl/npu_perf_counter.sv}
 scratchpad8 - scratchpad32 {set top scratchpad; lappend sources $root/rtl/scratchpad.sv}
 default {error "Unknown DC_BLOCK $block"}
}
set fd [open $out/sources.txt w]; puts $fd [join $sources \n]; close $fd
set rtl_defines {SYNTHESIS COREV_ASSERT_OFF}
if {$use_sram eq "1"} {
 if {$block ne "system"} {error "DC_SPM_SRAM currently supports integrated system synthesis"}
 lappend sources $root/synthesis/sram/scratchpad_sram_tsmc28.sv
 lappend rtl_defines NPU_SPM_SRAM
 set fd [open $out/sources.txt w]; puts $fd [join $sources \n]; close $fd
}
if {![analyze -format sverilog -define $rtl_defines $sources]} {error "RTL analyze failed; RTL left unchanged"}
if {[string match scratchpad* $block]} {
 set width [string range $block 10 end]
 if {![elaborate $top -parameters "DATA_WIDTH=$width"]} {error "Elaborate failed"}
} elseif {$block eq "cpu"} {
 if {![elaborate $top -parameters "X_EXT=1,DEBUG=0,M_EXT=1"]} {error "Elaborate failed"}
} else {if {![elaborate $top]} {error "Elaborate failed"}}
set top [get_object_name [current_design]]
if {![link]} {error "Link failed"}
redirect $out/check_pre.rpt {check_design}
write -format ddc -hierarchy -output $out/elaborated.ddc
create_clock -name core_clk -period $period [get_ports $clk]
set_clock_uncertainty 0.10 [get_clocks core_clk]
set_clock_transition 0.10 [get_clocks core_clk]
set data_inputs [remove_from_collection [all_inputs] [get_ports [list $clk $rst]]]
set_input_delay [expr {$period * 0.20}] -clock core_clk $data_inputs
set_output_delay [expr {$period * 0.20}] -clock core_clk [all_outputs]
set_input_transition 0.10 $data_inputs
# Library capacitance unit is pF, so 0.01 pF = 10 fF per output.
set_load 0.01 [all_outputs]
set_false_path -from [get_ports $rst]
if {$block in {system cpu}} {set_case_analysis 0 [get_ports scan_cg_en_i]}
# Explicit vectorless primary-input activity; report_power is NOT workload power.
set_switching_activity -static_probability 0.5 -toggle_rate 0.1 -base_clock core_clk $data_inputs
set_switching_activity -static_probability 1.0 -toggle_rate 0 [get_ports $rst]
if {$block in {system cpu}} {set_switching_activity -static_probability 0 -toggle_rate 0 [get_ports scan_cg_en_i]}
# Preserve hierarchy for CPU/NPU area attribution; no additional clock gating.
compile_ultra -no_autoungroup -no_boundary_optimization
source $root/synthesis/dc/reports.tcl
}
if {[catch {run_synthesis} message]} {puts stderr "FATAL: $message"; quit}
quit
