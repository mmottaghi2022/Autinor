/* test-qemu.ld -- where QEMU's mps2-an385 maps code and RAM.
 *
 * Used only by tests/run-c-tests-qemu.ps1 to execute a host-side test on the emulated Cortex-M3.
 * The firmware's own linker script is app/stm32f10x_flash.ld and is not involved.
 */
ENTRY(Reset_Handler)
_estack = ORIGIN(RAM) + LENGTH(RAM);

MEMORY
{
    CODE (rx)  : ORIGIN = 0x00000000, LENGTH = 4M
    RAM  (rwx) : ORIGIN = 0x20000000, LENGTH = 4M
}

SECTIONS
{
    .isr_vector : { KEEP(*(.isr_vector)) } > CODE
    .text   : { *(.text*) *(.rodata*) . = ALIGN(4); } > CODE
    .ARM.exidx : { *(.ARM.exidx*) } > CODE
    _sidata = LOADADDR(.data);
    .data   : { _sdata = .; *(.data*) . = ALIGN(4); _edata = .; } > RAM AT > CODE
    .bss    : { _sbss = .; *(.bss*) *(COMMON) . = ALIGN(4); _ebss = .; } > RAM
}
