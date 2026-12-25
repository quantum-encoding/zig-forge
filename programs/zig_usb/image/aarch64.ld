ENTRY(_start)
SECTIONS {
  . = 0x40200000;
  .text : { *(.text.boot) *(.text .text.*) } :text
  .rodata : { *(.rodata .rodata.*) } :text
  .data : { *(.data .data.*) *(.got .got.*) } :text
  .bss : { *(.bss .bss.*) *(COMMON) } :text
  /DISCARD/ : { *(.eh_frame*) *(.comment) }
}
PHDRS { text PT_LOAD FLAGS(7); }
