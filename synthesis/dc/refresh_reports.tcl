# Re-report an existing mapped DDC; no RTL elaboration or logic optimization.
proc env_default {name value} {if {[info exists ::env($name)]} {return $::env($name)}; return $value}
proc refresh {} {
 set root $::env(PROJECT_ROOT)
 set out $::env(DC_OUT)
 set block $::env(DC_BLOCK)
 set period $::env(DC_PERIOD_NS)
 set_app_var target_library [list $::env(DC_LIBRARY)]
 set_app_var link_library [concat {*} [get_app_var target_library] {dw_foundation.sldb}]
 read_ddc $out/mapped.ddc
 if {[sizeof_collection [get_designs *]] == 0} {error "No mapped design loaded"}
 if {![link]} {error "Link failed"}
 source $root/synthesis/dc/reports.tcl
}
if {[catch {refresh} message]} {puts stderr "FATAL: $message"; quit}
quit
