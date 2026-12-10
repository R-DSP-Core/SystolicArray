OUTPUT_ARCH(riscv)
ENTRY(_start)

/* NPU内部SPM空间与CPU主存空间独立；相同数值不表示同一存储器。
 * SPM地址仅使用低20位。这里只导出绝对符号，不为SPM分配ELF段。
 * 旧MMIO路径仍使用0x500xxxxx；新2D DMA描述符使用下列偏移。
 */
__npu_spm_base = 0x00000000;
__npu_spm_size = 0x00100000;
__npu_spm_limit = 0x00100000; /* 开区间上界 */
__npu_a_spm_offset = 0x00000000;
__npu_b_spm_offset = 0x00010000;
__npu_c_spm_offset = 0x00020000;

MEMORY
{
  RAM (rwx) : ORIGIN = 0x00000000, LENGTH = 16M
  EXTERNAL (rw) : ORIGIN = 0x01000000, LENGTH = 112M
}

SECTIONS
{
  .text :
  {
    KEEP(*(.text.init))
    *(.text .text.*)
  } > RAM

  .rodata :
  {
    *(.rodata .rodata.*)
  } > RAM

  .data :
  {
    *(.data .data.*)
    *(.sdata .sdata.*)
  } > RAM

  . = ALIGN(4);
  __bss_start = .;
  .bss (NOLOAD) :
  {
    *(.bss .bss.*)
    *(.sbss .sbss.*)
    *(COMMON)
  } > RAM
  . = ALIGN(4);
  __bss_end = .;

  __stack_top = ORIGIN(RAM) + LENGTH(RAM);

  /* Offline model constants occupy a separate external-memory region. */
  .model_weights :
  {
    *(.model_weights)
  } > EXTERNAL

  /* 整网验证保留所有中间张量，和只读权重分节，二者共享外部主存。 */
  .tensor_workspace : ALIGN(8)
  {
    *(.tensor_workspace)
  } > EXTERNAL

  /DISCARD/ :
  {
    *(.comment)
    *(.eh_frame*)
  }
}

ASSERT(__bss_end < (__stack_top - 4096), "program overlaps the 4 KiB stack")
