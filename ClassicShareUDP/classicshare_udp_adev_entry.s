    /* ClassicShare UDP ADEV entry stub.
     * Matches AVPN 0.4.9.1 adev.c exactly.
     */
    .section .rsrcheader
    .globl __Startup__

__Startup__:
    bra.s start
    .long 0
    .word 8
    .word 0x0004
    .word 0x8000
    .word 0
    .byte 3
    .ascii "1.0"
myname:
    .byte 16
    .ascii "ClassicShare UDP"

    .even

start:
    cmp #0x65,%d0
    beq myGetADEV
    cmp #0x66,%d0
    beq mySelectADEV
    rts

myGetADEV:
    lea myname(%pc),%a0
    addq.w #1,%d2
    cmp #1,%d2
    bne.s nomore
    move.b #0xFF,%d0
    rts
notme:
    clr.b %d0
    rts
nomore:
    move.b #1,%d0
    rts

mySelectADEV:
    move.l #0x00AC0000,%d1    /* ATLK resource ID 172 (0xAC) in high word */
    rts
