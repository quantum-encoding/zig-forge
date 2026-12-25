// A guest that does nothing but odd things to the arm64 machine: random writes and reads of
// every width at its devices and between them, queues of random descriptors, random calls to
// PSCI. It is an Image; tools/check_macos.py assembles it, puts a seed in it and runs it.
// At the end it prints K and switches off.
    .text
start:
    b go
    .long 0
    .quad 0                     // text_offset
    .quad 0x200000              // image_size
    .quad 0x0a
    .quad 0, 0, 0
    .ascii "ARM\x64"
    .long 0
seed: .quad 1
count: .quad 200000
go: adr x28, start
    adr x1, vectors
    msr vbar_el1, x1
    isb
    ldr x20, seed
    ldr x21, count
loop:
    // xorshift
    eor x20, x20, x20, lsl #13
    eor x20, x20, x20, lsr #7
    eor x20, x20, x20, lsl #17
    subs x21, x21, #1
    b.eq done
    // Where: the serial port, the clock, virtio slots, the holes, the interrupt controller.
    and x1, x20, #7
    adr x2, places
    ldr x2, [x2, x1, lsl #3]
    ubfx x3, x20, #8, #14
    add x2, x2, x3
    ubfx x4, x20, #24, #4
    lsr x5, x20, #32
    // Small numbers get further than big ones.
    tbz x20, #30, 1f
    and x5, x5, #0xff
1:  tbz x20, #29, 2f            // and the queues lie in RAM
    lsl x5, x5, #12
    and x5, x5, #0xffff000
2:  adr x6, table
    add x6, x6, x4, lsl #3
    br x6
table:
    strb w5, [x2]
    b loop
    strh w5, [x2]
    b loop
    b word
    b loop
    b wide
    b loop
    ldrb w5, [x2]
    b loop
    ldrsb x5, [x2]
    b loop
    ldrsh w5, [x2]
    b loop
    b lword
    b loop
    b word
    b loop
    b word
    b loop
    b word
    b loop
    b start_device
    b loop
    b call
    b loop
    str wzr, [x2]
    b loop
    ldr wzr, [x2]
    b loop
    b word
    b loop
word:
    and x2, x2, #~3
    str w5, [x2]
    b loop
lword:
    and x2, x2, #~3
    ldrsw x5, [x2]
    b loop
wide:
    and x2, x2, #~7
    str x5, [x2]
    b loop
start_device:                   // bring a device up to where its queues are served
    and x1, x5, #3
    mov x2, #0x0a000000
    add x2, x2, x1, lsl #9
    mov w3, #0
    str w3, [x2, #0x70]
    mov w3, #3
    str w3, [x2, #0x70]
    mov w3, #1
    str w3, [x2, #0x24]
    str w3, [x2, #0x20]
    mov w3, #11
    str w3, [x2, #0x70]
    ubfx w3, w20, #12, #1
    str w3, [x2, #0x30]
    mov w3, #8
    str w3, [x2, #0x38]
    mov x3, #0x40100000
    str w3, [x2, #0x80]
    str wzr, [x2, #0x84]
    // Eight descriptors and a ring of random numbers, mostly of the right order.
    mov x7, x20
    mov x8, #0
3:  eor x7, x7, x7, lsl #13
    eor x7, x7, x7, lsr #7
    eor x7, x7, x7, lsl #17
    and x9, x7, #0xffff
    add x9, x9, x3
    str x9, [x3, x8]
    add x10, x8, #8
    ubfx x11, x7, #20, #12
    and x12, x7, #0x7000000000000
    orr x11, x11, x12, lsr #16
    and x12, x7, #0x7000000000
    orr x11, x11, x12, lsl #12
    str x11, [x3, x10]
    add x8, x8, #16
    cmp x8, #128
    b.ne 3b
    add x4, x3, #0x1000
    str w4, [x2, #0x90]
    str wzr, [x2, #0x94]
    add x6, x3, #0x2000
    str w6, [x2, #0xa0]
    str wzr, [x2, #0xa4]
    // The same place for version 1, whose available ring follows the descriptors.
    mov w9, #4096
    str w9, [x2, #0x28]
    str w9, [x2, #0x3c]
    lsr w9, w3, #12
    str w9, [x2, #0x40]
    mov w9, #1
    str w9, [x2, #0x44]
    mov w9, #15
    str w9, [x2, #0x70]
    and x9, x7, #0x0007000700070007
    str w9, [x4, #4]
    str w9, [x3, #0x84]
    lsr x9, x9, #32
    str w9, [x4, #8]
    str w9, [x3, #0x88]
    ubfx w9, w20, #14, #3
    strh w9, [x4, #2]
    strh w9, [x3, #0x82]
    ubfx w9, w20, #12, #1
    str w9, [x2, #0x50]
    b loop
call:                           // PSCI without the functions that end the run
    mov w0, #0x84000000
    and w1, w20, #0x40000000
    orr w0, w0, w1
    ubfx w1, w20, #16, #5
    cmp w1, #2
    b.eq loop
    cmp w1, #3
    b.eq loop
    cmp w1, #8
    b.eq loop
    cmp w1, #9
    b.eq loop
    orr w0, w0, w1
    mov x1, x5
    lsr x2, x20, #5
    mov x3, x20
    hvc #0
    b loop
done:
    mov x2, #0x09000000
    mov w3, #0x301
    str w3, [x2, #0x30]
    mov w3, #'K'
    str w3, [x2]
    mov w0, #0x0008
    movk w0, #0x8400, lsl #16
    hvc #0
    b .
    .p2align 3
places:
    .quad 0x09000000, 0x09010000, 0x0a000000, 0x0a000000, 0x0a000200, 0x0b000000, 0x3f000000, 0x0a000000
    // An exception is not the machine's fault: go on with the next number.
    .p2align 11
vectors:
    .rept 16
    .p2align 7
    adr x9, loop
    msr elr_el1, x9
    mov x9, #0x3c5
    msr spsr_el1, x9
    eret
    .endr
