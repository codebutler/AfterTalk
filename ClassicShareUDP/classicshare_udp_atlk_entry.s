    /* ClassicShare UDP ATLK entry stub.
     *
     * The ATLK resource is called by the LAP Manager. The entry point is
     * a tiny assembly shim that dispatches:
     *  - "write" path for outgoing packets (D0 == 0, ENQ check).
     *  - "control" path for AInstall/AShutdown/AGetInfo/etc.
     *
     * We also provide small assembly helpers for:
     *  - Installing/removing LAPWrite hooks.
     *  - Storing a global context pointer.
     *  - Calling LAP read dispatch with the correct registers.
     *  - Read/ReadRest glue for LAP to consume UDP payloads.
     */
    .text
    .globl __Startup__
    .globl csudpAtlkWrite
    .globl csudpAtlkControl
    .globl LAPWriteInsert
    .globl LAPWriteRemove
    .globl GetSetContextPointer
    .globl CallLAPReadDispatch
    .globl Read
    .globl ReadPacket
    .globl ReadRest

/* Resource entry point. This label must be the first symbol. */
__Startup__:
    /* Header fields required by the ATLK format. */
    bra.s doWrite
    bra.s doControl
    .word 0
    .word 8
    .word 0x0004
    .word 0x8000
    .word 0
    .byte 3
    .ascii "1.0"
    .byte 21
    .ascii "ClassicShare UDP ATLK"

doWrite:
    /* D0 contains an ENQ flag; when non-zero, skip our write path. */
    tst.b %d0
    bne .LdoneWrite
    /* Save registers expected by the caller, then call C write handler. */
    movem.l %a0/%a1/%a2/%d2,-(%sp)
    move.l %a2,%a0
    jsr csudpAtlkWrite
    movem.l (%sp)+,%a0/%a1/%a2/%d2
.LdoneWrite:
    /* Return through the original LAP write routine in A0. */
    moveq #0,%d0
    jmp (%a0)

doControl:
    /* Save registers, then call C control handler. */
    movem.l %a0-%a2/%d1-%d4,-(%sp)
    move.l %d4,%d2
    jsr csudpAtlkControl
    movem.l (%sp)+,%a0-%a2/%d1-%d4
    rts

LAPWriteInsert:
    /* Call LAPMgr with command 2 to install our write hook. */
    move.l %d0,%d4
    move.b #0,%d1
    moveq #2,%d0
    moveq #0,%d2
    lea __Startup__,%a0
    move.l 0xB18,%a1
    jsr 2(%a1)
    rts

LAPWriteRemove:
    /* Call LAPMgr with command 3 to remove our write hook. */
    move.l %d0,%d4
    moveq #3,%d0
    move.l 0xB18,%a1
    jsr 2(%a1)
    rts

GetSetContextPointer:
    /* Small global pointer storage for the ATLK context. */
    cmp #0,%d0
    bne .Lsetpointer
    lea .Lpointerdata,%a0
    move.l (%a0),%a0
    bra .Lexit
.Lsetpointer:
    lea .Lpointerdata,%a1
    move.l %a0,(%a1)
.Lexit:
    rts
.Lpointerdata:
    .long 0

CallLAPReadDispatch:
    /* Set up LAP read dispatch registers and call LAPMgr.
     * Stack args (68k C):
     *   4(sp)  = mppvars
     *   8(sp)  = buffer (mppvars + 6)
     *  12(sp)  = length
     *  16(sp)  = laptype (byte)
     */
    lea Read,%a4
    move.l 4(%sp),%a2
    move.l 8(%sp),%a3
    move.l #0xFFFF0000,%d2
    move.b 16(%sp),%d2
    move.l 12(%sp),%d1
    moveq #1,%d0
    move.l 0xB18,%a1
    jsr 2(%a1)
    rts

Read:
    /* Entry used by LAP to read packet bytes from our buffered UDP payload. */
    bra.s .LRdPkt
    bra.s .LRdRest
.LRdPkt:
    /* ReadPacket returns remaining byte count in D0. */
    movem.l %d2/%a0-%a3,-(%sp)
    move.l %d3,%d0
    move.l %a3,%a0
    move.l %d3,-(%sp)
    jsr ReadPacket
    move.l %d0,%d1
    move.l #0,%d3
    move.l (%sp)+,%d0
    movem.l (%sp)+,%d2/%a0-%a3
    add.l %d0,%a3
    tst.l %d3
    rts
.LRdRest:
    /* ReadRest returns a signed delta between requested and actual bytes. */
    movem.l %d2/%a0-%a3,-(%sp)
    move.l %d3,%d0
    move.l %a3,%a0
    move.l %d3,-(%sp)
    jsr ReadRest
    move.l %d0,%d3
    move.l (%sp)+,%d0
    sub.l %d3,%d0
    movem.l (%sp)+,%d2/%a0-%a3
    add.l %d0,%a3
    move.l #0,%d0
    tst.l %d0
    rts
