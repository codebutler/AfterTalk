/* ClassicShare UDP Custom Driver.
 * DRVR resource for handling MacTCP/UDP operations.
 * Called via timer ticks (accRun) for lazy initialization.
 *
 * Driver is installed by ATLK and receives context pointer via open call.
 */

asm(
    "    .section .rsrcheader\n"
    "    .globl __Startup__\n"
    "\n"
    "__Startup__:\n"
    /* DRVR header */
    "    .word 0x6400\n"         /* drvrFlags: dNeedTime|dNeedLock|dRAMBased */
    "    .word 60\n"             /* drvrDelay: 60 ticks = 1 second */
    "    .word 0\n"              /* drvrEMask */
    "    .word 0\n"              /* drvrMenu */
    "    .word drvrOpen - __Startup__\n"
    "    .word drvrPrime - __Startup__\n"
    "    .word drvrControl - __Startup__\n"
    "    .word drvrStatus - __Startup__\n"
    "    .word drvrClose - __Startup__\n"
    /* Driver name (Pascal string) */
    "drvrName:\n"
    "    .byte 6\n"
    "    .ascii \".CSUDP\"\n"
    "    .even\n"
    "\n"
    /* Context pointer - stored by open routine */
    "myContext:\n"
    "    .long 0\n"
    "\n"
    /* MacTCP driver name */
    "ippName:\n"
    "    .byte 4\n"
    "    .ascii \".IPP\"\n"
    "    .even\n"
    "\n"
    /* Open routine - a0=IOParamPtr, a1=DCtlPtr */
    "drvrOpen:\n"
    "    movem.l %a0-%a2,-(%sp)\n"
    /* Enable timer and set flags */
    "    move.w 4(%a1),%d0\n"     /* dCtlFlags */
    "    or.w #0x6400,%d0\n"      /* dNeedTime|dNeedLock|dRAMBased */
    "    or.w #0x0020,%d0\n"      /* dOpened */
    "    move.w %d0,4(%a1)\n"
    "    move.w #60,6(%a1)\n"     /* dCtlDelay = 60 ticks */
    /* Get context from csParam[0] in the open call */
    "    move.l 28(%a0),%d0\n"    /* csParam[0] = context ptr */
    "    lea myContext(%pc),%a2\n"
    "    move.l %d0,(%a2)\n"
    "    move.l %d0,24(%a1)\n"    /* dCtlStorage = context */
    "    movem.l (%sp)+,%a0-%a2\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    /* Prime routine - not used */
    "drvrPrime:\n"
    "    moveq #-1,%d0\n"         /* paramErr */
    "    rts\n"
    "\n"
    /* Control routine - a0=CntrlParamPtr, a1=DCtlPtr */
    "drvrControl:\n"
    "    move.w 26(%a0),%d0\n"    /* csCode */
    "    cmp.w #1,%d0\n"          /* accRun */
    "    beq doAccRun\n"
    "    moveq #-1,%d0\n"         /* paramErr for unknown csCode */
    "    rts\n"
    "\n"
    /* accRun - timer tick handler */
    "doAccRun:\n"
    "    movem.l %d1-%d2/%a0-%a3,-(%sp)\n"
    "    lea myContext(%pc),%a2\n"
    "    move.l (%a2),%a2\n"
    "    tst.l %a2\n"
    "    beq.s accRun_done\n"     /* No context, skip */
    /* Check if MacTCP already opened */
    "    tst.w (%a2)\n"           /* tcpRefNum at offset 0 */
    "    bne.s accRun_done\n"     /* Already initialized */
    /* Try to open MacTCP .IPP */
    "    sub.l #50,%sp\n"
    "    move.l %sp,%a0\n"
    "    moveq #12,%d0\n"
    "accRun_clr:\n"
    "    clr.l (%a0)+\n"
    "    dbf %d0,accRun_clr\n"
    "    clr.w (%a0)\n"
    "    move.l %sp,%a0\n"
    "    lea ippName(%pc),%a1\n"
    "    move.l %a1,18(%a0)\n"    /* ioNamePtr */
    "    .short 0xA000\n"         /* _PBOpenSync */
    "    tst.w %d0\n"
    "    bne.s accRun_no_tcp\n"
    "    move.w 24(%a0),(%a2)\n"  /* Store tcpRefNum */
    /* Create UDP stream */
    "    move.l %sp,%a0\n"
    "    moveq #12,%d0\n"
    "accRun_clr2:\n"
    "    clr.l (%a0)+\n"
    "    dbf %d0,accRun_clr2\n"
    "    clr.w (%a0)\n"
    "    move.l %sp,%a0\n"
    "    move.w (%a2),22(%a0)\n"  /* ioRefNum = tcpRefNum */
    "    move.w #20,26(%a0)\n"    /* csCode = UDPCreate */
    "    move.l 8(%a2),28(%a0)\n" /* rcvBuff = recvBuf from context */
    "    move.w #2048,32(%a0)\n"  /* rcvBuffLen */
    "    clr.l 34(%a0)\n"         /* notifyProc */
    "    clr.w 38(%a0)\n"         /* localPort = 0 (dynamic) */
    "    clr.l 40(%a0)\n"         /* userDataPtr */
    "    .short 0xA004\n"         /* _PBControlSync */
    "    tst.w %d0\n"
    "    bne.s accRun_no_udp\n"
    "    move.l 30(%a0),4(%a2)\n" /* Store udpStream */
    "accRun_no_udp:\n"
    "accRun_no_tcp:\n"
    "    add.l #50,%sp\n"
    "accRun_done:\n"
    "    movem.l (%sp)+,%d1-%d2/%a0-%a3\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    /* Status routine - not used */
    "drvrStatus:\n"
    "    moveq #-1,%d0\n"         /* paramErr */
    "    rts\n"
    "\n"
    /* Close routine - a0=IOParamPtr, a1=DCtlPtr */
    "drvrClose:\n"
    "    movem.l %a0-%a3,-(%sp)\n"
    "    lea myContext(%pc),%a2\n"
    "    move.l (%a2),%a3\n"
    "    tst.l %a3\n"
    "    beq.s close_done\n"
    /* Release UDP stream if we have one */
    "    tst.l 4(%a3)\n"          /* udpStream */
    "    beq.s close_no_stream\n"
    "    sub.l #50,%sp\n"
    "    move.l %sp,%a0\n"
    "    moveq #12,%d0\n"
    "close_clr:\n"
    "    clr.l (%a0)+\n"
    "    dbf %d0,close_clr\n"
    "    clr.w (%a0)\n"
    "    move.l %sp,%a0\n"
    "    move.w (%a3),22(%a0)\n"  /* ioRefNum = tcpRefNum */
    "    move.w #24,26(%a0)\n"    /* csCode = UDPRelease */
    "    move.l 4(%a3),28(%a0)\n" /* udpStream */
    "    .short 0xA004\n"         /* _PBControlSync */
    "    add.l #50,%sp\n"
    "close_no_stream:\n"
    /* Clear context pointer */
    "    lea myContext(%pc),%a2\n"
    "    clr.l (%a2)\n"
    "close_done:\n"
    "    movem.l (%sp)+,%a0-%a3\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    "    .text\n"
);
