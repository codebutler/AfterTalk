    /* ClassicShare UDP ADEV entry stub.
     *
     * The Network control panel calls the ADEV resource by jumping to the
     * first instruction in the resource. There is no C calling convention
     * here, so we use a small assembly shim to:
     *  - Branch based on D0 (GetADEV vs SelectADEV).
     *  - Return A0 as a Pascal string pointer for the icon label.
     *  - Return D0 as the status flag for GetADEV.
     *  - Return D1 as the parameter RAM value for SelectADEV.
     *
     * This file stays minimal: all UI and PRAM logic lives in C.
     */
    .text
    .globl __Startup__
    .globl csudpSelectADEV

/* Resource entry point. This label must be the first symbol. */
__Startup__:
    /* Header fields required by the ADEV format. These are interpreted
     * by the system and the Network control panel.
     */
    bra.s start
    .long 0
    .word 8
    .word 0x0004
    .word 0x8000
    .word 0
    .byte 3
    .ascii "1.0"
myname:
    /* Pascal string for the ADEV name shown under the icon. */
    .byte 16
    .ascii "ClassicShare UDP"

start:
    /* D0 contains the call selector. */
    cmp #0x65,%d0
    beq myGetADEV
    cmp #0x66,%d0
    beq mySelectADEV
    rts

myGetADEV:
    /* Return the name pointer in A0. */
    lea myname,%a0
    /* D2 is used to enumerate multiple entries per ADEV. We only have one. */
    addq.w #1,%d2
    cmp #1,%d2
    bne.s .Lnomore
    /* Check if parameter RAM indicates this ADEV was selected.
     * D1 contains the PRAM value; the high word holds our 'CS' signature.
     */
    move.l %d1,%d3
    swap %d3
    cmp.w #0x4353,%d3
    bne.s .Lnotme
    /* D0 = -1 (0xFF) means "this is the current selection". */
    move.b #0xFF,%d0
    rts
.Lnotme:
    /* D0 = 0 means "available, but not selected". */
    clr.b %d0
    rts
.Lnomore:
    /* D0 = 1 means "no more selections". */
    move.b #1,%d0
    rts

mySelectADEV:
    /* Call into C to show options and compute PRAM value.
     * We pass D1 (current PRAM) and D2 (GetADEV token) on the stack.
     * Return value is in D0 and must be moved to D1 for the caller.
     */
    move.l %d1,-(%sp)
    move.l %d2,-(%sp)
    jsr csudpSelectADEV
    addq.l #8,%sp
    move.l %d0,%d1
    rts
