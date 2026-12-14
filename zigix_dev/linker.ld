OUTPUT_FORMAT(elf64-x86-64)
ENTRY(_start)

/* No PHDRS block: with explicit PHDRS, lld emits the RW segment with
   filesz == memsz, materializing ~100 MB of .bss zeros into the ELF
   (which overflowed the GCE image's ESP). Auto-generated program
   headers give .bss a proper zero-fill (filesz < memsz) segment —
   same approach as linker-aarch64.ld. Limine and BOOTX64 both
   zero-fill memsz beyond filesz. */

SECTIONS
{
    /* Higher half kernel base address */
    . = 0xFFFFFFFF80000000;

    .text : {
        *(.text .text.*)
    }

    . = ALIGN(4K);

    .rodata : {
        *(.rodata .rodata.*)
    }

    . = ALIGN(4K);

    .data : {
        *(.data .data.*)
        /* Limine request structs — must be in a writable, loadable segment */
        *(.limine_reqs)
    }

    . = ALIGN(4K);

    .bss : {
        __bss_start = .;
        *(COMMON)
        *(.bss .bss.*)
        __bss_end = .;
    }

    __kernel_end = .;

    /DISCARD/ : {
        *(.eh_frame*)
        *(.note .note.*)
    }
}
