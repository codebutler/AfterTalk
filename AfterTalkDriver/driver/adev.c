/* AfterTalk UDP - adev.c
 * ADEV entry point for Network control panel.
 * Based on AVPN 0.4.9.1, name changed to "AfterTalk UDP"
 * Build as code resource type 'adev' ID 2
 */

void __Startup__(void);

#define kGetADEV 0x65
#define kSelectADEV 0x66

asm void __Startup__(void) {
	bra.s start
	dc.l 0
	dc.w 8
	dc.w 0x0004
	dc.w 0x8000
	dc.w 0
	dc.b "\p0.4"
#if 0
	dc.b 1 // major version number
	dc.b 1 // build #
	dc.b 1 // stage #
	dc.b 1 // revision
	dc.w 'US' // country code
#endif

myname:
	dc.b "\pAfterTalk UDP" // Resource name

	/* This is done in assembly instead of C because there are multiple registers we need
	 * to hand back, and this is simple enough to not justify the wrapper overhead.
	 *
	 * D0 contains how we're called.
	 * D1 contains pram value for appletalk config
	 * D2 is the value returned from the last call.
	 * Return:
	 * A0 should be the name of the adev
	 * D0: 0xFF if D1 indicated us, 1 if not
	 * D2: value to be passed along to next GetADEV and SelectADEV
	 */
start:
	cmp #kGetADEV, d0
	beq myGetADEV
	cmp #kSelectADEV, d0
	beq mySelectADEV
	rts

myGetADEV:
	lea myname, a0
	// D2 is used to control multiple atlk resources per adev.  It'll be 0 the first time
	// *this* resource is called, and the purpose is to keep track of how many times we've
	// been called so we know whether and which atlk we're supposed to be responding to.
	// In our case, we only have 1.
	addq.w #1, d2
	cmp #1, d2
	bne.s @nomore
	// D1 will contain whatever value we had set to d1 in SelectADEV.  It was stored in PRAM,
	// and we're trying to determine if we are what was stored in PRAM.
	cmp.l #0x00020000, d1
	bne.s @notme
	move.b #0xFF, d0
	rts

@notme:
	clr.b d0
	rts

@nomore:
	move.b #1, d0
	rts

mySelectADEV:
	// Put in a unique value for storage.  This is actually really bad, the bytes
	// in this word are meaningful as a kind of namespace allocation.  All that *really*
	// matters is we can find ourselves later, and no one else conflicts.
	// Using 0x00020000 to be different from AVPN's 0x00010000
	move.l #0x00020000, d1
	rts
}
