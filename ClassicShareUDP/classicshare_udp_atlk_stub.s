    /* Minimal ATLK stub - just returns without doing anything */
    .section .rsrcheader
    .globl __Startup__

__Startup__:
    bra.s doWrite
    bra.s doControl
    .word 0
    .word 8
    .word 0x0004
    .word 0x8000
    .word 0
    .byte 3
    .ascii "0.1"
    .byte 16
    .ascii "ClassicShare UDP"
    .even

doWrite:
    /* Just return success */
    moveq #0,%d0
    jmp (%a0)

doControl:
    /* Return 0 for all commands */
    moveq #0,%d0
    rts
