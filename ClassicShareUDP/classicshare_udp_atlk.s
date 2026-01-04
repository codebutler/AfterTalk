/* ClassicShare UDP ATLK - pure assembly version
 * Lazy MacTCP initialization in doWrite handler.
 *
 * Context structure (32 bytes):
 *   0: tcpRefNum (2 bytes) - MacTCP driver refnum
 *   2: initState (2 bytes) - 0=uninit, 1=initing, 2=ready
 *   4: udpStream (4 bytes) - UDP stream handle
 *   8: recvBuf (4 bytes) - receive buffer for UDP
 *  12: destIP (4 bytes) = 0xFFFFFFFF (broadcast)
 *  16: destPort (2 bytes) = 1029
 *  18: srcNode (1 byte)
 *  19: reserved (13 bytes)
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
ippName:
    .byte 4
    .ascii ".IPP"
    .even

/* Trampolines - must be within 127 bytes of header */
doWrite:
    bra.w doWrite_impl
doControl:
    bra.w doControl_impl

/* doWrite implementation - lazy MacTCP init */
doWrite_impl:
    tst.b %d0
    bne.w doWrite_done
    movem.l %d1-%d2/%a0-%a4,-(%sp)
    lea myContext(%pc),%a3
    move.l (%a3),%a3
    move.l %a3,%d0
    tst.l %d0
    beq.w doWrite_exit
    cmp.w #2,2(%a3)
    beq.w doWrite_send
    tst.w 2(%a3)
    bne.w doWrite_exit
    bsr.w initMacTCP
    tst.w %d0
    bne.w doWrite_exit
doWrite_send:
    /* TODO: UDP send code here */
doWrite_exit:
    movem.l (%sp)+,%d1-%d2/%a0-%a4
doWrite_done:
    moveq #0,%d0
    jmp (%a0)

/* doControl implementation */
doControl_impl:
    cmp.w #1,%d0
    beq.w doControl_install
    cmp.w #2,%d0
    beq.w doControl_shutdown
    cmp.w #3,%d0
    beq.w getinfo
    cmp.w #9,%d0
    beq.w addnode
    cmp.w #11,%d0
    beq.w getnoderef
    moveq #-50,%d0
    rts

doControl_install:
    bra.w install
doControl_shutdown:
    bra.w shutdown

getinfo:
    move.w #3,(%a1)
    move.w #22,2(%a1)
    move.l #9600,4(%a1)
    clr.b 8(%a1)
    clr.b 9(%a1)
    clr.b 10(%a1)
    clr.b 11(%a1)
    clr.b 12(%a1)
    move.b #1,13(%a1)
    clr.l 14(%a1)
    clr.w 18(%a1)
    move.w #1,20(%a1)
    moveq #0,%d0
    rts

addnode:
    moveq #0,%d0
    rts

getnoderef:
    move.w #0xFFFF,0x2A(%a0)
    moveq #0,%d0
    rts

install:
    movem.l %d1-%d2/%a0-%a3,-(%sp)
    move.l #32,%d0
    .short 0xA71E              /* NewPtrSysClear */
    move.l %a0,%d0
    tst.l %d0
    beq.w install_fail
    move.l %a0,%a2
    lea myContext(%pc),%a1
    move.l %a0,(%a1)
    move.l #0xFFFFFFFF,12(%a2)
    move.w #1029,16(%a2)
    move.l #2048,%d0
    .short 0xA71E              /* NewPtrSysClear */
    move.l %a0,8(%a2)
    move.l 20(%sp),%d1
    moveq #2,%d0
    moveq #0,%d2
    lea __Startup__(%pc),%a0
    move.l 0xB18,%a1
    jsr 2(%a1)
    movem.l (%sp)+,%d1-%d2/%a0-%a3
    moveq #0,%d0
    rts

install_fail:
    movem.l (%sp)+,%d1-%d2/%a0-%a3
    moveq #-1,%d0
    rts

/* Initialize MacTCP - called from doWrite_impl */
/* a3 = context pointer (preserved across call) */
initMacTCP:
    movem.l %a2-%a3,-(%sp)
    move.w #1,2(%a3)           /* initState = 1 (initing) */
    sub.l #50,%sp
    move.l %sp,%a0
    moveq #12,%d0
initMacTCP_clr:
    clr.l (%a0)+
    dbf %d0,initMacTCP_clr
    clr.w (%a0)
    move.l %sp,%a0
    lea ippName(%pc),%a1
    move.l %a1,18(%a0)         /* ioNamePtr */
    .short 0xA000              /* PBOpenSync */
    tst.w %d0
    bne.w initMacTCP_fail
    move.w 24(%a0),(%a3)       /* Save tcpRefNum */
    move.l %sp,%a0
    moveq #12,%d0
initMacTCP_clr2:
    clr.l (%a0)+
    dbf %d0,initMacTCP_clr2
    clr.w (%a0)
    move.l %sp,%a0
    move.w (%a3),24(%a0)       /* ioCRefNum = tcpRefNum */
    move.w #20,26(%a0)         /* csCode = 20 (UDPCreate) */
    move.l 8(%a3),28(%a0)      /* rcvBuff */
    move.w #2048,32(%a0)       /* rcvBuffLen */
    clr.l 34(%a0)              /* notifyProc = NULL */
    clr.w 38(%a0)              /* localPort = 0 */
    clr.l 40(%a0)              /* userDataPtr = NULL */
    .short 0xA004              /* PBControlSync */
    tst.w %d0
    bne.w initMacTCP_fail
    move.l 30(%a0),4(%a3)      /* Save udpStream */
    move.w #2,2(%a3)           /* initState = 2 (ready) */
    add.l #50,%sp
    movem.l (%sp)+,%a2-%a3
    moveq #0,%d0
    rts
initMacTCP_fail:
    clr.w 2(%a3)               /* initState = 0 (uninit) */
    add.l #50,%sp
    movem.l (%sp)+,%a2-%a3
    moveq #-1,%d0
    rts

shutdown:
    movem.l %a0-%a3,-(%sp)
    moveq #3,%d0
    move.l 0xB18,%a1
    jsr 2(%a1)
    lea myContext(%pc),%a1
    move.l (%a1),%a2
    move.l %a2,%d0
    tst.l %d0
    beq.w shutdown_done
    clr.l (%a1)
    tst.l 4(%a2)
    beq.w shutdown_no_udp
    sub.l #50,%sp
    move.l %sp,%a0
    moveq #12,%d0
shutdown_clr:
    clr.l (%a0)+
    dbf %d0,shutdown_clr
    clr.w (%a0)
    move.l %sp,%a0
    move.w (%a2),24(%a0)       /* ioCRefNum = tcpRefNum */
    move.w #24,26(%a0)         /* csCode = 24 (UDPRelease) */
    move.l 4(%a2),30(%a0)      /* udpStream */
    .short 0xA004              /* PBControlSync */
    add.l #50,%sp
shutdown_no_udp:
    move.l 8(%a2),%a0
    move.l %a0,%d0
    tst.l %d0
    beq.w shutdown_no_buf
    .short 0xA01F              /* DisposePtr */
shutdown_no_buf:
    move.l %a2,%a0
    .short 0xA01F              /* DisposePtr */
shutdown_done:
    movem.l (%sp)+,%a0-%a3
    moveq #0,%d0
    rts
