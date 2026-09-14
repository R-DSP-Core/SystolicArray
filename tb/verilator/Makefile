ROOT_DIR := $(abspath ../..)
BUILD_DIR := $(ROOT_DIR)/build/verilator
TOP := cv32e40x_verilator_top
FLIST := tb/verilator/cv32e40x_verilator.flist
CPP_DRIVER := tb/verilator/sim_main.cpp
VERILATOR ?= verilator
PROGRAM ?= npu_full
PROGRAMS := hello arithmetic memory matmul npu_full
PROGRAM_DIR := $(ROOT_DIR)/test_program
PROGRAM_HEX := $(PROGRAM_DIR)/bin/$(PROGRAM).hex
SIM_ARGS ?=
MEM_SEED ?= 1
MEM_MAX_LATENCY ?= 9
MEM_GNT_STALL_PCT ?= 40
NPU_RANDOM_SEEDS ?= 1 2 3735928559 305419896
NPU_REGRESSION_TIMEOUT ?= 1500000

# npu_full runs a 16-case regression and prints a detailed RTL performance
# snapshot for every case.  Give the generic run-program target the same
# timeout budget as npu-regression when this firmware is selected.
ifeq ($(PROGRAM),npu_full)
PROGRAM_SIM_ARGS := +timeout_cycles=$(NPU_REGRESSION_TIMEOUT)
endif

VERILATOR_FLAGS := \
	--cc \
	--exe $(CPP_DRIVER) \
	--build \
	-j 0 \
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

.PHONY: all help build run trace program run-program trace-program \
	run-all-programs list-programs npu-regression npu-random-regression clean

all: run

help:
	@echo "CV32E40X Verilator targets:"
	@echo "  run                         Run the built-in assembly smoke test"
	@echo "  trace                       Run the smoke test and write a VCD"
	@echo "  run-program PROGRAM=name    Build and run one bare-metal C program"
	@echo "  trace-program PROGRAM=name  Run one C program and write a VCD"
	@echo "  run-all-programs            Build and run all C programs"
	@echo "  npu-regression              Run the 16-case GEMM regression"
	@echo "  npu-random-regression       Run GEMM with random OBI timing seeds"
	@echo "  list-programs               List available C programs"
	@echo "  clean                       Remove generated files"

build:
	mkdir -p $(BUILD_DIR)
	cd $(ROOT_DIR) && $(VERILATOR) $(VERILATOR_FLAGS)

run: build
	cd $(ROOT_DIR) && $(BUILD_DIR)/V$(TOP) $(SIM_ARGS)

trace: VERILATOR_FLAGS += --trace
trace: build
	cd $(ROOT_DIR) && $(BUILD_DIR)/V$(TOP) +trace $(SIM_ARGS)

program:
	$(MAKE) -C $(PROGRAM_DIR) PROGRAM=$(PROGRAM) all

run-program: build program
	cd $(ROOT_DIR) && $(BUILD_DIR)/V$(TOP) +firmware=$(PROGRAM_HEX) $(PROGRAM_SIM_ARGS) $(SIM_ARGS)

trace-program: VERILATOR_FLAGS += --trace
trace-program: build program
	cd $(ROOT_DIR) && $(BUILD_DIR)/V$(TOP) +firmware=$(PROGRAM_HEX) +trace $(SIM_ARGS)

npu-regression: build
	$(MAKE) program PROGRAM=npu_full
	cd $(ROOT_DIR) && $(BUILD_DIR)/V$(TOP) \
		+firmware=$(PROGRAM_DIR)/bin/npu_full.hex \
		+timeout_cycles=$(NPU_REGRESSION_TIMEOUT)

npu-random-regression: build
	$(MAKE) program PROGRAM=npu_full
	@set -e; \
	for seed in $(NPU_RANDOM_SEEDS); do \
		echo "[NPU RANDOM REGRESSION] seed=$$seed"; \
		$(BUILD_DIR)/V$(TOP) \
			+firmware=$(PROGRAM_DIR)/bin/npu_full.hex \
			+mem_seed=$$seed \
			+mem_max_latency=$(MEM_MAX_LATENCY) \
			+mem_gnt_stall_pct=$(MEM_GNT_STALL_PCT) \
			+timeout_cycles=$(NPU_REGRESSION_TIMEOUT); \
	done

run-all-programs: build
	@set -e; \
	for program in $(PROGRAMS); do \
		$(MAKE) program PROGRAM=$$program; \
		$(BUILD_DIR)/V$(TOP) +firmware=$(PROGRAM_DIR)/bin/$$program.hex; \
	done

list-programs:
	@echo $(PROGRAMS)

clean:
	$(MAKE) -C $(PROGRAM_DIR) clean
	rm -rf $(BUILD_DIR)
