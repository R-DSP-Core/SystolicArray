.DEFAULT_GOAL := all
ROOT_DIR := $(abspath ../..)
BUILD_DIR := $(ROOT_DIR)/build/verilator
TOP := cv32e40x_verilator_top
FLIST := tb/verilator/cv32e40x_verilator.flist
CPP_DRIVER := tb/verilator/sim_main.cpp
VERILATOR ?= verilator
JOBS ?= 4
V3_CHECK_DIR := $(ROOT_DIR)/build/v3_validation
B_SPM_DEPTH ?= 4096
PROGRAM ?= lenet5
PROGRAMS := hello arithmetic memory matmul lenet5
# 旧MMIO固件保留源文件，迁移前不可在当前XIF DMA顶层运行。
LEGACY_MMIO_PROGRAMS := npu_full npu_v5 npu_acc_stall npu_pingpong resnet50_small alexnet_small mobilenet_small
PROGRAM_DIR := $(ROOT_DIR)/test_program
PROGRAM_HEX := $(PROGRAM_DIR)/bin/$(PROGRAM).hex
PROGRAM_ELF := $(ROOT_DIR)/build/test_program/$(PROGRAM)/$(PROGRAM).elf
PROGRAM_BIN_DIR := $(PROGRAM_DIR)/bin
PROGRAM_WORK_DIR := $(ROOT_DIR)/build/test_program/$(PROGRAM)
ifneq ($(B_SPM_DEPTH),4096)
PROGRAM_WORK_DIR := $(ROOT_DIR)/build/test_program_b$(B_SPM_DEPTH)/$(PROGRAM)
PROGRAM_BIN_DIR := $(ROOT_DIR)/build/test_program_b$(B_SPM_DEPTH)/bin
PROGRAM_HEX := $(PROGRAM_BIN_DIR)/$(PROGRAM).hex
PROGRAM_ELF := $(PROGRAM_WORK_DIR)/$(PROGRAM).elf
endif
PYTHON ?= python3
OBSERVATION_DIR ?= $(ROOT_DIR)/build/observations
OBSERVE := $(PYTHON) $(ROOT_DIR)/tools/npu_monitor/run_program.py --simulator $(BUILD_DIR)/V$(TOP) --output-root $(OBSERVATION_DIR)
SIM_ARGS ?=
PINGPONG_OUT ?= $(ROOT_DIR)/build/pingpong_case
MEM_SEED ?= 1
MEM_MAX_LATENCY ?= 9
MEM_GNT_STALL_PCT ?= 40
NPU_RANDOM_SEEDS ?= 1 2 3735928559 305419896
NPU_REGRESSION_TIMEOUT ?= 1500000
SCHEDULER_DEPTHS ?= 1 3 16
SCHEDULER_ACC_DEPTH ?= 64
SCHEDULER_PREFETCH ?= 1
SCHEDULER_STALLS ?= 1

# Full NPU regression firmware needs a larger simulation timeout.
ifneq ($(filter $(PROGRAM),npu_full npu_v5 npu_acc_stall),)
PROGRAM_SIM_ARGS := +timeout_cycles=$(NPU_REGRESSION_TIMEOUT)
endif
ifneq ($(filter $(PROGRAM),resnet50_small alexnet_small mobilenet_small),)
PROGRAM_SIM_ARGS := +timeout_cycles=300000000
endif
ifeq ($(PROGRAM),lenet5)
PROGRAM_SIM_ARGS := +timeout_cycles=20000000
endif

VERILATOR_FLAGS := -GB_SPM_DEPTH=$(B_SPM_DEPTH) \
	--cc \
	--assert \
	--exe $(CPP_DRIVER) \
	--build \
	-j $(JOBS) \
	-Wno-fatal \
	-Wno-BLKANDNBLK \
	-Wno-COMBDLY \
	-Wno-IMPLICIT \
	-Wno-UNOPTFLAT \
	-Wno-WIDTHEXPAND \
	-Wno-WIDTHTRUNC \
	-DCOREV_ASSERT_OFF \
	--top-module $(TOP) \
	--Mdir $(BUILD_DIR) \
	-f $(FLIST)

# Passive testbench observer: every complete CPU simulation exports an HTML capture.
VERILATOR_FLAGS += tb/verilator/npu_live_monitor.sv \
	tb/verilator/axi4_dma_protocol_checker.sv tb/verilator/npu_dma_protocol_bind.sv
ifeq ($(PPA_MONITOR),1)
VERILATOR_FLAGS += tb/verilator/npu_ppa_monitor.sv
endif
ifeq ($(DMA_AUDIT),1)
VERILATOR_FLAGS += tb/verilator/dma_control_audit.sv
endif

.PHONY: ppa-lenet
ppa-lenet:
	@mkdir -p $(ROOT_DIR)/build/ppa
	$(MAKE) run-program PROGRAM=lenet5 BUILD_DIR=$(ROOT_DIR)/build/verilator_ppa \
		PPA_MONITOR=1 OBSERVATION_DIR=$(ROOT_DIR)/build/ppa/observations \
		SIM_ARGS="$(SIM_ARGS) +ppa_stats=$(ROOT_DIR)/build/ppa/runtime.json"
	$(PYTHON) $(ROOT_DIR)/synthesis/dc/analyze_activity.py \
		$(ROOT_DIR)/build/ppa/observations/lenet5 --output $(ROOT_DIR)/build/ppa/activity_passive.json

# 诊断使用独立对象目录，避免带计时的固件覆盖正式基准。
.PHONY: profile-lenet
profile-lenet: build
	$(MAKE) -C $(PROGRAM_DIR) PROGRAM=lenet5 \
		WORK_DIR=$(ROOT_DIR)/build/lenet_profile/software \
		BIN_DIR=$(ROOT_DIR)/build/lenet_profile/bin \
		EXTRA_CPPFLAGS="-DLENET_DIAGNOSTICS=1 -DLENET_LAYER_PROFILE=1"
	cd $(ROOT_DIR) && $(PYTHON) tools/npu_monitor/run_program.py \
		--simulator $(BUILD_DIR)/V$(TOP) --program lenet5 \
		--firmware build/lenet_profile/bin/lenet5.hex \
		--elf build/lenet_profile/software/lenet5.elf \
		--output-root build/lenet_profile/observations -- +timeout_cycles=20000000 $(SIM_ARGS) \
		>build/lenet_profile/run.log 2>&1 \
		|| { cat $(ROOT_DIR)/build/lenet_profile/run.log; exit 1; }
	$(PYTHON) $(ROOT_DIR)/tools/summarize_lenet_profile.py \
		$(ROOT_DIR)/build/lenet_profile/run.log --output $(ROOT_DIR)/build/lenet_profile/profile.json


.PHONY: fifo-regression xif-regression scheduler-regression dma-scheduler-regression all help build run trace program run-program trace-program \
	run-all-programs list-programs npu-regression npu-random-regression clean \
	lint lint-npu-modules acc-regression acc-fifo-regression spm-regression pe-regression controller-regression transpose-regression v3-dma-program npu-v3-dma

all: run

.PHONY: pingpong-case
pingpong-case: build
	$(PYTHON) $(ROOT_DIR)/tools/compare_pingpong.py \
		--simulator $(BUILD_DIR)/V$(TOP) --output-root $(PINGPONG_OUT)

help:
	@echo "CV32E40X Verilator targets:"
	@echo "  run                         Run the built-in assembly smoke test"
	@echo "  trace                       Run the smoke test and write a VCD"
	@echo "  run-program PROGRAM=name    Build and run one bare-metal C program"
	@echo "  trace-program PROGRAM=name  Run one C program and write a VCD"
	@echo "  run-all-programs            Build and run all C programs"
	@echo "  npu-regression              Run V5 OS/WS submit/WAIT/ACC regression"
	@echo "  npu-random-regression       Run V5 firmware with random OBI timing seeds"
	@echo "  lint                        Check the complete RTL integration"
	@echo "  lint-npu-modules            Check NPU modules independently; keep all logs"
	@echo "  acc-regression              Simulate acc_adapter with the real scratchpad"
	@echo "  acc-fifo-regression         Check bursts, ordering, fullness, responses and reset"
	@echo "  spm-regression              Check INT8 shift layout and INT32 SPM read/write"
	@echo "  pe-regression               Check OS result valid when switching prop_mode"
	@echo "  xif-regression              Check retained XIF attributes during ID stalls and kill"
	@echo "  ppa-lenet                   Run LeNet with passive DMA/FIFO PPA statistics"
	@echo "  profile-lenet               Run an isolated LeNet build with per-layer CPU timing"
	@echo "  pingpong-case               Compare serial DMA and A-SPM ping-pong on identical work"
	@echo "  scheduler-regression        Check V5 queues, WAIT and real ACC/C-SPM"
	@echo "  dma-scheduler-regression    Check XIF DMA queues, completion and errors with real DMA"
	@echo "  fifo-regression             Check reusable FIFO boundaries, ordering and reset"
	@echo "  controller-regression       Check command completion and ACC backpressure"
	@echo "  transpose-regression        Check shifted A memory reads and input reordering"
	@echo "  v3-dma-program              Build V3 DMA/layout checks without NPU instructions"
	@echo "  npu-v3-dma                  Run V3 DMA/layout checks on the integrated RTL"
	@echo "  list-programs               List available C programs"
	@echo "  clean                       Remove generated files"
	@echo "  CPU simulation targets export build/observations/<program>.html automatically"

build:
	mkdir -p $(BUILD_DIR)
	cd $(ROOT_DIR) && $(VERILATOR) $(VERILATOR_FLAGS)

# Keep width, latch and port diagnostics visible during integration review.
lint:
	cd $(ROOT_DIR) && $(VERILATOR) --lint-only --assert -Wno-fatal -Wno-BLKANDNBLK \
		-DCOREV_ASSERT_OFF --top-module $(TOP) -f $(FLIST)

lint-npu-modules:
	@mkdir -p $(V3_CHECK_DIR)/logs
	@set -eu; cd $(ROOT_DIR); result=0; \
	for module in scratchpad acc_adapter spm_adapter systolic_array systolic_controller systolic_scheduler; do \
		extra=""; test "$$module" != systolic_array || extra="rtl/pe.sv"; \
		test "$$module" != systolic_scheduler || extra="rtl/sync_fifo.sv"; \
		if $(VERILATOR) --lint-only -Wno-fatal --top-module $$module \
			rtl/include/cv32e40x_pkg.sv $$extra rtl/$$module.sv \
			>$(V3_CHECK_DIR)/logs/$$module.lint.log 2>&1; then \
			echo "[LINT PASS] $$module"; \
		else \
			echo "[LINT FAIL] $$module: $(V3_CHECK_DIR)/logs/$$module.lint.log"; \
			result=1; \
		fi; \
	done; exit $$result

acc-regression:
	mkdir -p $(V3_CHECK_DIR)/acc_obj $(V3_CHECK_DIR)/logs
	cd $(ROOT_DIR) && $(VERILATOR) --binary --timing --assert -j $(JOBS) \
		-Wno-fatal --top-module acc_adapter_tb --Mdir $(V3_CHECK_DIR)/acc_obj \
		rtl/include/cv32e40x_pkg.sv rtl/acc_adapter.sv rtl/scratchpad.sv \
		tb/verilator/acc_adapter_tb.sv >$(V3_CHECK_DIR)/logs/acc.build.log 2>&1 \
		|| { cat $(V3_CHECK_DIR)/logs/acc.build.log; exit 1; }
	@result=0; for case_name in datapath; do \
		if (ulimit -c 0; $(V3_CHECK_DIR)/acc_obj/Vacc_adapter_tb +test=$$case_name) \
			>$(V3_CHECK_DIR)/logs/acc_$$case_name.log 2>&1; then \
			cat $(V3_CHECK_DIR)/logs/acc_$$case_name.log; \
		else \
			cat $(V3_CHECK_DIR)/logs/acc_$$case_name.log; result=1; \
		fi; \
	done; exit $$result

acc-fifo-regression:
	@mkdir -p $(V3_CHECK_DIR)/logs
	@set -eu; cd $(ROOT_DIR); result=0; \
	for depth in 1 3 8; do \
		obj=$(V3_CHECK_DIR)/acc_fifo_$$depth; mkdir -p $$obj; \
		if $(VERILATOR) --binary --timing --assert -j $(JOBS) -Wno-fatal \
			--top-module acc_fifo_tb -GFIFO_DEPTH=$$depth --Mdir $$obj \
			rtl/include/cv32e40x_pkg.sv rtl/acc_adapter.sv rtl/scratchpad.sv \
			tb/verilator/acc_fifo_tb.sv >$(V3_CHECK_DIR)/logs/acc_fifo_$$depth.build.log 2>&1; then \
			for case_name in burst mixed full reset write_hold; do \
				if (ulimit -c 0; $$obj/Vacc_fifo_tb +test=$$case_name) \
					>$(V3_CHECK_DIR)/logs/acc_fifo_$${depth}_$$case_name.run.log 2>&1; then \
					cat $(V3_CHECK_DIR)/logs/acc_fifo_$${depth}_$$case_name.run.log; \
				else cat $(V3_CHECK_DIR)/logs/acc_fifo_$${depth}_$$case_name.run.log; result=1; fi; \
			done; \
		else cat $(V3_CHECK_DIR)/logs/acc_fifo_$$depth.build.log; result=1; fi; \
	done; exit $$result

pe-regression:
	mkdir -p $(V3_CHECK_DIR)/pe_obj $(V3_CHECK_DIR)/logs
	cd $(ROOT_DIR) && $(VERILATOR) --binary --timing --assert -j $(JOBS) \
		-Wno-fatal --top-module pe_result_tb --Mdir $(V3_CHECK_DIR)/pe_obj \
		rtl/include/cv32e40x_pkg.sv rtl/pe.sv tb/verilator/pe_result_tb.sv \
		>$(V3_CHECK_DIR)/logs/pe.build.log 2>&1 \
		|| { cat $(V3_CHECK_DIR)/logs/pe.build.log; exit 1; }
	@result=0; for case_name in no_input zero_input upstream reverse_no_input reverse_zero_input reverse_upstream; do \
		case $$case_name in \
			no_input) args="+incoming_valid=0 +incoming_data=0" ;; \
			zero_input) args="+incoming_valid=1 +incoming_data=0" ;; \
			upstream) args="+incoming_valid=1 +incoming_data=99" ;; \
			reverse_no_input) args="+reverse=1 +incoming_valid=0 +incoming_data=0" ;; \
			reverse_zero_input) args="+reverse=1 +incoming_valid=1 +incoming_data=0" ;; \
			reverse_upstream) args="+reverse=1 +incoming_valid=1 +incoming_data=99" ;; \
		esac; \
		if (ulimit -c 0; $(V3_CHECK_DIR)/pe_obj/Vpe_result_tb $$args) \
			>$(V3_CHECK_DIR)/logs/pe_$$case_name.run.log 2>&1; then \
			cat $(V3_CHECK_DIR)/logs/pe_$$case_name.run.log; \
		else cat $(V3_CHECK_DIR)/logs/pe_$$case_name.run.log; result=1; fi; \
	done; exit $$result

controller-regression:
	mkdir -p $(V3_CHECK_DIR)/controller_obj $(V3_CHECK_DIR)/logs
	cd $(ROOT_DIR) && $(VERILATOR) --binary --timing --assert -j $(JOBS) \
		-Wno-fatal --top-module systolic_controller_tb --Mdir $(V3_CHECK_DIR)/controller_obj \
		rtl/include/cv32e40x_pkg.sv rtl/systolic_controller.sv \
		tb/verilator/systolic_controller_tb.sv >$(V3_CHECK_DIR)/logs/controller_tb.build.log 2>&1 \
		|| { cat $(V3_CHECK_DIR)/logs/controller_tb.build.log; exit 1; }
	@result=0; for case_name in drain backpressure repeat layout acc_addresses; do \
		if (ulimit -c 0; $(V3_CHECK_DIR)/controller_obj/Vsystolic_controller_tb +test=$$case_name) \
			>$(V3_CHECK_DIR)/logs/controller_$$case_name.run.log 2>&1; then \
			cat $(V3_CHECK_DIR)/logs/controller_$$case_name.run.log; \
		else \
			cat $(V3_CHECK_DIR)/logs/controller_$$case_name.run.log; result=1; \
		fi; \
	done; exit $$result

transpose-regression:
	mkdir -p $(V3_CHECK_DIR)/transpose_obj $(V3_CHECK_DIR)/logs
	cd $(ROOT_DIR) && $(VERILATOR) --binary --timing --assert -j $(JOBS) \
		-Wno-fatal --top-module systolic_transpose_tb --Mdir $(V3_CHECK_DIR)/transpose_obj \
		rtl/include/cv32e40x_pkg.sv rtl/spm_adapter.sv rtl/scratchpad.sv \
		rtl/systolic_controller.sv tb/verilator/systolic_transpose_tb.sv \
		>$(V3_CHECK_DIR)/logs/transpose.build.log 2>&1 \
		|| { cat $(V3_CHECK_DIR)/logs/transpose.build.log; exit 1; }
	@result=0; for case_name in rect wrap full last; do \
		if (ulimit -c 0; $(V3_CHECK_DIR)/transpose_obj/Vsystolic_transpose_tb +test=$$case_name) \
			>$(V3_CHECK_DIR)/logs/transpose_$$case_name.run.log 2>&1; then \
			cat $(V3_CHECK_DIR)/logs/transpose_$$case_name.run.log; \
		else cat $(V3_CHECK_DIR)/logs/transpose_$$case_name.run.log; result=1; fi; \
	done; exit $$result

spm-regression:
	@mkdir -p $(V3_CHECK_DIR)/logs
	@set -eu; cd $(ROOT_DIR); result=0; \
	for dma_width in 32 64; do for width in 8 32; do \
		obj=$(V3_CHECK_DIR)/spm_$${width}_dma$$dma_width; mkdir -p $$obj; \
		if $(VERILATOR) --binary --timing --assert -j $(JOBS) -Wno-fatal \
			--top-module spm_adapter_tb -GDATA_WIDTH=$$width -GDMA_DATA_WIDTH=$$dma_width --Mdir $$obj \
			rtl/include/cv32e40x_pkg.sv rtl/spm_adapter.sv rtl/scratchpad.sv \
			tb/verilator/spm_adapter_tb.sv >$(V3_CHECK_DIR)/logs/spm_$${width}_dma$$dma_width.build.log 2>&1; then \
			if (ulimit -c 0; $$obj/Vspm_adapter_tb) \
				>$(V3_CHECK_DIR)/logs/spm_$${width}_dma$$dma_width.run.log 2>&1; then \
				cat $(V3_CHECK_DIR)/logs/spm_$${width}_dma$$dma_width.run.log; \
			else cat $(V3_CHECK_DIR)/logs/spm_$${width}_dma$$dma_width.run.log; result=1; fi; \
		else cat $(V3_CHECK_DIR)/logs/spm_$${width}_dma$$dma_width.build.log; result=1; fi; \
	done; done; exit $$result

run: build
	cd $(ROOT_DIR) && $(OBSERVE) --program smoke -- $(SIM_ARGS)

trace: VERILATOR_FLAGS += --trace
trace: build
	cd $(ROOT_DIR) && $(OBSERVE) --program smoke -- +trace $(SIM_ARGS)

program:
	$(MAKE) -C $(PROGRAM_DIR) PROGRAM=$(PROGRAM) \
		WORK_DIR=$(PROGRAM_WORK_DIR) BIN_DIR=$(PROGRAM_BIN_DIR) \
		EXTRA_CPPFLAGS="$(EXTRA_CPPFLAGS) -DLENET_B_SPM_ROWS=$(B_SPM_DEPTH) -DBENCH_B_ROWS=$(B_SPM_DEPTH)" all

# Separate object directories avoid reusing objects with different CPP flags.
# This target verifies only the V3 data-movement prerequisites, not GEMM.
v3-dma-program:
	$(MAKE) -C $(PROGRAM_DIR) PROGRAM=npu_full \
		WORK_DIR=$(V3_CHECK_DIR)/dma_software BIN_DIR=$(V3_CHECK_DIR)/dma_bin \
		EXTRA_CPPFLAGS=-DNPU_V3_DMA_ONLY=1 all

npu-v3-dma: build v3-dma-program
	cd $(ROOT_DIR) && $(OBSERVE) --program npu_v3_dma \
		--firmware $(V3_CHECK_DIR)/dma_bin/npu_full.hex --elf $(V3_CHECK_DIR)/dma_software/npu_full.elf -- \
		+timeout_cycles=$(NPU_REGRESSION_TIMEOUT) $(SIM_ARGS)

check-dma-program:
	@case " $(LEGACY_MMIO_PROGRAMS) " in \
		*" $(PROGRAM) "*) echo "$(PROGRAM) still uses legacy MMIO DMA; migrate it to npu_dma_2d.h before running on this top."; exit 2 ;; \
		*) ;; \
	esac

.PHONY: check-dma-program
run-program: check-dma-program build program
	cd $(ROOT_DIR) && $(OBSERVE) --program $(PROGRAM) --firmware $(PROGRAM_HEX) --elf $(PROGRAM_ELF) -- $(PROGRAM_SIM_ARGS) $(SIM_ARGS)

trace-program: VERILATOR_FLAGS += --trace
trace-program: check-dma-program build program
	cd $(ROOT_DIR) && $(OBSERVE) --program $(PROGRAM) --firmware $(PROGRAM_HEX) --elf $(PROGRAM_ELF) -- +trace $(PROGRAM_SIM_ARGS) $(SIM_ARGS)

npu-regression: build
	$(MAKE) program PROGRAM=npu_v5
	cd $(ROOT_DIR) && $(OBSERVE) --program npu_v5 \
		--firmware $(PROGRAM_DIR)/bin/npu_v5.hex --elf $(ROOT_DIR)/build/test_program/npu_v5/npu_v5.elf -- \
		+timeout_cycles=$(NPU_REGRESSION_TIMEOUT)

npu-random-regression: build
	$(MAKE) program PROGRAM=npu_v5
	@set -e; \
	for seed in $(NPU_RANDOM_SEEDS); do \
		echo "[NPU RANDOM REGRESSION] seed=$$seed"; \
		$(OBSERVE) --program npu_v5_seed_$$seed \
			--firmware $(PROGRAM_DIR)/bin/npu_v5.hex --elf $(ROOT_DIR)/build/test_program/npu_v5/npu_v5.elf -- \
			+mem_seed=$$seed \
			+mem_max_latency=$(MEM_MAX_LATENCY) \
			+mem_gnt_stall_pct=$(MEM_GNT_STALL_PCT) \
			+timeout_cycles=$(NPU_REGRESSION_TIMEOUT); \
	done

run-all-programs: build
	@set -e; \
	for program in $(PROGRAMS); do \
		$(MAKE) run-program PROGRAM=$$program; \
	done

list-programs:
	@echo $(PROGRAMS)

clean:
	$(MAKE) -C $(PROGRAM_DIR) clean
	rm -rf $(BUILD_DIR)

# Packed payloads, non-power-of-two depths, simultaneous transfers and reset.
fifo-regression:
	@mkdir -p $(V3_CHECK_DIR)/fifo
	cd $(ROOT_DIR) && $(VERILATOR) --binary --timing --assert -j $(JOBS) -Wno-fatal \
		--top-module sync_fifo_tb --Mdir $(V3_CHECK_DIR)/fifo/obj \
		rtl/sync_fifo.sv tb/verilator/sync_fifo_tb.sv >$(V3_CHECK_DIR)/fifo/build.log 2>&1 \
		|| { cat $(V3_CHECK_DIR)/fifo/build.log; exit 1; }
	$(V3_CHECK_DIR)/fifo/obj/Vsync_fifo_tb

# Real ACC FIFO/C-SPM, full task queues, snapshots, response backpressure and WAIT.
DMA_SCHEDULER_DEPTHS ?= 1 3
dma-scheduler-regression:
	@set -eu; cd $(ROOT_DIR); for depth in $(DMA_SCHEDULER_DEPTHS); do \
		out=$(ROOT_DIR)/build/dma_scheduler_validation/depth_$$depth; \
		mkdir -p $$out; \
		$(VERILATOR) --binary --timing --assert -j $(JOBS) -Wno-fatal \
			--top-module scheduler_dma_tb -GQUEUE_DEPTH=$$depth --Mdir $$out/obj \
			-Irtl/include rtl/include/cv32e40x_pkg.sv rtl/cv32e40x_if_xif.sv \
			rtl/axi4.sv rtl/sync_fifo.sv rtl/accelerator_ctl.sv rtl/systolic_scheduler.sv \
			rtl/dma_2d.sv tb/verilator/scheduler_dma_tb.sv >$$out/build.log 2>&1 \
			|| { cat $$out/build.log; exit 1; }; \
		$$out/obj/Vscheduler_dma_tb >$$out/run.log 2>&1 \
			|| { cat $$out/run.log; exit 1; }; \
		cat $$out/run.log; \
	done

# Real ACC FIFO/C-SPM, full task queues, snapshots, response backpressure and WAIT.
scheduler-regression:
	@mkdir -p $(ROOT_DIR)/build/v5_validation
	@set -eu; cd $(ROOT_DIR); for depth in $(SCHEDULER_DEPTHS); do \
		mkdir -p $(ROOT_DIR)/build/v5_validation/scheduler_$${depth}_acc$(SCHEDULER_ACC_DEPTH)_ws$(SCHEDULER_PREFETCH)_stall$(SCHEDULER_STALLS)/obj; \
		$(VERILATOR) --binary --timing --assert -j $(JOBS) -Wno-fatal \
			--top-module systolic_scheduler_tb -GQUEUE_DEPTH=$$depth -GACC_DEPTH=$(SCHEDULER_ACC_DEPTH) \
			-GPREFETCH=$(SCHEDULER_PREFETCH) -GSTALLS=$(SCHEDULER_STALLS) \
			--Mdir $(ROOT_DIR)/build/v5_validation/scheduler_$${depth}_acc$(SCHEDULER_ACC_DEPTH)_ws$(SCHEDULER_PREFETCH)_stall$(SCHEDULER_STALLS)/obj \
			rtl/include/cv32e40x_pkg.sv rtl/pe.sv rtl/systolic_array.sv \
			rtl/acc_adapter.sv rtl/scratchpad.sv rtl/sync_fifo.sv rtl/systolic_scheduler.sv \
			tb/verilator/systolic_scheduler_tb.sv \
			>$(ROOT_DIR)/build/v5_validation/scheduler_$${depth}_acc$(SCHEDULER_ACC_DEPTH)_ws$(SCHEDULER_PREFETCH)_stall$(SCHEDULER_STALLS).build.log 2>&1 \
			|| { cat $(ROOT_DIR)/build/v5_validation/scheduler_$${depth}_acc$(SCHEDULER_ACC_DEPTH)_ws$(SCHEDULER_PREFETCH)_stall$(SCHEDULER_STALLS).build.log; exit 1; }; \
		$(ROOT_DIR)/build/v5_validation/scheduler_$${depth}_acc$(SCHEDULER_ACC_DEPTH)_ws$(SCHEDULER_PREFETCH)_stall$(SCHEDULER_STALLS)/obj/Vsystolic_scheduler_tb; \
	done

# Check issue metadata on the real ID stage, including accepted-but-stalled instructions.
xif-regression:
	@mkdir -p $(ROOT_DIR)/build/v5_validation
	cd $(ROOT_DIR) && $(VERILATOR) --binary --timing --assert -j $(JOBS) \
		-Wno-fatal -Wno-BLKANDNBLK -DCOREV_ASSERT_OFF \
		--top-module xif_issue_attributes_tb --Mdir $(ROOT_DIR)/build/v5_validation/xif_obj \
		-f $(FLIST) tb/verilator/xif_issue_attributes_tb.sv \
		>$(ROOT_DIR)/build/v5_validation/xif.build.log 2>&1 \
		|| { cat $(ROOT_DIR)/build/v5_validation/xif.build.log; exit 1; }
	$(ROOT_DIR)/build/v5_validation/xif_obj/Vxif_issue_attributes_tb
	cd $(ROOT_DIR) && $(VERILATOR) --binary --timing --assert -j $(JOBS) \
		-Wno-fatal --top-module xif_result_backpressure_tb \
		--Mdir $(ROOT_DIR)/build/v5_validation/xif_result_obj \
		rtl/include/cv32e40x_pkg.sv rtl/cv32e40x_if_xif.sv rtl/cv32e40x_wb_stage.sv \
		tb/verilator/xif_result_backpressure_tb.sv \
		>$(ROOT_DIR)/build/v5_validation/xif_result.build.log 2>&1 \
		|| { cat $(ROOT_DIR)/build/v5_validation/xif_result.build.log; exit 1; }
	$(ROOT_DIR)/build/v5_validation/xif_result_obj/Vxif_result_backpressure_tb
