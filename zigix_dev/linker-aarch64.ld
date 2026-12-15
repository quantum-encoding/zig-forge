/* ARM64 Linker Script for Zigix
 *
 * The kernel is linked in the upper half of the address space, at
 * KERNEL_VA_BASE + its physical load address, and loaded at the physical
 * address: every section's load address (LMA) is its link address (VMA)
 * minus KERNEL_VA_BASE. The entry point in the ELF header is the PHYSICAL
 * address of _start, which is where a loader with the MMU off has to jump.
 *
 * Load address is configurable via -Dload_addr= in build.zig:
 *   0x40080000 — QEMU virt (default)
 *   0x80000    — Raspberry Pi 4/5 (kernel8.img)
 *   0x40000000 — U-Boot standard load address
 *
 * Override: zig build -Darch=aarch64 -Dload_addr=0x80000
 */

ENTRY(_start_phys)

/* Default load address — overridable via --defsym __load_addr=0xNNNN */
PROVIDE(__load_addr = 0x40080000);

/* Must match mmu.KERNEL_VA_BASE. */
KERNEL_VA_BASE = 0xFFFF000000000000;

SECTIONS
{
    . = KERNEL_VA_BASE + __load_addr;

    .text : AT(ADDR(.text) - KERNEL_VA_BASE) {
        *(.text._start)
        *(.text .text.*)
    }

    .rodata : AT(ADDR(.rodata) - KERNEL_VA_BASE) ALIGN(4K) {
        *(.rodata .rodata.*)
    }

    .data : AT(ADDR(.data) - KERNEL_VA_BASE) ALIGN(4K) {
        *(.data .data.*)
    }

    .bss : AT(ADDR(.bss) - KERNEL_VA_BASE) ALIGN(4K) {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        __bss_end = .;
    }

    . = ALIGN(16);

    /* 64KB kernel stack */
    . += 64K;
    __stack_top = .;

    _start_phys = _start - KERNEL_VA_BASE;

    /DISCARD/ : {
        *(.comment)
        *(.note*)
        *(.eh_frame*)
    }
}
