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
     *
     * NOTE: All LEA instructions MUST use PC-relative addressing for
     * position-independent code in flat binaries.
     */
    .section .rsrcheader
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
    .ascii "0.1"
    .byte 16
    .ascii "ClassicShare UDP"

    /* Ensure the entry code is word-aligned. */
    .even

doWrite:
    /*
     * LAP Manager write dispatch entry point.
     * Registers on entry:
     *   D0.b = ENQ flag (0 = process write, non-zero = skip)
     *   D2   = destination address
     *   A0   = return address (use jmp, NOT rts!)
     *   A1   = WDS pointer
     *   A2   = MPP variables pointer
     */
    tst.b %d0
    bne.s .LdoneWrite

    /* Save registers including A0 (return address) */
    movem.l %d0-%d2/%a0-%a2,-(%sp)

    /* Push arguments for csudpAtlkWrite(long destaddr, Ptr wds, Ptr mppvars)
     * GCC 68k: args pushed right-to-left, each as 32-bit value
     */
    move.l %a2,-(%sp)       /* mppvars */
    move.l %a1,-(%sp)       /* wds */
    move.l %d2,-(%sp)       /* destaddr */

    /* Must use PC-relative call for position-independent code */
    lea csudpAtlkWrite(%pc),%a3
    jsr (%a3)

    lea 12(%sp),%sp         /* Pop 3 args (12 bytes) */
    movem.l (%sp)+,%d0-%d2/%a0-%a2

.LdoneWrite:
    moveq #0,%d0
    jmp (%a0)               /* Return via A0, not rts! */

doControl:
    /*
     * LAP Manager control dispatch entry point.
     * Registers on entry:
     *   D0.w = command (AInstall, AShutdown, AGetInfo, etc.)
     *   D1.l = context
     *   D4.l = port
     *   A0   = pbuff (parameter block)
     *   A1   = buffer
     * Returns: D0 = result code
     */
    /* Save registers (not D0 - we need it for return value) */
    movem.l %d1-%d4/%a0-%a2,-(%sp)

    /* Push arguments for csudpAtlkControl(short cmd, long ctx, long port, char *buffer, char *pbuff)
     * GCC 68k: args pushed right-to-left
     */
    move.l %a0,-(%sp)       /* pbuff */
    move.l %a1,-(%sp)       /* buffer */
    move.l %d4,-(%sp)       /* port (note: D4, not D2!) */
    move.l %d1,-(%sp)       /* ctx */
    ext.l %d0               /* Sign-extend cmd from word to long */
    move.l %d0,-(%sp)       /* cmd */

    /* Must use PC-relative call for position-independent code */
    lea csudpAtlkControl(%pc),%a3
    jsr (%a3)

    /* D0 now contains the return value - don't clobber it */
    lea 20(%sp),%sp         /* Pop 5 args (20 bytes) */
    movem.l (%sp)+,%d1-%d4/%a0-%a2

    rts

LAPWriteInsert:
    /* Call LAPMgr with command 2 to install our write hook.
     * C calling convention: first arg in D0 (ctx), second in D1 (port)
     * But we need port in D4 for LAPMgr.
     */
    move.l %d1,%d4          /* port -> D4 */
    move.b #0,%d1
    move.l %d0,-(%sp)       /* save ctx (though we don't use it) */
    moveq #2,%d0            /* command 2 = insert */
    moveq #0,%d2
    lea __Startup__(%pc),%a0  /* PC-relative! */
    move.l 0xB18,%a1
    jsr 2(%a1)
    move.l (%sp)+,%d0
    rts

LAPWriteRemove:
    /* Call LAPMgr with command 3 to remove our write hook.
     * C calling convention: first arg in D0 (port)
     */
    move.l %d0,%d4          /* port -> D4 */
    moveq #3,%d0
    move.l 0xB18,%a1
    jsr 2(%a1)
    rts

GetSetContextPointer:
    /* Small global pointer storage for the ATLK context.
     * GCC 68k stack-based calling convention:
     *   4(sp) = ctx (Ptr, 4 bytes)
     *   8(sp) = set (char, passed as 4-byte value, actual byte at 11(sp))
     * Returns stored pointer in D0.
     */
    move.b 11(%sp),%d0      /* get 'set' flag (low byte of 4-byte arg) */
    tst.b %d0
    bne .Lsetpointer
    lea .Lpointerdata(%pc),%a1  /* PC-relative! */
    move.l (%a1),%d0        /* return stored pointer in D0 */
    rts
.Lsetpointer:
    lea .Lpointerdata(%pc),%a1  /* PC-relative! */
    move.l 4(%sp),%d0       /* get ctx from stack */
    move.l %d0,(%a1)        /* store it */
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
    lea Read(%pc),%a4       /* PC-relative! */
    move.l 4(%sp),%a2
    move.l 8(%sp),%a3
    move.l #0xFFFF0000,%d2
    move.b 19(%sp),%d2      /* laptype is 4th byte of 4th arg */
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
    /* ReadPacket: LAP Manager calls with D3=len, A3=buffer
     * C function: unsigned long ReadPacket(Ptr buffer, unsigned long len)
     * Returns remaining byte count in D1, advances A3 by bytes read.
     */
    movem.l %d2/%a0-%a3,-(%sp)
    move.l %d3,-(%sp)           /* push len (2nd arg) */
    move.l %a3,-(%sp)           /* push buffer (1st arg) */
    /* Must use PC-relative call for position-independent code */
    lea ReadPacket(%pc),%a0
    jsr (%a0)
    addq.l #8,%sp               /* pop 2 args */
    move.l %d0,%d1              /* remaining count -> D1 */
    movem.l (%sp)+,%d2/%a0-%a3
    add.l %d3,%a3               /* advance A3 by requested len */
    sub.l %d1,%a3               /* back up by remaining (not read) */
    tst.l %d1                   /* set Z flag based on remaining */
    rts
.LRdRest:
    /* ReadRest: LAP Manager calls with D3=len, A3=buffer
     * C function: long ReadRest(Ptr buffer, unsigned long len)
     * Returns delta (requested - actual) in D3, advances A3 by bytes read.
     */
    movem.l %d2/%a0-%a2,-(%sp)
    move.l %d3,-(%sp)           /* push len (2nd arg) */
    move.l %a3,-(%sp)           /* push buffer (1st arg) */
    /* Must use PC-relative call for position-independent code */
    lea ReadRest(%pc),%a0
    jsr (%a0)
    addq.l #8,%sp               /* pop 2 args */
    move.l %d3,%d1              /* save original len */
    move.l %d0,%d3              /* delta -> D3 */
    movem.l (%sp)+,%d2/%a0-%a2
    sub.l %d3,%d1               /* actual bytes = len - delta */
    add.l %d1,%a3               /* advance A3 by actual bytes read */
    moveq #0,%d0                /* clear D0 (success) */
    rts
