    /* ClassicShare UDP ATLK entry stub.
     * Matches AVPN atlk.c __Startup__ structure exactly.
     */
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
myContext:
    .long 0

    .even

doWrite:
    /* LAP write - just return success for now */
    moveq #0,%d0
    jmp (%a0)

doControl:
    /* Handle control commands */
    cmp.w #1,%d0            /* AInstall */
    beq.s install
    cmp.w #2,%d0            /* AShutdown */
    beq.s shutdown
    cmp.w #3,%d0            /* AGetInfo */
    beq.s getinfo
    cmp.w #9,%d0            /* AAddNode */
    beq.s addnode
    cmp.w #11,%d0           /* AGetNodeRef */
    beq.s getnoderef
    /* Default: return paramErr */
    moveq #-50,%d0
    rts

install:
    moveq #0,%d0
    rts

shutdown:
    moveq #0,%d0
    rts

getinfo:
    /* Fill AInfo at A1 - matches AVPN MyControl case AGetInfo */
    move.w #3,(%a1)         /* version = 3 */
    move.w #22,2(%a1)       /* size */
    move.l #9600,4(%a1)     /* speed */
    clr.b 8(%a1)            /* bandwidth */
    clr.b 9(%a1)            /* pad1 */
    clr.b 10(%a1)           /* pad2 */
    clr.b 11(%a1)           /* pad3 */
    clr.b 12(%a1)           /* flags */
    move.b #1,13(%a1)       /* laplen = 1 */
    clr.l 14(%a1)           /* linkaddr[0-3] */
    clr.w 18(%a1)           /* linkaddr[4-5] */
    move.w #1,20(%a1)       /* maxnodes = 1 */
    moveq #0,%d0
    rts

addnode:
    moveq #0,%d0
    rts

getnoderef:
    move.w #0xFFFF,0x2A(%a0)
    moveq #0,%d0
    rts
