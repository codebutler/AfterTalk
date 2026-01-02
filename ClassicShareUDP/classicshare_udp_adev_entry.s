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
    .section .rsrcheader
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

    /* Ensure the entry code is word-aligned. */
    .even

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
    /* Always advertise the entry (same approach as AppleTalk over IP). */
    move.b #0xFF,%d0
    moveq #1,%d2
    rts

mySelectADEV:
    /*
     * SelectADEV: User selected this ADEV in the control panel.
     * Registers on entry:
     *   D1.l = current PRAM value
     *   D2.l = token from GetADEV
     * Returns:
     *   D1.l = new PRAM value to store
     */
    movem.l %d0/%d2/%a0-%a2,-(%sp)

    /* Push arguments for csudpSelectADEV(unsigned long currentD1, unsigned long token) */
    move.l %d2,-(%sp)       /* token */
    move.l %d1,-(%sp)       /* currentD1 */

    jsr csudpSelectADEV

    lea 8(%sp),%sp          /* Pop 2 args */
    move.l %d0,%d1          /* Return value goes in D1 */

    movem.l (%sp)+,%d0/%d2/%a0-%a2
    rts
