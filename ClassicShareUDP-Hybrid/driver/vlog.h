/*
 * vlog.h - Debug logging to QEMU console via virtio
 *
 * Provides DebugStr-like functionality without halting the system.
 * Output appears in the QEMU monitor/console where the VM is running.
 *
 * Usage:
 *   VLog("\pHello world");     // Pascal string (like DebugStr)
 *   VLogC("Hello world");      // C string
 *   VLogHex("value=", 0x1234); // Hex output
 *
 * IMPORTANT: MMIO requires 32-bit aligned access - byte reads don't work!
 */

#ifndef VLOG_H
#define VLOG_H

#include <Slots.h>
#include <String.h>

/*
 * Read a 32-bit little-endian value from memory.
 * 68k is big-endian, so we do a 32-bit read then swap bytes.
 * MMIO requires 32-bit access - byte reads don't work!
 */
static unsigned long VLogReadLE32(volatile unsigned long *addr) {
    unsigned long val = *addr;  /* 32-bit read */
    /* Swap from big-endian (68k native) to little-endian */
    return ((val >> 24) & 0xFF) |
           ((val >> 8) & 0xFF00) |
           ((val << 8) & 0xFF0000) |
           ((val << 24) & 0xFF000000);
}

/*
 * Find the virtio console's emergency write register.
 * Based on classicvirtio/log-classic.c - virtioSerialRegister()
 */
static volatile char *VLogFindConsole(void) {
    int slot, dev, i;
    SpBlock sp;
    char *p;
    unsigned char *base;
    unsigned char *device;

    for (slot = 8; slot < 16; slot++) {
        /* Zero SpBlock */
        p = (char *)&sp;
        for (i = 0; i < sizeof(SpBlock); i++) p[i] = 0;

        /* Check if slot has a board sResource */
        sp.spSlot = slot;
        sp.spID = 1;
        if (SRsrcInfo(&sp) != 0) continue;

        /* Get the board's sRsrcName */
        sp.spID = 2;
        if (SFindStruct(&sp) != 0) continue;

        /* Verify it's "Virtio" */
        p = (char *)sp.spsPointer;
        if (p[0] != 'V' || p[1] != 'i' || p[2] != 'r' ||
            p[3] != 't' || p[4] != 'i' || p[5] != 'o') continue;

        /* This is classicvirtio - scan for console device */
        base = (unsigned char *)(0xF0000000UL + ((unsigned long)slot << 24));

        for (dev = 0; dev < 32; dev++) {
            device = base + 0x200 + (0x200 * dev);

            /* Check magic=0x74726976, version=2, deviceID=3 (console) */
            if (VLogReadLE32((volatile unsigned long *)(device + 0x00)) == 0x74726976UL &&
                VLogReadLE32((volatile unsigned long *)(device + 0x04)) == 2 &&
                VLogReadLE32((volatile unsigned long *)(device + 0x08)) == 3) {
                /* Return emergency write register at config+8 = offset 0x108 */
                return (volatile char *)(device + 0x108);
            }
        }
    }

    return (volatile char *)0;
}

/*
 * VLog - Write a Pascal string to QEMU console.
 */
static void VLog(const unsigned char *pstr) {
    volatile char *reg;
    int i;

    reg = VLogFindConsole();
    if (!reg) return;

    for (i = 0; i < pstr[0]; i++) {
        *reg = pstr[1 + i];
    }
    *reg = '\n';
}

/*
 * VLogC - Write a C string to QEMU console (with newline).
 */
static void VLogC(const char *str) {
    volatile char *reg;

    reg = VLogFindConsole();
    if (!reg) return;

    while (*str) {
        *reg = *str++;
    }
    *reg = '\n';
}

/*
 * VLogStr - Write a C string without newline.
 */
static void VLogStr(const char *str) {
    volatile char *reg;

    reg = VLogFindConsole();
    if (!reg) return;

    while (*str) {
        *reg = *str++;
    }
}

/*
 * VLogHexVal - Write a hex value without newline (compact: with 0x prefix, no leading zeros).
 */
static void VLogHexVal(unsigned long value) {
    volatile char *reg;
    int i, digit, started;

    reg = VLogFindConsole();
    if (!reg) return;

    *reg = '0';
    *reg = 'x';

    started = 0;
    for (i = 28; i >= 0; i -= 4) {
        digit = (value >> i) & 0xF;
        if (digit || started || i == 0) {
            *reg = (digit < 10) ? ('0' + digit) : ('A' + digit - 10);
            started = 1;
        }
    }
}

/*
 * VLogDecVal - Write a decimal value without newline.
 * Uses repeated subtraction to avoid division (no libgcc dependency).
 */
static void VLogDecVal(unsigned long value) {
    volatile char *reg;
    int started = 0;
    char digit;

    reg = VLogFindConsole();
    if (!reg) return;

    if (value == 0) {
        *reg = '0';
        return;
    }

    /* Process each decimal place using subtraction */
    digit = '0';
    while (value >= 1000000000UL) { value -= 1000000000UL; digit++; }
    if (digit != '0') { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 100000000UL) { value -= 100000000UL; digit++; }
    if (digit != '0' || started) { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 10000000UL) { value -= 10000000UL; digit++; }
    if (digit != '0' || started) { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 1000000UL) { value -= 1000000UL; digit++; }
    if (digit != '0' || started) { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 100000UL) { value -= 100000UL; digit++; }
    if (digit != '0' || started) { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 10000UL) { value -= 10000UL; digit++; }
    if (digit != '0' || started) { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 1000UL) { value -= 1000UL; digit++; }
    if (digit != '0' || started) { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 100UL) { value -= 100UL; digit++; }
    if (digit != '0' || started) { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 10UL) { value -= 10UL; digit++; }
    if (digit != '0' || started) { *reg = digit; started = 1; }

    digit = '0';
    while (value >= 1UL) { value -= 1UL; digit++; }
    *reg = digit;
}

/*
 * VLogNL - Write newline.
 */
static void VLogNL(void) {
    volatile char *reg;

    reg = VLogFindConsole();
    if (!reg) return;

    *reg = '\n';
}

/*
 * VLogHex - Write a value as hexadecimal to QEMU console.
 * Note: Avoids static arrays which don't work in code resources.
 */
static void VLogHex(const char *prefix, unsigned long value) {
    volatile char *reg;
    int i, digit;

    reg = VLogFindConsole();
    if (!reg) return;

    while (*prefix) {
        *reg = *prefix++;
    }

    *reg = '0';
    *reg = 'x';

    for (i = 28; i >= 0; i -= 4) {
        digit = (value >> i) & 0xF;
        *reg = (digit < 10) ? ('0' + digit) : ('A' + digit - 10);
    }

    *reg = '\n';
}

#endif /* VLOG_H */
