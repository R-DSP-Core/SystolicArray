PROGRAM ?= hello
BIN_DIR ?= bin
WORK_DIR ?= ../build/test_program/$(PROGRAM)

SUPPORTED_PROGRAMS := hello arithmetic memory matmul npu_full lenet5 npu_v5 npu_pingpong npu_acc_stall resnet50_small alexnet_small mobilenet_small
SOURCE_DIR := src
LINK_SCRIPT ?= $(SOURCE_DIR)/link.ld
ifneq ($(filter $(PROGRAM),resnet50_small alexnet_small mobilenet_small),)
LINK_SCRIPT := $(SOURCE_DIR)/link_network.ld
endif
PROGRAM_SOURCE := $(SOURCE_DIR)/$(PROGRAM).c
ELF := $(WORK_DIR)/$(PROGRAM).elf
BIN := $(BIN_DIR)/$(PROGRAM).bin
HEX := $(BIN_DIR)/$(PROGRAM).hex
DIS := $(BIN_DIR)/$(PROGRAM).dis

ifneq ($(CROSS_COMPILE),)
CC := $(CROSS_COMPILE)gcc
OBJCOPY := $(CROSS_COMPILE)objcopy
OBJDUMP := $(CROSS_COMPILE)objdump
TARGET_FLAGS :=
LINK_TARGET_FLAGS :=
else
RISCV_GCC := $(shell command -v riscv64-unknown-elf-gcc 2>/dev/null || command -v riscv32-unknown-elf-gcc 2>/dev/null)
ifneq ($(RISCV_GCC),)
CC := $(RISCV_GCC)
TOOL_PREFIX := $(patsubst %gcc,%,$(RISCV_GCC))
OBJCOPY := $(TOOL_PREFIX)objcopy
OBJDUMP := $(TOOL_PREFIX)objdump
TARGET_FLAGS :=
LINK_TARGET_FLAGS :=
else
CC := clang
OBJCOPY := llvm-objcopy
OBJDUMP := llvm-objdump
TARGET_FLAGS := --target=riscv32-unknown-elf
LINK_TARGET_FLAGS := --target=riscv32-unknown-elf -fuse-ld=lld
endif
endif

ARCH_FLAGS := -march=rv32im_zicsr -mabi=ilp32
CPPFLAGS := -I$(SOURCE_DIR)
CPPFLAGS += $(EXTRA_CPPFLAGS)
ifneq ($(filter $(PROGRAM),lenet5 npu_v5 npu_pingpong npu_acc_stall resnet50_small alexnet_small mobilenet_small),)
CPPFLAGS += -DTB_QUIET_PERF=1
endif
CFLAGS := $(TARGET_FLAGS) $(ARCH_FLAGS) -O2 -g -ffreestanding -fno-builtin \
	-fno-stack-protector -fdata-sections -ffunction-sections -Wall -Wextra
ASFLAGS := $(TARGET_FLAGS) $(ARCH_FLAGS) -g
LDFLAGS := $(LINK_TARGET_FLAGS) $(ARCH_FLAGS) -nostdlib -Wl,-T,$(LINK_SCRIPT) \
	-Wl,--gc-sections -Wl,--no-relax

OBJECTS := $(WORK_DIR)/crt0.o $(WORK_DIR)/runtime.o $(WORK_DIR)/$(PROGRAM).o

.PHONY: all check-program clean run

all: check-program $(HEX) $(DIS)

# Compile and simulate through the common observation-enabled flow.
run:
	$(MAKE) -C ../tb/verilator run-program PROGRAM=$(PROGRAM)

check-program:
	@case " $(SUPPORTED_PROGRAMS) " in \
		*" $(PROGRAM) "*) ;; \
		*) echo "Unknown PROGRAM=$(PROGRAM). Supported: $(SUPPORTED_PROGRAMS)"; exit 2 ;; \
	esac

$(BIN_DIR) $(WORK_DIR):
	mkdir -p $@

$(WORK_DIR)/crt0.o: $(SOURCE_DIR)/crt0.S | $(WORK_DIR)
	$(CC) $(CPPFLAGS) $(ASFLAGS) -c $< -o $@

$(WORK_DIR)/runtime.o: $(SOURCE_DIR)/runtime.c $(SOURCE_DIR)/runtime.h | $(WORK_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) -c $< -o $@

$(WORK_DIR)/$(PROGRAM).o: $(PROGRAM_SOURCE) $(SOURCE_DIR)/runtime.h | $(WORK_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) -c $< -o $@

ifeq ($(PROGRAM),lenet5)
$(WORK_DIR)/lenet5.o: $(SOURCE_DIR)/lenet5_weights.h
endif

$(SOURCE_DIR)/lenet5_weights.h: ../tools/generate_lenet_weights.py
	python3 $< --output $@

$(ELF): $(OBJECTS) $(LINK_SCRIPT)
	$(CC) $(OBJECTS) $(LDFLAGS) -o $@

$(BIN): $(ELF) | $(BIN_DIR)
	$(OBJCOPY) -O binary $< $@

$(HEX): $(BIN)
	od -An -v -tx4 $< > $@

$(DIS): $(ELF) | $(BIN_DIR)
	$(OBJDUMP) -d -S $< > $@

clean:
	rm -f $(BIN_DIR)/*.bin $(BIN_DIR)/*.hex $(BIN_DIR)/*.dis \
		$(BIN_DIR)/*.o $(BIN_DIR)/*.elf $(BIN_DIR)/*.map
	rm -rf $(WORK_DIR)

ifneq ($(filter $(PROGRAM),resnet50_small alexnet_small mobilenet_small),)
$(WORK_DIR)/$(PROGRAM).o: $(SOURCE_DIR)/network_bench.h $(SOURCE_DIR)/$(PROGRAM)_model.h
endif

$(SOURCE_DIR)/resnet50_small_model.h $(SOURCE_DIR)/alexnet_small_model.h $(SOURCE_DIR)/mobilenet_small_model.h &: ../tools/generate_network_bench.py
	python3 $<
