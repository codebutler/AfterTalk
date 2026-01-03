/* ClassicShare UDP ATLK combined C file.
 * Step 1+5: Minimal ATLK with LAPWriteInsert to register write hook.
 */

/* Entry point with LAPWriteInsert call in install handler */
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
    "\n"
    "    .even\n"
    "\n"
    "doWrite:\n"
    "    /* LAP write - just return success for now */\n"
    "    moveq #0,%d0\n"
    "    jmp (%a0)\n"
    "\n"
    "doControl:\n"
    "    /* Handle control commands */\n"
    "    cmp.w #1,%d0\n"
    "    beq.s install\n"
    "    cmp.w #2,%d0\n"
    "    beq.s shutdown\n"
    "    cmp.w #3,%d0\n"
    "    beq.s getinfo\n"
    "    cmp.w #9,%d0\n"
    "    beq.s addnode\n"
    "    cmp.w #11,%d0\n"
    "    beq.s getnoderef\n"
    "    /* Default: return paramErr */\n"
    "    moveq #-50,%d0\n"
    "    rts\n"
    "\n"
    "install:\n"
    "    /* Save D4 (port) for LAPWriteInsert */\n"
    "    move.l %d4,-(%sp)\n"
    "    move.l %d1,-(%sp)\n"
    "    /* Call LAPWriteInsert: D0=2 (insert), D1=laptype, D2=0, A0=handler */\n"
    "    move.l %d4,%d1\n"           /* port -> D1 (laptype) */
    "    moveq #2,%d0\n"             /* LAPWriteInsert selector */
    "    moveq #0,%d2\n"             /* flags = 0 */
    "    lea __Startup__(%pc),%a0\n" /* handler = our entry point */
    "    move.l 0xB18,%a1\n"         /* LAP Manager dispatch */
    "    jsr 2(%a1)\n"               /* Call LAPMgr+2 */
    "    move.l (%sp)+,%d1\n"
    "    move.l (%sp)+,%d4\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    "shutdown:\n"
    "    /* Call LAPWriteRemove: D0=3 (remove), D4=port */\n"
    "    move.l %d4,-(%sp)\n"
    "    moveq #3,%d0\n"             /* LAPWriteRemove selector */
    "    move.l 0xB18,%a1\n"         /* LAP Manager dispatch */
    "    jsr 2(%a1)\n"               /* Call LAPMgr+2 */
    "    move.l (%sp)+,%d4\n"
    "    moveq #0,%d0\n"
    "    rts\n"
    "\n"
    "getinfo:\n"
    "    /* Fill AInfo at A1 */\n"
    "    move.w #3,(%a1)\n"          /* version = 3 */
    "    move.w #22,2(%a1)\n"        /* size */
    "    move.l #9600,4(%a1)\n"      /* speed */
    "    clr.b 8(%a1)\n"             /* bandwidth */
    "    clr.b 9(%a1)\n"             /* pad1 */
    "    clr.b 10(%a1)\n"            /* pad2 */
    "    clr.b 11(%a1)\n"            /* pad3 */
    "    clr.b 12(%a1)\n"            /* flags */
    "    move.b #1,13(%a1)\n"        /* laplen = 1 */
    "    clr.l 14(%a1)\n"            /* linkaddr[0-3] */
    "    clr.w 18(%a1)\n"            /* linkaddr[4-5] */
    "    move.w #1,20(%a1)\n"        /* maxnodes = 1 */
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
    "    .text\n"
);
