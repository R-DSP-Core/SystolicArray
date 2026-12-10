# 对已映射DDC做定向STA，不重新优化或修改设计。由DC_OUT/DC_LIBRARY指定输入。
proc diagnose {} {
    set out $::env(DC_OUT)
    set_app_var target_library [list $::env(DC_LIBRARY)]
    set macros {}
    if {[info exists ::env(DC_MACRO_LIBRARIES)] && $::env(DC_MACRO_LIBRARIES) ne ""} {
        set macros [split $::env(DC_MACRO_LIBRARIES) \n]
    }
    set_app_var link_library [concat {*} [get_app_var target_library] $macros {dw_foundation.sldb}]
    read_ddc $out/mapped.ddc
    if {![link]} {error "Mapped DDC link failed"}
    set starts [all_registers -clock_pins]
    set ends [all_registers -data_pins]
    # SRAM宏的时钟到Q和输入setup/hold也必须参与，不能仅报告外围FF。
    set macro_cells [get_cells -hierarchical -filter {ref_name =~ TS6N28HPCPSVTA*}]
    if {[sizeof_collection $macro_cells] > 0} {
        set macro_pins [get_pins -of_objects $macro_cells]
        set starts [add_to_collection -unique $starts [filter_collection $macro_pins {full_name =~ */CLKR}]]
        set ends [add_to_collection -unique $ends [filter_collection $macro_pins {direction == in && full_name !~ */CLKR && full_name !~ */CLKW}]]
    }
    set cpu_s [filter_collection $starts {full_name =~ core/*}]
    set cpu_e [filter_collection $ends {full_name =~ core/*}]
    set npu_s [remove_from_collection $starts $cpu_s]
    set npu_e [remove_from_collection $ends $cpu_e]
    foreach name {a_spm b_spm c_spm systolic_scheduler systolic_array acc_adapter dma accelerator_ctl a_spm_adapter b_spm_adapter c_spm_adapter} {
        set ${name}_s [filter_collection $starts "full_name =~ ${name}_i/*"]
        set ${name}_e [filter_collection $ends "full_name =~ ${name}_i/*"]
    }
    set b_read_e [filter_collection $ends {full_name =~ b_spm_i/rdata_reg*}]
    set a_read_e [filter_collection $ends {full_name =~ a_spm_i/rdata_reg*}]
    set c_read_e [filter_collection $ends {full_name =~ c_spm_i/rdata_reg*}]
    if {[sizeof_collection $macro_cells] > 0} {
        set b_read_e [filter_collection $ends {full_name =~ b_spm_i/*/AB* || full_name =~ b_spm_i/*/REB}]
        set a_read_e [filter_collection $ends {full_name =~ a_spm_i/*/AB* || full_name =~ a_spm_i/*/REB}]
        set c_read_e [filter_collection $ends {full_name =~ c_spm_i/*/AB* || full_name =~ c_spm_i/*/REB}]
    }
    set pairs [list \
        system $starts $ends cpu $cpu_s $cpu_e npu $npu_s $npu_e \
        cpu_to_npu $cpu_s $npu_e npu_to_cpu $npu_s $cpu_e \
        b_read_all $starts $b_read_e b_read_storage $b_spm_s $b_read_e \
        scheduler_to_b_read $systolic_scheduler_s $b_read_e \
        b_read_to_array $b_spm_s $systolic_array_e \
        scheduler_to_array $systolic_scheduler_s $systolic_array_e \
        acc_to_array $acc_adapter_s $systolic_array_e \
        scheduler_to_a_read $systolic_scheduler_s $a_read_e \
        a_read_storage $a_spm_s $a_read_e c_read_all $starts $c_read_e \
        array_internal $systolic_array_s $systolic_array_e \
        array_to_acc $systolic_array_s $acc_adapter_e \
        acc_internal $acc_adapter_s $acc_adapter_e \
        scheduler_internal $systolic_scheduler_s $systolic_scheduler_e \
        dma_internal $dma_s $dma_e \
        frontend_internal $accelerator_ctl_s $accelerator_ctl_e \
        frontend_to_scheduler $accelerator_ctl_s $systolic_scheduler_e \
        scheduler_to_dma $systolic_scheduler_s $dma_e \
        dma_to_scheduler $dma_s $systolic_scheduler_e \
        dma_to_a_spm $dma_s $a_spm_e dma_to_b_spm $dma_s $b_spm_e \
        dma_to_c_spm $dma_s $c_spm_e c_read_to_acc $c_spm_s $acc_adapter_e \
        acc_to_c_spm $acc_adapter_s $c_spm_e]
    set dir $out/focused_timing
    file mkdir $dir
    set fp [open $dir/paths.tsv w]
    puts $fp "category\tstartpoint\tendpoint\tslack_ns"
    foreach {name from to} $pairs {
        if {[sizeof_collection $from] == 0 || [sizeof_collection $to] == 0} {
            puts $fp "$name\tNO_ENDPOINT_COLLECTION\t\t"
            continue
        }
        set paths [get_timing_paths -from $from -to $to -max_paths 1]
        if {[sizeof_collection $paths] == 0} {
            puts $fp "$name\tNO_PATH\t\t"
            continue
        }
        set first [index_collection $paths 0]
        puts $fp "$name\t[get_object_name [get_attribute $first startpoint]]\t[get_object_name [get_attribute $first endpoint]]\t[get_attribute $first slack]"
        redirect $dir/${name}.rpt {
            report_timing -from $from -to $to -max_paths 5 -nworst 1 \
                -input_pins -nets -transition_time -capacitance -significant_digits 5
        }
    }
    close $fp
    redirect $dir/hold.rpt {report_timing -delay_type min -max_paths 10 -significant_digits 5}
    redirect $dir/constraint_summary.rpt {report_constraint -all_violators -nosplit}
    redirect $dir/check_timing.rpt {check_timing}
    set fp [open $dir/SUCCESS w]; puts $fp "Focused reports complete; no optimization performed"; close $fp
}
if {[catch {diagnose} message]} {puts stderr "FATAL: $message"; exit 1}
quit
