/*
 * vlog.h - Optional debug logging to QEMU console via virtio
 *
 * Disabled by default in release builds. Define DEBUG_VLOG to enable.
 *
 * IMPORTANT: Call VLogInit() ONCE at non-interrupt time (e.g. AInstall or main)
 * so Slot Manager traps (SRsrcInfo/SFindStruct) are NEVER invoked at interrupt time!
 * MMIO requires 32-bit aligned access - byte reads don't work.
 */

#ifndef VLOG_H
#define VLOG_H

#ifdef DEBUG_VLOG

#include <Slots.h>
#include <String.h>

/*
 * Read a 32-bit little-endian value from memory.
 * 68k is big-endian, so we do a 32-bit read then swap bytes.
 */
static unsigned long VLogReadLE32(volatile unsigned long *addr) {
	unsigned long val = *addr;
	return ((val >> 24) & 0xFFUL) |
	       ((val >> 8) & 0xFF00UL) |
	       ((val << 8) & 0xFF0000UL) |
	       ((val << 24) & 0xFF000000UL);
}

/*
 * Discover the virtio console's emergency write register.
 * MUST ONLY be called at non-interrupt time (calls Slot Manager traps).
 */
static volatile char *VLogFindConsole(void) {
	int slot, dev;
	unsigned int i;
	SpBlock sp;
	char *p;
	unsigned char *base;
	unsigned char *device;

	for (slot = 8; slot < 16; slot++) {
		p = (char *)&sp;
		for (i = 0; i < sizeof(SpBlock); i++) p[i] = 0;

		sp.spSlot = slot;
		sp.spID = 1;
		if (SRsrcInfo(&sp) != 0) continue;

		sp.spID = 2;
		if (SFindStruct(&sp) != 0) continue;

		p = (char *)sp.spsPointer;
		if (!p || p[0] != 'V' || p[1] != 'i' || p[2] != 'r' ||
		    p[3] != 't' || p[4] != 'i' || p[5] != 'o') continue;

		base = (unsigned char *)(0xF0000000UL + ((unsigned long)slot << 24));

		for (dev = 0; dev < 32; dev++) {
			device = base + 0x200 + (0x200 * dev);
			if (VLogReadLE32((volatile unsigned long *)(device + 0x00)) == 0x74726976UL &&
			    VLogReadLE32((volatile unsigned long *)(device + 0x04)) == 2 &&
			    VLogReadLE32((volatile unsigned long *)(device + 0x08)) == 3) {
				return (volatile char *)(device + 0x108);
			}
		}
	}

	return (volatile char *)0;
}

/*
 * PC-relative / global cached register accessor.
 * Call VLogInit() once at non-interrupt time before any VLog* calls.
 */
static volatile char *gVLogCachedReg = (volatile char *)0;

static void VLogInit(void) {
	gVLogCachedReg = VLogFindConsole();
}

static void VLogSetReg(volatile char *reg) {
	gVLogCachedReg = reg;
}

static void VLog(const unsigned char *pstr) {
	volatile char *reg = gVLogCachedReg;
	int i;
	if (!reg || !pstr) return;
	for (i = 0; i < pstr[0]; i++) {
		*reg = pstr[1 + i];
	}
	*reg = '\n';
}

static void VLogC(const char *str) {
	volatile char *reg = gVLogCachedReg;
	if (!reg || !str) return;
	while (*str) {
		*reg = *str++;
	}
	*reg = '\n';
}

static void VLogStr(const char *str) {
	volatile char *reg = gVLogCachedReg;
	if (!reg || !str) return;
	while (*str) {
		*reg = *str++;
	}
}

static void VLogHexVal(unsigned long value) {
	volatile char *reg = gVLogCachedReg;
	int i, digit, started;
	if (!reg) return;

	*reg = '0';
	*reg = 'x';
	started = 0;
	for (i = 28; i >= 0; i -= 4) {
		digit = (int)((value >> i) & 0xF);
		if (digit || started || i == 0) {
			*reg = (char)((digit < 10) ? ('0' + digit) : ('A' + digit - 10));
			started = 1;
		}
	}
}

static void VLogDecVal(unsigned long value) {
	volatile char *reg = gVLogCachedReg;
	int started = 0;
	char digit;
	if (!reg) return;

	if (value == 0) {
		*reg = '0';
		return;
	}

	digit = '0'; while (value >= 1000000000UL) { value -= 1000000000UL; digit++; }
	if (digit != '0') { *reg = digit; started = 1; }
	digit = '0'; while (value >= 100000000UL) { value -= 100000000UL; digit++; }
	if (digit != '0' || started) { *reg = digit; started = 1; }
	digit = '0'; while (value >= 10000000UL) { value -= 10000000UL; digit++; }
	if (digit != '0' || started) { *reg = digit; started = 1; }
	digit = '0'; while (value >= 1000000UL) { value -= 1000000UL; digit++; }
	if (digit != '0' || started) { *reg = digit; started = 1; }
	digit = '0'; while (value >= 100000UL) { value -= 100000UL; digit++; }
	if (digit != '0' || started) { *reg = digit; started = 1; }
	digit = '0'; while (value >= 10000UL) { value -= 10000UL; digit++; }
	if (digit != '0' || started) { *reg = digit; started = 1; }
	digit = '0'; while (value >= 1000UL) { value -= 1000UL; digit++; }
	if (digit != '0' || started) { *reg = digit; started = 1; }
	digit = '0'; while (value >= 100UL) { value -= 100UL; digit++; }
	if (digit != '0' || started) { *reg = digit; started = 1; }
	digit = '0'; while (value >= 10UL) { value -= 10UL; digit++; }
	if (digit != '0' || started) { *reg = digit; started = 1; }
	digit = '0'; while (value >= 1UL) { value -= 1UL; digit++; }
	*reg = digit;
}

static void VLogNL(void) {
	volatile char *reg = gVLogCachedReg;
	if (!reg) return;
	*reg = '\n';
}

static void VLogHex(const char *prefix, unsigned long value) {
	volatile char *reg = gVLogCachedReg;
	int i, digit;
	if (!reg || !prefix) return;
	while (*prefix) {
		*reg = *prefix++;
	}
	*reg = '0';
	*reg = 'x';
	for (i = 28; i >= 0; i -= 4) {
		digit = (int)((value >> i) & 0xF);
		*reg = (char)((digit < 10) ? ('0' + digit) : ('A' + digit - 10));
	}
	*reg = '\n';
}

#else /* !DEBUG_VLOG */

#define VLogInit()            ((void)0)
#define VLogSetReg(reg)       ((void)0)
#define VLog(pstr)            ((void)0)
#define VLogC(str)            ((void)0)
#define VLogStr(str)          ((void)0)
#define VLogHexVal(val)       ((void)0)
#define VLogDecVal(val)       ((void)0)
#define VLogNL()              ((void)0)
#define VLogHex(prefix, val)  ((void)0)

#endif /* DEBUG_VLOG */

#endif /* VLOG_H */
