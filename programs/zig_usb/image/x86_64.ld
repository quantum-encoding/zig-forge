ENTRY(_start)
SECTIONS {
  . = 0x100000;
  .note.Xen : { KEEP(*(.note.Xen)) } :text :note
  .text : { *(.text.boot) *(.text .text.*) } :text
  .rodata : { *(.rodata .rodata.*) } :text
  .data : { *(.data .data.*) *(.got .got.*) } :text
  .bss : { *(.bss .bss.*) *(COMMON) } :text
  /DISCARD/ : { *(.eh_frame*) *(.comment) }
}
PHDRS { text PT_LOAD FLAGS(7); note PT_NOTE FLAGS(4); }
