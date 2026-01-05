/* ClassicShare UDP ATLK - pure assembly version
 * MacTCP initialization during install.
 *
 * Context structure (40 bytes):
 *   0: tcpRefNum (2 bytes) - MacTCP driver refnum
 *   2: initState (2 bytes) - 0=uninit, 1=initing, 2=ready
 *   4: udpStream (4 bytes) - UDP stream handle
 *   8: recvBuf (4 bytes) - receive buffer for UDP
 *  12: destIP (4 bytes) = 0xFFFFFFFF (broadcast)
 *  16: destPort (2 bytes) = 1029
 *  18: reserved (2 bytes)
 *  20: sendPB (4 bytes) - pointer to send param block (50 bytes)
 *  24: sendWDS (12 bytes) - WDS for send: length(2), ptr(4), 0(2), 0(4)
 *  36: reserved (4 bytes)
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

/* doWrite implementation - NO lazy init, just send if ready */
doWrite_impl:
    movem.l %d1-%d2/%a0-%a4,-(%sp)
    lea myContext(%pc),%a3
    move.l (%a3),%a3
    move.l %a3,%d0
    tst.l %d0
    beq.w doWrite_exit              /* No context */
    cmp.w #2,2(%a3)
    bne.w doWrite_exit              /* MacTCP not ready, skip */
doWrite_send:
    /* UDP send - a3=context */
    /* Use persistent sendPB from context */

    /* Get original a1 (WDS ptr) from stack */
    /* Stack after movem.l: d1,d2,a0,a1,a2,a3,a4 = 7 longs = 28 bytes */
    /* a1 is at offset 12 from sp */
    move.l 12(%sp),%a4          /* a4 = original WDS pointer */

    /* Get sendPB pointer from context */
    move.l 20(%a3),%a0          /* a0 = sendPB */
    move.l %a0,%d0
    tst.l %d0
    beq.w doWrite_exit          /* No sendPB, skip */

    /* Clear and setup param block */
    move.w (%a3),24(%a0)        /* ioCRefNum = tcpRefNum */
    move.w #22,26(%a0)          /* csCode = 22 (UDPWrite) */
    move.l 4(%a3),30(%a0)       /* udpStream */
    clr.w 34(%a0)               /* checkSum = 0 */
    move.l %a4,36(%a0)          /* wdsPtr = caller's WDS */
    move.l 12(%a3),40(%a0)      /* remoteHost = destIP (broadcast) */
    move.w 16(%a3),44(%a0)      /* remotePort = destPort (1029) */
    clr.l 12(%a0)               /* ioCompletion = NULL (fire and forget) */

    .short 0xA404               /* PBControlAsync - MUST be async from LAP handler! */
    /* Ignore errors for now */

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
    movem.l %d1-%d2/%a0-%a4,-(%sp)

    move.l #40,%d0             /* 40-byte context */
    .short 0xA71E              /* NewPtrSysClear */
    move.l %a0,%d0
    tst.l %d0
    beq.w install_fail
    move.l %a0,%a2
    lea myContext(%pc),%a1
    move.l %a0,(%a1)
    move.l #0xFFFFFFFF,12(%a2)
    move.w #1029,16(%a2)

    /* Allocate receive buffer (2048 bytes) */
    move.l #2048,%d0
    .short 0xA71E              /* NewPtrSysClear */
    move.l %a0,%d0
    tst.l %d0
    beq.w install_fail         /* recvBuf alloc failed */
    move.l %a0,8(%a2)

    /* Allocate send param block (50 bytes) */
    move.l #50,%d0
    .short 0xA71E              /* NewPtrSysClear */
    move.l %a0,%d0
    tst.l %d0
    beq.w install_fail         /* sendPB alloc failed */
    move.l %a0,20(%a2)         /* sendPB */

    /* Initialize MacTCP - works if selected after boot when MacTCP is ready */
    move.l %a2,%a3             /* initMacTCP expects context in a3 */
    bsr.w initMacTCP
    tst.w %d0
    bne.s install_init_failed

    /* Two beeps = MacTCP init SUCCESS */
    move.w #30,-(%sp)
    .short 0xA9C8              /* SysBeep */
    move.w #30,-(%sp)
    .short 0xA9C8              /* SysBeep */
    bra.w install_continue

install_init_failed:
    /* MacTCP init failed - skip LAPWriteInsert, just return failure */
    /* One long beep to signal failure */
    move.w #60,-(%sp)
    .short 0xA9C8              /* SysBeep - longer beep */

    movem.l (%sp)+,%d1-%d2/%a0-%a4
    moveq #-1,%d0              /* Return failure */
    rts

install_continue:
    /* MacTCP init succeeded - register LAP handler */
    moveq #2,%d1               /* Protocol type = 2 (Long DDP) */
    moveq #2,%d0               /* LAPWriteInsert */
    moveq #0,%d2               /* Flags */
    lea __Startup__(%pc),%a0
    move.l 0xB18,%a1
    jsr 2(%a1)

    /* Two beeps = install complete with LAP handler registered */
    move.w #30,-(%sp)
    .short 0xA9C8
    move.w #30,-(%sp)
    .short 0xA9C8

    movem.l (%sp)+,%d1-%d2/%a0-%a4
    moveq #0,%d0
    rts

install_fail:
    movem.l (%sp)+,%d1-%d2/%a0-%a4
    moveq #-1,%d0
    rts

/* Initialize MacTCP - called from install (safe context) */
/* a3 = context pointer (preserved across call) */
initMacTCP:
    movem.l %a2-%a4,-(%sp)     /* Save a4 too for zone */
    move.w #1,2(%a3)           /* initState = 1 (initing) */

    /* Save current zone, switch to SystemZone */
    .short 0xA11A              /* GetZone -> a0 */
    move.l %a0,%a4             /* Save old zone in a4 */
    .short 0xA11E              /* SystemZone -> a0 */
    .short 0xA01B              /* SetZone(a0) */

    sub.l #56,%sp              /* Allocate 56 bytes (need room for 54-byte clear) */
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
    bne.w initMacTCP_fail_open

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
    /* Standard MacTCP UDPCreate offsets: stream(28-out), rcvBuff(32), rcvBuffLen(36), notifyProc(38), localPort(42) */
    move.l 8(%a3),32(%a0)      /* rcvBuff */
    move.w #2048,36(%a0)       /* rcvBuffLen */
    clr.l 38(%a0)              /* notifyProc = NULL */
    clr.w 42(%a0)              /* localPort = 0 */
    .short 0xA004              /* PBControlSync */
    tst.w %d0
    bne.w initMacTCP_fail_udp

    move.l 28(%a0),4(%a3)      /* Save udpStream from offset 28 */
    move.w #2,2(%a3)           /* initState = 2 (ready) */
    add.l #56,%sp

    /* Restore zone */
    move.l %a4,%a0
    .short 0xA01B              /* SetZone(a0) */

    movem.l (%sp)+,%a2-%a4
    moveq #0,%d0
    rts

initMacTCP_fail_open:
    /* 3 short beeps = PBOpenSync failed (can't open .IPP driver) */
    move.w #5,-(%sp)
    .short 0xA9C8
    move.w #5,-(%sp)
    .short 0xA9C8
    move.w #5,-(%sp)
    .short 0xA9C8
    bra.s initMacTCP_fail_common

initMacTCP_fail_udp:
    /* 4 short beeps = UDPCreate failed */
    move.w #5,-(%sp)
    .short 0xA9C8
    move.w #5,-(%sp)
    .short 0xA9C8
    move.w #5,-(%sp)
    .short 0xA9C8
    move.w #5,-(%sp)
    .short 0xA9C8

initMacTCP_fail_common:
    clr.w 2(%a3)               /* initState = 0 (uninit) */
    add.l #56,%sp

    /* Restore zone */
    move.l %a4,%a0
    .short 0xA01B              /* SetZone(a0) */

    movem.l (%sp)+,%a2-%a4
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
    sub.l #56,%sp              /* Allocate 56 bytes (need room for 54-byte clear) */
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
    add.l #56,%sp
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

/* showNotification - display a dialog with message
 * Input: a0 = pointer to Pascal string
 * Trashes: d0-d2, a0-a1
 * Uses Notification Manager (NMInstall)
 */
showNotification:
    movem.l %a2-%a3,-(%sp)
    move.l %a0,%a3             /* Save string pointer */

    /* Allocate NMRec (36 bytes) */
    move.l #36,%d0
    .short 0xA71E              /* NewPtrSysClear */
    move.l %a0,%d0
    tst.l %d0
    beq.s showNotif_done
    move.l %a0,%a2             /* a2 = NMRec pointer */

    /* Setup NMRec */
    move.w #8,4(%a2)           /* qType = nmType (8) */
    move.l #-1,20(%a2)         /* nmSound = -1 (system beep) */
    move.l %a3,24(%a2)         /* nmStr = our string */
    move.l #-1,28(%a2)         /* nmResp = -1 (auto-remove) */

    /* NMInstall */
    move.l %a2,%a0
    .short 0xA05E              /* NMInstall */

    /* Wait a moment for user to see it */
    move.l #120,%a0            /* 2 seconds in ticks */
    .short 0xA03B              /* Delay */

    /* NMRemove */
    move.l %a2,%a0
    .short 0xA05F              /* NMRemove */

    /* Free NMRec */
    move.l %a2,%a0
    .short 0xA01F              /* DisposePtr */

showNotif_done:
    movem.l (%sp)+,%a2-%a3
    rts

/* Message strings (Pascal format) */
msgInstall:   .byte 7;  .ascii "Install"
    .even
msgInitTCP:   .byte 10; .ascii "InitMacTCP"
    .even
msgSuccess:   .byte 7;  .ascii "Success"
    .even
msgInitFail:  .byte 8;  .ascii "InitFail"
    .even
