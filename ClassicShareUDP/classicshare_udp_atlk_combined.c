/* ClassicShare UDP ATLK combined C file.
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

asm(
    "    .section .rsrcheader\n"
    "    .globl __Startup__\n"
    "\n"
    "__Startup__:\n"
    "    bra.s doWrite\n"
    "    bra.s doControl\n"
    "    .word 0\n"
    "    .word 8\n"
    "    .word 0x0004\n"
    "    .word 0x8000\n"
    "    .word 0\n"
    "    .byte 3\n"
    "    .ascii \"0.1\"\n"
    "    .byte 16\n"
    "    .ascii \"ClassicShare UDP\"\n"
    "myContext:\n"
    "    .long 0\n"
    "ippName:\n"
    "    .byte 4\n"
    "    .ascii \".IPP\"\n"
    "    .even\n"
    "\n"
    /* Trampolines - must be within 127 bytes of header */
    "doWrite:\n"
    "    bra.w doWrite_impl\n"
    "doControl:\n"
    "    bra.w doControl_impl\n"
    "\n"
    /* doWrite implementation - lazy MacTCP init */
    "doWrite_impl:\n"
    "    tst.b %d0\n"               /* Check packet type in d0.b */
    "    bne.w doWrite_done\n"      /* Non-zero = not our packet, skip */
    "    movem.l %d1-%d2/%a0-%a4,-(%sp)\n"
    "    lea myContext(%pc),%a3\n"
    "    move.l (%a3),%a3\n"        /* a3 = context pointer */
    "    move.l %a3,%d0\n"          /* 68000 can't tst.l %an */
    "    tst.l %d0\n"
    "    beq.w doWrite_exit\n"      /* No context, skip */
    "    cmp.w #2,2(%a3)\n"         /* initState == 2 (ready)? */
    "    beq.w doWrite_send\n"
    "    tst.w 2(%a3)\n"            /* initState == 0? */
    "    bne.w doWrite_exit\n"      /* If 1 (initing), skip */
    "    bsr.w initMacTCP\n"        /* Initialize MacTCP */
    "    tst.w %d0\n"
    "    bne.w doWrite_exit\n"      /* Init failed, skip */
    "doWrite_send:\n"
    "    /* TODO: UDP send code here */\n"
    "doWrite_exit:\n"
    "    movem.l (%sp)+,%d1-%d2/%a0-%a4\n"
    "doWrite_done:\n"
    "    moveq #0,%d0\n"
    "    jmp (%a0)\n"
    "\n"
    /* doControl implementation */
    "doControl_impl:\n"
    "    cmp.w #1,%d0\n"
    "    beq.s doControl_install\n"
    "    cmp.w #2,%d0\n"
    "    beq.s doControl_shutdown\n"
    "    cmp.w #3,%d0\n"
    "    beq.s getinfo\n"
    "    cmp.w #9,%d0\n"
    "    beq.s addnode\n"
    "    cmp.w #11,%d0\n"
    "    beq.s getnoderef\n"
    "    moveq #-50,%d0\n"
    "    rts\n"
    "\n"
    "doControl_install:\n"
    "    bra install\n"
    "doControl_shutdown:\n"
    "    bra shutdown\n"
    "\n"
    "getinfo:\n"
    "    move.w #3,(%a1)\n"
    "    move.w #22,2(%a1)\n"
    "    move.l #9600,4(%a1)\n"
    "    clr.b 8(%a1)\n"
    "    clr.b 9(%a1)\n"
    "    clr.b 10(%a1)\n"
    "    clr.b 11(%a1)\n"
    "    clr.b 12(%a1)\n"
    "    move.b #1,13(%a1)\n"
    "    clr.l 14(%a1)\n"
    "    clr.w 18(%a1)\n"
    "    move.w #1,20(%a1)\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    "addnode:\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    "getnoderef:\n"
    "    move.w #0xFFFF,0x2A(%a0)\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    "install:\n"
    "    movem.l %d1-%d2/%a0-%a3,-(%sp)\n"
    /* Allocate context (32 bytes) */
    "    move.l #32,%d0\n"
    "    .short 0xA71E\n"
    "    move.l %a0,%d0\n"          /* 68000 can't tst.l %an */
    "    tst.l %d0\n"
    "    beq.w install_fail\n"
    "    move.l %a0,%a2\n"
    "    lea myContext(%pc),%a1\n"
    "    move.l %a0,(%a1)\n"
    /* Set default dest IP and port */
    "    move.l #0xFFFFFFFF,12(%a2)\n"
    "    move.w #1029,16(%a2)\n"
    /* Allocate receive buffer (2048 bytes) for driver */
    "    move.l #2048,%d0\n"
    "    .short 0xA71E\n"
    "    move.l %a0,8(%a2)\n"
    /* LAPWriteInsert */
    "    move.l 20(%sp),%d1\n"
    "    moveq #2,%d0\n"
    "    moveq #0,%d2\n"
    "    lea __Startup__(%pc),%a0\n"
    "    move.l 0xB18,%a1\n"
    "    jsr 2(%a1)\n"
    /* Success */
    "    movem.l (%sp)+,%d1-%d2/%a0-%a3\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    "install_fail:\n"
    "    movem.l (%sp)+,%d1-%d2/%a0-%a3\n"
    "    moveq #-1,%d0\n"
    "    rts\n"
    "\n"
    /* Initialize MacTCP - called from doWrite_impl */
    /* a3 = context pointer (preserved across call) */
    "initMacTCP:\n"
    "    movem.l %a2-%a3,-(%sp)\n"
    "    move.w #1,2(%a3)\n"        /* initState = 1 (initing) */
    /* Allocate 50-byte param block on stack */
    "    sub.l #50,%sp\n"
    "    move.l %sp,%a0\n"
    /* Clear param block */
    "    moveq #12,%d0\n"
    "initMacTCP_clr:\n"
    "    clr.l (%a0)+\n"
    "    dbf %d0,initMacTCP_clr\n"
    "    clr.w (%a0)\n"
    /* PBOpenSync to open .IPP driver */
    "    move.l %sp,%a0\n"
    "    lea ippName(%pc),%a1\n"
    "    move.l %a1,18(%a0)\n"      /* ioNamePtr */
    "    .short 0xA000\n"           /* PBOpenSync */
    "    tst.w %d0\n"
    "    bne.s initMacTCP_fail\n"
    "    move.w 24(%a0),(%a3)\n"    /* Save tcpRefNum */
    /* Clear param block again for UDPCreate */
    "    move.l %sp,%a0\n"
    "    moveq #12,%d0\n"
    "initMacTCP_clr2:\n"
    "    clr.l (%a0)+\n"
    "    dbf %d0,initMacTCP_clr2\n"
    "    clr.w (%a0)\n"
    /* UDPCreate */
    "    move.l %sp,%a0\n"
    "    move.w (%a3),24(%a0)\n"    /* ioCRefNum = tcpRefNum */
    "    move.w #20,26(%a0)\n"      /* csCode = 20 (UDPCreate) */
    "    move.l 8(%a3),28(%a0)\n"   /* rcvBuff */
    "    move.w #2048,32(%a0)\n"    /* rcvBuffLen */
    "    clr.l 34(%a0)\n"           /* notifyProc = NULL */
    "    clr.w 38(%a0)\n"           /* localPort = 0 (let system choose) */
    "    clr.l 40(%a0)\n"           /* userDataPtr = NULL */
    "    .short 0xA004\n"           /* PBControlSync */
    "    tst.w %d0\n"
    "    bne.s initMacTCP_fail\n"
    "    move.l 30(%a0),4(%a3)\n"   /* Save udpStream */
    "    move.w #2,2(%a3)\n"        /* initState = 2 (ready) */
    "    add.l #50,%sp\n"
    "    movem.l (%sp)+,%a2-%a3\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "initMacTCP_fail:\n"
    "    clr.w 2(%a3)\n"            /* initState = 0 (uninit) */
    "    add.l #50,%sp\n"
    "    movem.l (%sp)+,%a2-%a3\n"
    "    moveq #-1,%d0\n"
    "    rts\n"
    "\n"
    "shutdown:\n"
    "    movem.l %a0-%a3,-(%sp)\n"
    /* LAPWriteRemove */
    "    moveq #3,%d0\n"
    "    move.l 0xB18,%a1\n"
    "    jsr 2(%a1)\n"
    "    lea myContext(%pc),%a1\n"
    "    move.l (%a1),%a2\n"
    "    move.l %a2,%d0\n"          /* 68000 can't tst.l %an */
    "    tst.l %d0\n"
    "    beq.s shutdown_done_jmp\n"
    "    clr.l (%a1)\n"
    /* Release UDP stream if it exists */
    "    tst.l 4(%a2)\n"            /* udpStream != NULL? */
    "    beq.s shutdown_no_udp\n"
    "    sub.l #50,%sp\n"
    "    move.l %sp,%a0\n"
    "    moveq #12,%d0\n"
    "shutdown_clr:\n"
    "    clr.l (%a0)+\n"
    "    dbf %d0,shutdown_clr\n"
    "    clr.w (%a0)\n"
    "    move.l %sp,%a0\n"
    "    move.w (%a2),24(%a0)\n"    /* ioCRefNum = tcpRefNum */
    "    move.w #24,26(%a0)\n"      /* csCode = 24 (UDPRelease) */
    "    move.l 4(%a2),30(%a0)\n"   /* udpStream */
    "    .short 0xA004\n"           /* PBControlSync */
    "    add.l #50,%sp\n"
    "    bra.s shutdown_no_udp\n"
    "shutdown_done_jmp:\n"
    "    bra.s shutdown_done\n"
    "shutdown_no_udp:\n"
    /* Free receive buffer if allocated */
    "    move.l 8(%a2),%a0\n"
    "    move.l %a0,%d0\n"          /* 68000 can't tst.l %an */
    "    tst.l %d0\n"
    "    beq.s shutdown_no_buf\n"
    "    .short 0xA01F\n"           /* DisposePtr */
    "shutdown_no_buf:\n"
    /* Free context */
    "    move.l %a2,%a0\n"
    "    .short 0xA01F\n"           /* DisposePtr */
    "shutdown_done:\n"
    "    movem.l (%sp)+,%a0-%a3\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    "    .text\n"
);
