// platinum_cdef.cpp — Mac OS 9 Platinum CDEF control renderers
// Direct port from Python CDEF reference renderers.
// Every drawing call corresponds to specific instructions in the CDEF binaries.
// Colors and coordinates are EXACT values from 68k binary disassembly.

#include "include/platinum_quickdraw.h"
#include "include/platinum_cdef.h"
#include "include/CImGui.h"
#include <algorithm>
#include <cmath>

// ===========================================================================
// Dark Platinum Helpers — monotonic cool-graphite chrome & semantic ink
// ===========================================================================

static inline QDColor cdef_qd(QDColor light, QDColor dark) {
    return PlatinumIsDarkMode() ? dark : light;
}

static inline ImU32 cdef_u32(ImU32 light, ImU32 dark) {
    return PlatinumIsDarkMode() ? dark : light;
}

static inline ImU32 cdef_qd_u32(QDColor light, QDColor dark) {
    return qd_color_to_imu32(PlatinumIsDarkMode() ? dark : light);
}

// Monotonic dark-mode mapping for CDEF 2 bevel button layers & fills.
static inline ImU32 cdef2_tone(uint8_t light_g, bool active, bool pressed_or_toggled) {
    if (!PlatinumIsDarkMode()) {
        return IM_COL32(light_g, light_g, light_g, 255);
    }
    if (!active) {
        if (pressed_or_toggled) {
            // Inactive toggled: recessed dark graphite
            if (light_g >= 0xB0) return IM_COL32(0x23, 0x23, 0x29, 255);
            if (light_g >= 0x90) return IM_COL32(0x46, 0x46, 0x50, 255);
            if (light_g >= 0x80) return IM_COL32(0x3B, 0x3B, 0x44, 255);
            return IM_COL32(0x34, 0x34, 0x3C, 255);
        } else {
            // Inactive normal: flat muted graphite with soft border
            if (light_g >= 0xD0) return IM_COL32(0x2C, 0x2C, 0x32, 255);
            if (light_g >= 0xA0) return IM_COL32(0x46, 0x46, 0x50, 255);
            return IM_COL32(0x3E, 0x3E, 0x48, 255);
        }
    }
    if (pressed_or_toggled) {
        // Pressed / toggled: sunken deep graphite with dark top-left & lighter bottom-right
        switch (light_g >> 4) {
            case 0xB: return IM_COL32(0x48, 0x48, 0x52, 255);
            case 0xA: return IM_COL32(0x42, 0x42, 0x4C, 255);
            case 0x9: return IM_COL32(0x3A, 0x3A, 0x43, 255);
            case 0x8: return IM_COL32(0x23, 0x23, 0x29, 255); // face fill
            case 0x7: return IM_COL32(0x2C, 0x2C, 0x34, 255);
            case 0x6: return IM_COL32(0x1E, 0x1E, 0x24, 255);
            case 0x5: return IM_COL32(0x18, 0x18, 0x1D, 255);
            case 0x4: return IM_COL32(0x1A, 0x1A, 0x20, 255);
            case 0x3: return IM_COL32(0x14, 0x14, 0x19, 255);
            case 0x2: return IM_COL32(0x10, 0x10, 0x14, 255);
            default:  return IM_COL32(0x0A, 0x0A, 0x0D, 255);
        }
    }
    // Active normal bevel button: elevated above #2B2B2F window chrome
    switch (light_g >> 4) {
        case 0xF: return IM_COL32(0x5E, 0x5E, 0x68, 255); // bright TL inner highlight
        case 0xE: return IM_COL32(0x50, 0x50, 0x5A, 255);
        case 0xC: return IM_COL32(0x3A, 0x3A, 0x42, 255); // face fill
        case 0xB: return IM_COL32(0x34, 0x34, 0x3C, 255);
        case 0xA: return IM_COL32(0x2E, 0x2E, 0x35, 255);
        case 0x9: return IM_COL32(0x28, 0x28, 0x2F, 255);
        case 0x8: return IM_COL32(0x22, 0x22, 0x28, 255); // inner BR shadow
        case 0x7: return IM_COL32(0x1E, 0x1E, 0x24, 255);
        case 0x6: return IM_COL32(0x1C, 0x1C, 0x22, 255); // outer TL border
        case 0x5: return IM_COL32(0x16, 0x16, 0x1B, 255);
        case 0x3: return IM_COL32(0x0B, 0x0B, 0x0E, 255); // outer BR border
        default:  return IM_COL32(0x09, 0x09, 0x0C, 255);
    }
}

// ===========================================================================
// Shared Helpers: PIL → ImGui coordinate translation
// PIL draws INCLUSIVE on both endpoints; ImGui uses exclusive max.
// ===========================================================================

static inline void draw_hline(ImDrawList* dl, int x1, int x2, int y, ImU32 col) {
    if (!dl) return;
    int xmin = x1 < x2 ? x1 : x2;
    int xmax = x1 > x2 ? x1 : x2;
    dl->AddRectFilled(ImVec2((float)xmin, (float)y),
                      ImVec2((float)(xmax + 1), (float)(y + 1)), col);
}

static inline void draw_vline(ImDrawList* dl, int x, int y1, int y2, ImU32 col) {
    if (!dl) return;
    int ymin = y1 < y2 ? y1 : y2;
    int ymax = y1 > y2 ? y1 : y2;
    dl->AddRectFilled(ImVec2((float)x, (float)ymin),
                      ImVec2((float)(x + 1), (float)(ymax + 1)), col);
}

static inline void draw_point(ImDrawList* dl, int x, int y, ImU32 col) {
    if (!dl) return;
    dl->AddRectFilled(ImVec2((float)x, (float)y),
                      ImVec2((float)(x + 1), (float)(y + 1)), col);
}

static inline void draw_filled_rect(ImDrawList* dl, int l, int t, int r, int b, ImU32 col) {
    if (!dl || l > r || t > b) return;
    dl->AddRectFilled(ImVec2((float)l, (float)t),
                      ImVec2((float)(r + 1), (float)(b + 1)), col);
}

static inline void draw_outline_rect(ImDrawList* dl, int l, int t, int r, int b, ImU32 col) {
    draw_hline(dl, l, r, t, col);
    draw_hline(dl, l, r, b, col);
    draw_vline(dl, l, t, b, col);
    draw_vline(dl, r, t, b, col);
}

// Aliases for code that uses short names
#define hline draw_hline
#define vline draw_vline
#define point draw_point

// platinum_cdef23.cpp — CDEF 23 Push Button, Checkbox, Radio Button
// Direct port from the Python CDEF 23 reference renderer (cdef23_buttons.py).
// Every drawing call corresponds to a specific instruction in the CDEF 23 binary.


// ===========================================================================
// Color Constants — from CDEF 23 disassembly (cdef_23.bin)
// ===========================================================================

static const QDColor C23_BLACK = {0x00, 0x00, 0x00};
static const QDColor C23_WHITE = {0xFF, 0xFF, 0xFF};

// Normal button face fill — 0x14B4: RGBColor ($DDDD, $DDDD, $DDDD)
static const QDColor C23_FILL_NORMAL = {0xDD, 0xDD, 0xDD};
// Pressed button face fill — 0x1486: RGBColor ($6666, $6666, $6666)
static const QDColor C23_FILL_PRESSED = {0x66, 0x66, 0x66};
// Inactive button face fill — BackColor 0x1E (indexed lightGray ≈ #CCCCCC)
static const QDColor C23_FILL_INACTIVE = {0xCC, 0xCC, 0xCC};

// Normal bevel colors (sub_1A30)
// Layer 1: ForeColor(whiteColor=0x1E=30) — 0x1A4E — WHITE highlight
static const QDColor C23_BN_L1 = {0xFF, 0xFF, 0xFF};
// Layer 2: SetThemeBackground #BBBB — 0x1A9C
static const QDColor C23_BN_L2 = {0xBB, 0xBB, 0xBB};
// Layer 3: SetThemeBackground #7777 — 0x1AE4
static const QDColor C23_BN_L3 = {0x77, 0x77, 0x77};
// Layer 4: SetThemeBackground #AAAA — 0x1B20
static const QDColor C23_BN_L4 = {0xAA, 0xAA, 0xAA};

// Pressed bevel colors (sub_1B58)
// Layer 1: SetThemeBackground #8888 — 0x1B88
static const QDColor C23_BP_L1 = {0x88, 0x88, 0x88};
// Layer 2: SetThemeBackground #7777 — 0x1BD4
static const QDColor C23_BP_L2 = {0x77, 0x77, 0x77};
// Layer 3: SetThemeBackground #4444 — 0x1C28
static const QDColor C23_BP_L3 = {0x44, 0x44, 0x44};
// Layer 4: SetThemeBackground #5555 — 0x1C64
static const QDColor C23_BP_L4 = {0x55, 0x55, 0x55};

// Frame bevel corner dots — 0x15E0: SetThemeBackground #2222
static const QDColor C23_CORNER = {0x22, 0x22, 0x22};

// Default ring colors (sub_2088)
static const QDColor C23_DR_77 = {0x77, 0x77, 0x77};
static const QDColor C23_DR_88 = {0x88, 0x88, 0x88};
static const QDColor C23_DR_AA = {0xAA, 0xAA, 0xAA};
static const QDColor C23_DR_BB = {0xBB, 0xBB, 0xBB};
static const QDColor C23_DR_CC = {0xCC, 0xCC, 0xCC};
static const QDColor C23_DR_DD = {0xDD, 0xDD, 0xDD};
static const QDColor C23_DR_22 = {0x22, 0x22, 0x22};

// Inactive frame color — 0x1590: SetThemeBackground #8888
static const QDColor C23_INACTIVE_FRAME = {0x88, 0x88, 0x88};


// ===========================================================================
// Helper: draw a 1px-wide line between two inclusive endpoints
// PIL draw.line([(x1,y1),(x2,y2)], fill=c) is inclusive on both endpoints.
//
// For pen-tracking lines, the Python uses draw.line with exact coordinates.
// We translate each to AddRectFilled with the +1 rule on the max coordinate.
// ===========================================================================

// (hline, vline, point are aliased to draw_hline, draw_vline, draw_point above)


// ===========================================================================
// _draw_normal_bevel — sub_1A30 (0x1A30-0x1B56)
// 4-layer 3D bevel for normal (unpressed) push button.
//
// PACKED LONG FORMAT: QuickDraw Point = {v (high word), h (low word)}.
// For Move/Line packed args: high_word = dv, low_word = dh.
// ===========================================================================

static void cdef23_normal_bevel(ImDrawList* dl, int left, int top, int right, int bottom)
{
    int height = bottom - top;  // d3 — 0x1A3C
    int width  = right - left;  // d4 — 0x1A46
    int px, py, dv, dh;
    ImU32 col;

    // -----------------------------------------------------------------------
    // Layer 1: ForeColor(whiteColor) ≈ WHITE — 0x1A4E
    // Top-left highlight edge
    // -----------------------------------------------------------------------
    col = cdef_qd_u32(C23_BN_L1, {0x62, 0x62, 0x6D});

    // 0x1A60: MoveTo(h=left+2, v=bottom-4)
    px = left + 2; py = bottom - 4;

    // 0x1A6A: push dh=0, push dv=6-height → Line(dh=0, dv=6-height) — UP
    // draw.line([(px, py), (px, py + dv)], fill=c)
    dv = 6 - height;
    vline(dl, px, py, py + dv, col);
    py += dv;  // pen = (left+2, top+2)

    // 0x1A72: $00010001 → Move(dh=1, dv=1)
    px += 1; py += 1;  // pen = (left+3, top+3)

    // 0x1A7A: $FFFF0000 → (dv=-1, dh=0) → Line(dh=0, dv=-1) — UP 1
    // draw.line([(px, py), (px, py - 1)], fill=c)
    vline(dl, px, py, py - 1, col);
    py -= 1;  // pen = (left+3, top+2)

    // 0x1A84: push dh=width-7, push dv=0 → Line(dh=width-7, dv=0) — RIGHT
    // draw.line([(px, py), (px + dh, py)], fill=c)
    dh = width - 7;
    hline(dl, px, px + dh, py, col);
    px += dh;  // pen = (right-4, top+2)

    // -----------------------------------------------------------------------
    // Layer 2: #BBBBBB — 0x1A9C
    // -----------------------------------------------------------------------
    col = cdef_qd_u32(C23_BN_L2, {0x4E, 0x4E, 0x57});

    // 0x1AA2: pea $2.w → $00000002 → Move(dh=2, dv=0) — RIGHT 2
    px += 2;  // pen = (right-2, top+2)

    // 0x1AA8: pea $FFFF.w → $FFFFFFFF → Line(dh=-1, dv=-1) — diagonal UL
    // draw.line([(px, py), (px - 1, py - 1)], fill=c)
    point(dl, px,     py,     col);
    point(dl, px - 1, py - 1, col);
    px -= 1; py -= 1;  // pen = (right-3, top+1)

    // 0x1AB2: push dh=5-width, push dv=0 → Move(dh=5-width, dv=0) — LEFT
    px += (5 - width);  // pen = (left+2, top+1)

    // 0x1ABA: $0001FFFF → (dv=1, dh=-1) → Line(dh=-1, dv=1) — diagonal DL
    // draw.line([(px, py), (px - 1, py + 1)], fill=c)
    point(dl, px,     py,     col);
    point(dl, px - 1, py + 1, col);
    px -= 1; py += 1;  // pen = (left+1, top+2)

    // 0x1AC4: push dh=0, push dv=height-5 → Move(dh=0, dv=height-5) — DOWN
    py += (height - 5);  // pen = (left+1, bottom-3)

    // 0x1ACC: $00010001 → Line(dh=1, dv=1) — diagonal DR
    // draw.line([(px, py), (px + 1, py + 1)], fill=c)
    point(dl, px,     py,     col);
    point(dl, px + 1, py + 1, col);
    px += 1; py += 1;  // pen = (left+2, bottom-2)

    // -----------------------------------------------------------------------
    // Layer 3: #777777 — 0x1AE4
    // -----------------------------------------------------------------------
    col = cdef_qd_u32(C23_BN_L3, {0x22, 0x22, 0x28});

    // 0x1AEA: pea $1.w → $00000001 → Move(dh=1, dv=0) — RIGHT 1
    px += 1;  // pen = (left+3, bottom-2)

    // 0x1AF4: push dh=width-6, push dv=0 → Line(dh=width-6, dv=0) — RIGHT
    // draw.line([(px, py), (px + dh, py)], fill=c)
    dh = width - 6;
    hline(dl, px, px + dh, py, col);
    px += dh;  // pen = (right-3, bottom-2)

    // 0x1AFC: $FFFF0000 → (dv=-1, dh=0) → Move(dh=0, dv=-1) — UP 1
    py -= 1;  // pen = (right-3, bottom-3)

    // 0x1B02: pea $1.w → $00000001 → Line(dh=1, dv=0) — RIGHT 1
    // draw.line([(px, py), (px + 1, py)], fill=c)
    hline(dl, px, px + 1, py, col);
    px += 1;  // pen = (right-2, bottom-3)

    // 0x1B0C: push dh=0, push dv=6-height → Line(dh=0, dv=6-height) — UP
    // draw.line([(px, py), (px, py + dv)], fill=c)
    dv = 6 - height;
    vline(dl, px, py, py + dv, col);
    py += dv;  // pen = (right-2, top+3)

    // -----------------------------------------------------------------------
    // Layer 4: #AAAAAA — 0x1B20
    // -----------------------------------------------------------------------
    col = cdef_qd_u32(C23_BN_L4, {0x30, 0x30, 0x38});

    // 0x1B28: $0000FFFF → (dv=0, dh=-1) → Move(dh=-1, dv=0) — LEFT 1
    px -= 1;  // pen = (right-3, top+3)

    // 0x1B32: push dh=0, push dv=height-7 → Line(dh=0, dv=height-7) — DOWN
    // draw.line([(px, py), (px, py + dv)], fill=c)
    dv = height - 7;
    vline(dl, px, py, py + dv, col);
    py += dv;  // pen = (right-3, bottom-4)

    // 0x1B3A: $0000FFFF → Move(dh=-1, dv=0) — LEFT 1
    px -= 1;  // pen = (right-4, bottom-4)

    // 0x1B42: $00010000 → (dv=1, dh=0) → Line(dh=0, dv=1) — DOWN 1
    // draw.line([(px, py), (px, py + 1)], fill=c)
    vline(dl, px, py, py + 1, col);
    py += 1;  // pen = (right-4, bottom-3)

    // 0x1B4C: push dh=7-width, push dv=0 → Line(dh=7-width, dv=0) — LEFT
    // draw.line([(px, py), (px + dh, py)], fill=c)
    dh = 7 - width;
    hline(dl, px, px + dh, py, col);
    px += dh;  // pen = (left+3, bottom-3)
}


// ===========================================================================
// _draw_pressed_bevel — sub_1B58 (0x1B58-0x1C9A)
// 4-layer 3D bevel for pressed push button (sunken effect).
// Pressed bevel is REVERSED — shadows on top-left, highlights on bottom-right.
// ===========================================================================

static void cdef23_pressed_bevel(ImDrawList* dl, int left, int top, int right, int bottom)
{
    int height = bottom - top;  // d3
    int width  = right - left;  // d4
    int px, py, dv, dh;
    ImU32 col;

    // -----------------------------------------------------------------------
    // Layer 1: #888888 — 0x1B88 — bottom-right highlight
    // -----------------------------------------------------------------------
    col = cdef_qd_u32(C23_BP_L1, {0x44, 0x44, 0x4E});

    // 0x1B9A: MoveTo(h=left+3, v=bottom-2)
    px = left + 3; py = bottom - 2;

    // 0x1BA4: push dh=width-6, push dv=0 → Line(dh=width-6, dv=0) — RIGHT
    // draw.line([(px, py), (px + dh, py)], fill=c)
    dh = width - 6;
    hline(dl, px, px + dh, py, col);
    px += dh;  // pen = (right-3, bottom-2)

    // 0x1BAC: $FFFF0000 → Move(dh=0, dv=-1) — UP 1
    py -= 1;  // pen = (right-3, bottom-3)

    // 0x1BB2: pea $1.w → $00000001 → Line(dh=1, dv=0) — RIGHT 1
    // draw.line([(px, py), (px + 1, py)], fill=c)
    hline(dl, px, px + 1, py, col);
    px += 1;  // pen = (right-2, bottom-3)

    // 0x1BBC: push dh=0, push dv=6-height → Line(dh=0, dv=6-height) — UP
    // draw.line([(px, py), (px, py + dv)], fill=c)
    dv = 6 - height;
    vline(dl, px, py, py + dv, col);
    py += dv;  // pen = (right-2, top+3)

    // -----------------------------------------------------------------------
    // Layer 2: #777777 — 0x1BD4 — inner shadow
    // -----------------------------------------------------------------------
    col = cdef_qd_u32(C23_BP_L2, {0x33, 0x33, 0x3C});

    // 0x1BDC: $FFFF0000 → Move(dh=0, dv=-1) — UP 1
    py -= 1;  // pen = (right-2, top+2)

    // 0x1BE4: $0001FFFF → (dv=1, dh=-1) → Line(dh=-1, dv=1) — diagonal DL
    // draw.line([(px, py), (px - 1, py + 1)], fill=c)
    point(dl, px,     py,     col);
    point(dl, px - 1, py + 1, col);
    px -= 1; py += 1;  // pen = (right-3, top+3)

    // 0x1BEE: push dh=0, push dv=height-7 → Line(dh=0, dv=height-7) — DOWN
    // draw.line([(px, py), (px, py + dv)], fill=c)
    dv = height - 7;
    vline(dl, px, py, py + dv, col);
    py += dv;  // pen = (right-3, bottom-4)

    // 0x1BF6: $0000FFFF → Move(dh=-1, dv=0) — LEFT 1
    px -= 1;  // pen = (right-4, bottom-4)

    // 0x1BFE: $00010000 → (dv=1, dh=0) → Line(dh=0, dv=1) — DOWN 1
    // draw.line([(px, py), (px, py + 1)], fill=c)
    vline(dl, px, py, py + 1, col);
    py += 1;  // pen = (right-4, bottom-3)

    // 0x1C08: push dh=7-width, push dv=0 → Line(dh=7-width, dv=0) — LEFT
    // draw.line([(px, py), (px + dh, py)], fill=c)
    dh = 7 - width;
    hline(dl, px, px + dh, py, col);
    px += dh;  // pen = (left+3, bottom-3)

    // 0x1C10: $0001FFFF → (dv=1, dh=-1) → Line(dh=-1, dv=1) — diagonal DL
    // draw.line([(px, py), (px - 1, py + 1)], fill=c)
    point(dl, px,     py,     col);
    point(dl, px - 1, py + 1, col);
    px -= 1; py += 1;  // pen = (left+2, bottom-2)

    // -----------------------------------------------------------------------
    // Layer 3: #444444 — 0x1C28 — top-left shadow (sunken)
    // -----------------------------------------------------------------------
    col = cdef_qd_u32(C23_BP_L3, {0x11, 0x11, 0x15});

    // 0x1C2E: pea $FFFF.w → $FFFFFFFF → Move(dh=-1, dv=-1) — diagonal UL
    px -= 1; py -= 1;  // pen = (left+1, bottom-3)

    // 0x1C38: push dh=0, push dv=5-height → Line(dh=0, dv=5-height) — UP
    // draw.line([(px, py), (px, py + dv)], fill=c)
    dv = 5 - height;
    vline(dl, px, py, py + dv, col);
    py += dv;  // pen = (left+1, top+2)

    // 0x1C3E: pea $1.w → $00000001 → Move(dh=1, dv=0) — RIGHT 1
    px += 1;  // pen = (left+2, top+2)

    // 0x1C46: $FFFF0000 → (dv=-1, dh=0) → Line(dh=0, dv=-1) — UP 1
    // draw.line([(px, py), (px, py - 1)], fill=c)
    vline(dl, px, py, py - 1, col);
    py -= 1;  // pen = (left+2, top+1)

    // 0x1C50: push dh=width-5, push dv=0 → Line(dh=width-5, dv=0) — RIGHT
    // draw.line([(px, py), (px + dh, py)], fill=c)
    dh = width - 5;
    hline(dl, px, px + dh, py, col);
    px += dh;  // pen = (right-3, top+1)

    // -----------------------------------------------------------------------
    // Layer 4: #555555 — 0x1C64 — anti-alias
    // -----------------------------------------------------------------------
    col = cdef_qd_u32(C23_BP_L4, {0x17, 0x17, 0x1C});

    // 0x1C6C: $0001FFFF → Move(dh=-1, dv=1) — (dv=1, dh=-1)
    px -= 1; py += 1;  // pen = (right-4, top+2)

    // 0x1C76: push dh=7-width, push dv=0 → Line(dh=7-width, dv=0) — LEFT
    // draw.line([(px, py), (px + dh, py)], fill=c)
    dh = 7 - width;
    hline(dl, px, px + dh, py, col);
    px += dh;  // pen = (left+3, top+2)

    // 0x1C7E: $00010000 → Move(dh=0, dv=1) — DOWN 1
    py += 1;  // pen = (left+3, top+3)

    // 0x1C86: $0000FFFF → (dv=0, dh=-1) → Line(dh=-1, dv=0) — LEFT 1
    // draw.line([(px, py), (px - 1, py)], fill=c)
    hline(dl, px, px - 1, py, col);
    px -= 1;  // pen = (left+2, top+3)

    // 0x1C90: push dh=0, push dv=height-7 → Line(dh=0, dv=height-7) — DOWN
    // draw.line([(px, py), (px, py + dv)], fill=c)
    dv = height - 7;
    vline(dl, px, py, py + dv, col);
    py += dv;  // pen = (left+2, bottom-4)
}


// ===========================================================================
// _draw_frame_bevel — sub_154E (0x154E-0x165E)
// FrameRoundRect(rect, 8, 8) + corner dots
// ===========================================================================

static void cdef23_frame_bevel(QDGrafPort* port, int left, int top, int right, int bottom, bool active)
{
    QDRect rect = qd_set_rect(left, top, right, bottom);

    if (active) {
        // 0x15A8: ForeColor(blackColor=0x21) then FrameRoundRect
        qd_fore_color(port, cdef_qd(C23_BLACK, {0x08, 0x08, 0x0A}));
        qd_frame_round_rect(port, rect, 8, 8);
    } else {
        // 0x157A-0x1590: SetThemeBackground(#888888) for disabled
        qd_fore_color(port, cdef_qd(C23_INACTIVE_FRAME, {0x48, 0x48, 0x52}));
        qd_frame_round_rect(port, rect, 8, 8);
    }

    // Corner dots — only for active, hilite < 254 — 0x15BA-0x15C6 check
    if (!active) return;

    QDColor color = cdef_qd(C23_CORNER, {0x14, 0x14, 0x18});  // 0x15CA-0x15E0: #222222

    // Corner 1: Top-left — 0x15E2-0x15FC
    // MoveTo(h=left, v=top+2) — Line(0,0) = dot
    qd_draw_point(port, left, top + 2, color);
    // Move $FFFE0002 → (dv=-2, dh=2) → pen = (left+2, top)
    // Line(0,0) = dot
    qd_draw_point(port, left + 2, top, color);

    // Corner 2: Top-right — 0x15FE-0x1618
    // MoveTo(h=right-3, v=top) — Line(0,0) = dot
    qd_draw_point(port, right - 3, top, color);
    // Move $00020002 → (dv=2, dh=2) → pen = (right-1, top+2)
    // Line(0,0) = dot
    qd_draw_point(port, right - 1, top + 2, color);

    // Corner 3: Bottom-right — 0x161A-0x163A
    // MoveTo(h=right-1, v=bottom-3) — Line(0,0) = dot
    qd_draw_point(port, right - 1, bottom - 3, color);
    // Move $0002FFFE → (dv=2, dh=-2) → pen = (right-3, bottom-1)
    // Line(0,0) = dot
    qd_draw_point(port, right - 3, bottom - 1, color);

    // Corner 4: Bottom-left — 0x163C-0x165C
    // MoveTo(h=left+2, v=bottom-1) — Line(0,0) = dot
    qd_draw_point(port, left + 2, bottom - 1, color);
    // Move $FFFEFFFE → (dv=-2, dh=-2) → pen = (left, bottom-3)
    // Line(0,0) = dot
    qd_draw_point(port, left, bottom - 3, color);
}


// ===========================================================================
// _draw_default_ring — sub_2088 d5=0 path (0x21C4-0x2534)
// 3px ring around default push buttons with full 3D bevel.
// ===========================================================================

static void cdef23_default_ring(QDGrafPort* port, ImDrawList* dl,
                                 int left, int top, int right, int bottom)
{
    // 0x20E6: InsetRect(-3, -3) — outset by 3
    int L = left - 3, T = top - 3, R = right + 3, B = bottom + 3;
    int W = R - L;
    int H = B - T;
    (void)W; (void)H;

    QDRect outset = qd_set_rect(L, T, R, B);

    // 0x21C4: ForeColor(blackColor)
    // 0x21D4: FrameRoundRect(outset, 11, 11) — outer ring in BLACK
    qd_fore_color(port, cdef_qd(C23_BLACK, {0x08, 0x08, 0x0A}));
    qd_frame_round_rect(port, outset, 11, 11);

    ImU32 col77 = cdef_qd_u32(C23_DR_77, {0x1C, 0x1C, 0x21});
    ImU32 col88 = cdef_qd_u32(C23_DR_88, {0x24, 0x24, 0x2B});
    ImU32 colAA = cdef_qd_u32(C23_DR_AA, {0x30, 0x30, 0x38});
    ImU32 colBB = cdef_qd_u32(C23_DR_BB, {0x3B, 0x3B, 0x44});
    ImU32 colCC = cdef_qd_u32(C23_DR_CC, {0x44, 0x44, 0x4E});
    ImU32 colDD = cdef_qd_u32(C23_DR_DD, {0x52, 0x52, 0x5E});

    // --- #77 shadow (0x21EE-225C): bottom-right edges ---

    // 0x21FE: MoveTo(L+4, B-2), Line(W-8, 0) — bottom shadow line
    // draw.line([(L + 4, B - 2), (R - 4, B - 2)], fill=C77)
    hline(dl, L + 4, R - 4, B - 2, col77);

    // 0x220A: Line(2, -2) — BR corner diagonal
    // draw.point((R - 4, B - 2), fill=C77)  # shared with h-line
    // draw.point((R - 3, B - 3), fill=C77)
    point(dl, R - 4, B - 2, col77);  // already drawn by hline, but Python draws it again
    point(dl, R - 3, B - 3, col77);

    // 0x2212: Line(0, -(H-8)) — right shadow column
    // draw.line([(R - 2, T + 4), (R - 2, B - 4)], fill=C77)
    vline(dl, R - 2, T + 4, B - 4, col77);

    // 0x2222: Move(-3,-1), Line(1,1) — TR corner 2px diagonal
    // draw.point((R - 5, T + 3), fill=C77)
    // draw.point((R - 4, T + 4), fill=C77)
    point(dl, R - 5, T + 3, col77);
    point(dl, R - 4, T + 4, col77);

    // 0x2234: Move(0,H-9), Line(-1,1) — lower-R inner
    // draw.point((R - 4, B - 5), fill=C77)
    // draw.point((R - 5, B - 4), fill=C77)
    point(dl, R - 4, B - 5, col77);
    point(dl, R - 5, B - 4, col77);

    // 0x224A: Move(-(W-9),0), Line(-1,-1) — lower-L inner
    // draw.point((L + 4, B - 4), fill=C77)
    // draw.point((L + 3, B - 5), fill=C77)
    point(dl, L + 4, B - 4, col77);
    point(dl, L + 3, B - 5, col77);

    // 0x2256: Move(0,-(H-9)), Line(1,-1) — upper-L inner
    // draw.point((L + 3, T + 4), fill=C77)
    // draw.point((L + 4, T + 3), fill=C77)
    point(dl, L + 3, T + 4, col77);
    point(dl, L + 4, T + 3, col77);

    // --- #88 secondary shadow (0x225E-22A8): 4 corner pixels ---

    // 0x2284: Move(-1,H-5), Line(0,0) — BL corner
    // draw.point((L + 3, B - 2), fill=C88)
    point(dl, L + 3, B - 2, col88);

    // 0x2292: Move(W-7,-1), Line(1,-1) — BR corner diagonal
    // draw.point((R - 4, B - 3), fill=C88)
    // draw.point((R - 3, B - 4), fill=C88)
    point(dl, R - 4, B - 3, col88);
    point(dl, R - 3, B - 4, col88);

    // 0x22A8: Move(1,-(H-7)), Line(0,0) — TR corner
    // draw.point((R - 2, T + 3), fill=C88)
    point(dl, R - 2, T + 3, col88);

    // --- #AA mid-tone (0x22C2-2316): inner ring path ---

    // 0x22D0: Line(0,-1) from (R-4, T+3) — TR inner column
    // draw.point((R - 4, T + 3), fill=CAA)
    // draw.point((R - 4, T + 2), fill=CAA)
    point(dl, R - 4, T + 3, colAA);
    point(dl, R - 4, T + 2, colAA);

    // 0x22DA: Line(-(W-8), 0) — top AA row
    // draw.line([(L + 4, T + 2), (R - 4, T + 2)], fill=CAA)
    hline(dl, L + 4, R - 4, T + 2, colAA);

    // 0x22E2: Line(-2, 2) — TL diagonal
    // draw.point((L + 4, T + 2), fill=CAA)  # shared
    // draw.point((L + 3, T + 3), fill=CAA)
    // draw.point((L + 2, T + 4), fill=CAA)
    point(dl, L + 4, T + 2, colAA);
    point(dl, L + 3, T + 3, colAA);
    point(dl, L + 2, T + 4, colAA);

    // 0x22EC: Line(0, H-8) — left AA column
    // draw.line([(L + 2, T + 4), (L + 2, B - 4)], fill=CAA)
    vline(dl, L + 2, T + 4, B - 4, colAA);

    // 0x22FA: Move(1,0), Line(0,1) — BL inner
    // draw.point((L + 3, B - 4), fill=CAA)
    // draw.point((L + 3, B - 3), fill=CAA)
    point(dl, L + 3, B - 4, colAA);
    point(dl, L + 3, B - 3, colAA);

    // 0x2304: Line(W-8, 0) — bottom AA row
    // draw.line([(L + 3, B - 3), (R - 5, B - 3)], fill=CAA)
    hline(dl, L + 3, R - 5, B - 3, colAA);

    // 0x230C: Line(2, -2) — BR inner diagonal
    // draw.point((R - 5, B - 3), fill=CAA)  # shared
    // draw.point((R - 4, B - 4), fill=CAA)
    // draw.point((R - 3, B - 5), fill=CAA)
    point(dl, R - 5, B - 3, colAA);
    point(dl, R - 4, B - 4, colAA);
    point(dl, R - 3, B - 5, colAA);

    // 0x2316: Line(0, 8-H) — right AA column
    // draw.line([(R - 3, T + 3), (R - 3, B - 5)], fill=CAA)
    vline(dl, R - 3, T + 3, B - 5, colAA);

    // --- #BB corner pixels (0x2330-233A, 0x23EE-23F8) ---

    // 0x233A: Move(0,-1), Line(0,0) — TR outer
    // draw.point((R - 3, T + 2), fill=CBB)
    point(dl, R - 3, T + 2, colBB);

    // 0x23F8: Move(1,1), Line(0,0) — BL outer
    // draw.point((L + 2, B - 3), fill=CBB)
    point(dl, L + 2, B - 3, colBB);

    // --- #CC corner pixels (0x2354-235C, 0x23D2-23D4) ---

    // 0x235C: Move(-1,-1), Line(0,0) — TR outer
    // draw.point((R - 4, T + 1), fill=CCC)
    point(dl, R - 4, T + 1, colCC);

    // 0x23D4: Move(0,1), Line(0,0) — BL outer
    // draw.point((L + 1, B - 4), fill=CCC)
    point(dl, L + 1, B - 4, colCC);

    // --- #DD highlight (0x237E-23B0): top-left edges ---

    // 0x2386: Line(-(W-8), 0) from (R-5, T+1) — top highlight row
    // draw.line([(L + 4, T + 1), (R - 5, T + 1)], fill=CDD)
    hline(dl, L + 4, R - 5, T + 1, colDD);

    // 0x2396: Move(0,1), Line(-1,0) — TL corner step
    // draw.point((L + 3, T + 2), fill=CDD)
    // draw.point((L + 2, T + 2), fill=CDD)
    point(dl, L + 3, T + 2, colDD);
    point(dl, L + 2, T + 2, colDD);

    // 0x23A6: Move(0,1), Line(-1,0) — TL corner step
    // draw.point((L + 2, T + 3), fill=CDD)
    // draw.point((L + 1, T + 3), fill=CDD)
    point(dl, L + 2, T + 3, colDD);
    point(dl, L + 1, T + 3, colDD);

    // 0x23B0: Line(0, H-8) — left highlight column
    // draw.line([(L + 1, T + 3), (L + 1, B - 5)], fill=CDD)
    vline(dl, L + 1, T + 3, B - 5, colDD);

    // --- #22 corner dots (0x2412-247C) ---
    // 4 pairs at the outset rect corners, same pattern as sub_154E
    QDColor dr22 = cdef_qd(C23_DR_22, {0x14, 0x14, 0x18});

    // 0x2422: TL: (L, T+3) and (L+3, T)
    qd_draw_point(port, L, T + 3, dr22);
    qd_draw_point(port, L + 3, T, dr22);

    // 0x2438+: TR: (R - 1, T + 3) and (R - 4, T)
    qd_draw_point(port, R - 1, T + 3, dr22);
    qd_draw_point(port, R - 4, T, dr22);

    // 0x2452+: BR: (R - 1, B - 4) and (R - 4, B - 1)
    qd_draw_point(port, R - 1, B - 4, dr22);
    qd_draw_point(port, R - 4, B - 1, dr22);

    // 0x246C+: BL: (L, B - 4) and (L + 3, B - 1)
    qd_draw_point(port, L, B - 4, dr22);
    qd_draw_point(port, L + 3, B - 1, dr22);
}


// ===========================================================================
// _draw_inactive_default_ring — sub_2088, d5==0 path, inactive
// From FUN_00002088, d5==0 path (lines 1359-1427 in cdef_23.c).
// 1. 2px white erase frame
// 2. 1px stippled gray frame
// 3. 4 corner dot pairs in BLACK
// ===========================================================================

static void cdef23_inactive_default_ring(QDGrafPort* port,
                                          int left, int top, int right, int bottom)
{
    // Outset by 3 — same as active ring (0x20E6: InsetRect -3,-3)
    int L = left - 3, T = top - 3, R = right + 3, B = bottom + 3;

    // Step 1: Soft background erase frame (blends with Platinum window bg)
    QDColor BG_DD = cdef_qd({0xDD, 0xDD, 0xDD}, {0x2B, 0x2B, 0x2F});
    qd_fore_color(port, BG_DD);
    qd_frame_round_rect(port, qd_set_rect(L + 1, T + 1, R - 1, B - 1), 11, 11);
    qd_frame_round_rect(port, qd_set_rect(L + 2, T + 2, R - 2, B - 2), 11, 11);

    // Step 2: Gray 1px frame on outset rect
    QDColor GRAY88 = cdef_qd({0x88, 0x88, 0x88}, {0x48, 0x48, 0x52});
    qd_fore_color(port, GRAY88);
    qd_frame_round_rect(port, qd_set_rect(L, T, R, B), 11, 11);

    // Step 3: Matching gray corner dots at the rounded transitions
    qd_draw_point(port, L, T + 3, GRAY88);
    qd_draw_point(port, L + 3, T, GRAY88);
    qd_draw_point(port, R - 1, T + 3, GRAY88);
    qd_draw_point(port, R - 4, T, GRAY88);
    qd_draw_point(port, R - 1, B - 4, GRAY88);
    qd_draw_point(port, R - 4, B - 1, GRAY88);
    qd_draw_point(port, L, B - 4, GRAY88);
    qd_draw_point(port, L + 3, B - 1, GRAY88);
}


// ===========================================================================
// draw_push_button — CDEF 23, variants 0, 6, 7
// Main drawing sequence (steps 1-8).
//
// Drawing order from CDEF23_PUSHBUTTON_TRACE.md:
// 1. InsetRect(-3,-3) if default — 0x0D94
// 2. FrameRoundRect(8,8) — 0x0DBE
// 3. EraseRoundRect(8,8) with fill color — 0x14D4/0x14A6
// 4. Bevel (4 layers) — sub_1A30 or sub_1B58
// 5. Frame bevel corners — sub_154E
// 6. Default ring — sub_2088
// 7. Icon (variants 6/7) — via CopyBits from cicn resource
// 8. Text label — 0x11CE+
//
// NOTE: Text (step 8) and icon (step 7) are handled by ImGui, not here.
// ===========================================================================

extern "C"
void platinum_draw_push_button(ImDrawList* dl, int left, int top, int right, int bottom,
                                bool active, bool pressed, bool is_default)
{
    if (!dl || left >= right || top >= bottom) return;
    QDGrafPort port;
    qd_init_port(&port, dl);

    // Step 1: Default button outset — 0x0D80-0x0D9A
    // If default, the work rect is outset by 3 to make room for the ring.
    int wl = left, wt = top, wr = right, wb = bottom;
    if (is_default) {
        wl -= 3; wt -= 3; wr += 3; wb += 3;  // 0x0D94
    }

    // Step 2: FrameRoundRect(work_rect, 8, 8) — 0x0DBE
    // Only draw black outer work_rect frame when active (inactive default ring uses (11,11) gray).
    if (active) {
        qd_fore_color(&port, cdef_qd(C23_BLACK, {0x08, 0x08, 0x0A}));
        qd_frame_round_rect(&port, qd_set_rect(wl, wt, wr, wb), 8, 8);
    }

    // Steps 3-4 happen inside sub_1450 (push button fill)
    // IMPORTANT: sub_1450 receives the CONTROL rect (a3), not the work_rect.
    // The control rect is passed at 0x10D2: pea $136(a7) = contrlRect copy.
    // So fill, bevel, corners, and ring all operate on the original rect.

    if (active && !pressed) {
        // NORMAL state — 0x14B4-0x14D4
        // Step 3: EraseRoundRect(ctrl_rect, 8, 8)
        qd_back_color(&port, cdef_qd(C23_FILL_NORMAL, {0x3E, 0x3E, 0x46}));
        qd_erase_round_rect(&port, qd_set_rect(left, top, right, bottom), 8, 8);
        // Step 4: Normal bevel — sub_1A30
        cdef23_normal_bevel(dl, left, top, right, bottom);
    } else if (active && pressed) {
        // PRESSED state — 0x1486-0x14AA
        // Step 3: EraseRoundRect(ctrl_rect, 8, 8)
        qd_back_color(&port, cdef_qd(C23_FILL_PRESSED, {0x1F, 0x1F, 0x25}));
        qd_erase_round_rect(&port, qd_set_rect(left, top, right, bottom), 8, 8);
        // Step 4: Pressed bevel — sub_1B58
        cdef23_pressed_bevel(dl, left, top, right, bottom);
    } else {
        // INACTIVE state — 0x14E8-0x150C
        qd_back_color(&port, cdef_qd(C23_FILL_INACTIVE, {0x2C, 0x2C, 0x32}));
        qd_erase_round_rect(&port, qd_set_rect(left, top, right, bottom), 8, 8);
    }

    // Step 5: Frame bevel — sub_154E at 0x1514 — uses control rect
    // Draws FrameRoundRect(rect, 8, 8) for ALL states, plus corner dots for active
    cdef23_frame_bevel(&port, left, top, right, bottom, active);

    // Step 6: Default ring — sub_2088 at 0x1534
    // Uses control rect, outsets it by 3 internally
    if (is_default && active) {
        cdef23_default_ring(&port, dl, left, top, right, bottom);
    } else if (is_default && !active) {
        cdef23_inactive_default_ring(&port, left, top, right, bottom);
    }

    // Steps 7-8: Icon and text label are handled by ImGui caller.
}


// ===========================================================================
// Checkbox and Radio Button glyph declarations
// The 4bpp glyph data is already extracted and embedded in imgui_widgets.cpp.
// These functions are declared here for completeness.
// ===========================================================================

// Checkbox glyph index mapping (12 glyphs):
//   Active:   0=unchecked, 1=checked(X), 2=checked(checkmark), 3=mixed
//   Pressed:  4=unchecked, 5=checked(X), 6=checked(checkmark), 7=mixed
//   Inactive: 8=unchecked, 9=checked(X), 10=checked(checkmark), 11=mixed
// Mac OS 9 uses checkmark (glyph 2), not X (glyph 1).

// Radio button glyph index mapping (9 glyphs, starting at index 12):
//   Active:   12=unselected, 13=selected, 14=mixed
//   Pressed:  15=unselected, 16=selected, 17=mixed
//   Inactive: 18=unselected, 19=selected, 20=mixed

// int cdef23_checkbox_glyph_index(int value, bool active, bool pressed);
// int cdef23_radio_glyph_index(int value, bool active, bool pressed);
// void cdef23_blit_glyph(ImDrawList* dl, const uint8_t* glyph_data, int x, int y, float scale);


//
//   cdef9_separator.py   (78 lines)
//   cdef17_edit_text.py  (123 lines — CORRECTED frame colors)
//   cdef5_progress_bar.py (233 lines)
//   cdef25_popup_button.py (206 lines)
//
// All colors and coordinates taken EXACTLY from the Python sources.


// ===========================================================================
// Helper: draw a 1px horizontal line (PIL inclusive endpoints → ImGui rect)
// PIL draw.line([(x1,y),(x2,y)], fill=c) with both endpoints inclusive
// ===========================================================================

// ===========================================================================
// Helper: draw a 1px vertical line (PIL inclusive endpoints → ImGui rect)
// PIL draw.line([(x,y1),(x,y2)], fill=c) with both endpoints inclusive
// ===========================================================================

// ===========================================================================
// Helper: draw a single pixel
// PIL draw.point((x,y), fill=c)
// ===========================================================================

// ===========================================================================
// Helper: draw a filled rectangle (PIL inclusive all edges)
// PIL draw.rectangle([l,t,r,b], fill=c) — inclusive on all edges
// ===========================================================================

// ===========================================================================
// Helper: draw an outlined rectangle (PIL inclusive outline)
// PIL draw.rectangle([l,t,r,b], outline=c) — 4 edge lines
// ===========================================================================

// ===========================================================================
// Helper: draw a general line (may be horizontal, vertical, or diagonal)
// PIL draw.line([(x1,y1),(x2,y2)], fill=c) — inclusive endpoints
// ===========================================================================
static inline void draw_line(ImDrawList* dl, int x1, int y1, int x2, int y2, ImU32 col) {
    if (y1 == y2) {
        // Horizontal
        int xmin = x1 < x2 ? x1 : x2;
        int xmax = x1 > x2 ? x1 : x2;
        draw_hline(dl, xmin, xmax, y1, col);
    } else if (x1 == x2) {
        // Vertical
        draw_vline(dl, x1, y1, y2, col);
    } else {
        // Diagonal — shouldn't occur in these CDEFs but handle anyway
        dl->AddLine(ImVec2((float)x1 + 0.5f, (float)y1 + 0.5f),
                    ImVec2((float)x2 + 0.5f, (float)y2 + 0.5f), col);
    }
}


// ###########################################################################
// CDEF 9 — Separator line control
// Traced from cdef_9.bin disassembly (2,749 bytes)
// ###########################################################################

// Separator colors — from sub_03d4 themed drawing path
// Active: 0x0500 move.w #$bbbb, d0 / 0x0536 move.w #$dddd, d0
static const QDColor SEPARATOR_ACTIVE_DARK   = {0xBB, 0xBB, 0xBB};
static const QDColor SEPARATOR_ACTIVE_LIGHT  = {0xDD, 0xDD, 0xDD};
// Inactive: 0x0506 move.w #$8888, d0 / 0x053c move.w #$ffff, d0
static const QDColor SEPARATOR_INACTIVE_DARK  = {0x88, 0x88, 0x88};
static const QDColor SEPARATOR_INACTIVE_LIGHT = {0xFF, 0xFF, 0xFF};

extern "C" void platinum_draw_separator(ImDrawList* dl, int left, int top, int right, int bottom,
                                bool active)
{
    int width  = right - left;
    int height = bottom - top;

    QDColor dark, light;
    if (active) {
        dark  = cdef_qd(SEPARATOR_ACTIVE_DARK,  {0x16, 0x16, 0x1A});
        light = cdef_qd(SEPARATOR_ACTIVE_LIGHT, {0x44, 0x44, 0x4E});
    } else {
        dark  = cdef_qd(SEPARATOR_INACTIVE_DARK,  {0x1C, 0x1C, 0x21});
        light = cdef_qd(SEPARATOR_INACTIVE_LIGHT, {0x3A, 0x3A, 0x42});
    }

    ImU32 col_dark  = qd_color_to_imu32(dark);
    ImU32 col_light = qd_color_to_imu32(light);

    // Orientation: sub_09ae at 0x09ae — bit 0 of varCode
    // auto-detect from rect aspect ratio (wider = horizontal, taller = vertical)
    if (width >= height) {
        // Horizontal separator
        // Midpoint calculation from 0x0480-0x0492:
        //   d0 = bottom - top (height)
        //   d3 = (height + (height >> 15)) >> 1 = height / 2 (rounded)
        //   midpoint_v = top + d3
        int mid_v = top + height / 2;

        // Dark line: MoveTo(left, mid_v) → LineTo(right-2, mid_v) — 0x051c-0x052e
        draw_hline(dl, left, right - 2, mid_v, col_dark);

        // Light line: MoveTo(left+1, mid_v+1) → LineTo(right-1, mid_v+1) — 0x0552-0x0570
        draw_hline(dl, left + 1, right - 1, mid_v + 1, col_light);
    } else {
        // Vertical separator
        // Midpoint calculation from 0x04ae-0x04c0 / 0x0576-0x0588:
        //   d0 = right - left (width)
        //   midpoint_h = left + width / 2
        int mid_h = left + width / 2;

        // Dark line: MoveTo(mid_h, top) → LineTo(mid_h, bottom-2) — 0x05ae-0x05c0
        draw_vline(dl, mid_h, top, bottom - 2, col_dark);

        // Light line: MoveTo(mid_h+1, top+1) → LineTo(mid_h+1, bottom-1) — 0x05e4-0x0602
        draw_vline(dl, mid_h + 1, top + 1, bottom - 1, col_light);
    }
}


// ###########################################################################
// CDEF 17 — Edit text field frame
// Traced from cdef_17.bin disassembly (8,273 bytes)
// ###########################################################################

// Frame colors
static const QDColor C17_BLACK          = {0x00, 0x00, 0x00};
static const QDColor C17_WHITE          = {0xFF, 0xFF, 0xFF};
static const QDColor C17_FRAME_SHADOW   = {0x88, 0x88, 0x88};  // top/left shadow (sunken)
static const QDColor C17_FRAME_HIGHLIGHT= {0xFF, 0xFF, 0xFF};  // bottom/right highlight
static const QDColor C17_FRAME_INNER    = {0xCC, 0xCC, 0xCC};  // inner shadow line
static const QDColor C17_BACKGROUND     = {0xFF, 0xFF, 0xFF};
static const QDColor C17_FOCUS_RING     = {0x66, 0x66, 0xCC};  // DEFAULT_HIGHLIGHT_COLOR
static const QDColor C17_FOCUS_RING_OUTER = {0x66, 0x99, 0xDD};// lighter ring derived
static const QDColor C17_INACTIVE_BG    = {0xEE, 0xEE, 0xEE};
static const QDColor C17_FRAME_INACTIVE = {0x88, 0x88, 0x88};

extern "C" void platinum_draw_edit_text_frame(ImDrawList* dl, int left, int top, int right, int bottom,
                                      bool active, bool focused)
{
    ImU32 col_shadow    = cdef_qd_u32(C17_FRAME_SHADOW,    {0x12, 0x12, 0x16});
    ImU32 col_highlight = cdef_qd_u32(C17_FRAME_HIGHLIGHT, {0x4B, 0x4B, 0x56});
    ImU32 col_inactive  = cdef_qd_u32(C17_FRAME_INACTIVE,  {0x48, 0x48, 0x52});

    // Step 1: Draw focus ring (behind frame, 3px outset) — tracks active Platinum color scheme
    if (focused && active) {
        bool is_colored = (platinum_scheme_c0[0] != platinum_scheme_c0[1] ||
                           platinum_scheme_c0[1] != platinum_scheme_c0[2]);
        uint8_t r = is_colored ? platinum_scheme_c2[0] : (PlatinumIsDarkMode() ? 0x58 : C17_FOCUS_RING.r);
        uint8_t g = is_colored ? platinum_scheme_c2[1] : (PlatinumIsDarkMode() ? 0x80 : C17_FOCUS_RING.g);
        uint8_t b = is_colored ? platinum_scheme_c2[2] : (PlatinumIsDarkMode() ? 0xCC : C17_FOCUS_RING.b);
        ImU32 ring = IM_COL32(r, g, b, 255);
        ImU32 ring_outer = IM_COL32(
            std::min(255, (int)r + (PlatinumIsDarkMode() ? 0x22 : 0x33)),
            std::min(255, (int)g + (PlatinumIsDarkMode() ? 0x22 : 0x33)),
            std::min(255, (int)b + (PlatinumIsDarkMode() ? 0x22 : 0x33)),
            255
        );

        draw_outline_rect(dl, left - 3, top - 3, right + 2, bottom + 2, ring_outer);
        draw_outline_rect(dl, left - 2, top - 2, right + 1, bottom + 1, ring);
        draw_outline_rect(dl, left - 1, top - 1, right, bottom, ring);
    }

    // Step 2: Fill background
    ImU32 bg;
    if (active) {
        bg = cdef_qd_u32(C17_BACKGROUND, {0x1A, 0x1A, 0x1E});
    } else {
        bg = cdef_qd_u32(C17_INACTIVE_BG, {0x23, 0x23, 0x28});
    }
    // draw.rectangle([left, top, right-1, bottom-1], fill=bg)
    draw_filled_rect(dl, left, top, right - 1, bottom - 1, bg);

    // Step 3: Draw 2px inset frame (sunken appearance)
    if (active) {
        // Outer bevel: shadow top/left, highlight bottom/right
        // draw.line([(left, top), (right-1, top)], fill=FRAME_SHADOW)
        draw_hline(dl, left, right - 1, top, col_shadow);
        // draw.line([(left, top), (left, bottom-1)], fill=FRAME_SHADOW)
        draw_vline(dl, left, top, bottom - 1, col_shadow);
        // draw.line([(right-1, top), (right-1, bottom-1)], fill=FRAME_HIGHLIGHT)
        draw_vline(dl, right - 1, top, bottom - 1, col_highlight);
        // draw.line([(left, bottom-1), (right-1, bottom-1)], fill=FRAME_HIGHLIGHT)
        draw_hline(dl, left, right - 1, bottom - 1, col_highlight);

        // Inner frame: complete 4-sided 1px black border (Mac OS 9 Appearance Manager CDEF 17)
        ImU32 col_black = cdef_qd_u32(C17_BLACK, {0x07, 0x07, 0x0A});
        draw_outline_rect(dl, left + 1, top + 1, right - 2, bottom - 2, col_black);
    } else {
        // draw.rectangle([left, top, right-1, bottom-1], outline=FRAME_INACTIVE)
        draw_outline_rect(dl, left, top, right - 1, bottom - 1, col_inactive);
    }
}


// ###########################################################################
// CDEF 5 — Progress bar
// Traced from cdef_5.bin disassembly (7,440 bytes)
// ###########################################################################

// Track colors — from cdef_5.bin drawing path (sub_06ac)
static const QDColor C5_BLACK              = {0x00, 0x00, 0x00};
static const QDColor C5_WHITE              = {0xFF, 0xFF, 0xFF};
static const QDColor C5_TRACK_FRAME_DARK   = {0xAA, 0xAA, 0xAA}; // outer top/left bevel (C: 0xAAAA)
static const QDColor C5_TRACK_FRAME_LIGHT  = {0xFF, 0xFF, 0xFF}; // outer bottom/right bevel
static const QDColor C5_TRACK_FRAME_INNER  = {0x00, 0x00, 0x00}; // inner frame (C: black FrameRect)
static const QDColor C5_TRACK_BACKGROUND   = {0xFF, 0xFF, 0xFF}; // white fill

// Indicator colors — from sub_086c fill path
static const QDColor C5_INDICATOR_ACTIVE   = {0x33, 0x66, 0xCC}; // blue fill (Platinum default)
static const QDColor C5_INDICATOR_INACTIVE = {0xAA, 0xAA, 0xAA};

// Indeterminate pattern — FUN_0000132a 10-step "pipe" gradient
// Symmetric bell curve: dark → bright → dark, creating cylindrical shading
static const QDColor C5_BARBERPOLE_GRADIENT[10] = {
    {0x55, 0x55, 0x55},  // step 0: darkest edge
    {0x77, 0x77, 0x77},  // step 1
    {0xAA, 0xAA, 0xAA},  // step 2
    {0xBB, 0xBB, 0xBB},  // step 3
    {0xFF, 0xFF, 0xFF},  // step 4: brightest center
    {0xDD, 0xDD, 0xDD},  // step 5
    {0xBB, 0xBB, 0xBB},  // step 6
    {0x99, 0x99, 0x99},  // step 7
    {0x77, 0x77, 0x77},  // step 8
    {0x55, 0x55, 0x55},  // step 9: darkest edge
};

// Inactive barber pole: uniform flat #CC
static const QDColor C5_BARBERPOLE_INACTIVE = {0xCC, 0xCC, 0xCC};

// 3D indicator bevel CLUT colors — from 'clut' (-20233) in Appearance Extension
static const QDColor C5_CLUT_1 = {0xCC, 0xCC, 0xFF}; // inner highlight fill
static const QDColor C5_CLUT_2 = {0x99, 0x99, 0xFF}; // corner accents
static const QDColor C5_CLUT_3 = {0x66, 0x66, 0xCC}; // left+top outer frame — 0x0da0
static const QDColor C5_CLUT_4 = {0x33, 0x33, 0x99}; // top outer + inner bottom-right
static const QDColor C5_CLUT_6 = {0x00, 0x00, 0x55}; // bottom+right outer shadow

// Track interior bevel colors — FUN_00000a52
static const QDColor C5_TRACK_BB = {0xBB, 0xBB, 0xBB};
static const QDColor C5_TRACK_55 = {0x55, 0x55, 0x55};
static const QDColor C5_TRACK_88 = {0x88, 0x88, 0x88};
static const QDColor C5_TRACK_DD = {0xDD, 0xDD, 0xDD};

extern "C" void platinum_draw_progress_bar(ImDrawList* dl, int left, int top, int right, int bottom,
                                   int value, int max_value, int min_value,
                                   bool indeterminate, bool active, int frame)
{
    if (!dl || left >= right || top >= bottom) return;

    ImU32 col_frame_dark  = cdef_qd_u32(C5_TRACK_FRAME_DARK,  {0x14, 0x14, 0x18});
    ImU32 col_frame_light = cdef_qd_u32(C5_TRACK_FRAME_LIGHT, {0x4A, 0x4A, 0x54});
    ImU32 col_frame_inner = cdef_qd_u32(C5_TRACK_FRAME_INNER, {0x07, 0x07, 0x0A});

    // Step 1: Draw track frame (beveled 2px border)
    // Outer bevel: dark top/left, light bottom/right
    // draw.line([(left, top), (right-1, top)], fill=TRACK_FRAME_DARK)
    draw_hline(dl, left, right - 1, top, col_frame_dark);
    // draw.line([(left, top), (left, bottom-1)], fill=TRACK_FRAME_DARK)
    draw_vline(dl, left, top, bottom - 1, col_frame_dark);
    // draw.line([(right-1, top), (right-1, bottom-1)], fill=TRACK_FRAME_LIGHT)
    draw_vline(dl, right - 1, top, bottom - 1, col_frame_light);
    // draw.line([(left, bottom-1), (right-1, bottom-1)], fill=TRACK_FRAME_LIGHT)
    draw_hline(dl, left, right - 1, bottom - 1, col_frame_light);

    // Inner frame — solid black FrameRect (C: ForeColor(black) + FrameRect)
    // draw.rectangle([left+1, top+1, right-2, bottom-2], outline=TRACK_FRAME_INNER)
    draw_outline_rect(dl, left + 1, top + 1, right - 2, bottom - 2, col_frame_inner);

    // Step 2: Fill track interior — FUN_00000a52 3D sunken bevel
    int inner_left   = left + 2;
    int inner_top    = top + 2;
    int inner_right  = right - 2;
    int inner_bottom = bottom - 2;

    int track_width  = inner_right - inner_left;
    int track_height = inner_bottom - inner_top;

    if (track_width >= 5) {
        // Full sunken bevel — FUN_00000a52 width>=5 path (lines 866-947)
        ImU32 col_bb    = cdef_qd_u32(C5_TRACK_BB, {0x1E, 0x1E, 0x23});
        ImU32 col_black = cdef_qd_u32(C5_BLACK,    {0x0A, 0x0A, 0x0D});
        ImU32 col_55    = cdef_qd_u32(C5_TRACK_55, {0x13, 0x13, 0x17});
        ImU32 col_88    = cdef_qd_u32(C5_TRACK_88, {0x18, 0x18, 0x1D});
        ImU32 col_dd    = cdef_qd_u32(C5_TRACK_DD, {0x34, 0x34, 0x3C});

        // Fill with #BB first
        // draw.rectangle([inner_left, inner_top, inner_right-1, inner_bottom-1], fill=(0xBB,...))
        draw_filled_rect(dl, inner_left, inner_top, inner_right - 1, inner_bottom - 1, col_bb);

        // BLACK left edge
        // draw.line([(inner_left, inner_top), (inner_left, inner_bottom-1)], fill=BLACK)
        draw_vline(dl, inner_left, inner_top, inner_bottom - 1, col_black);

        // #55 second left edge
        // draw.line([(inner_left+1, inner_top), (inner_left+1, inner_bottom-1)], fill=(0x55,...))
        draw_vline(dl, inner_left + 1, inner_top, inner_bottom - 1, col_55);

        // #88 L-shape: left+2 bottom→top, then across to right-2
        // draw.line([(inner_left+2, inner_bottom-1), (inner_left+2, inner_top)], fill=(0x88,...))
        draw_vline(dl, inner_left + 2, inner_top, inner_bottom - 1, col_88);
        // draw.line([(inner_left+2, inner_top), (inner_right-2, inner_top)], fill=(0x88,...))
        draw_hline(dl, inner_left + 2, inner_right - 2, inner_top, col_88);

        // #DD L-shape: bottom edge + right edge highlight
        // draw.line([(inner_left+3, inner_bottom-1), (inner_right-1, inner_bottom-1)], fill=(0xDD,...))
        draw_hline(dl, inner_left + 3, inner_right - 1, inner_bottom - 1, col_dd);
        // draw.line([(inner_right-1, inner_bottom-1), (inner_right-1, inner_top+1)], fill=(0xDD,...))
        draw_vline(dl, inner_right - 1, inner_top + 1, inner_bottom - 1, col_dd);

        // #BB corner dot at top-right
        // draw.point((inner_right-1, inner_top), fill=(0xBB,...))
        draw_point(dl, inner_right - 1, inner_top, col_bb);
    } else {
        // Narrow track — simple fill
        ImU32 col_bg = cdef_qd_u32(C5_TRACK_BACKGROUND, {0x1B, 0x1B, 0x1F});
        // draw.rectangle([inner_left, inner_top, inner_right-1, inner_bottom-1], fill=TRACK_BACKGROUND)
        draw_filled_rect(dl, inner_left, inner_top, inner_right - 1, inner_bottom - 1, col_bg);
    }

    if (track_width <= 0 || track_height <= 0)
        return;

    if (indeterminate) {
        // Step 3: Draw barber pole — FUN_0000109c + FUN_0000132a
        // 10-step gradient pipe: each diagonal position maps to a gradient
        // step, creating a smooth cylindrical shading effect.
        // Animation shifts the diagonal offset by 2px per frame.
        if (!active) {
            // Inactive barber pole is a uniform flat fill — draw as a single quad
            draw_filled_rect(dl, inner_left, inner_top, inner_right - 1, inner_bottom - 1,
                             cdef_qd_u32(C5_BARBERPOLE_INACTIVE, {0x32, 0x32, 0x3A}));
            return;
        }

        // Guard against negative frame values producing negative modulo indices
        int anim_offset = (((frame % 4) + 4) % 4) * 2;  // 2px shift per frame

        // Check if using a colored scheme for tinted barber pole
        bool is_colored_bp = (platinum_scheme_c0[0] != platinum_scheme_c0[1] ||
                              platinum_scheme_c0[1] != platinum_scheme_c0[2]);

        // Precompute 10-step gradient palette
        ImU32 palette[10];
        if (is_colored_bp) {
            float scales[10] = {0.4f, 0.6f, 0.8f, 0.9f, 1.0f, 0.9f, 0.8f, 0.6f, 0.5f, 0.4f};
            for (int i = 0; i < 10; i++) {
                uint8_t r = (uint8_t)(platinum_scheme_c0[0] * scales[i]);
                uint8_t g = (uint8_t)(platinum_scheme_c0[1] * scales[i]);
                uint8_t b = (uint8_t)(platinum_scheme_c0[2] * scales[i]);
                palette[i] = IM_COL32(r, g, b, 255);
            }
        } else {
            for (int i = 0; i < 10; i++) {
                palette[i] = qd_color_to_imu32(C5_BARBERPOLE_GRADIENT[i]);
            }
        }

        // Batch barber pole as clipped diagonal 1px stripes instead of O(W*H) per-pixel quads
        // Every pixel with the same diagonal index d = x + y shares the same palette color.
        dl->PushClipRect(ImVec2((float)inner_left, (float)inner_top),
                         ImVec2((float)inner_right, (float)inner_bottom), true);
        int max_diag = track_width + track_height - 1;
        // Cap diagonal count for pathological huge rects
        if (max_diag > 8192) max_diag = 8192;
        for (int d = 0; d < max_diag; d++) {
            int pos = ((d + anim_offset) % 10 + 10) % 10;
            ImU32 col = palette[pos];
            // Diagonal runs from top (y=0, x=d) down-left to (y=track_height, x=d-track_height)
            float x0 = (float)(inner_left + d);
            float y0 = (float)inner_top;
            float x1 = (float)(inner_left + d - track_height);
            float y1 = (float)(inner_top + track_height);
            dl->AddQuadFilled(
                ImVec2(x0, y0),
                ImVec2(x0 + 1.0f, y0),
                ImVec2(x1 + 1.0f, y1),
                ImVec2(x1, y1),
                col);
        }
        dl->PopClipRect();
    } else {
        // Step 4: Calculate and draw determinate fill
        // Fill width calculation from sub_086c (use 64-bit arithmetic to avoid overflow):
        // fill_width = (value - min) * track_width / (max - min)
        int64_t value_range = (int64_t)max_value - (int64_t)min_value;
        if (value_range <= 0)
            return;

        int clamped = value;
        if (clamped < min_value) clamped = min_value;
        if (clamped > max_value) clamped = max_value;

        int fill_width = (int)(((int64_t)clamped - (int64_t)min_value) * (int64_t)track_width / value_range);

        if (fill_width > 0) {
            bool is_colored = (platinum_scheme_c0[0] != platinum_scheme_c0[1] ||
                               platinum_scheme_c0[1] != platinum_scheme_c0[2]);

            ImU32 col_fill;
            if (is_colored && active) {
                col_fill = IM_COL32(platinum_scheme_c0[0], platinum_scheme_c0[1], platinum_scheme_c0[2], 255);
            } else if (active) {
                col_fill = qd_color_to_imu32(C5_INDICATOR_ACTIVE);  // default blue #3366CC
            } else {
                col_fill = cdef_qd_u32(C5_INDICATOR_INACTIVE, {0x3E, 0x3E, 0x48});  // gray inactive
            }

            int fl = inner_left;
            int ft = inner_top;
            int fr = inner_left + fill_width;
            int fb = inner_bottom;

            // Fill base color
            // draw.rectangle([fl, ft, fr-1, fb-1], fill=fill_color)
            draw_filled_rect(dl, fl, ft, fr - 1, fb - 1, col_fill);

            // 3D indicator bevel — FUN_00000d92 traced from disassembly
            // Colors from 'clut' (-20233) in Appearance Extension:
            //   idx 0: #EEEEEE  idx 1: #CCCCFF  idx 2: #9999FF
            //   idx 3: #6666CC  idx 4: #333399  idx 5: #000088
            //   idx 6: #000055  idx 7: #000000
            if (active && fill_width > 4 && track_height > 4) {
                ImU32 c1, c2, c3, c4, c6;
                if (is_colored) {
                    c1 = IM_COL32(
                        std::min(255, (int)platinum_scheme_c1[0] + 0x22),
                        std::min(255, (int)platinum_scheme_c1[1] + 0x22),
                        std::min(255, (int)platinum_scheme_c1[2] + 0x22), 255);
                    c2 = IM_COL32(platinum_scheme_c1[0], platinum_scheme_c1[1], platinum_scheme_c1[2], 255);
                    c3 = IM_COL32(platinum_scheme_c2[0], platinum_scheme_c2[1], platinum_scheme_c2[2], 255);
                    c4 = IM_COL32(platinum_scheme_c3[0], platinum_scheme_c3[1], platinum_scheme_c3[2], 255);
                    c6 = IM_COL32(platinum_scheme_c4[0], platinum_scheme_c4[1], platinum_scheme_c4[2], 255);
                } else {
                    c1 = qd_color_to_imu32(C5_CLUT_1);
                    c2 = qd_color_to_imu32(C5_CLUT_2);
                    c3 = qd_color_to_imu32(C5_CLUT_3);
                    c4 = qd_color_to_imu32(C5_CLUT_4);
                    c6 = qd_color_to_imu32(C5_CLUT_6);
                }
                ImU32 col_white = qd_color_to_imu32(C5_WHITE);

                // CLUT index 3 (#6666CC): left+top outer frame — 0x0da0
                // draw.line([(fl, fb-1), (fl, ft)], fill=c3)       # left edge
                draw_vline(dl, fl, ft, fb - 1, c3);
                // draw.line([(fl, ft), (fl+1, ft)], fill=c3)       # top-left corner
                draw_hline(dl, fl, fl + 1, ft, c3);
                // draw.line([(fl+2, ft+1), (fr-2, ft+1)], fill=c3) # top inner
                draw_hline(dl, fl + 2, fr - 2, ft + 1, c3);
                // draw.point((fl+1, fb-2), fill=c3)                # dot
                draw_point(dl, fl + 1, fb - 2, c3);
                // draw.line([(fl+2, fb-3), (fr-3, fb-3)], fill=c3) # bottom inner
                draw_hline(dl, fl + 2, fr - 3, fb - 3, c3);

                // CLUT index 4 (#333399): top outer + inner bottom-right
                // draw.line([(fl+2, ft), (fr-1, ft)], fill=c4)           # top outer
                draw_hline(dl, fl + 2, fr - 1, ft, c4);
                // draw.point((fl+1, fb-1), fill=c4)                      # dot
                draw_point(dl, fl + 1, fb - 1, c4);
                // draw.line([(fl+2, fb-2), (fr-2, fb-2)], fill=c4)       # bottom inner
                draw_hline(dl, fl + 2, fr - 2, fb - 2, c4);
                // draw.line([(fr-2, fb-2), (fr-2, ft+2)], fill=c4)       # right inner
                draw_vline(dl, fr - 2, ft + 2, fb - 2, c4);

                // CLUT index 6 (#000055): bottom+right outer shadow
                // draw.line([(fl+2, fb-1), (fr-1, fb-1)], fill=c6)       # bottom outer
                draw_hline(dl, fl + 2, fr - 1, fb - 1, c6);
                // draw.line([(fr-1, fb-1), (fr-1, ft+1)], fill=c6)       # right outer
                draw_vline(dl, fr - 1, ft + 1, fb - 1, c6);

                // CLUT index 2 (#9999FF): corner accents
                // draw.point((fl+1, ft+1), fill=c2)                       # top-left dot
                draw_point(dl, fl + 1, ft + 1, c2);
                // draw.line([(fl+2, ft+2), (fr-3, ft+2)], fill=c2)       # top inner 2
                draw_hline(dl, fl + 2, fr - 3, ft + 2, c2);
                // draw.line([(fl+2, fb-4), (fr-3, fb-4)], fill=c2)       # bottom inner 2
                draw_hline(dl, fl + 2, fr - 3, fb - 4, c2);
                // draw.point((fl+1, fb-3), fill=c2)                       # dot
                draw_point(dl, fl + 1, fb - 3, c2);

                // CLUT index 1 (#CCCCFF): inner highlight fill
                // draw.point((fl+1, ft+2), fill=c1)                       # dot
                draw_point(dl, fl + 1, ft + 2, c1);
                // draw.line([(fl+2, ft+3), (fr-3, ft+3)], fill=c1)       # top body
                draw_hline(dl, fl + 2, fr - 3, ft + 3, c1);
                // draw.line([(fr-3, ft+3), (fr-3, ft+5)], fill=c1)       # right body
                draw_vline(dl, fr - 3, ft + 3, ft + 5, c1);
                // draw.line([(fr-3, ft+5), (fl+2, ft+5)], fill=c1)       # bottom body
                draw_hline(dl, fl + 2, fr - 3, ft + 5, c1);
                // draw.point((fl+1, fb-4), fill=c1)                       # dot
                draw_point(dl, fl + 1, fb - 4, c1);

                // WHITE (#FFFFFF): highlight dots — hardcoded at 0x0f92
                // draw.line([(fl+1, ft+3), (fl+1, ft+4)], fill=WHITE)
                draw_vline(dl, fl + 1, ft + 3, ft + 4, col_white);
                // draw.line([(fl+2, ft+4), (fr-4, ft+4)], fill=WHITE)
                draw_hline(dl, fl + 2, fr - 4, ft + 4, col_white);
                // draw.point((fl+1, fb-5), fill=WHITE)
                draw_point(dl, fl + 1, fb - 5, col_white);
            }
        }
    }
}


// ###########################################################################
// CDEF 25 — Popup button
// Traced from cdef_25.bin disassembly (10,811 bytes)
// ###########################################################################

// Button colors — from cdef_25.bin drawing paths
static const QDColor C25_BLACK           = {0x00, 0x00, 0x00};
static const QDColor C25_WHITE           = {0xFF, 0xFF, 0xFF};
static const QDColor C25_FILL_NORMAL     = {0xDD, 0xDD, 0xDD};  // button face
static const QDColor C25_FILL_PRESSED    = {0x66, 0x66, 0x66};  // pressed fill (C: RGBBackColor 0x6666)
static const QDColor C25_FRAME           = {0x00, 0x00, 0x00};  // frame
static const QDColor C25_BEVEL_LIGHT     = {0xFF, 0xFF, 0xFF};  // highlight top/left (C: ForeColor whiteColor)
static const QDColor C25_BEVEL_SHADOW    = {0xAA, 0xAA, 0xAA};  // shadow bottom/right (C: RGBForeColor 0xAAAA)
static const QDColor C25_PRESSED_TL      = {0x55, 0x55, 0x55};  // pressed sunken top/left (C: RGBForeColor 0x5555)
static const QDColor C25_PRESSED_BR      = {0x77, 0x77, 0x77};  // pressed shadow bottom/right (C: RGBForeColor 0x7777)

// Arrow indicator colors
static const QDColor C25_ARROW_COLOR     = {0x00, 0x00, 0x00};
static const QDColor C25_ARROW_PRESSED   = {0xFF, 0xFF, 0xFF};
static const QDColor C25_ARROW_INACTIVE  = {0x88, 0x88, 0x88};

// Inactive colors
static const QDColor C25_INACTIVE_FILL   = {0xDD, 0xDD, 0xDD};
static const QDColor C25_INACTIVE_FRAME  = {0x88, 0x88, 0x88};

// Anti-aliasing corner color
static const QDColor C25_AA_CORNER       = {0x22, 0x22, 0x22};

// Arrow dimensions
static const int C25_ARROW_WIDTH       = 8;   // arrow indicator area width
static const int C25_ARROW_MARGIN      = 3;   // right margin from button edge
static const int C25_TEXT_RIGHT_MARGIN = 18;   // right margin (arrow area + padding)

// ---------------------------------------------------------------------------
// _draw_popup_arrow — Diamond-shaped popup arrow indicator
// From FUN_00001a50 in cdef_25.c: two PaintPoly triangles.
// sVar3=8, sVar2=4. Diamond shape (up + down triangles).
// C: MoveTo(h_center-5, v_center+1) → Line(8,0) → Line(-4,4) → Line(-4,-4)
//    MoveTo(h_center-5, v_center-1) → Line(8,0) → Line(-4,-4) → Line(-4,4)
// ---------------------------------------------------------------------------
static void draw_popup_arrow(ImDrawList* dl, int cx, int cy, ImU32 col)
{
    // Down-pointing triangle: flat top at cy+1, point at (cx-1, cy+5)
    // draw.polygon([(cx-5, cy+1), (cx+3, cy+1), (cx-1, cy+5)], fill=color)
    ImVec2 down_tri[3] = {
        ImVec2((float)(cx - 5), (float)(cy + 1)),
        ImVec2((float)(cx + 3), (float)(cy + 1)),
        ImVec2((float)(cx - 1), (float)(cy + 5)),
    };
    dl->AddConvexPolyFilled(down_tri, 3, col);

    // Up-pointing triangle: flat bottom at cy-1, point at (cx-1, cy-5)
    // draw.polygon([(cx-5, cy-1), (cx+3, cy-1), (cx-1, cy-5)], fill=color)
    ImVec2 up_tri[3] = {
        ImVec2((float)(cx - 5), (float)(cy - 1)),
        ImVec2((float)(cx + 3), (float)(cy - 1)),
        ImVec2((float)(cx - 1), (float)(cy - 5)),
    };
    dl->AddConvexPolyFilled(up_tri, 3, col);
}

extern "C" void platinum_draw_popup_button(ImDrawList* dl, int left, int top, int right, int bottom,
                                   bool active, bool pressed)
{
    int width  = right - left;
    int height = bottom - top;

    // Create GrafPort for QuickDraw RoundRect operations
    QDGrafPort port;
    qd_init_port(&port, dl);

    // Step 1: Draw button background fill — EraseRoundRect(rect, 8, 8)
    QDColor fill;
    if (!active) {
        fill = cdef_qd(C25_INACTIVE_FILL, {0x2C, 0x2C, 0x32});
    } else if (pressed) {
        fill = cdef_qd(C25_FILL_PRESSED, {0x1F, 0x1F, 0x25});
    } else {
        fill = cdef_qd(C25_FILL_NORMAL, {0x3E, 0x3E, 0x46});
    }

    // port.back_color(fill)
    qd_back_color(&port, fill);
    // port.erase_round_rect(rect, 8, 8)
    QDRect button_rect = qd_set_rect((int16_t)left, (int16_t)top,
                                      (int16_t)right, (int16_t)bottom);
    qd_erase_round_rect(&port, button_rect, 8, 8);

    // Step 2: Draw bevel — FUN_00000588 inner bevel layers (lines 618-727)
    // C draws inside a RoundRect clipping region (OpenRgn/CloseRgn at lines 466-481)
    // so bevels are auto-clipped. We draw bevels BEFORE frame so frame covers corners.
    ImU32 col_bevel_light  = cdef_qd_u32(C25_BEVEL_LIGHT,  {0x60, 0x60, 0x6B});
    ImU32 col_bevel_shadow = cdef_qd_u32(C25_BEVEL_SHADOW, {0x24, 0x24, 0x2B});
    ImU32 col_pressed_tl   = cdef_qd_u32(C25_PRESSED_TL,   {0x12, 0x12, 0x16});
    ImU32 col_pressed_br   = cdef_qd_u32(C25_PRESSED_BR,   {0x42, 0x42, 0x4B});

    if (active && !pressed) {
        // Normal bevel: white highlight top/left, #AA shadow bottom/right
        // Layer 1: ForeColor(whiteColor=0x1E) — top + left highlight
        // draw.line([(left+1, top+1), (right-2, top+1)], fill=POPUP_BEVEL_LIGHT)
        draw_hline(dl, left + 1, right - 2, top + 1, col_bevel_light);
        // draw.line([(left+1, top+1), (left+1, bottom-2)], fill=POPUP_BEVEL_LIGHT)
        draw_vline(dl, left + 1, top + 1, bottom - 2, col_bevel_light);
        // Layer 2: RGBForeColor(0xAAAA) — bottom + right shadow
        // draw.line([(right-2, top+2), (right-2, bottom-2)], fill=POPUP_BEVEL_SHADOW)
        draw_vline(dl, right - 2, top + 2, bottom - 2, col_bevel_shadow);
        // draw.line([(left+2, bottom-2), (right-2, bottom-2)], fill=POPUP_BEVEL_SHADOW)
        draw_hline(dl, left + 2, right - 2, bottom - 2, col_bevel_shadow);
    } else if (active && pressed) {
        // Pressed bevel: #55 sunken top/left, #77 highlight bottom/right
        // Layer 1: RGBForeColor(0x5555) — top + left (sunken effect)
        // draw.line([(left+1, top+1), (right-2, top+1)], fill=POPUP_PRESSED_TL)
        draw_hline(dl, left + 1, right - 2, top + 1, col_pressed_tl);
        // draw.line([(left+1, top+1), (left+1, bottom-2)], fill=POPUP_PRESSED_TL)
        draw_vline(dl, left + 1, top + 1, bottom - 2, col_pressed_tl);
        // Layer 2: RGBForeColor(0x7777) — bottom + right
        // draw.line([(right-2, top+2), (right-2, bottom-2)], fill=POPUP_PRESSED_BR)
        draw_vline(dl, right - 2, top + 2, bottom - 2, col_pressed_br);
        // draw.line([(left+2, bottom-2), (right-2, bottom-2)], fill=POPUP_PRESSED_BR)
        draw_hline(dl, left + 2, right - 2, bottom - 2, col_pressed_br);
    }

    // Step 3: Draw frame — FrameRoundRect(rect, 8, 8) — line 615 in C
    // Drawn AFTER bevels so frame covers any bevel pixels in the corner areas
    if (active) {
        qd_fore_color(&port, cdef_qd(C25_FRAME, {0x08, 0x08, 0x0A}));
    } else {
        qd_fore_color(&port, cdef_qd(C25_INACTIVE_FRAME, {0x48, 0x48, 0x52}));
    }
    // port.frame_round_rect(rect, 8, 8)
    qd_frame_round_rect(&port, button_rect, 8, 8);

    // Corner anti-aliasing pixels — FUN_00000588 @ 0x0729-0x078a
    if (active) {
        ImU32 aa = cdef_qd_u32(C25_AA_CORNER, {0x14, 0x14, 0x18});
        // Top-left corner
        // draw.point((left, top+2), fill=aa)
        draw_point(dl, left, top + 2, aa);
        // draw.point((left+2, top), fill=aa)
        draw_point(dl, left + 2, top, aa);
        // Top-right corner
        // draw.point((right-1-2, top), fill=aa)
        draw_point(dl, right - 1 - 2, top, aa);
        // draw.point((right-1, top+2), fill=aa)
        draw_point(dl, right - 1, top + 2, aa);
        // Bottom-right corner
        // draw.point((right-1, bottom-1-2), fill=aa)
        draw_point(dl, right - 1, bottom - 1 - 2, aa);
        // draw.point((right-1-2, bottom-1), fill=aa)
        draw_point(dl, right - 1 - 2, bottom - 1, aa);
        // Bottom-left corner
        // draw.point((left+2, bottom-1), fill=aa)
        draw_point(dl, left + 2, bottom - 1, aa);
        // draw.point((left, bottom-1-2), fill=aa)
        draw_point(dl, left, bottom - 1 - 2, aa);
    }

    // Step 4: Draw diamond arrow indicator (right side)
    // C: h_center = left + (right-left)/2, v_center = top + (bottom-top)/2
    // arrow_x = right - ARROW_MARGIN - ARROW_WIDTH // 2
    int arrow_x = right - C25_ARROW_MARGIN - C25_ARROW_WIDTH / 2;
    // arrow_y = top + height // 2
    int arrow_y = top + height / 2;

    ImU32 arrow_col;
    if (!active) {
        arrow_col = cdef_qd_u32(C25_ARROW_INACTIVE, {0x74, 0x74, 0x7E});
    } else if (pressed) {
        arrow_col = cdef_qd_u32(C25_ARROW_PRESSED, {0xFF, 0xFF, 0xFF});
    } else {
        arrow_col = cdef_qd_u32(C25_ARROW_COLOR, {0xEC, 0xEC, 0xF2});
    }

    draw_popup_arrow(dl, arrow_x, arrow_y, arrow_col);

    // Separator line between text and arrow
    // sep_x = right - TEXT_RIGHT_MARGIN + 2
    int sep_x = right - C25_TEXT_RIGHT_MARGIN + 2;
    if (active) {
        // draw.line([(sep_x, top+3), (sep_x, bottom-4)], fill=POPUP_BEVEL_SHADOW)
        draw_vline(dl, sep_x, top + 3, bottom - 4, col_bevel_shadow);
        // draw.line([(sep_x+1, top+3), (sep_x+1, bottom-4)], fill=POPUP_BEVEL_LIGHT)
        draw_vline(dl, sep_x + 1, top + 3, bottom - 4, col_bevel_light);
    }

    // Step 5: Text rendering is handled by the caller (needs font system)
}


//
//   cdef10_group_box.py  (155 lines)
//   cdef14_placard.py     (72 lines)
//   cdef21_window_header.py (96 lines)
//   cdef11_image_well.py  (72 lines)
//   cdef2_bevel_button.py (259 lines)
//
// Colors are EXACT values from 68k binary disassembly — do not change.


// ===========================================================================
// Helper: draw a 1px horizontal line (PIL inclusive endpoints)
// draw.line([(x1,y), (x2,y)], fill=c) where x1 <= x2
// ===========================================================================

// ===========================================================================
// Helper: draw a 1px vertical line (PIL inclusive endpoints)
// draw.line([(x,y1), (x,y2)], fill=c) where y1 <= y2
// ===========================================================================

// ===========================================================================
// Helper: draw a general 1px line (PIL inclusive endpoints)
// Handles horizontal, vertical, or diagonal lines.
// draw.line([(x1,y1), (x2,y2)], fill=c)
// ===========================================================================
static inline void line(ImDrawList* dl, int x1, int y1, int x2, int y2, ImU32 col) {
    if (y1 == y2) {
        hline(dl, x1, x2, y1, col);
    } else if (x1 == x2) {
        vline(dl, x1, y1, y2, col);
    } else {
        // Diagonal — shouldn't happen in these CDEFs but handle anyway
        dl->AddLine(ImVec2((float)x1 + 0.5f, (float)y1 + 0.5f),
                    ImVec2((float)x2 + 0.5f, (float)y2 + 0.5f), col);
    }
}

// ===========================================================================
// Helper: draw a single pixel
// draw.point((x,y), fill=c)
// ===========================================================================

// ===========================================================================
// Helper: draw a filled rectangle (PIL inclusive coordinates)
// draw.rectangle([l,t,r,b], fill=c)
// ===========================================================================
static inline void fill_rect(ImDrawList* dl, int l, int t, int r, int b, ImU32 col) {
    dl->AddRectFilled(ImVec2((float)l, (float)t),
                      ImVec2((float)(r + 1), (float)(b + 1)), col);
}

// ===========================================================================
// Helper: draw an outlined rectangle (PIL inclusive coordinates)
// draw.rectangle([l,t,r,b], outline=c) — 1px outline
// ===========================================================================
static inline void frame_rect(ImDrawList* dl, int l, int t, int r, int b, ImU32 col) {
    // Top edge
    hline(dl, l, r, t, col);
    // Bottom edge
    hline(dl, l, r, b, col);
    // Left edge
    vline(dl, l, t, b, col);
    // Right edge
    vline(dl, r, t, b, col);
}

// ===========================================================================
// Helper: make gray ImU32 from a single byte value
// ===========================================================================
static inline ImU32 gray(uint8_t v) {
    return IM_COL32(v, v, v, 255);
}

// ===========================================================================
// Helper: make ImU32 from r,g,b
// ===========================================================================
static inline ImU32 rgb(uint8_t r, uint8_t g, uint8_t b) {
    return IM_COL32(r, g, b, 255);
}


// ###########################################################################
//
// CDEF 10 — Group Box
//
// Traced from cdef_10.bin disassembly (6,483 bytes).
//
// ###########################################################################

// Primary group box colors — from DrawThemePrimaryGroup
static const QDColor CDEF10_PRIMARY_ACTIVE_OUTER     = {0x99, 0x99, 0x99};
static const QDColor CDEF10_PRIMARY_INACTIVE_OUTER   = {0xBB, 0xBB, 0xBB};

// Secondary group box colors — from DrawThemeSecondaryGroup
static const QDColor CDEF10_SECONDARY_ACTIVE_OUTER   = {0xAA, 0xAA, 0xAA};
static const QDColor CDEF10_SECONDARY_INACTIVE_OUTER = {0xCC, 0xCC, 0xCC};

// Inner highlight (same for all variants)
static const QDColor CDEF10_INNER_HIGHLIGHT          = {0xEE, 0xEE, 0xEE};

// Text colors
static const QDColor CDEF10_TEXT_ACTIVE               = {0x00, 0x00, 0x00};
static const QDColor CDEF10_TEXT_INACTIVE              = {0x88, 0x88, 0x88};

// variant: 0=primary, 1=secondary, 2=primary+title, 3=secondary+title
// title_gap_start, title_gap_end: pixel range to break top frame for title
//   (set both to 0 to draw without title gap)
extern "C" void platinum_draw_group_box(
    ImDrawList* dl,
    int left, int top, int right, int bottom,
    bool active,
    int variant,
    int title_gap_start,
    int title_gap_end)
{
    bool is_secondary = (variant == 1 || variant == 3);
    bool has_title = (title_gap_start != 0 || title_gap_end != 0);

    // Select outer color
    ImU32 outer;
    if (is_secondary) {
        outer = active ? cdef_qd_u32(CDEF10_SECONDARY_ACTIVE_OUTER,   {0x1A, 0x1A, 0x1F})
                       : cdef_qd_u32(CDEF10_SECONDARY_INACTIVE_OUTER, {0x3C, 0x3C, 0x45});
    } else {
        outer = active ? cdef_qd_u32(CDEF10_PRIMARY_ACTIVE_OUTER,   {0x17, 0x17, 0x1C})
                       : cdef_qd_u32(CDEF10_PRIMARY_INACTIVE_OUTER, {0x3B, 0x3B, 0x44});
    }
    ImU32 inner = active
        ? cdef_qd_u32(CDEF10_INNER_HIGHLIGHT, {0x44, 0x44, 0x4E})
        : cdef_qd_u32(CDEF10_INNER_HIGHLIGHT, {0x30, 0x30, 0x37});

    if (has_title) {
        if (is_secondary) {
            // Secondary with title: L-shaped bevel — dark top+left, light bottom+right
            // Outer (dark) — top edge (with gap) + left edge
            if (title_gap_start > left) {
                // draw.line([(left, top), (title_gap_start, top)], fill=outer)
                hline(dl, left, title_gap_start, top, outer);
            }
            if (title_gap_end < right - 1) {
                // draw.line([(title_gap_end, top), (right - 2, top)], fill=outer)
                hline(dl, title_gap_end, right - 2, top, outer);
            }
            // draw.line([(left, top), (left, bottom - 2)], fill=outer)
            vline(dl, left, top, bottom - 2, outer);

            // Inner (light) — bottom edge + right edge
            // draw.line([(left + 1, bottom - 1), (right - 1, bottom - 1)], fill=inner)
            hline(dl, left + 1, right - 1, bottom - 1, inner);
            // draw.line([(right - 1, bottom - 1), (right - 1, top + 1)], fill=inner)
            vline(dl, right - 1, top + 1, bottom - 1, inner);
        } else {
            // Primary with title: full 2-layer frame — inner highlight first, outer on top
            // Inner highlight with gap
            if (title_gap_start > left + 1) {
                // draw.line([(left + 1, top + 1), (title_gap_start, top + 1)], fill=inner)
                hline(dl, left + 1, title_gap_start, top + 1, inner);
            }
            if (title_gap_end < right - 2) {
                // draw.line([(title_gap_end, top + 1), (right - 2, top + 1)], fill=inner)
                hline(dl, title_gap_end, right - 2, top + 1, inner);
            }
            // draw.line([(left + 1, top + 1), (left + 1, bottom - 2)], fill=inner)
            vline(dl, left + 1, top + 1, bottom - 2, inner);
            // draw.line([(right - 2, top + 1), (right - 2, bottom - 2)], fill=inner)
            vline(dl, right - 2, top + 1, bottom - 2, inner);
            // draw.line([(left + 1, bottom - 2), (right - 2, bottom - 2)], fill=inner)
            hline(dl, left + 1, right - 2, bottom - 2, inner);

            // Outer frame with gap (on top)
            if (title_gap_start > left) {
                // draw.line([(left, top), (title_gap_start, top)], fill=outer)
                hline(dl, left, title_gap_start, top, outer);
            }
            if (title_gap_end < right - 1) {
                // draw.line([(title_gap_end, top), (right - 1, top)], fill=outer)
                hline(dl, title_gap_end, right - 1, top, outer);
            }
            // draw.line([(left, top), (left, bottom - 1)], fill=outer)
            vline(dl, left, top, bottom - 1, outer);
            // draw.line([(right - 1, top), (right - 1, bottom - 1)], fill=outer)
            vline(dl, right - 1, top, bottom - 1, outer);
            // draw.line([(left, bottom - 1), (right - 1, bottom - 1)], fill=outer)
            hline(dl, left, right - 1, bottom - 1, outer);
        }
    } else {
        // No title
        if (is_secondary) {
            // Secondary group box — L-shaped 3D bevel (FUN_00000e0a)
            // Dark on top+left (outer), light on bottom+right (inner highlight)
            // Outer: MoveTo(left, bottom-2) -> LineTo(left, top) -> LineTo(right-2, top)
            // draw.line([(left, bottom - 2), (left, top)], fill=outer)
            vline(dl, left, top, bottom - 2, outer);
            // draw.line([(left, top), (right - 2, top)], fill=outer)
            hline(dl, left, right - 2, top, outer);

            // Inner: MoveTo(left+1, bottom-1) -> LineTo(right-1, bottom-1) -> LineTo(right-1, top+1)
            // draw.line([(left + 1, bottom - 1), (right - 1, bottom - 1)], fill=inner)
            hline(dl, left + 1, right - 1, bottom - 1, inner);
            // draw.line([(right - 1, bottom - 1), (right - 1, top + 1)], fill=inner)
            vline(dl, right - 1, top + 1, bottom - 1, inner);
        } else {
            // Primary group box — 2-layer full frame (FUN_00000d2e)
            // Inner highlight first, then outer frame on top
            // draw.rectangle([left + 1, top + 1, right - 2, bottom - 2], outline=inner)
            frame_rect(dl, left + 1, top + 1, right - 2, bottom - 2, inner);
            // draw.rectangle([left, top, right - 1, bottom - 1], outline=outer)
            frame_rect(dl, left, top, right - 1, bottom - 1, outer);
        }
    }
}


// ###########################################################################
//
// CDEF 14 — Placard
//
// Traced from cdef_14.bin disassembly (2,892 bytes).
//
// ###########################################################################

// Active colors — from sub_044C at 0x0530-0x05F6
static const QDColor CDEF14_ACTIVE_FILL      = {0xDD, 0xDD, 0xDD};
static const QDColor CDEF14_ACTIVE_FRAME     = {0x00, 0x00, 0x00};
static const QDColor CDEF14_ACTIVE_HIGHLIGHT = {0xFF, 0xFF, 0xFF};
static const QDColor CDEF14_ACTIVE_SHADOW    = {0xAA, 0xAA, 0xAA};

// Disabled colors — from sub_044C at 0x0508-0x0520
static const QDColor CDEF14_DISABLED_FILL    = {0xEE, 0xEE, 0xEE};
static const QDColor CDEF14_DISABLED_FRAME   = {0x55, 0x55, 0x55};

extern "C" void platinum_draw_placard(
    ImDrawList* dl,
    int left, int top, int right, int bottom,
    bool active)
{
    if (active) {
        fill_rect(dl, left, top, right - 1, bottom - 1,
                  cdef_qd_u32(CDEF14_ACTIVE_FILL, {0x32, 0x32, 0x38}));
        frame_rect(dl, left, top, right - 1, bottom - 1,
                   cdef_qd_u32(CDEF14_ACTIVE_FRAME, {0x08, 0x08, 0x0A}));
        ImU32 hi = cdef_qd_u32(CDEF14_ACTIVE_HIGHLIGHT, {0x52, 0x52, 0x5C});
        ImU32 sh = cdef_qd_u32(CDEF14_ACTIVE_SHADOW,    {0x1F, 0x1F, 0x25});
        vline(dl, left + 1, top + 1, bottom - 3, hi);
        hline(dl, left + 1, right - 2, top + 1, hi);
        hline(dl, left + 2, right - 2, bottom - 2, sh);
        vline(dl, right - 2, top + 2, bottom - 2, sh);
    } else {
        fill_rect(dl, left, top, right - 1, bottom - 1,
                  cdef_qd_u32(CDEF14_DISABLED_FILL, {0x28, 0x28, 0x2E}));
        frame_rect(dl, left, top, right - 1, bottom - 1,
                   cdef_qd_u32(CDEF14_DISABLED_FRAME, {0x48, 0x48, 0x52}));
    }
}


// ###########################################################################
//
// CDEF 21 — Window Header
//
// Traced from cdef_21.bin disassembly (2,621 bytes).
//
// ###########################################################################

// Background fill — sub_040e: BackColor = 0xDDDD
static const QDColor CDEF21_FILL              = {0xDD, 0xDD, 0xDD};

// Active colors — sub_05d2
static const QDColor CDEF21_ACTIVE_FRAME      = {0x00, 0x00, 0x00};
static const QDColor CDEF21_ACTIVE_HIGHLIGHT  = {0xFF, 0xFF, 0xFF};
static const QDColor CDEF21_ACTIVE_SHADOW     = {0xAA, 0xAA, 0xAA};

// Inactive colors
static const QDColor CDEF21_INACTIVE_FRAME    = {0x55, 0x55, 0x55};

// variant: 0 = standard header (4-sided frame)
//          1 = list view header (3-sided frame, no bottom)
extern "C" void platinum_draw_window_header(
    ImDrawList* dl,
    int left, int top, int right, int bottom,
    bool active,
    int variant)
{
    ImU32 fill_col = active
        ? cdef_qd_u32(CDEF21_FILL, {0x33, 0x33, 0x39})
        : cdef_qd_u32(CDEF21_FILL, {0x28, 0x28, 0x2D});

    // Step 1: Fill background
    fill_rect(dl, left, top, right - 1, bottom - 1, fill_col);

    if (active) {
        ImU32 frame_col     = cdef_qd_u32(CDEF21_ACTIVE_FRAME,     {0x08, 0x08, 0x0A});
        ImU32 highlight_col = cdef_qd_u32(CDEF21_ACTIVE_HIGHLIGHT, {0x52, 0x52, 0x5C});
        ImU32 shadow_col    = cdef_qd_u32(CDEF21_ACTIVE_SHADOW,    {0x20, 0x20, 0x26});

        // Step 2: Outer frame
        if (variant == 0) {
            frame_rect(dl, left, top, right - 1, bottom - 1, frame_col);
        } else {
            vline(dl, left, top, bottom - 1, frame_col);
            hline(dl, left, right - 1, top, frame_col);
            vline(dl, right - 1, top, bottom - 1, frame_col);
        }

        const int shadow_b = (variant == 0) ? (bottom - 2) : (bottom - 1);

        // Step 3: Inner bevel — highlight on top-left
        vline(dl, left + 1, top + 1, shadow_b - 1, highlight_col);
        hline(dl, left + 1, right - 2, top + 1, highlight_col);

        // Step 4: Inner bevel — shadow on bottom-right
        hline(dl, left + 2, right - 2, shadow_b, shadow_col);
        vline(dl, right - 2, top + 2, shadow_b, shadow_col);
    } else {
        // Inactive: frame only, no inner bevel
        ImU32 frame_col = cdef_qd_u32(CDEF21_INACTIVE_FRAME, {0x48, 0x48, 0x52});

        if (variant == 0) {
            frame_rect(dl, left, top, right - 1, bottom - 1, frame_col);
        } else {
            vline(dl, left, top, bottom - 1, frame_col);
            hline(dl, left, right - 1, top, frame_col);
            vline(dl, right - 1, top, bottom - 1, frame_col);
        }
    }
}

// Appearance Manager — Platinum List View / Data Browser column header button
// Exact Mac OS 8/9 Appearance Manager pixel values (kThemeListViewHeaderButton):
//   - Normal:  #CCCCCC face, #666666 outer TL / #333333 outer BR (#555555 outer TR/BL),
//              #FFFFFF inner TL / #888888 inner BR (#CCCCCC inner TR/BL)
//   - Sorted:  #888888 face, #111111 outer TL / #444444 outer BR (#222222 outer TR/BL),
//              #555555 inner TL / #AAAAAA inner BR (#777777 inner TR/BL)
//   - Pressed: #666666 face, #111111 outer TL / #333333 outer BR (#222222 outer TR/BL),
//              #444444 inner TL / #888888 inner BR (#555555 inner TR/BL)
// Adjacent columns each draw their own right (#88/#33) and left (#66/#FF) edges,
// creating the signature 2px sculpted Platinum column seam (#33 | #66).
extern "C" void platinum_draw_list_header_cell(
    ImDrawList* dl,
    int left, int top, int right, int bottom,
    bool active, bool sorted, bool pressed,
    bool draw_top_border, bool draw_left_border, bool draw_right_border)
{
    if (!dl || right <= left || bottom <= top)
        return;

    const int L = left;
    const int T = top;
    const int R = right - 1;
    const int B = bottom - 1;

    const int il = draw_left_border  ? (L + 1) : L;
    const int it = draw_top_border   ? (T + 1) : T;
    const int ir = draw_right_border ? (R - 1) : R;
    const int ib = B - 1;

    const bool dark = PlatinumIsDarkMode();
    if (active) {
        ImU32 face_col, outer_tl, outer_br, outer_mix, inner_tl, inner_br, inner_mix;
        if (dark) {
            if (pressed) {
                face_col  = IM_COL32(0x1D, 0x1D, 0x22, 0xFF);
                outer_tl  = IM_COL32(0x08, 0x08, 0x0A, 0xFF);
                outer_br  = IM_COL32(0x16, 0x16, 0x1B, 0xFF);
                outer_mix = IM_COL32(0x0E, 0x0E, 0x12, 0xFF);
                inner_tl  = IM_COL32(0x12, 0x12, 0x16, 0xFF);
                inner_br  = IM_COL32(0x36, 0x36, 0x3F, 0xFF);
                inner_mix = IM_COL32(0x22, 0x22, 0x28, 0xFF);
            } else if (sorted) {
                face_col  = IM_COL32(0x26, 0x26, 0x2C, 0xFF);
                outer_tl  = IM_COL32(0x09, 0x09, 0x0C, 0xFF);
                outer_br  = IM_COL32(0x1A, 0x1A, 0x20, 0xFF);
                outer_mix = IM_COL32(0x10, 0x10, 0x14, 0xFF);
                inner_tl  = IM_COL32(0x16, 0x16, 0x1B, 0xFF);
                inner_br  = IM_COL32(0x3E, 0x3E, 0x48, 0xFF);
                inner_mix = IM_COL32(0x2A, 0x2A, 0x31, 0xFF);
            } else {
                face_col  = IM_COL32(0x35, 0x35, 0x3C, 0xFF);
                outer_tl  = IM_COL32(0x1E, 0x1E, 0x24, 0xFF);
                outer_br  = IM_COL32(0x0B, 0x0B, 0x0E, 0xFF);
                outer_mix = IM_COL32(0x15, 0x15, 0x1A, 0xFF);
                inner_tl  = IM_COL32(0x56, 0x56, 0x62, 0xFF);
                inner_br  = IM_COL32(0x22, 0x22, 0x28, 0xFF);
                inner_mix = IM_COL32(0x35, 0x35, 0x3C, 0xFF);
            }
        } else if (pressed) {
            face_col  = IM_COL32(0x66, 0x66, 0x66, 0xFF);
            outer_tl  = IM_COL32(0x11, 0x11, 0x11, 0xFF);
            outer_br  = IM_COL32(0x33, 0x33, 0x33, 0xFF);
            outer_mix = IM_COL32(0x22, 0x22, 0x22, 0xFF);
            inner_tl  = IM_COL32(0x44, 0x44, 0x44, 0xFF);
            inner_br  = IM_COL32(0x88, 0x88, 0x88, 0xFF);
            inner_mix = IM_COL32(0x55, 0x55, 0x55, 0xFF);
        } else if (sorted) {
            face_col  = IM_COL32(0x88, 0x88, 0x88, 0xFF);
            outer_tl  = IM_COL32(0x11, 0x11, 0x11, 0xFF);
            outer_br  = IM_COL32(0x44, 0x44, 0x44, 0xFF);
            outer_mix = IM_COL32(0x22, 0x22, 0x22, 0xFF);
            inner_tl  = IM_COL32(0x55, 0x55, 0x55, 0xFF);
            inner_br  = IM_COL32(0xAA, 0xAA, 0xAA, 0xFF);
            inner_mix = IM_COL32(0x77, 0x77, 0x77, 0xFF);
        } else {
            face_col  = IM_COL32(0xCC, 0xCC, 0xCC, 0xFF);
            outer_tl  = IM_COL32(0x66, 0x66, 0x66, 0xFF);
            outer_br  = IM_COL32(0x33, 0x33, 0x33, 0xFF);
            outer_mix = IM_COL32(0x55, 0x55, 0x55, 0xFF);
            inner_tl  = IM_COL32(0xFF, 0xFF, 0xFF, 0xFF);
            inner_br  = IM_COL32(0x88, 0x88, 0x88, 0xFF);
            inner_mix = IM_COL32(0xCC, 0xCC, 0xCC, 0xFF);
        }

        // 1. Face fill
        draw_filled_rect(dl, L, T, R, B, face_col);

        // 2. Inner 1px 3D Platinum bevel (with anti-diagonal corner pixels)
        if (ir > il && ib > it) {
            draw_hline(dl, il, ir - 1, it, inner_tl);
            draw_vline(dl, il, it, ib - 1, inner_tl);
            draw_hline(dl, il + 1, ir, ib, inner_br);
            draw_vline(dl, ir, it + 1, ib, inner_br);
            draw_point(dl, ir, it, inner_mix);
            draw_point(dl, il, ib, inner_mix);
        }

        // 3. Outer 1px sculpted border
        draw_hline(dl, draw_left_border ? (L + 1) : L, R, B, outer_br);
        if (draw_top_border) {
            draw_hline(dl, L, draw_right_border ? (R - 1) : R, T, outer_tl);
        }
        if (draw_left_border) {
            draw_vline(dl, L, T, B - 1, outer_tl);
            draw_point(dl, L, B, outer_mix);
        }
        if (draw_right_border) {
            draw_vline(dl, R, draw_top_border ? (T + 1) : T, B, outer_br);
            if (draw_top_border) {
                draw_point(dl, R, T, outer_mix);
            }
        }
    } else {
        // Inactive window: flat fill, subtle dividers & bottom border
        const ImU32 fill_col = dark
            ? (sorted ? IM_COL32(0x22, 0x22, 0x28, 0xFF) : IM_COL32(0x2B, 0x2B, 0x31, 0xFF))
            : (sorted ? IM_COL32(0xCC, 0xCC, 0xCC, 0xFF) : IM_COL32(0xEE, 0xEE, 0xEE, 0xFF));
        const ImU32 frame_col = dark ? IM_COL32(0x42, 0x42, 0x4C, 0xFF) : IM_COL32(0x88, 0x88, 0x88, 0xFF);
        const ImU32 bot_col   = dark ? IM_COL32(0x4A, 0x4A, 0x54, 0xFF) : IM_COL32(0x55, 0x55, 0x55, 0xFF);
        draw_filled_rect(dl, L, T, R, B, fill_col);
        draw_hline(dl, L, R, B, bot_col);
        if (draw_top_border)   draw_hline(dl, L, R, T, frame_col);
        if (draw_left_border)  draw_vline(dl, L, T, B - 1, frame_col);
        if (draw_right_border) draw_vline(dl, R, T, B - 1, frame_col);
    }
}


// ###########################################################################
//
// CDEF 11 — Image Well
//
// Traced from cdef_11.bin disassembly (6,680 bytes).
//
// ###########################################################################

// Active bevel colors — from sub_08EC
static const QDColor CDEF11_SHADOW    = {0x88, 0x88, 0x88};
static const QDColor CDEF11_HIGHLIGHT = {0xFF, 0xFF, 0xFF};

extern "C" void platinum_draw_image_well(
    ImDrawList* dl,
    int left, int top, int right, int bottom,
    bool active,
    bool fill_center)
{
    ImU32 white_col     = cdef_u32(IM_COL32(0xFF, 0xFF, 0xFF, 255), IM_COL32(0x1B, 0x1B, 0x1F, 255));
    ImU32 shadow_col    = cdef_qd_u32(CDEF11_SHADOW,    {0x13, 0x13, 0x17});
    ImU32 highlight_col = cdef_qd_u32(CDEF11_HIGHLIGHT, {0x4A, 0x4A, 0x54});

    // Fill center with white
    if (fill_center) {
        // draw.rectangle([left, top, right - 1, bottom - 1], fill=WHITE)
        fill_rect(dl, left, top, right - 1, bottom - 1, white_col);
    }

    if (active) {
        // sub_08EC: InsetRect(controlRect, -1, -1) — expand bevel outward
        // expanded rect: (left-1, top-1, right+1, bottom+1)

        // Layer 1: Shadow #888888 on top + left edges
        // draw.line([(left - 1, bottom), (left - 1, top - 1)], fill=WELL_SHADOW)
        vline(dl, left - 1, top - 1, bottom, shadow_col);
        // draw.line([(left - 1, top - 1), (right - 1, top - 1)], fill=WELL_SHADOW)
        hline(dl, left - 1, right - 1, top - 1, shadow_col);

        // Layer 2: Highlight #FFFFFF on bottom + right edges
        // draw.line([(left, bottom), (right, bottom)], fill=WELL_HIGHLIGHT)
        hline(dl, left, right, bottom, highlight_col);
        // draw.line([(right, bottom), (right, top)], fill=WELL_HIGHLIGHT)
        vline(dl, right, top, bottom, highlight_col);
    } else {
        // Inactive/disabled: 2px #888888 frame via double FrameRect
        // draw.rectangle([left - 2, top - 2, right + 1, bottom + 1], outline=WELL_SHADOW)
        frame_rect(dl, left - 2, top - 2, right + 1, bottom + 1, shadow_col);
        // draw.rectangle([left - 1, top - 1, right, bottom], outline=WELL_SHADOW)
        frame_rect(dl, left - 1, top - 1, right, bottom, shadow_col);
    }
}


// ###########################################################################
//
// CDEF 2 — Bevel Button
//
// Traced from cdef_2.bin disassembly (15,284 bytes — largest CDEF).
//
// Color tables extracted from binary data section — different per variant
// and state.
//
// ###########################################################################

// Inactive text color
static const QDColor CDEF2_INACTIVE_TEXT = {0x88, 0x88, 0x88};

// ---------------------------------------------------------------------------
// Bevel layer definition: (top_left, bottom_right, corner) as gray byte values
// ---------------------------------------------------------------------------
struct BevelLayer {
    uint8_t top_left;
    uint8_t bottom_right;
    uint8_t corner;
};

// ---------------------------------------------------------------------------
// Color table for a bevel button: fill color + up to 4 layers
// ---------------------------------------------------------------------------
struct BevelColorTable {
    uint8_t fill;
    int     num_layers;
    BevelLayer layers[4];
};

// ---------------------------------------------------------------------------
// Normal state — sub_117a @ 0x1234/0x1242/0x1256
// ---------------------------------------------------------------------------
static const BevelColorTable CDEF2_NORMAL_SMALL = {
    0xCC, 2, {
        {0x66, 0x33, 0x55},   // layer 0 (outermost)
        {0xFF, 0x88, 0xCC},   // layer 1 (innermost)
    }
};

static const BevelColorTable CDEF2_NORMAL_NORMAL = {
    0xCC, 3, {
        {0x66, 0x33, 0x55},   // layer 0 (outermost)
        {0xCC, 0x77, 0xAA},   // layer 1
        {0xFF, 0x99, 0xCC},   // layer 2 (innermost)
    }
};

static const BevelColorTable CDEF2_NORMAL_LARGE = {
    0xCC, 4, {
        {0x66, 0x33, 0x55},   // layer 0 (outermost)
        {0xCC, 0x55, 0xAA},   // layer 1
        {0xEE, 0x77, 0xBB},   // layer 2
        {0xFF, 0x99, 0xCC},   // layer 3 (innermost)
    }
};

// ---------------------------------------------------------------------------
// Pressed state — sub_1270 @ 0x1326/0x1334/0x1348
// Also used for toggled (sub_1362 delegates to sub_1270)
// ---------------------------------------------------------------------------
static const BevelColorTable CDEF2_PRESSED_SMALL = {
    0x88, 2, {
        {0x11, 0x44, 0x22},   // layer 0 (outermost)
        {0x55, 0xAA, 0x77},   // layer 1 (innermost)
    }
};

static const BevelColorTable CDEF2_PRESSED_NORMAL = {
    0x88, 3, {
        {0x11, 0x44, 0x22},   // layer 0 (outermost)
        {0x44, 0xBB, 0x77},   // layer 1
        {0x66, 0x99, 0x88},   // layer 2 (innermost)
    }
};

static const BevelColorTable CDEF2_PRESSED_LARGE = {
    0x88, 4, {
        {0x11, 0x44, 0x22},   // layer 0 (outermost)
        {0x33, 0xBB, 0x44},   // layer 1
        {0x44, 0xAA, 0x77},   // layer 2
        {0x66, 0x99, 0x88},   // layer 3 (innermost)
    }
};

// ---------------------------------------------------------------------------
// Inactive state — sub_14de @ 0x1576/0x1584/0x1598
// ---------------------------------------------------------------------------
static const BevelColorTable CDEF2_INACTIVE_SMALL = {
    0xDD, 2, {
        {0xAA, 0x99, 0xAA},   // layer 0
        {0xDD, 0xDD, 0xDD},   // layer 1
    }
};

static const BevelColorTable CDEF2_INACTIVE_NORMAL = {
    0xDD, 3, {
        {0xAA, 0x99, 0xAA},   // layer 0
        {0xDD, 0xDD, 0xDD},   // layer 1
        {0xDD, 0xDD, 0xDD},   // layer 2
    }
};

static const BevelColorTable CDEF2_INACTIVE_LARGE = {
    0xDD, 4, {
        {0xAA, 0x88, 0x99},   // layer 0
        {0xDD, 0xDD, 0xDD},   // layer 1
        {0xDD, 0xDD, 0xDD},   // layer 2
        {0xDD, 0xDD, 0xDD},   // layer 3
    }
};

// ---------------------------------------------------------------------------
// Inactive toggled state — sub_1330 @ 0x1476/0x1484/0x1498
// ---------------------------------------------------------------------------
static const BevelColorTable CDEF2_INACTIVE_TOGGLED_SMALL = {
    0xBB, 2, {
        {0x77, 0x99, 0x88},   // layer 0
        {0xBB, 0xBB, 0xBB},   // layer 1
    }
};

static const BevelColorTable CDEF2_INACTIVE_TOGGLED_NORMAL = {
    0xBB, 3, {
        {0x77, 0x99, 0x88},   // layer 0
        {0xBB, 0xBB, 0xBB},   // layer 1
        {0xBB, 0xBB, 0xBB},   // layer 2
    }
};

static const BevelColorTable CDEF2_INACTIVE_TOGGLED_LARGE = {
    0xBB, 4, {
        {0x77, 0x99, 0x88},   // layer 0
        {0xBB, 0xBB, 0xBB},   // layer 1
        {0xBB, 0xBB, 0xBB},   // layer 2
        {0xBB, 0xBB, 0xBB},   // layer 3
    }
};

// ---------------------------------------------------------------------------
// Select color table based on state and variant
// ---------------------------------------------------------------------------
static const BevelColorTable* cdef2_select_colors(
    bool active, bool pressed, bool toggled, int variant)
{
    // variant: 0=small, 1=normal, 2=large
    if (!active) {
        if (toggled) {
            switch (variant) {
                case 0: return &CDEF2_INACTIVE_TOGGLED_SMALL;
                case 2: return &CDEF2_INACTIVE_TOGGLED_LARGE;
                default: return &CDEF2_INACTIVE_TOGGLED_NORMAL;
            }
        } else {
            switch (variant) {
                case 0: return &CDEF2_INACTIVE_SMALL;
                case 2: return &CDEF2_INACTIVE_LARGE;
                default: return &CDEF2_INACTIVE_NORMAL;
            }
        }
    } else if (pressed || toggled) {
        switch (variant) {
            case 0: return &CDEF2_PRESSED_SMALL;
            case 2: return &CDEF2_PRESSED_LARGE;
            default: return &CDEF2_PRESSED_NORMAL;
        }
    } else {
        switch (variant) {
            case 0: return &CDEF2_NORMAL_SMALL;
            case 2: return &CDEF2_NORMAL_LARGE;
            default: return &CDEF2_NORMAL_NORMAL;
        }
    }
}

// ---------------------------------------------------------------------------
// Draw bevel layers matching FUN_1724 in cdef_2.bin.
//
// Each call to FUN_1724 draws one bevel ring with 3 colors:
//   - corner color at (left, bottom-1) and (right-1, top)
//   - top_left color along left edge and top edge
//   - bottom_right color along bottom edge and right edge
//
// Layers are drawn outermost first, then InsetRect(1,1) between each.
// ---------------------------------------------------------------------------
static void cdef2_draw_bevel_layers(
    ImDrawList* dl,
    int left, int top, int right, int bottom,
    const BevelLayer* layers,
    int num_layers,
    bool active,
    bool pressed_or_toggled)
{
    for (int i = 0; i < num_layers; i++) {
        int l = left + i;
        int t = top + i;
        int r = right - 1 - i;
        int b = bottom - 1 - i;

        if (l >= r || t >= b) break;

        ImU32 tl = cdef2_tone(layers[i].top_left, active, pressed_or_toggled);
        ImU32 br = cdef2_tone(layers[i].bottom_right, active, pressed_or_toggled);
        ImU32 cn = cdef2_tone(layers[i].corner, active, pressed_or_toggled);

        // Corner pixels — sub_1724 @ 0x174c: (left, bottom-1) and (right-1, top)
        // draw.point((l, b), fill=cn)
        point(dl, l, b, cn);
        // draw.point((r, t), fill=cn)
        point(dl, r, t, cn);

        // Top-left edges — sub_1724 @ 0x1792
        // Left edge: (left, bottom-2) to (left, top)
        // draw.line([(l, b - 1), (l, t)], fill=tl)
        vline(dl, l, t, b - 1, tl);
        // Top edge: continues from (left, top) to (right-2, top)
        // draw.line([(l, t), (r - 1, t)], fill=tl)
        hline(dl, l, r - 1, t, tl);

        // Bottom-right edges — sub_1724 @ 0x17c8
        // Bottom edge: (left+1, bottom-1) to (right-1, bottom-1)
        // draw.line([(l + 1, b), (r, b)], fill=br)
        hline(dl, l + 1, r, b, br);
        // Right edge: continues from (right-1, bottom-1) to (right-1, top+1)
        // draw.line([(r, b), (r, t + 1)], fill=br)
        vline(dl, r, t + 1, b, br);
    }
}

// variant: 0=small (procID 32), 1=normal (procID 33), 2=large (procID 34)
extern "C" void platinum_draw_bevel_button(
    ImDrawList* dl,
    int left, int top, int right, int bottom,
    bool active,
    bool pressed,
    bool toggled,
    int variant)
{
    // Select color table based on state
    const BevelColorTable* ct = cdef2_select_colors(active, pressed, toggled, variant);

    int num_layers = ct->num_layers;

    // FUN_16e4: EraseRect with fill color, inset by num_layers
    // draw.rectangle([left + num_layers, top + num_layers,
    //                 right - 1 - num_layers, bottom - 1 - num_layers], fill=fill_color)
    const bool pressed_or_toggled = pressed || toggled;
    ImU32 fill_col = cdef2_tone(ct->fill, active, pressed_or_toggled);
    fill_rect(dl,
              left + num_layers, top + num_layers,
              right - 1 - num_layers, bottom - 1 - num_layers,
              fill_col);

    // Draw bevel layers (no separate frame — outermost layer IS the border)
    cdef2_draw_bevel_layers(dl, left, top, right, bottom,
                            ct->layers, num_layers, active, pressed_or_toggled);
}



// ===========================================================================
// CDEF 24 — Scrollbar (from cdef24_scrollbar.py)
// ===========================================================================

// platinum_cdef24.cpp — CDEF 24 Scroll Bar control renderer
// Every drawing call corresponds to specific instructions in the CDEF 24 binary (13,425 bytes).
//
// Components:
//   - Track background: patterned fill, groove appearance
//   - Arrow buttons: 16x16 at each end, up/down or left/right (4bpp PixMaps)
//
// Mac OS 8/9 style: both arrow buttons at bottom (vertical) or right (horizontal).


// ===========================================================================
// Color Constants — from CDEF 24 disassembly (cdef_24.bin)
// ===========================================================================

static const ImU32 C24_TRACK_FILL           = IM_COL32(0xEE, 0xEE, 0xEE, 255);  // RGBBackColor(0xEEEE) + EraseRect
static const ImU32 C24_TRACK_FRAME          = IM_COL32(0x00, 0x00, 0x00, 255);  // outer frame (FUN_0000071e)
static const ImU32 C24_TRACK_BEVEL_OUTER_TL = IM_COL32(0x77, 0x77, 0x77, 255);  // outer top/left L-shape
static const ImU32 C24_TRACK_BEVEL_OUTER_BR = IM_COL32(0xCC, 0xCC, 0xCC, 255);  // outer opposite edge

// Thumb colors — from embedded PixMap CLUT at a4+0xb74 (file 0x33de)
static const ImU32 C24_THUMB_FILL           = IM_COL32(0xBB, 0xBB, 0xBB, 255);  // CLUT index 6
static const ImU32 C24_THUMB_BEVEL_OUTER_TL = IM_COL32(0x99, 0x99, 0x99, 255);  // bitmap col 1 — CLUT index 4
static const ImU32 C24_THUMB_BEVEL_INNER_TL = IM_COL32(0xAA, 0xAA, 0xAA, 255);  // bitmap col 2 — CLUT index 1
static const ImU32 C24_THUMB_BEVEL_OUTER_BR = IM_COL32(0xDD, 0xDD, 0xDD, 255);  // bitmap col 14 — CLUT index 5
static const ImU32 C24_THUMB_BEVEL_INNER_BR = IM_COL32(0xCC, 0xCC, 0xCC, 255);  // bitmap col 13 — CLUT index 0
static const ImU32 C24_THUMB_GRIP_HIGHLIGHT = IM_COL32(0xDD, 0xDD, 0xDD, 255);  // CLUT index 5
static const ImU32 C24_THUMB_GRIP_SHADOW    = IM_COL32(0x99, 0x99, 0x99, 255);  // CLUT index 4

// Inactive colors
static const ImU32 C24_INACTIVE_FILL        = IM_COL32(0xDD, 0xDD, 0xDD, 255);
static const ImU32 C24_INACTIVE_FRAME       = IM_COL32(0x88, 0x88, 0x88, 255);
static const ImU32 C24_INACTIVE_TRACK       = IM_COL32(0xEE, 0xEE, 0xEE, 255);

static const ImU32 C24_BLACK                = IM_COL32(0x00, 0x00, 0x00, 255);

// Arrow button size (fixed 16x16)
static const int ARROW_SIZE = 16;

// Minimum thumb size
static const int MIN_THUMB_SIZE = 16;

// ===========================================================================
// Arrow button embedded 4bpp PixMap data (sub_1c64, d4=0-3)
// Each bitmap: 16 rows x 16 cols, 4bpp, 8 bytes/row = 128 bytes
// Extracted from cdef_24.bin at a4+0x540 (file offsets 0x2daa-0x2f2a+128)
// Pixel indices: 0=highlight, 1=face, 2=shadow, 3=glyph, 4=frame
// Packed: high nibble = left pixel, low nibble = right pixel
// ===========================================================================

static const uint8_t arrow_up[16][8] = {
    {0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44},  // row 0: top frame
    {0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x14},  // row 1: highlight row (0) with face corner
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 2: bevel row
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 3
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 4
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 5
    {0x40, 0x11, 0x11, 0x13, 0x31, 0x11, 0x11, 0x24},  // row 6: arrow tip (2px)
    {0x40, 0x11, 0x11, 0x33, 0x33, 0x11, 0x11, 0x24},  // row 7: arrow (4px)
    {0x40, 0x11, 0x13, 0x33, 0x33, 0x31, 0x11, 0x24},  // row 8: arrow (6px)
    {0x40, 0x11, 0x33, 0x33, 0x33, 0x33, 0x11, 0x24},  // row 9: arrow base (8px)
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 10
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 11
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 12
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 13
    {0x41, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x24},  // row 14: bottom shadow edge
    {0x43, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x34},  // row 15: bottom frame
};

static const uint8_t arrow_down[16][8] = {
    {0x43, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x34},  // row 0: top frame
    {0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x14},  // row 1: highlight row
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 2
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 3
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 4
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 5
    {0x40, 0x11, 0x33, 0x33, 0x33, 0x33, 0x11, 0x24},  // row 6: arrow base (8px)
    {0x40, 0x11, 0x13, 0x33, 0x33, 0x31, 0x11, 0x24},  // row 7: arrow (6px)
    {0x40, 0x11, 0x11, 0x33, 0x33, 0x11, 0x11, 0x24},  // row 8: arrow (4px)
    {0x40, 0x11, 0x11, 0x13, 0x31, 0x11, 0x11, 0x24},  // row 9: arrow tip (2px)
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 10
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 11
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 12
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 13
    {0x41, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x24},  // row 14: bottom shadow edge
    {0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44},  // row 15: bottom frame
};

static const uint8_t arrow_left[16][8] = {
    {0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44},  // row 0: top frame
    {0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x13},  // row 1: highlight row, right glyph edge
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x23},  // row 2
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x23},  // row 3
    {0x40, 0x11, 0x11, 0x11, 0x13, 0x11, 0x11, 0x23},  // row 4: arrow tip (1px)
    {0x40, 0x11, 0x11, 0x11, 0x33, 0x11, 0x11, 0x23},  // row 5: arrow (2px)
    {0x40, 0x11, 0x11, 0x13, 0x33, 0x11, 0x11, 0x23},  // row 6: arrow (3px)
    {0x40, 0x11, 0x11, 0x33, 0x33, 0x11, 0x11, 0x23},  // row 7: arrow base (4px)
    {0x40, 0x11, 0x11, 0x33, 0x33, 0x11, 0x11, 0x23},  // row 8: arrow base (4px)
    {0x40, 0x11, 0x11, 0x13, 0x33, 0x11, 0x11, 0x23},  // row 9: arrow (3px)
    {0x40, 0x11, 0x11, 0x11, 0x33, 0x11, 0x11, 0x23},  // row 10: arrow (2px)
    {0x40, 0x11, 0x11, 0x11, 0x13, 0x11, 0x11, 0x23},  // row 11: arrow tip (1px)
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x23},  // row 12
    {0x40, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x23},  // row 13
    {0x41, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x23},  // row 14: bottom shadow edge
    {0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44},  // row 15: bottom frame
};

static const uint8_t arrow_right[16][8] = {
    {0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44},  // row 0: top frame
    {0x30, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x14},  // row 1: left glyph edge, highlight row
    {0x30, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 2
    {0x30, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 3
    {0x30, 0x11, 0x11, 0x31, 0x11, 0x11, 0x11, 0x24},  // row 4: arrow tip (1px)
    {0x30, 0x11, 0x11, 0x33, 0x11, 0x11, 0x11, 0x24},  // row 5: arrow (2px)
    {0x30, 0x11, 0x11, 0x33, 0x31, 0x11, 0x11, 0x24},  // row 6: arrow (3px)
    {0x30, 0x11, 0x11, 0x33, 0x33, 0x11, 0x11, 0x24},  // row 7: arrow base (4px)
    {0x30, 0x11, 0x11, 0x33, 0x33, 0x11, 0x11, 0x24},  // row 8: arrow base (4px)
    {0x30, 0x11, 0x11, 0x33, 0x31, 0x11, 0x11, 0x24},  // row 9: arrow (3px)
    {0x30, 0x11, 0x11, 0x33, 0x11, 0x11, 0x11, 0x24},  // row 10: arrow (2px)
    {0x30, 0x11, 0x11, 0x31, 0x11, 0x11, 0x11, 0x24},  // row 11: arrow tip (1px)
    {0x30, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 12
    {0x30, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x24},  // row 13
    {0x31, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x24},  // row 14: bottom shadow edge
    {0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44, 0x44},  // row 15: bottom frame
};

// ===========================================================================
// Arrow CLUTs — from sub_1c64 CLUT selection (d6 state parameter)
// d6=1 normal: a4+0xb14 (file 0x337e)
// d6=2 pressed: a4+0xae4 (file 0x334e)
// d6=0 inactive: a4+0xb44 (file 0x33ae)
// Index: 0=highlight, 1=face, 2=shadow, 3=glyph, 4=frame
// ===========================================================================

static const ImU32 arrow_clut_normal[5] = {
    IM_COL32(0xFF, 0xFF, 0xFF, 255),  // 0: highlight edge
    IM_COL32(0xDD, 0xDD, 0xDD, 255),  // 1: button face
    IM_COL32(0xBB, 0xBB, 0xBB, 255),  // 2: shadow edge
    IM_COL32(0x00, 0x00, 0x00, 255),  // 3: arrow glyph
    IM_COL32(0x00, 0x00, 0x00, 255),  // 4: frame
};

static const ImU32 arrow_clut_pressed[5] = {
    IM_COL32(0x55, 0x55, 0x55, 255),  // 0: reversed: dark highlight
    IM_COL32(0x77, 0x77, 0x77, 255),  // 1: reversed: dark face
    IM_COL32(0x99, 0x99, 0x99, 255),  // 2: reversed: lighter shadow
    IM_COL32(0x00, 0x00, 0x00, 255),  // 3: arrow glyph
    IM_COL32(0x00, 0x00, 0x00, 255),  // 4: frame
};

static const ImU32 arrow_clut_inactive[5] = {
    IM_COL32(0xEE, 0xEE, 0xEE, 255),  // 0: uniform flat face
    IM_COL32(0xEE, 0xEE, 0xEE, 255),  // 1: uniform flat face
    IM_COL32(0xEE, 0xEE, 0xEE, 255),  // 2: uniform flat face
    IM_COL32(0x88, 0x88, 0x88, 255),  // 3: grayed glyph
    IM_COL32(0x88, 0x88, 0x88, 255),  // 4: grayed frame
};

static const ImU32 arrow_clut_normal_dark[5] = {
    IM_COL32(0x54, 0x54, 0x5E, 255),  // 0: highlight edge
    IM_COL32(0x38, 0x38, 0x40, 255),  // 1: button face
    IM_COL32(0x22, 0x22, 0x28, 255),  // 2: shadow edge
    IM_COL32(0xE6, 0xE6, 0xEE, 255),  // 3: arrow glyph (interior)
    IM_COL32(0x08, 0x08, 0x0A, 255),  // 4: frame
};

static const ImU32 arrow_clut_pressed_dark[5] = {
    IM_COL32(0x1A, 0x1A, 0x20, 255),  // 0: sunken dark top-left
    IM_COL32(0x24, 0x24, 0x2B, 255),  // 1: sunken face
    IM_COL32(0x3F, 0x3F, 0x48, 255),  // 2: lighter bottom-right
    IM_COL32(0xFF, 0xFF, 0xFF, 255),  // 3: arrow glyph (interior)
    IM_COL32(0x08, 0x08, 0x0A, 255),  // 4: frame
};

static const ImU32 arrow_clut_inactive_dark[5] = {
    IM_COL32(0x27, 0x27, 0x2D, 255),  // 0: uniform flat face
    IM_COL32(0x27, 0x27, 0x2D, 255),  // 1: uniform flat face
    IM_COL32(0x27, 0x27, 0x2D, 255),  // 2: uniform flat face
    IM_COL32(0x64, 0x64, 0x6E, 255),  // 3: muted glyph (interior)
    IM_COL32(0x46, 0x46, 0x50, 255),  // 4: muted frame
};

// ===========================================================================
// _draw_arrow_button — Render one 16x16 arrow using embedded 4bpp PixMap
// sub_1c64: selects bitmap by direction (d4=0-3), CLUT by state (d6).
// ===========================================================================

static void _draw_arrow_button(ImDrawList* dl,
                                int left, int top, int right, int bottom,
                                int direction, // 0=up, 1=down, 2=left, 3=right
                                bool active, bool pressed)
{
    int w = right - left;
    int h = bottom - top;
    if (w <= 0 || h <= 0) return;

    // Select CLUT based on state
    const bool dark = PlatinumIsDarkMode();
    const ImU32* clut;
    if (!active)
        clut = dark ? arrow_clut_inactive_dark : arrow_clut_inactive;
    else if (pressed)
        clut = dark ? arrow_clut_pressed_dark : arrow_clut_pressed;
    else
        clut = dark ? arrow_clut_normal_dark : arrow_clut_normal;

    // Select bitmap
    const uint8_t (*bitmap)[8];
    switch (direction) {
        case 0:  bitmap = arrow_up;    break;
        case 1:  bitmap = arrow_down;  break;
        case 2:  bitmap = arrow_left;  break;
        case 3:  bitmap = arrow_right; break;
        default: bitmap = arrow_up;    break;
    }

    // Render 16x16 4bpp bitmap pixel-by-pixel
    for (int row = 0; row < 16; row++) {
        for (int col = 0; col < 16; col++) {
            int byte_off = col / 2;
            uint8_t b = bitmap[row][byte_off];
            int px = (col % 2 == 0) ? ((b >> 4) & 0xF) : (b & 0xF);
            if (px < 5) {
                // Note: outer seam edge pixels in arrow bitmaps use index 3 for the shared 1px border.
                // In Dark mode, keep the 1px outer seam dark (clut[4]) while lighting the interior glyph (clut[3]).
                const bool on_edge = (row == 0 || row == 15 || col == 0 || col == 15);
                ImU32 color = (dark && px == 3 && on_edge) ? clut[4] : clut[px];
                draw_point(dl, left + col, top + row, color);
            }
        }
    }
}

// ===========================================================================
// _draw_thumb — Scroll bar thumb/indicator with bevel and grip ridges
// FUN_00001a64 renders thumb to offscreen, overlays grip bitmap, frames it.
// Procedural rendering with raised bevel (light top-left) and centered
// grip ridges matching the bitmap pattern.
// ===========================================================================

static void _draw_thumb(ImDrawList* dl,
                         int left, int top, int right, int bottom,
                         int orientation, // 0=vertical, 1=horizontal
                         bool active, bool pressed)
{
    int w = right - left;
    int h = bottom - top;
    if (w <= 0 || h <= 0) return;

    if (!active) {
        // Inactive thumb: fill + frame
        draw_filled_rect(dl, left, top, right - 1, bottom - 1,
                         cdef_u32(C24_INACTIVE_FILL, IM_COL32(0x2B, 0x2B, 0x31, 255)));
        draw_outline_rect(dl, left, top, right - 1, bottom - 1,
                          cdef_u32(C24_INACTIVE_FRAME, IM_COL32(0x46, 0x46, 0x50, 255)));
        return;
    }

    // Check if using a colored scheme (non-Silver)
    bool is_colored = (platinum_scheme_c0[0] != platinum_scheme_c0[1] ||
                       platinum_scheme_c0[1] != platinum_scheme_c0[2]);
    const bool dark = PlatinumIsDarkMode();

    ImU32 fill, inner_tl, inner_br, grip_hi, grip_sh;
    if (is_colored) {
        // Colored scheme: in Dark mode use deeper c2 for balanced luminance on dark track
        const uint8_t* base = dark ? platinum_scheme_c2 : platinum_scheme_c0;
        uint8_t fr = base[0], fg = base[1], fb = base[2];
        fill = IM_COL32(fr, fg, fb, 255);
        uint8_t hr = (uint8_t)(fr + 0x22 > 255 ? 255 : fr + 0x22);
        uint8_t hg = (uint8_t)(fg + 0x22 > 255 ? 255 : fg + 0x22);
        uint8_t hb = (uint8_t)(fb + 0x22 > 255 ? 255 : fb + 0x22);
        uint8_t sr = (uint8_t)(fr < 0x22 ? 0 : fr - 0x22);
        uint8_t sg = (uint8_t)(fg < 0x22 ? 0 : fg - 0x22);
        uint8_t sb = (uint8_t)(fb < 0x22 ? 0 : fb - 0x22);
        inner_tl = IM_COL32(hr, hg, hb, 255);
        inner_br = IM_COL32(sr, sg, sb, 255);
        grip_hi  = inner_tl;
        grip_sh  = inner_br;
    } else if (dark) {
        fill     = IM_COL32(0x4C, 0x4C, 0x56, 255);
        inner_tl = IM_COL32(0x68, 0x68, 0x74, 255);
        inner_br = IM_COL32(0x2D, 0x2D, 0x35, 255);
        grip_hi  = inner_tl;
        grip_sh  = inner_br;
    } else {
        fill = C24_THUMB_FILL;
        inner_tl = C24_THUMB_BEVEL_OUTER_BR;
        inner_br = C24_THUMB_BEVEL_OUTER_TL;
        grip_hi  = C24_THUMB_GRIP_HIGHLIGHT;
        grip_sh  = C24_THUMB_GRIP_SHADOW;
    }
    // Note: pressed state uses same fill (#BB) per Python source
    draw_filled_rect(dl, left + 1, top + 1, right - 2, bottom - 2, fill);

    if (!pressed) {
        if (orientation == 0) {
            // VERTICAL thumb bevel
            // Left+top highlight bevel
            // draw.line([(left + 1, bottom - 2), (left + 1, top + 1)], fill=inner_tl)
            draw_vline(dl, left + 1, top + 1, bottom - 2, inner_tl);
            // draw.line([(left + 2, top + 1), (right - 2, top + 1)], fill=inner_tl)
            draw_hline(dl, left + 2, right - 2, top + 1, inner_tl);
            // Right+bottom shadow bevel
            // draw.line([(right - 2, top + 2), (right - 2, bottom - 2)], fill=inner_br)
            draw_vline(dl, right - 2, top + 2, bottom - 2, inner_br);
            // draw.line([(left + 2, bottom - 2), (right - 3, bottom - 2)], fill=inner_br)
            draw_hline(dl, left + 2, right - 3, bottom - 2, inner_br);

            // Grip ridges -- 4 pairs centered, from thumb PixMap rows 4-11
            int grip_height = 8;
            if (h >= grip_height + 6) {
                int gy = top + (h - grip_height) / 2;
                int gx1 = left + 4;
                int gx2 = right - 5;
                if (gx2 > gx1) {
                    for (int i = 0; i < 4; i++) {
                        draw_hline(dl, gx1, gx2, gy + i * 2, grip_hi);
                        draw_hline(dl, gx1, gx2, gy + i * 2 + 1, grip_sh);
                    }
                }
            }
        } else {
            // HORIZONTAL thumb bevel
            // Left+top highlight bevel
            // draw.line([(left + 1, bottom - 2), (left + 1, top + 1)], fill=inner_tl)
            draw_vline(dl, left + 1, top + 1, bottom - 2, inner_tl);
            // draw.line([(left + 2, top + 1), (right - 2, top + 1)], fill=inner_tl)
            draw_hline(dl, left + 2, right - 2, top + 1, inner_tl);
            // Right+bottom shadow bevel
            // draw.line([(right - 2, top + 2), (right - 2, bottom - 2)], fill=inner_br)
            draw_vline(dl, right - 2, top + 2, bottom - 2, inner_br);
            // draw.line([(left + 2, bottom - 2), (right - 3, bottom - 2)], fill=inner_br)
            draw_hline(dl, left + 2, right - 3, bottom - 2, inner_br);

            // Grip ridges -- 4 pairs centered vertical lines
            int grip_width = 8;
            if (w >= grip_width + 6) {
                int gx = left + (w - grip_width) / 2;
                int gy1 = top + 4;
                int gy2 = bottom - 5;
                if (gy2 > gy1) {
                    for (int i = 0; i < 4; i++) {
                        draw_vline(dl, gx + i * 2, gy1, gy2, grip_hi);
                        draw_vline(dl, gx + i * 2 + 1, gy1, gy2, grip_sh);
                    }
                }
            }
        }
    }

    // FrameRect -- 1px black frame
    // draw.rectangle([left, top, right - 1, bottom - 1], outline=BLACK)
    draw_outline_rect(dl, left, top, right - 1, bottom - 1, C24_BLACK);
}

// ===========================================================================
// _draw_vertical_scrollbar — Vertical scroll bar with Mac OS 8/9 double
// arrow style: both arrows at BOTTOM, track fills from top.
// ===========================================================================

static void _draw_vertical_scrollbar(ImDrawList* dl,
                                      int left, int top, int right, int bottom,
                                      float grab_min, float grab_max,
                                      bool active, bool thumb_held, int arrow_pressed)
{
    int height = bottom - top;

    // Mac OS 8/9: both 16x16 arrow buttons stacked at BOTTOM, sharing their 1px black
    // seam so the divider between up/down arrows (and between thumb and up-arrow) is 1px.
    int up_top    = bottom - (ARROW_SIZE * 2 - 1);
    int up_bottom = bottom - (ARROW_SIZE - 1);
    int dn_top    = bottom - ARROW_SIZE;
    int dn_bottom = bottom;

    // Track runs from top to up_top + 1 (sharing up-arrow's 1px top black border)
    int track_top    = top;
    int track_bottom = up_top + 1;
    int track_height = track_bottom - track_top;

    // Draw track background
    const ImU32 track_fill = cdef_u32(C24_TRACK_FILL,           IM_COL32(0x1E, 0x1E, 0x23, 255));
    const ImU32 track_tl   = cdef_u32(C24_TRACK_BEVEL_OUTER_TL, IM_COL32(0x12, 0x12, 0x16, 255));
    const ImU32 track_br   = cdef_u32(C24_TRACK_BEVEL_OUTER_BR, IM_COL32(0x32, 0x32, 0x3A, 255));
    const ImU32 track_frm  = cdef_u32(C24_TRACK_FRAME,          IM_COL32(0x08, 0x08, 0x0A, 255));
    draw_filled_rect(dl, left, track_top, right - 1, track_bottom - 1, track_fill);

    // Track bevel -- L-shape pattern matching FUN_000014e2
    draw_vline(dl, left, track_top, track_bottom - 1, track_tl);
    draw_hline(dl, left, right - 1, track_top, track_tl);
    draw_vline(dl, right - 1, track_top, track_bottom - 1, track_br);

    // Draw thumb if there's space
    if (active && track_height > MIN_THUMB_SIZE) {
        // Convert normalized grab_min/grab_max to pixel positions within track
        int thumb_top    = track_top + (int)(grab_min * track_height);
        int thumb_bottom = track_top + (int)(grab_max * track_height);
        int thumb_size   = thumb_bottom - thumb_top;

        // Clamp thumb size to minimum
        if (thumb_size < MIN_THUMB_SIZE) {
            thumb_size = MIN_THUMB_SIZE;
            // Re-center on the grab midpoint
            float mid = (grab_min + grab_max) * 0.5f;
            thumb_top = track_top + (int)(mid * track_height) - thumb_size / 2;
            thumb_bottom = thumb_top + thumb_size;
        }

        // Clamp to track bounds
        if (thumb_top < track_top) {
            thumb_top = track_top;
            thumb_bottom = thumb_top + thumb_size;
        }
        if (thumb_bottom > track_bottom) {
            thumb_bottom = track_bottom;
            thumb_top = thumb_bottom - thumb_size;
        }

        _draw_thumb(dl, left, thumb_top, right, thumb_bottom,
                    0 /* vertical */, active, thumb_held);
    }

    // Draw arrow buttons -- both at bottom, up then down
    // sub_1c64 uses embedded clut+CopyBits, always grayscale
    _draw_arrow_button(dl, left, up_top, right, up_bottom,
                       0 /* up */, active, arrow_pressed == 1);
    _draw_arrow_button(dl, left, dn_top, right, dn_bottom,
                       1 /* down */, active, arrow_pressed == 2);

    // Outer frame -- FUN_0000071e: FrameRect on full control rect
    draw_outline_rect(dl, left, top, right - 1, bottom - 1, track_frm);
}

// ===========================================================================
// _draw_horizontal_scrollbar — Horizontal scroll bar with Mac OS 8/9 double
// arrow style: both arrows at RIGHT, track fills from left.
// ===========================================================================

static void _draw_horizontal_scrollbar(ImDrawList* dl,
                                        int left, int top, int right, int bottom,
                                        float grab_min, float grab_max,
                                        bool active, bool thumb_held, int arrow_pressed)
{
    int width = right - left;

    // Mac OS 8/9: both 16x16 arrow buttons stacked at RIGHT, sharing their 1px black seam.
    int left_arrow_left   = right - (ARROW_SIZE * 2 - 1);
    int left_arrow_right  = right - (ARROW_SIZE - 1);
    int right_arrow_left  = right - ARROW_SIZE;
    int right_arrow_right = right;

    // Track runs from left to left_arrow_left + 1 (sharing left-arrow's 1px left black border)
    int track_left  = left;
    int track_right = left_arrow_left + 1;
    int track_width = track_right - track_left;

    // Draw track background
    const ImU32 track_fill = cdef_u32(C24_TRACK_FILL,           IM_COL32(0x1E, 0x1E, 0x23, 255));
    const ImU32 track_tl   = cdef_u32(C24_TRACK_BEVEL_OUTER_TL, IM_COL32(0x12, 0x12, 0x16, 255));
    const ImU32 track_br   = cdef_u32(C24_TRACK_BEVEL_OUTER_BR, IM_COL32(0x32, 0x32, 0x3A, 255));
    const ImU32 track_frm  = cdef_u32(C24_TRACK_FRAME,          IM_COL32(0x08, 0x08, 0x0A, 255));
    draw_filled_rect(dl, track_left, top, track_right - 1, bottom - 1, track_fill);

    // Track bevel -- L-shape pattern matching FUN_000014e2
    draw_vline(dl, track_left, top, bottom - 1, track_tl);
    draw_hline(dl, track_left, track_right - 1, top, track_tl);
    draw_hline(dl, track_left, track_right - 1, bottom - 1, track_br);

    // Draw thumb if there's space
    if (active && track_width > MIN_THUMB_SIZE) {
        // Convert normalized grab_min/grab_max to pixel positions within track
        int thumb_left  = track_left + (int)(grab_min * track_width);
        int thumb_right = track_left + (int)(grab_max * track_width);
        int thumb_size  = thumb_right - thumb_left;

        // Clamp thumb size to minimum
        if (thumb_size < MIN_THUMB_SIZE) {
            thumb_size = MIN_THUMB_SIZE;
            float mid = (grab_min + grab_max) * 0.5f;
            thumb_left = track_left + (int)(mid * track_width) - thumb_size / 2;
            thumb_right = thumb_left + thumb_size;
        }

        // Clamp to track bounds
        if (thumb_left < track_left) {
            thumb_left = track_left;
            thumb_right = thumb_left + thumb_size;
        }
        if (thumb_right > track_right) {
            thumb_right = track_right;
            thumb_left = thumb_right - thumb_size;
        }

        _draw_thumb(dl, thumb_left, top, thumb_right, bottom,
                    1 /* horizontal */, active, thumb_held);
    }

    // Draw arrow buttons -- both at right, left-arrow then right-arrow
    // sub_1c64 uses embedded clut+CopyBits, always grayscale
    _draw_arrow_button(dl, left_arrow_left, top, left_arrow_right, bottom,
                       2 /* left */, active, arrow_pressed == 1);
    _draw_arrow_button(dl, right_arrow_left, top, right_arrow_right, bottom,
                       3 /* right */, active, arrow_pressed == 2);

    // Outer frame -- FUN_0000071e: FrameRect on full control rect
    draw_outline_rect(dl, left, top, right - 1, bottom - 1, track_frm);
}

// ===========================================================================
// Main entry point — dispatch to vertical/horizontal
// ===========================================================================

extern "C"
void platinum_draw_scrollbar(ImDrawList* dl,
                              int left, int top, int right, int bottom,
                              int axis,           // 0=vertical, 1=horizontal
                              float grab_min, float grab_max, // normalized 0-1 thumb position
                              bool active, bool thumb_held, int arrow_pressed,
                              bool window_focused)
{
    if (!dl || left >= right || top >= bottom) return;
    if (!std::isfinite(grab_min)) grab_min = 0.0f;
    if (!std::isfinite(grab_max)) grab_max = 1.0f;
    if (grab_min < 0.0f) grab_min = 0.0f;
    if (grab_min > 1.0f) grab_min = 1.0f;
    if (grab_max < grab_min) grab_max = grab_min;
    if (grab_max > 1.0f) grab_max = 1.0f;

    // Unfocused window: plain gray rect with frame, no buttons
    if (!window_focused) {
        draw_filled_rect(dl, left, top, right - 1, bottom - 1,
                         cdef_u32(C24_INACTIVE_TRACK, IM_COL32(0x23, 0x23, 0x28, 255)));
        draw_outline_rect(dl, left, top, right - 1, bottom - 1,
                          cdef_u32(C24_TRACK_FRAME, IM_COL32(0x46, 0x46, 0x50, 255)));
        return;
    }

    // Focused window: always draw track + arrow buttons.
    // When nothing to scroll (!active), arrows draw in disabled state, no thumb.
    if (axis == 0) {
        _draw_vertical_scrollbar(dl, left, top, right, bottom,
                                  grab_min, grab_max, active, thumb_held, arrow_pressed);
    } else {
        _draw_horizontal_scrollbar(dl, left, top, right, bottom,
                                    grab_min, grab_max, active, thumb_held, arrow_pressed);
    }
}

// ===========================================================================
// P3 CDEFs — Slider, Disclosure Triangle, Tabs
// ===========================================================================

// cdef_p3_port.cpp — CDEFs 3, 4, 8 ported from Python to C++
//
// Ported from:
//   cdef3_slider.py         (482 lines) — Slider with track groove, thumb, tick marks
//   cdef4_disclosure.py     (177 lines) — Disclosure triangle with 1bpp glyphs
//   cdef8_tabs.py           (598 lines) — Tab control with pane and corner glyphs
//
// Colors are EXACT values from 68k binary disassembly — do not change.


// ###########################################################################
//
// CDEF 3 — Slider
//
// Traced from cdef_3.bin disassembly (11,155 bytes).
//
// Drawing sequence (from sub_0ba8):
// 1. Setup drawing state — sub_178a
// 2. Calculate track rectangle — sub_14f0
// 3. Draw track groove — sub_0884
// 4. Draw thumb indicator — sub_0c00
// 5. Draw tick marks (if enabled) — sub_0d52
//
// Track: 5px groove with beveled edges.
// Thumb: 16x16 procedural rendering (replaces 4bpp bitmap from data section).
// Tick marks: 5px lines perpendicular to track.
//
// ###########################################################################

// Track colors — from cdef_3.bin sub_0884 drawing path
static const ImU32 TRACK_FILL      = IM_COL32(0xEE, 0xEE, 0xEE, 255); // groove interior
static const ImU32 TRACK_SHADOW    = IM_COL32(0x77, 0x77, 0x77, 255); // top/left bevel (sunken)
static const ImU32 TRACK_HIGHLIGHT = IM_COL32(0xFF, 0xFF, 0xFF, 255); // bottom/right bevel
static const ImU32 TRACK_FRAME     = IM_COL32(0xAA, 0xAA, 0xAA, 255); // groove frame

// Tick mark colors — from sub_0d52
static const ImU32 TICK_ACTIVE     = IM_COL32(0x00, 0x00, 0x00, 255); // 0x0E76
static const ImU32 TICK_INACTIVE   = IM_COL32(0x77, 0x77, 0x77, 255); // RGBForeColor(0x7777) at 0x0ed2
static const ImU32 TICK_SHADOW     = IM_COL32(0x88, 0x88, 0x88, 255);
static const ImU32 COL_WHITE       = IM_COL32(0xFF, 0xFF, 0xFF, 255);
static const ImU32 COL_BLACK       = IM_COL32(0x00, 0x00, 0x00, 255);

// Dimensions
static const int TRACK_WIDTH = 5;   // groove width in pixels
static const int THUMB_SIZE  = 16;  // thumb is 16x16
static const int TICK_LENGTH = 5;   // tick mark length
static const int TICK_OFFSET = 2;   // gap between track and ticks

// ---------------------------------------------------------------------------
// _draw_track_groove — Draw the track groove, 3D sunken channel.
// From sub_0884 in cdef_3.bin.
// ---------------------------------------------------------------------------
static void _draw_track_groove(ImDrawList* dl, int left, int top, int right, int bottom, bool horizontal) {
    const ImU32 t_fill = cdef_u32(TRACK_FILL,      IM_COL32(0x1A, 0x1A, 0x1F, 255));
    const ImU32 t_shad = cdef_u32(TRACK_SHADOW,    IM_COL32(0x0E, 0x0E, 0x12, 255));
    const ImU32 t_hi   = cdef_u32(TRACK_HIGHLIGHT, IM_COL32(0x4A, 0x4A, 0x54, 255));
    const ImU32 t_frm  = cdef_u32(TRACK_FRAME,     IM_COL32(0x2E, 0x2E, 0x36, 255));

    if (horizontal) {
        int cy = (top + bottom) / 2;
        int groove_top = cy - TRACK_WIDTH / 2;
        int groove_bottom = groove_top + TRACK_WIDTH;

        draw_filled_rect(dl, left, groove_top, right - 1, groove_bottom - 1, t_fill);
        draw_hline(dl, left, right - 1, groove_top, t_shad);
        draw_vline(dl, left, groove_top, groove_bottom - 1, t_shad);
        draw_hline(dl, left, right - 1, groove_bottom - 1, t_hi);
        draw_vline(dl, right - 1, groove_top, groove_bottom - 1, t_hi);
        draw_hline(dl, left + 1, right - 2, groove_top + 1, t_frm);
        draw_vline(dl, left + 1, groove_top + 1, groove_bottom - 2, t_frm);
    } else {
        int cx = (left + right) / 2;
        int groove_left = cx - TRACK_WIDTH / 2;
        int groove_right = groove_left + TRACK_WIDTH;

        draw_filled_rect(dl, groove_left, top, groove_right - 1, bottom - 1, t_fill);
        draw_hline(dl, groove_left, groove_right - 1, top, t_shad);
        draw_vline(dl, groove_left, top, bottom - 1, t_shad);
        draw_hline(dl, groove_left, groove_right - 1, bottom - 1, t_hi);
        draw_vline(dl, groove_right - 1, top, bottom - 1, t_hi);
        draw_hline(dl, groove_left + 1, groove_right - 2, top + 1, t_frm);
        draw_vline(dl, groove_left + 1, top + 1, bottom - 2, t_frm);
    }
}

// ---------------------------------------------------------------------------
// 4bpp thumb bitmaps + 1bpp masks from cdef_3.bin (A4+0x3C0 / A4+0x300).
// CLUT is clut -20233. Silver uses the same blue accent as other schemes.
// Inactive bitmaps also use indices 8-E as baked grayscale.
// ---------------------------------------------------------------------------
static const uint8_t THUMB_H_NORMAL[128] = {
    0xF7,0x77,0x77,0x77,0x77,0xFF,0xFF,0xFF,0x70,0x11,0x11,0x11,0x11,0x7F,0xFF,0xFF,
    0x71,0x22,0x22,0x22,0x22,0x37,0xFF,0xFF,0x71,0x22,0x22,0x22,0x22,0x23,0x7F,0xFF,
    0x71,0x20,0x11,0x11,0x12,0x22,0x37,0xFF,0x71,0x22,0x44,0x44,0x44,0x22,0x23,0x7F,
    0x71,0x20,0x11,0x11,0x12,0x22,0x22,0x37,0x71,0x22,0x44,0x44,0x44,0x22,0x22,0x37,
    0x71,0x20,0x11,0x11,0x12,0x22,0x22,0x37,0x71,0x22,0x44,0x44,0x44,0x22,0x23,0x7F,
    0x71,0x22,0x22,0x22,0x22,0x22,0x37,0xFF,0x71,0x22,0x22,0x22,0x22,0x23,0x7F,0xFF,
    0x71,0x22,0x22,0x22,0x22,0x37,0xFF,0xFF,0x72,0x33,0x33,0x33,0x33,0x7F,0xFF,0xFF,
    0xF7,0x77,0x77,0x77,0x77,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
};
static const uint8_t THUMB_H_PRESSED[128] = {
    0xF7,0x77,0x77,0x77,0x77,0xFF,0xFF,0xFF,0x71,0x22,0x22,0x22,0x22,0x7F,0xFF,0xFF,
    0x72,0x33,0x33,0x33,0x33,0x47,0xFF,0xFF,0x72,0x33,0x33,0x33,0x33,0x34,0x7F,0xFF,
    0x72,0x31,0x22,0x22,0x23,0x33,0x47,0xFF,0x72,0x33,0x66,0x66,0x66,0x33,0x34,0x7F,
    0x72,0x31,0x22,0x22,0x23,0x33,0x33,0x47,0x72,0x33,0x66,0x66,0x66,0x33,0x33,0x47,
    0x72,0x31,0x22,0x22,0x23,0x33,0x33,0x47,0x72,0x33,0x66,0x66,0x66,0x33,0x34,0x7F,
    0x72,0x33,0x33,0x33,0x33,0x33,0x47,0xFF,0x72,0x33,0x33,0x33,0x33,0x34,0x7F,0xFF,
    0x72,0x33,0x33,0x33,0x33,0x47,0xFF,0xFF,0x73,0x44,0x44,0x44,0x44,0x7F,0xFF,0xFF,
    0xF7,0x77,0x77,0x77,0x77,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
};
static const uint8_t THUMB_H_INACTIVE[128] = {
    0xF8,0x88,0x48,0x88,0x48,0xFF,0xFF,0xFF,0x8E,0xFF,0xDF,0xFF,0xDF,0x8F,0xFF,0xFF,
    0x8F,0xDD,0xAD,0xDD,0xAD,0xB8,0xFF,0xFF,0x8F,0xDD,0xAD,0xDD,0xAD,0xDB,0x8F,0xFF,
    0x8F,0xDF,0xDF,0xFF,0xDD,0xDD,0xB8,0xFF,0x8F,0xDD,0x6A,0xAA,0x6A,0xDD,0xDB,0x8F,
    0x8F,0xDF,0xDF,0xFF,0xDD,0xDD,0xDD,0xB8,0x8F,0xDD,0x6A,0xAA,0x6A,0xDD,0xDD,0xB8,
    0x8F,0xDF,0xDF,0xFF,0xDD,0xDD,0xDD,0xB8,0x8F,0xDD,0x6A,0xAA,0x6A,0xDD,0xDB,0x8F,
    0x8F,0xDD,0xAD,0xDD,0xAD,0xDD,0xB8,0xFF,0x8F,0xDD,0xAD,0xDD,0xAD,0xDB,0x8F,0xFF,
    0x8F,0xDD,0xAD,0xDD,0xAD,0xB8,0xFF,0xFF,0x8D,0xBB,0x8B,0xBB,0x8B,0x8F,0xFF,0xFF,
    0xF8,0x88,0x48,0x88,0x48,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
};
static const uint8_t THUMB_V_NORMAL[128] = {
    0xF7,0x77,0x77,0x77,0x77,0x77,0x77,0xFF,0x70,0x11,0x11,0x11,0x11,0x11,0x12,0x7F,
    0x71,0x22,0x22,0x22,0x22,0x22,0x23,0x7F,0x71,0x22,0x02,0x02,0x02,0x22,0x23,0x7F,
    0x71,0x22,0x14,0x14,0x14,0x22,0x23,0x7F,0x71,0x22,0x14,0x14,0x14,0x22,0x23,0x7F,
    0x71,0x22,0x14,0x14,0x14,0x22,0x23,0x7F,0x71,0x22,0x14,0x14,0x14,0x22,0x23,0x7F,
    0x71,0x22,0x14,0x14,0x14,0x22,0x23,0x7F,0x71,0x22,0x24,0x24,0x24,0x22,0x23,0x7F,
    0xF7,0x32,0x22,0x22,0x22,0x23,0x7F,0xFF,0xFF,0x73,0x22,0x22,0x22,0x23,0x7F,0xFF,
    0xFF,0xF7,0x32,0x22,0x22,0x37,0xFF,0xFF,0xFF,0xFF,0x73,0x22,0x23,0x7F,0xFF,0xFF,
    0xFF,0xFF,0xF7,0x33,0x37,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0x77,0x7F,0xFF,0xFF,0xFF,
};
static const uint8_t THUMB_V_PRESSED[128] = {
    0xF7,0x77,0x77,0x77,0x77,0x77,0x77,0xFF,0x71,0x22,0x22,0x22,0x22,0x22,0x23,0x7F,
    0x72,0x33,0x33,0x33,0x33,0x33,0x34,0x7F,0x72,0x33,0x13,0x13,0x13,0x33,0x34,0x7F,
    0x72,0x33,0x26,0x26,0x26,0x33,0x34,0x7F,0x72,0x33,0x26,0x26,0x26,0x33,0x34,0x7F,
    0x72,0x33,0x26,0x26,0x26,0x33,0x34,0x7F,0x72,0x33,0x26,0x26,0x26,0x33,0x34,0x7F,
    0x72,0x33,0x26,0x26,0x26,0x33,0x34,0x7F,0x72,0x33,0x36,0x36,0x36,0x33,0x34,0x7F,
    0xF7,0x43,0x33,0x33,0x33,0x34,0x7F,0xFF,0xFF,0x74,0x33,0x33,0x33,0x34,0x7F,0xFF,
    0xFF,0xF7,0x43,0x33,0x33,0x47,0xFF,0xFF,0xFF,0xFF,0x74,0x33,0x34,0x7F,0xFF,0xFF,
    0xFF,0xFF,0xF7,0x44,0x47,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0x77,0x7F,0xFF,0xFF,0xFF,
};
static const uint8_t THUMB_V_INACTIVE[128] = {
    0xF8,0x88,0x88,0x88,0x88,0x88,0x88,0xFF,0x8E,0xFF,0xFF,0xFF,0xFF,0xFF,0xFD,0x8F,
    0x8F,0xDD,0xDD,0xDD,0xDD,0xDD,0xDB,0x8F,0x8F,0xDD,0xFD,0xFD,0xFD,0xDD,0xDB,0x8F,
    0x4D,0xAA,0xD6,0xD6,0xD6,0xAA,0xA8,0x4F,0x8F,0xDD,0xFA,0xFA,0xFA,0xDD,0xDB,0x8F,
    0x8F,0xDD,0xFA,0xFA,0xFA,0xDD,0xDB,0x8F,0x8F,0xDD,0xFA,0xFA,0xFA,0xDD,0xDB,0x8F,
    0x4D,0xAA,0xD6,0xD6,0xD6,0xAA,0xA8,0x4F,0x8F,0xDD,0xDA,0xDA,0xDA,0xDD,0xDB,0x8F,
    0xF8,0xBD,0xDD,0xDD,0xDD,0xDD,0xB8,0xFF,0xFF,0x8B,0xDD,0xDD,0xDD,0xDB,0x8F,0xFF,
    0xFF,0xF8,0xBD,0xDD,0xDD,0xB8,0xFF,0xFF,0xFF,0xFF,0x8B,0xDD,0xDB,0x8F,0xFF,0xFF,
    0xFF,0xFF,0xF8,0xBB,0xB8,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0x88,0x8F,0xFF,0xFF,0xFF,
};
static const uint8_t THUMB_MASK_H[32] = {
    0x7F,0xC0,0xFF,0xE0,0xFF,0xF0,0xFF,0xF8,0xFF,0xFC,0xFF,0xFE,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFE,0xFF,0xFC,0xFF,0xF8,0xFF,0xF0,0xFF,0xE0,0x7F,0xC0,0x00,0x00,
};
static const uint8_t THUMB_MASK_V[32] = {
    0x7F,0xFC,0xFF,0xFE,0xFF,0xFE,0xFF,0xFE,0xFF,0xFE,0xFF,0xFE,0xFF,0xFE,0xFF,0xFE,
    0xFF,0xFE,0xFF,0xFE,0x7F,0xFC,0x3F,0xF8,0x1F,0xF0,0x0F,0xE0,0x07,0xC0,0x03,0x80,
};

// clut -20233 (System 7/Platinum slider). Index F is transparent.
static const ImU32 kSliderClutSilver[16] = {
    IM_COL32(0xEE, 0xEE, 0xEE, 255), // 0 highlight
    IM_COL32(0xCC, 0xCC, 0xFF, 255), // 1 light blue
    IM_COL32(0x99, 0x99, 0xFF, 255), // 2 face
    IM_COL32(0x66, 0x66, 0xCC, 255), // 3 mid
    IM_COL32(0x33, 0x33, 0x99, 255), // 4 dark
    IM_COL32(0x00, 0x00, 0x88, 255), // 5
    IM_COL32(0x00, 0x00, 0x55, 255), // 6
    IM_COL32(0x00, 0x00, 0x00, 255), // 7 black
    IM_COL32(0x88, 0x88, 0x88, 255), // 8 inactive
    IM_COL32(0x99, 0x99, 0x99, 255), // 9
    IM_COL32(0xAA, 0xAA, 0xAA, 255), // A
    IM_COL32(0xBB, 0xBB, 0xBB, 255), // B
    IM_COL32(0xCC, 0xCC, 0xCC, 255), // C
    IM_COL32(0xDD, 0xDD, 0xDD, 255), // D
    IM_COL32(0xEE, 0xEE, 0xEE, 255), // E
    IM_COL32(0x00, 0x00, 0x00,   0), // F
};

static ImU32 _slider_lerp(ImU32 a, ImU32 b, float t) {
    int ar = (int)((a >> IM_COL32_R_SHIFT) & 0xFF);
    int ag = (int)((a >> IM_COL32_G_SHIFT) & 0xFF);
    int ab = (int)((a >> IM_COL32_B_SHIFT) & 0xFF);
    int br = (int)((b >> IM_COL32_R_SHIFT) & 0xFF);
    int bg = (int)((b >> IM_COL32_G_SHIFT) & 0xFF);
    int bb = (int)((b >> IM_COL32_B_SHIFT) & 0xFF);
    return IM_COL32((int)(ar + (br - ar) * t),
                    (int)(ag + (bg - ag) * t),
                    (int)(ab + (bb - ab) * t), 255);
}

static const ImU32 kSliderClutSilverDark[16] = {
    IM_COL32(0x64, 0x64, 0x70, 255), // 0 highlight
    IM_COL32(0x99, 0xAA, 0xEE, 255), // 1 light blue
    IM_COL32(0x66, 0x80, 0xCC, 255), // 2 face
    IM_COL32(0x44, 0x5A, 0xAA, 255), // 3 mid
    IM_COL32(0x28, 0x38, 0x7A, 255), // 4 dark
    IM_COL32(0x16, 0x22, 0x55, 255), // 5
    IM_COL32(0x0E, 0x16, 0x3A, 255), // 6
    IM_COL32(0x08, 0x08, 0x0A, 255), // 7 black
    IM_COL32(0x46, 0x46, 0x50, 255), // 8 inactive border
    IM_COL32(0x3D, 0x3D, 0x46, 255), // 9
    IM_COL32(0x36, 0x36, 0x3E, 255), // A
    IM_COL32(0x30, 0x30, 0x38, 255), // B
    IM_COL32(0x2C, 0x2C, 0x33, 255), // C
    IM_COL32(0x28, 0x28, 0x2F, 255), // D
    IM_COL32(0x38, 0x38, 0x42, 255), // E
    IM_COL32(0x00, 0x00, 0x00,   0), // F
};

static ImU32 _slider_clut_color(int idx, bool active) {
    if (idx == 0xF) return IM_COL32(0, 0, 0, 0);
    const bool dark = PlatinumIsDarkMode();
    const ImU32* base_clut = dark ? kSliderClutSilverDark : kSliderClutSilver;
    if (!active)
        return base_clut[idx & 0xF];

    bool is_colored = (platinum_scheme_c0[0] != platinum_scheme_c0[1] ||
                       platinum_scheme_c0[1] != platinum_scheme_c0[2]);
    if (!is_colored)
        return base_clut[idx & 0xF];

    ImU32 fill = IM_COL32(platinum_scheme_c0[0], platinum_scheme_c0[1], platinum_scheme_c0[2], 255);
    ImU32 hi   = IM_COL32(std::min(255, platinum_scheme_c0[0] + 0x33),
                          std::min(255, platinum_scheme_c0[1] + 0x33),
                          std::min(255, platinum_scheme_c0[2] + 0x33), 255);
    ImU32 sh   = IM_COL32(std::max(0, platinum_scheme_c0[0] - 0x33),
                          std::max(0, platinum_scheme_c0[1] - 0x33),
                          std::max(0, platinum_scheme_c0[2] - 0x33), 255);
    ImU32 darkc = IM_COL32(std::max(0, platinum_scheme_c0[0] - 0x66),
                           std::max(0, platinum_scheme_c0[1] - 0x66),
                           std::max(0, platinum_scheme_c0[2] - 0x66), 255);
    switch (idx) {
        case 0: return dark ? IM_COL32(0x64, 0x64, 0x70, 255) : IM_COL32(0xEE, 0xEE, 0xEE, 255);
        case 1: return _slider_lerp(hi, fill, 0.5f);
        case 2: return fill;
        case 3: return sh;
        case 4: return darkc;
        case 5: return _slider_lerp(darkc, COL_BLACK, 0.5f);
        case 6: return _slider_lerp(darkc, COL_BLACK, 0.75f);
        case 7: return dark ? IM_COL32(0x08, 0x08, 0x0A, 255) : COL_BLACK;
        default: return base_clut[idx & 0xF];
    }
}

static void _draw_thumb_bitmap(ImDrawList* dl, int cx, int cy,
                               bool horizontal, bool active, bool pressed) {
    const uint8_t* bitmap;
    const uint8_t* mask;
    if (horizontal) {
        mask = THUMB_MASK_H;
        if (!active)      bitmap = THUMB_H_INACTIVE;
        else if (pressed) bitmap = THUMB_H_PRESSED;
        else              bitmap = THUMB_H_NORMAL;
    } else {
        mask = THUMB_MASK_V;
        if (!active)      bitmap = THUMB_V_INACTIVE;
        else if (pressed) bitmap = THUMB_V_PRESSED;
        else              bitmap = THUMB_V_NORMAL;
    }

    const int left = cx - THUMB_SIZE / 2;
    const int top  = cy - THUMB_SIZE / 2;
    for (int row = 0; row < THUMB_SIZE; row++) {
        const uint16_t mask_word = (uint16_t)((mask[row * 2] << 8) | mask[row * 2 + 1]);
        for (int col = 0; col < THUMB_SIZE; col++) {
            if ((mask_word & (0x8000 >> col)) == 0) continue;
            const uint8_t packed = bitmap[row * 8 + col / 2];
            const int px = (col & 1) ? (packed & 0x0F) : (packed >> 4);
            if (px == 0xF) continue;
            const ImU32 col32 = _slider_clut_color(px, active);
            if ((col32 >> IM_COL32_A_SHIFT) == 0) continue;
            draw_point(dl, left + col, top + row, col32);
        }
    }
}

// ---------------------------------------------------------------------------
// _draw_tick_marks — Draw tick marks along the track.
// From sub_0d52 in cdef_3.bin. Ticks are 5px lines perpendicular to track.
// Active ticks in deep color get 3D bevel: shadow #888888 + highlight white.
// FUN_00000e4c (vertical slider), FUN_00000efe (horizontal slider).
// ---------------------------------------------------------------------------
static void _draw_tick_marks(ImDrawList* dl, int left, int top, int right, int bottom,
                             bool horizontal, int num_ticks, bool active) {
    if (num_ticks < 2) return;

    const ImU32 color   = active
        ? cdef_u32(TICK_ACTIVE,   IM_COL32(0xA4, 0xA4, 0xB0, 255))
        : cdef_u32(TICK_INACTIVE, IM_COL32(0x58, 0x58, 0x62, 255));
    const ImU32 tick_sh = cdef_u32(TICK_SHADOW, IM_COL32(0x14, 0x14, 0x18, 255));
    const ImU32 tick_hi = cdef_u32(COL_WHITE,   IM_COL32(0x46, 0x46, 0x50, 255));

    if (horizontal) {
        int cy = (top + bottom) / 2;
        int tick_y = cy + THUMB_SIZE / 2 + TICK_OFFSET;
        int track_start = left + THUMB_SIZE / 2;
        int track_end = right - THUMB_SIZE / 2;
        int track_len = track_end - track_start;
        int tick_end_y = tick_y + TICK_LENGTH - 1;

        for (int i = 0; i < num_ticks; i++) {
            int x = track_start + (i * track_len + (num_ticks - 1) / 2) / (num_ticks - 1);
            draw_vline(dl, x, tick_y, tick_end_y, color);
            if (active) {
                draw_vline(dl, x + 1, tick_y, tick_end_y + 1, tick_sh);
                draw_point(dl, x, tick_end_y + 1, tick_sh);
                draw_vline(dl, x - 1, tick_y - 1, tick_end_y, tick_hi);
                draw_point(dl, x, tick_y - 1, tick_hi);
            }
        }
    } else {
        int cx = (left + right) / 2;
        int tick_x = cx + THUMB_SIZE / 2 + TICK_OFFSET;
        int track_start = top + THUMB_SIZE / 2;
        int track_end = bottom - THUMB_SIZE / 2;
        int track_len = track_end - track_start;
        int tick_end_x = tick_x + TICK_LENGTH - 1;

        for (int i = 0; i < num_ticks; i++) {
            int y = track_start + (i * track_len + (num_ticks - 1) / 2) / (num_ticks - 1);
            draw_hline(dl, tick_x, tick_end_x, y, color);
            if (active) {
                draw_hline(dl, tick_x, tick_end_x + 1, y + 1, tick_sh);
                draw_point(dl, tick_end_x + 1, y, tick_sh);
                draw_hline(dl, tick_x - 1, tick_end_x, y - 1, tick_hi);
                draw_point(dl, tick_x - 1, y, tick_hi);
            }
        }
    }
}

// ===========================================================================
// platinum_draw_slider — Draw a slider control (CDEF 3).
//
// left, top, right, bottom: control rect
// value: current slider value (0.0 = min, 1.0 = max)
// active: True for active, False for inactive
// pressed: True for thumb being dragged
// horizontal: True for horizontal, False for vertical
// num_ticks: number of tick marks (0 = no ticks)
// ===========================================================================
extern "C" void platinum_draw_slider(ImDrawList* dl,
                                      int left, int top, int right, int bottom,
                                      float value, bool active, bool pressed,
                                      bool horizontal, int num_ticks) {
    if (!dl || left >= right || top >= bottom) return;

    // Step 1: Draw track groove (FUN_00000884)
    _draw_track_groove(dl, left, top, right, bottom, horizontal);

    // Step 2: Calculate and draw thumb position (FUN_00000ba8 — before ticks)
    // Clamp value to [0, 1] and guard against NaN/Inf
    float clamped = std::isfinite(value) ? value : 0.0f;
    if (clamped < 0.0f) clamped = 0.0f;
    if (clamped > 1.0f) clamped = 1.0f;

    int thumb_x, thumb_y;
    if (horizontal) {
        int track_start = left + THUMB_SIZE / 2;
        int track_end = right - THUMB_SIZE / 2;
        int track_len = std::max(0, track_end - track_start);
        thumb_x = track_start + (int)(clamped * track_len);
        thumb_y = (top + bottom) / 2;
    } else {
        int track_start = top + THUMB_SIZE / 2;
        int track_end = bottom - THUMB_SIZE / 2;
        int track_len = std::max(0, track_end - track_start);
        thumb_x = (left + right) / 2;
        thumb_y = track_start + (int)(clamped * track_len);
    }

    _draw_thumb_bitmap(dl, thumb_x, thumb_y, horizontal, active, pressed);

    // Step 3: Draw tick marks (FUN_00000d52 — after thumb per disasm)
    if (num_ticks > 0) {
        int safe_ticks = std::min(num_ticks, 1000);
        _draw_tick_marks(dl, left, top, right, bottom, horizontal, safe_ticks, active);
    }
}


// ###########################################################################
//
// CDEF 4 — Disclosure Triangle
//
// Traced from cdef_4.bin disassembly (5,874 bytes).
//
// 1bpp glyph bitmaps at a4 + 0xD8 (absolute 0x1268), 9 states x 24 bytes.
// sub_08ce: moveq #$18, d0; muls.w state, d0; lea $D8(a4), a0; adda d0, a0
// BitMap: rowBytes=2, bounds=(0,0,12,12) at offset 0x0918.
// CopyBits with srcOr (mode=1) at 0x090C.
//
// Glyph state selection via sub_0420:
//   State 0: closed-right OUTLINE (active normal)
//   State 1: closed-left OUTLINE (active normal)
//   State 2: open-down OUTLINE (active normal)
//   State 3: closed-right FILLED (active pressed)
//   State 4: closed-left FILLED (active pressed)
//   State 5: open-down FILLED (active pressed)
//   State 6: closed-right STIPPLED (disabled)
//   State 7: closed-left STIPPLED (disabled)
//   State 8: open-down STIPPLED (disabled)
//
// Colors set via RGBForeColor before CopyBits:
//   Active: black (#000000)
//   Inactive: gray (#888888)
//   Pressed: dark gray (#444444)
//
// ###########################################################################

static const int TRIANGLE_SIZE = 12;

// Glyph 0: closed-right OUTLINE (active normal)
static const uint8_t disclosure_glyph_0[12][12] = {
    {0,0,0,0,1,0,0,0,0,0,0,0},
    {0,0,0,0,1,1,0,0,0,0,0,0},
    {0,0,0,0,1,0,1,0,0,0,0,0},
    {0,0,0,0,1,0,0,1,0,0,0,0},
    {0,0,0,0,1,0,0,0,1,0,0,0},
    {0,0,0,0,1,0,0,0,0,1,0,0},
    {0,0,0,0,1,0,0,0,1,0,0,0},
    {0,0,0,0,1,0,0,1,0,0,0,0},
    {0,0,0,0,1,0,1,0,0,0,0,0},
    {0,0,0,0,1,1,0,0,0,0,0,0},
    {0,0,0,0,1,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Glyph 1: closed-left OUTLINE (active normal)
static const uint8_t disclosure_glyph_1[12][12] = {
    {0,0,0,0,0,0,0,1,0,0,0,0},
    {0,0,0,0,0,0,1,1,0,0,0,0},
    {0,0,0,0,0,1,0,1,0,0,0,0},
    {0,0,0,0,1,0,0,1,0,0,0,0},
    {0,0,0,1,0,0,0,1,0,0,0,0},
    {0,0,1,0,0,0,0,1,0,0,0,0},
    {0,0,0,1,0,0,0,1,0,0,0,0},
    {0,0,0,0,1,0,0,1,0,0,0,0},
    {0,0,0,0,0,1,0,1,0,0,0,0},
    {0,0,0,0,0,0,1,1,0,0,0,0},
    {0,0,0,0,0,0,0,1,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Glyph 2: open-down OUTLINE (active normal)
static const uint8_t disclosure_glyph_2[12][12] = {
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {1,1,1,1,1,1,1,1,1,1,1,0},
    {0,1,0,0,0,0,0,0,0,1,0,0},
    {0,0,1,0,0,0,0,0,1,0,0,0},
    {0,0,0,1,0,0,0,1,0,0,0,0},
    {0,0,0,0,1,0,1,0,0,0,0,0},
    {0,0,0,0,0,1,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Glyph 3: closed-right FILLED (active pressed)
static const uint8_t disclosure_glyph_3[12][12] = {
    {0,0,0,0,1,0,0,0,0,0,0,0},
    {0,0,0,0,1,1,0,0,0,0,0,0},
    {0,0,0,0,1,1,1,0,0,0,0,0},
    {0,0,0,0,1,1,1,1,0,0,0,0},
    {0,0,0,0,1,1,1,1,1,0,0,0},
    {0,0,0,0,1,1,1,1,1,1,0,0},
    {0,0,0,0,1,1,1,1,1,0,0,0},
    {0,0,0,0,1,1,1,1,0,0,0,0},
    {0,0,0,0,1,1,1,0,0,0,0,0},
    {0,0,0,0,1,1,0,0,0,0,0,0},
    {0,0,0,0,1,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Glyph 4: closed-left FILLED (active pressed)
static const uint8_t disclosure_glyph_4[12][12] = {
    {0,0,0,0,0,0,0,1,0,0,0,0},
    {0,0,0,0,0,0,1,1,0,0,0,0},
    {0,0,0,0,0,1,1,1,0,0,0,0},
    {0,0,0,0,1,1,1,1,0,0,0,0},
    {0,0,0,1,1,1,1,1,0,0,0,0},
    {0,0,1,1,1,1,1,1,0,0,0,0},
    {0,0,0,1,1,1,1,1,0,0,0,0},
    {0,0,0,0,1,1,1,1,0,0,0,0},
    {0,0,0,0,0,1,1,1,0,0,0,0},
    {0,0,0,0,0,0,1,1,0,0,0,0},
    {0,0,0,0,0,0,0,1,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Glyph 5: open-down FILLED (active pressed)
static const uint8_t disclosure_glyph_5[12][12] = {
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {1,1,1,1,1,1,1,1,1,1,1,0},
    {0,1,1,1,1,1,1,1,1,1,0,0},
    {0,0,1,1,1,1,1,1,1,0,0,0},
    {0,0,0,1,1,1,1,1,0,0,0,0},
    {0,0,0,0,1,1,1,0,0,0,0,0},
    {0,0,0,0,0,1,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Glyph 6: closed-right STIPPLED (disabled)
static const uint8_t disclosure_glyph_6[12][12] = {
    {0,0,0,0,1,0,0,0,0,0,0,0},
    {0,0,0,0,0,1,0,0,0,0,0,0},
    {0,0,0,0,1,0,1,0,0,0,0,0},
    {0,0,0,0,0,1,0,1,0,0,0,0},
    {0,0,0,0,1,0,1,0,1,0,0,0},
    {0,0,0,0,0,1,0,1,0,1,0,0},
    {0,0,0,0,1,0,1,0,1,0,0,0},
    {0,0,0,0,0,1,0,1,0,0,0,0},
    {0,0,0,0,1,0,1,0,0,0,0,0},
    {0,0,0,0,0,1,0,0,0,0,0,0},
    {0,0,0,0,1,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Glyph 7: closed-left STIPPLED (disabled)
static const uint8_t disclosure_glyph_7[12][12] = {
    {0,0,0,0,0,0,0,1,0,0,0,0},
    {0,0,0,0,0,0,1,0,0,0,0,0},
    {0,0,0,0,0,1,0,1,0,0,0,0},
    {0,0,0,0,1,0,1,0,0,0,0,0},
    {0,0,0,1,0,1,0,1,0,0,0,0},
    {0,0,1,0,1,0,1,0,0,0,0,0},
    {0,0,0,1,0,1,0,1,0,0,0,0},
    {0,0,0,0,1,0,1,0,0,0,0,0},
    {0,0,0,0,0,1,0,1,0,0,0,0},
    {0,0,0,0,0,0,1,0,0,0,0,0},
    {0,0,0,0,0,0,0,1,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Glyph 8: open-down STIPPLED (disabled)
static const uint8_t disclosure_glyph_8[12][12] = {
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {1,0,1,0,1,0,1,0,1,0,1,0},
    {0,1,0,1,0,1,0,1,0,1,0,0},
    {0,0,1,0,1,0,1,0,1,0,0,0},
    {0,0,0,1,0,1,0,1,0,0,0,0},
    {0,0,0,0,1,0,1,0,0,0,0,0},
    {0,0,0,0,0,1,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,0,0,0,0},
};

// Lookup table for all 9 glyphs
static const uint8_t (*disclosure_glyphs[9])[12] = {
    disclosure_glyph_0, disclosure_glyph_1, disclosure_glyph_2,
    disclosure_glyph_3, disclosure_glyph_4, disclosure_glyph_5,
    disclosure_glyph_6, disclosure_glyph_7, disclosure_glyph_8,
};

// ---------------------------------------------------------------------------
// _get_disclosure_glyph_index — Map state to 1bpp glyph index (0-8).
// From sub_0420 dispatch at offset 0x0420 in cdef_4.bin.
// open: false=closed (value 0), true=open (value 1)
// active: hilite/enabled state
// pressed: tracking/pressed state
// (only right-pointing variant 0 and open-down are used here)
// ---------------------------------------------------------------------------
static int _get_disclosure_glyph_index(bool open, bool active, bool pressed) {
    if (!open) {
        // closed — right-pointing (variant 0)
        if (!active)   return 6;  // stippled (disabled)
        else if (pressed) return 3;  // filled (pressed)
        else              return 0;  // outline (active normal)
    } else {
        // open — down-pointing
        if (!active)   return 8;  // stippled (disabled)
        else if (pressed) return 5;  // filled (pressed)
        else              return 2;  // outline (active normal)
    }
}

// ===========================================================================
// platinum_draw_disclosure_triangle — Draw a disclosure triangle (CDEF 4).
//
// left, top, right, bottom: control rect
// open: false=closed (right-pointing), true=open (down-pointing)
// active: True for active, False for inactive
// pressed: True for pressed/tracking state
// ===========================================================================
extern "C" void platinum_draw_disclosure_triangle(ImDrawList* dl,
                                                   int left, int top, int right, int bottom,
                                                   bool open, bool active, bool pressed) {
    // Select color based on state — from RGBForeColor calls before CopyBits
    ImU32 color;
    if (!active)       color = cdef_u32(gray(0x88), IM_COL32(0x6E, 0x6E, 0x78, 255));  // TRIANGLE_INACTIVE
    else if (pressed)  color = cdef_u32(gray(0x44), IM_COL32(0xFF, 0xFF, 0xFF, 255));  // TRIANGLE_PRESSED
    else               color = cdef_u32(COL_BLACK,  IM_COL32(0xE2, 0xE2, 0xEC, 255));  // TRIANGLE_ACTIVE

    // Center the triangle in the control rect
    int cx = (left + right) / 2;
    int cy = (top + bottom) / 2;

    // Get glyph index and render 1bpp bitmap
    int idx = _get_disclosure_glyph_index(open, active, pressed);
    const uint8_t (*glyph)[12] = disclosure_glyphs[idx];

    int gx = cx - TRIANGLE_SIZE / 2;
    int gy = cy - TRIANGLE_SIZE / 2;

    for (int row = 0; row < TRIANGLE_SIZE; row++) {
        for (int col = 0; col < TRIANGLE_SIZE; col++) {
            if (glyph[row][col]) {
                draw_point(dl, gx + col, gy + row, color);
            }
        }
    }
}


// ###########################################################################
//
// CDEF 8 — Tabs
//
// Traced from cdef_8.bin disassembly (14,778 bytes).
//
// Drawing sequence (from sub_0e66):
// 1. sub_1130: set up left/right corner glyph indices
// 2. sub_16d2: draw LEFT corner via CopyBits
// 3. PaintRect: fill tab body middle section
// 4. MoveTo/LineTo: draw frame/bevel edges between corners
// 5. sub_16d2: draw RIGHT corner
// 6. Tab label text centered in each tab
//
// ###########################################################################

// Tab pane colors — from sub_0c16 disassembly
static const ImU32 PANE_FILL         = IM_COL32(0xEE, 0xEE, 0xEE, 255); // 0x0c7a — pane background
static const ImU32 PANE_FRAME_ACTIVE = COL_BLACK;                        // 0x0cba — clr.w x3 = BLACK
static const ImU32 PANE_FRAME_INACTIVE = IM_COL32(0x55, 0x55, 0x55, 255); // sub_0c16 @ 0x0c98: #$5555
static const ImU32 PANE_BEVEL_LIGHT  = IM_COL32(0xCC, 0xCC, 0xCC, 255); // 0x0cf0 — outer top/left bevel
static const ImU32 PANE_BEVEL_DARK   = IM_COL32(0x99, 0x99, 0x99, 255); // 0x0d28 — outer bottom/right shadow
static const ImU32 PANE_HIGHLIGHT    = COL_WHITE;                        // 0x0dd8 — inner top/left highlight
static const ImU32 PANE_SHADOW       = IM_COL32(0xBB, 0xBB, 0xBB, 255); // 0x0e10 — inner bottom/right shadow

// Tab colors — from sub_0e66 RGBForeColor calls
static const ImU32 TAB_SELECTED_FILL   = IM_COL32(0xEE, 0xEE, 0xEE, 255); // 0x0F88 — selected = pane color
static const ImU32 TAB_UNSELECTED_FILL = IM_COL32(0xCC, 0xCC, 0xCC, 255); // 0x0FA2 — unselected tab face
static const ImU32 TAB_FRAME_COLOR     = IM_COL32(0x44, 0x44, 0x44, 255); // 0x1018 — tab frame

// Inactive colors
static const ImU32 TAB_INACTIVE_FILL  = IM_COL32(0xDD, 0xDD, 0xDD, 255);
static const ImU32 TAB_INACTIVE_FRAME = IM_COL32(0x55, 0x55, 0x55, 255); // sub_0c16 @ 0x0c98: #$5555

// Tab dimensions — from sub_1880
static const int LARGE_PANE_OFFSET = 21;  // sub_1880 @ 0x1908: move.w #$15
static const int SMALL_PANE_OFFSET = 16;  // sub_1880 @ 0x1946: move.w #$10
static const int CORNER_WIDTH      = 12;  // sub_1880 @ 0x190e: move.w #$c
static const int TAB_H_INSET       = 5;   // sub_0ab4 @ 0x0ae4: addq.w #$5

// ---------------------------------------------------------------------------
// 4bpp body glyph color table (from binary at a4+0xd70)
// 16 grayscale entries: index 0 = #FFFFFF through index 15 = #000000
// '.' = index 0 = #FFFFFF (white)
// '1'-'9','A'-'F' = color table lookup
// ---------------------------------------------------------------------------
static ImU32 _glyph_color(char ch, bool active) {
    if (PlatinumIsDarkMode()) {
        switch (ch) {
            case '.': return IM_COL32(0x52, 0x52, 0x5C, 255); // index 0 (highlight)
            case '1': return IM_COL32(0x33, 0x33, 0x39, 255); // selected tab / pane fill
            case '2': return IM_COL32(0x2A, 0x2A, 0x30, 255); // inactive unselected fill
            case '3': return IM_COL32(0x26, 0x26, 0x2C, 255); // unselected tab fill / outer bevel
            case '4': return IM_COL32(0x3B, 0x3B, 0x44, 255); // soft bevel
            case '5': return IM_COL32(0x22, 0x22, 0x28, 255);
            case '6': return IM_COL32(0x1E, 0x1E, 0x24, 255);
            case '7': return IM_COL32(0x1C, 0x1C, 0x22, 255);
            case '8': return IM_COL32(0x18, 0x18, 0x1E, 255);
            case '9': return IM_COL32(0x1E, 0x1E, 0x24, 255);
            case 'A': return active ? IM_COL32(0x15, 0x15, 0x1A, 255) : IM_COL32(0x48, 0x48, 0x52, 255);
            case 'B': return IM_COL32(0x15, 0x15, 0x1A, 255);
            case 'C': return IM_COL32(0x12, 0x12, 0x16, 255);
            case 'D': return IM_COL32(0x13, 0x13, 0x18, 255); // corner AA
            case 'E': return IM_COL32(0x0B, 0x0B, 0x0E, 255);
            case 'F': return IM_COL32(0x08, 0x08, 0x0A, 255); // active black outline
            default:  return IM_COL32(0xFF, 0x00, 0xFF, 255);
        }
    }
    switch (ch) {
        case '.': return IM_COL32(0xFF, 0xFF, 0xFF, 255); // index 0
        case '1': return IM_COL32(0xEE, 0xEE, 0xEE, 255);
        case '2': return IM_COL32(0xDD, 0xDD, 0xDD, 255);
        case '3': return IM_COL32(0xCC, 0xCC, 0xCC, 255);
        case '4': return IM_COL32(0xBB, 0xBB, 0xBB, 255);
        case '5': return IM_COL32(0xAA, 0xAA, 0xAA, 255);
        case '6': return IM_COL32(0x99, 0x99, 0x99, 255);
        case '7': return IM_COL32(0x88, 0x88, 0x88, 255);
        case '8': return IM_COL32(0x77, 0x77, 0x77, 255);
        case '9': return IM_COL32(0x66, 0x66, 0x66, 255);
        case 'A': return IM_COL32(0x55, 0x55, 0x55, 255);
        case 'B': return IM_COL32(0x44, 0x44, 0x44, 255);
        case 'C': return IM_COL32(0x33, 0x33, 0x33, 255);
        case 'D': return IM_COL32(0x22, 0x22, 0x22, 255);
        case 'E': return IM_COL32(0x11, 0x11, 0x11, 255);
        case 'F': return IM_COL32(0x00, 0x00, 0x00, 255);
        default:  return IM_COL32(0xFF, 0x00, 0xFF, 255); // magenta = error
    }
}

// ---------------------------------------------------------------------------
// Large body glyphs: a4+0x5f0, stride=0xC0, 24 rows x 12 cols
// Variant mapping (from sub_1130):
//   d3=4 (selected active):   left=0, right=1
//   d3=0 (unselected active): left=2, right=3
//   d3=1 (pressed):           left=4, right=5
//   d3=2 (inactive):          left=6, right=7
//   d3=6 (selected inactive): left=8, right=9
// ---------------------------------------------------------------------------

// Each glyph is an array of row strings (12 chars each)
// Rows < the glyph height are valid; glyph height varies by variant.

// 0: selected active LEFT (24 rows)
static const char* LARGE_BODY_0[] = {
    "..........DF", "........DF43", ".......D43..", "......D4..11",
    "......F3.111", ".....D4.1111", ".....F3.1111", ".....F3.1111",
    "....D4.11111", "....F3.11111", "....F3.11111", "...D4.111111",
    "...F3.111111", "...F3.111111", "..D4.1111111", "..F3.1111111",
    "..F3.1111111", ".D4.11111111", ".F3.11111111", ".F3.11111111",
    "D4.111111111", "F3.111111111", "331111111111", ".11111111111",
};
static const int LARGE_BODY_0_ROWS = 24;

// 1: selected active RIGHT (24 rows)
static const char* LARGE_BODY_1[] = {
    "FF..........", "34FF........", "..27F.......", "1114BD......",
    "11127F......", "11114BD.....", "111127F.....", "111127F.....",
    "111114BD....", "1111127F....", "1111127F....", "1111114BD...",
    "11111127F...", "11111127F...", "11111114BD..", "111111127F..",
    "111111127F..", "111111114BD.", "1111111127F.", "1111111127F.",
    "1111111114BF", "11111111124F", "111111111133", "11111111111.",
};
static const int LARGE_BODY_1_ROWS = 24;

// 2: unselected active LEFT (21 rows)
static const char* LARGE_BODY_2[] = {
    "..........DF", "........DF53", ".......D531.", "......D53.33",
    "......F3.333", ".....D5.3333", ".....F3.3333", ".....F313333",
    "....D5.33333", "....F3.33333", "....F3133333", "...D5.333333",
    "...F3.333333", "...F31333333", "..D5.3333333", "..F3.3333333",
    "..F313333333", ".D5.33333333", ".F3.33333333", ".F3133333333",
    "F5.333333333",
};
static const int LARGE_BODY_2_ROWS = 21;

// 3: unselected active RIGHT (21 rows)
static const char* LARGE_BODY_3[] = {
    "FF..........", "45FF........", ".127F.......", "3334BC......",
    "33335F......", "33334BC.....", "333337F.....", "333335F.....",
    "333334BC....", "3333337F....", "3333335F....", "3333334BC...",
    "33333337F...", "33333335F...", "33333334BC..", "333333337F..",
    "333333335F..", "333333334BC.", "3333333337F.", "3333333335F.",
    "3333333334BF",
};
static const int LARGE_BODY_3_ROWS = 21;

// 4: pressed LEFT (21 rows)
static const char* LARGE_BODY_4[] = {
    "..........DF", "........DFBB", ".......DBBAA", "......DBBA99",
    "......FBA999", ".....DBA9999", ".....FBA9999", ".....FBA9999",
    "....DBA99999", "....FBA99999", "....FBA99999", "...DBA999999",
    "...FBA999999", "...FBA999999", "..DBA9999999", "..FBA9999999",
    "..FBA9999999", ".DBA99999999", ".FBA99999999", ".FBA99999999",
    "FBA999999999",
};
static const int LARGE_BODY_4_ROWS = 21;

// 5: pressed RIGHT (21 rows)
static const char* LARGE_BODY_5[] = {
    "FF..........", "BBCF........", "AAA7F.......", "9998BC......",
    "99997F......", "99998BC.....", "999997F.....", "999998F.....",
    "999998BC....", "9999997F....", "9999998F....", "9999998BC...",
    "99999997F...", "99999998F...", "99999998BC..", "999999997F..",
    "999999998F..", "999999998BC.", "9999999997F.", "9999999998F.",
    "9999999998BF",
};
static const int LARGE_BODY_5_ROWS = 21;

// 6: inactive LEFT (21 rows)
static const char* LARGE_BODY_6[] = {
    "..........AA", "........AA22", ".......A2222", "......A22222",
    "......A22222", ".....A222222", ".....A222222", ".....A222222",
    "....A2222222", "....A2222222", "....A2222222", "...A22222222",
    "...A22222222", "...A22222222", "..A222222222", "..A222222222",
    "..A222222222", ".A2222222222", ".A2222222222", ".A2222222222",
    "A22222222222",
};
static const int LARGE_BODY_6_ROWS = 21;

// 7: inactive RIGHT (21 rows)
static const char* LARGE_BODY_7[] = {
    "AA..........", "22AA........", "2222A.......", "22222A......",
    "22222A......", "222222A.....", "222222A.....", "222222A.....",
    "2222222A....", "2222222A....", "2222222A....", "22222222A...",
    "22222222A...", "22222222A...", "222222222A..", "222222222A..",
    "222222222A..", "2222222222A.", "2222222222A.", "2222222222A.",
    "22222222222A",
};
static const int LARGE_BODY_7_ROWS = 21;

// 8: selected inactive LEFT (24 rows)
static const char* LARGE_BODY_8[] = {
    "..........AA", "........AA11", ".......A1111", "......A11111",
    "......A11111", ".....A111111", ".....A111111", ".....A111111",
    "....A1111111", "....A1111111", "....A1111111", "...A11111111",
    "...A11111111", "...A11111111", "..A111111111", "..A111111111",
    "..A111111111", ".A1111111111", ".A1111111111", ".A1111111111",
    "A11111111111", "111111111111", "111111111111", "111111111111",
};
static const int LARGE_BODY_8_ROWS = 24;

// 9: selected inactive RIGHT (24 rows)
static const char* LARGE_BODY_9[] = {
    "AA..........", "11AA........", "1111A.......", "11111A......",
    "11111A......", "111111A.....", "111111A.....", "111111A.....",
    "1111111A....", "1111111A....", "1111111A....", "11111111A...",
    "11111111A...", "11111111A...", "111111111A..", "111111111A..",
    "111111111A..", "1111111111A.", "1111111111A.", "1111111111A.",
    "11111111111A", "111111111111", "111111111111", "111111111111",
};
static const int LARGE_BODY_9_ROWS = 24;

// Small body glyphs: a4+0x0, stride=0x98, 19 rows x 12 cols

// 0: selected active LEFT (19 rows)
static const char* SMALL_BODY_0[] = {
    "..........DF", "........DF43", ".......D43..", "......D4..11",
    "......F3.111", ".....D4.1111", ".....F3.1111", "....D4.11111",
    "....F3.11111", "...D4.111111", "...F3.111111", "..D4.1111111",
    "..F3.1111111", ".D4.11111111", ".F3.11111111", "D4.111111111",
    "F3.111111111", "331111111111", ".11111111111",
};
static const int SMALL_BODY_0_ROWS = 19;

// 1: selected active RIGHT (19 rows)
static const char* SMALL_BODY_1[] = {
    "FF..........", "34FF........", "..27F.......", "1114BD......",
    "11127F......", "11114BD.....", "111127F.....", "111114BD....",
    "1111127F....", "1111114BD...", "11111127F...", "11111114BD..",
    "111111127F..", "111111114BD.", "1111111127F.", "1111111114BF",
    "11111111124F", "111111111133", "11111111111.",
};
static const int SMALL_BODY_1_ROWS = 19;

// 2: unselected active LEFT (16 rows)
static const char* SMALL_BODY_2[] = {
    "..........DF", "........DF53", ".......D531.", "......D53.33",
    "......F3.333", ".....D5.3333", ".....F313333", "....D5.33333",
    "....F3133333", "...D5.333333", "...F31333333", "..D5.3333333",
    "..F313333333", ".D5.33333333", ".F3133333333", "F5.333333333",
};
static const int SMALL_BODY_2_ROWS = 16;

// 3: unselected active RIGHT (16 rows)
static const char* SMALL_BODY_3[] = {
    "FF..........", "45FF........", ".127F.......", "3334BC......",
    "33337F......", "33334BC.....", "333337F.....", "333334BC....",
    "3333337F....", "3333334BC...", "33333337F...", "33333334BC..",
    "333333337F..", "333333334BC.", "3333333337F.", "3333333334BC",
};
static const int SMALL_BODY_3_ROWS = 16;

// ---------------------------------------------------------------------------
// Interior fill masks (exact exterior/interior boundary per row above pane)
// Rows 0..20 (large) or 0..15 (small) are above the pane; exterior '.' pixels
// outside the slanted outline are transparent so the window background shows
// cleanly. Rows >= mask_len (selected tab's 3px pane-join rows) are all interior.
// ---------------------------------------------------------------------------
static const int LARGE_LEFT_MIN_X[]  = {
    10, 8, 7, 6, 6, 5, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 1, 1, 1, 0
};
static const int LARGE_LEFT_MASK_LEN = 21;
static const int LARGE_RIGHT_MAX_X[] = {
    1, 3, 4, 5, 5, 6, 6, 6, 7, 7, 7, 8, 8, 8, 9, 9, 9, 10, 10, 10, 11
};
static const int LARGE_RIGHT_MASK_LEN = 21;

static const int SMALL_LEFT_MIN_X[]  = {
    10, 8, 7, 6, 6, 5, 5, 4, 4, 3, 3, 2, 2, 1, 1, 0
};
static const int SMALL_LEFT_MASK_LEN = 16;
static const int SMALL_RIGHT_MAX_X[] = {
    1, 3, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11
};
static const int SMALL_RIGHT_MASK_LEN = 16;

// ---------------------------------------------------------------------------
// _render_corner_glyph — Render a 4bpp corner body glyph from string data.
//
// Disassembly references:
//   - sub_1714: active corner — CopyBits with 4bpp PixMap
//   - sub_1880 @ 0x18e2: body glyph at a4+$5f0 (large) or a4+$0 (small)
//   - sub_1880 @ 0x1896: color table at a4+$d70
//   - Fill mask at a4+$1048 (large) or a4+$ffc (small) defines interior
//
// Each pixel: '.' = index 0 (#FFFFFF), '1'-'F' = color table lookup.
// Exterior pixels (outside fill mask) are skipped — pane shows through.
// Interior '.' pixels render as white (#FFFFFF) — inner highlight.
// ---------------------------------------------------------------------------
static void _render_corner_glyph(ImDrawList* dl, const char** glyph, int num_rows,
                                  int x_off, int y_off, int height,
                                  bool is_left, bool active, const int* mask, int mask_len) {
    int actual_rows = height < num_rows ? height : num_rows;
    for (int y = 0; y < actual_rows; y++) {
        const char* row = glyph[y];
        for (int x = 0; x < CORNER_WIDTH; x++) {
            // Check interior boundary
            if (y < mask_len) {
                if (is_left && x < mask[y])
                    continue;
                if (!is_left && x > mask[y])
                    continue;
            }
            char ch = row[x];
            draw_point(dl, x_off + x, y_off + y, _glyph_color(ch, active));
        }
    }
}

// ---------------------------------------------------------------------------
// _get_glyph_variants — Get (left_glyph, right_glyph, height) for a tab state.
//
// Variant mapping from sub_1130:
//   d3=4 (selected active):   left=0, right=1
//   d3=0 (unselected active): left=2, right=3
//   d3=2 (inactive):          left=6, right=7
//   d3=6 (selected inactive): left=8, right=9
// ---------------------------------------------------------------------------
struct TabGlyphVariant {
    const char** left_glyph;
    int left_rows;
    const char** right_glyph;
    int right_rows;
    int height;
};

static TabGlyphVariant _get_glyph_variants(bool selected, bool active, bool is_small) {
    TabGlyphVariant v;

    if (is_small) {
        int base_h = SMALL_PANE_OFFSET;
        if (active) {
            if (selected) {
                v.left_glyph = SMALL_BODY_0; v.left_rows = SMALL_BODY_0_ROWS;
                v.right_glyph = SMALL_BODY_1; v.right_rows = SMALL_BODY_1_ROWS;
                v.height = base_h + 3;
            } else {
                v.left_glyph = SMALL_BODY_2; v.left_rows = SMALL_BODY_2_ROWS;
                v.right_glyph = SMALL_BODY_3; v.right_rows = SMALL_BODY_3_ROWS;
                v.height = base_h;
            }
        } else {
            if (selected) {
                // Small inactive selected: use large variants 8,9
                v.left_glyph = LARGE_BODY_8; v.left_rows = LARGE_BODY_8_ROWS;
                v.right_glyph = LARGE_BODY_9; v.right_rows = LARGE_BODY_9_ROWS;
                v.height = base_h + 3;
            } else {
                // Small inactive: use large variants 6,7
                v.left_glyph = LARGE_BODY_6; v.left_rows = LARGE_BODY_6_ROWS;
                v.right_glyph = LARGE_BODY_7; v.right_rows = LARGE_BODY_7_ROWS;
                v.height = base_h;
            }
        }
    } else {
        int base_h = LARGE_PANE_OFFSET;
        if (active) {
            if (selected) {
                v.left_glyph = LARGE_BODY_0; v.left_rows = LARGE_BODY_0_ROWS;
                v.right_glyph = LARGE_BODY_1; v.right_rows = LARGE_BODY_1_ROWS;
                v.height = base_h + 3;
            } else {
                v.left_glyph = LARGE_BODY_2; v.left_rows = LARGE_BODY_2_ROWS;
                v.right_glyph = LARGE_BODY_3; v.right_rows = LARGE_BODY_3_ROWS;
                v.height = base_h;
            }
        } else {
            if (selected) {
                v.left_glyph = LARGE_BODY_8; v.left_rows = LARGE_BODY_8_ROWS;
                v.right_glyph = LARGE_BODY_9; v.right_rows = LARGE_BODY_9_ROWS;
                v.height = base_h + 3;
            } else {
                v.left_glyph = LARGE_BODY_6; v.left_rows = LARGE_BODY_6_ROWS;
                v.right_glyph = LARGE_BODY_7; v.right_rows = LARGE_BODY_7_ROWS;
                v.height = base_h;
            }
        }
    }

    return v;
}

// ---------------------------------------------------------------------------
// _draw_single_tab_north — Draw a single tab at the top (north orientation).
//
// Drawing sequence (from sub_0e66):
// 1. sub_16d2: draw LEFT corner body glyph (sub_1714 for active)
// 2. PaintRect: fill middle section with tab color
// 3. Frame/bevel lines between corners
// 4. sub_16d2: draw RIGHT corner body glyph
// ---------------------------------------------------------------------------
static void _draw_single_tab_north(ImDrawList* dl, int left, int top, int right, int bottom,
                                    bool selected, bool active, bool is_small) {
    int tab_h = bottom - top;

    // Get body glyph data for this tab state
    TabGlyphVariant v = _get_glyph_variants(selected, active, is_small);
    int actual_height = v.height < tab_h ? v.height : tab_h;

    // Select fill masks based on size
    const int* left_mask;
    int left_mask_len;
    const int* right_mask;
    int right_mask_len;

    if (is_small) {
        left_mask = SMALL_LEFT_MIN_X; left_mask_len = SMALL_LEFT_MASK_LEN;
        right_mask = SMALL_RIGHT_MAX_X; right_mask_len = SMALL_RIGHT_MASK_LEN;
    } else {
        left_mask = LARGE_LEFT_MIN_X; left_mask_len = LARGE_LEFT_MASK_LEN;
        right_mask = LARGE_RIGHT_MAX_X; right_mask_len = LARGE_RIGHT_MASK_LEN;
    }

    // Fill color for the middle section — from sub_0e66 @ 0x0f3c-0x0fba
    // d3=4 (selected active) and d3=6 (selected inactive) both use #EEEE
    // d3=0 (unselected active) uses #CCCC
    // d3=2 (inactive unselected) uses #DDDD
    ImU32 fill;
    if (selected)
        fill = cdef_u32(TAB_SELECTED_FILL, IM_COL32(0x33, 0x33, 0x39, 255));
    else
        fill = active
            ? cdef_u32(TAB_UNSELECTED_FILL, IM_COL32(0x26, 0x26, 0x2C, 255))
            : cdef_u32(TAB_INACTIVE_FILL,   IM_COL32(0x2A, 0x2A, 0x30, 255));

    // 1. Fill middle section between corners
    int mid_left = left + CORNER_WIDTH;
    int mid_right = right - CORNER_WIDTH;
    if (mid_left < mid_right) {
        draw_filled_rect(dl, mid_left, top, mid_right - 1, bottom - 1, fill);

        // Top frame line
        ImU32 frame_color = active
            ? cdef_u32(COL_BLACK,  IM_COL32(0x08, 0x08, 0x0A, 255))
            : cdef_u32(gray(0x55), IM_COL32(0x48, 0x48, 0x52, 255));
        draw_hline(dl, mid_left, mid_right - 1, top, frame_color);
    }

    // 2. Draw left body glyph
    _render_corner_glyph(dl, v.left_glyph, v.left_rows, left, top,
                          actual_height, true, active, left_mask, left_mask_len);

    // 3. Draw right body glyph
    _render_corner_glyph(dl, v.right_glyph, v.right_rows, right - CORNER_WIDTH, top,
                          actual_height, false, active, right_mask, right_mask_len);

    // 4. Middle section bevel lines (between corners, below row 0)
    if (mid_left < mid_right && active) {
        draw_hline(dl, mid_left, mid_right - 1, top + 1, _glyph_color('3', true));
        draw_hline(dl, mid_left, mid_right - 1, top + 2, _glyph_color('.', true));
    }
}

extern "C" void platinum_draw_tab_pane(ImDrawList* dl,
                                        int left, int top, int right, int bottom,
                                        bool active) {
    if (!dl || left >= right || top >= bottom) return;
    // Fill
    draw_filled_rect(dl, left, top, right - 1, bottom - 1,
                     cdef_u32(PANE_FILL, IM_COL32(0x33, 0x33, 0x39, 255)));

    // Outer frame
    ImU32 frame = active
        ? cdef_u32(PANE_FRAME_ACTIVE,   IM_COL32(0x08, 0x08, 0x0A, 255))
        : cdef_u32(PANE_FRAME_INACTIVE, IM_COL32(0x48, 0x48, 0x52, 255));
    draw_outline_rect(dl, left, top, right - 1, bottom - 1, frame);

    if (active) {
        ImU32 bevel_light = cdef_u32(PANE_BEVEL_LIGHT, IM_COL32(0x26, 0x26, 0x2C, 255));
        ImU32 bevel_dark  = cdef_u32(PANE_BEVEL_DARK,  IM_COL32(0x1D, 0x1D, 0x23, 255));
        ImU32 hi          = cdef_u32(PANE_HIGHLIGHT,   IM_COL32(0x52, 0x52, 0x5C, 255));
        ImU32 sh          = cdef_u32(PANE_SHADOW,      IM_COL32(0x24, 0x24, 0x2A, 255));
        draw_vline(dl, left + 1, top + 1, bottom - 3, bevel_light);
        draw_hline(dl, left + 1, right - 3, top + 1, bevel_light);
        draw_hline(dl, left + 2, right - 2, bottom - 2, bevel_dark);
        draw_vline(dl, right - 2, top + 2, bottom - 2, bevel_dark);

        draw_vline(dl, left + 2, top + 2, bottom - 3, hi);
        draw_hline(dl, left + 2, right - 4, top + 2, hi);
        draw_hline(dl, left + 3, right - 3, bottom - 3, sh);
        draw_vline(dl, right - 3, top + 3, bottom - 3, sh);
    }
}

// ===========================================================================
// platinum_draw_tabs — Draw a complete tab control (CDEF 8).
//
// left, top, right, bottom: control rect
// num_tabs: number of tabs
// selected: index of selected tab (0-based)
// active: True for active, False for inactive
// is_small: True for small tabs (procID 129), False for large (procID 128)
// tab_widths: array of pixel widths for each tab (num_tabs entries)
// ===========================================================================
extern "C" void platinum_draw_tabs(ImDrawList* dl,
                                    int left, int top, int right, int bottom,
                                    int num_tabs, int selected, bool active,
                                    bool is_small, const int* tab_widths) {
    if (!dl || num_tabs <= 0 || !tab_widths || left >= right || top >= bottom) return;

    int pane_offset = is_small ? SMALL_PANE_OFFSET : LARGE_PANE_OFFSET;

    // Tab pane: below the tabs (north orientation)
    int pane_top = top + pane_offset;
    platinum_draw_tab_pane(dl, left, pane_top, right, bottom, active);

    // Build tab rects — all tabs start at 'top', selected extends 3px
    // into pane (sub_1880 @ 0x1968: addq.w #3 for selected)
    int tab_x = left + TAB_H_INSET;

    // Draw unselected tabs first (behind)
    for (int i = 0; i < num_tabs; i++) {
        if (i == selected) {
            tab_x += tab_widths[i];
            continue;
        }
        int tw = tab_widths[i];
        int tab_right = tab_x + tw;
        int tab_bottom = pane_top;  // unselected ends at pane_top

        _draw_single_tab_north(dl, tab_x, top, tab_right, tab_bottom,
                                false, active, is_small);
        tab_x += tw;
    }

    // Draw selected tab last (in front, overwrites pane frame)
    tab_x = left + TAB_H_INSET;
    for (int i = 0; i < num_tabs; i++) {
        if (i == selected) {
            int tw = tab_widths[i];
            int tab_right = tab_x + tw;
            int tab_bottom = pane_top + 3;  // selected extends 3px below pane_top

            _draw_single_tab_north(dl, tab_x, top, tab_right, tab_bottom,
                                    true, active, is_small);
        }
        tab_x += tab_widths[i];
    }
}

static const int TAB_LABEL_HPAD = 12;
static const int TAB_MIN_WIDTH  = 40;

extern "C" void platinum_draw_tabs_labeled(ImDrawList* dl,
                                            int left, int top, int right, int bottom,
                                            const char* const* labels, int num_tabs,
                                            int selected, bool active, bool is_small) {
    if (num_tabs <= 0 || labels == nullptr) return;
    if (num_tabs > 16) num_tabs = 16;

    int tab_area_width = (right - left) - TAB_H_INSET * 2;
    int natural[16];
    int total_natural = 0;
    for (int i = 0; i < num_tabs; i++) {
        ImVec2 sz = ImGui::CalcTextSize(labels[i] ? labels[i] : "");
        int w = (int)sz.x + TAB_LABEL_HPAD * 2;
        if (w < TAB_MIN_WIDTH) w = TAB_MIN_WIDTH;
        natural[i] = w;
        total_natural += w;
    }

    int widths[16];
    if (total_natural <= tab_area_width) {
        int extra = tab_area_width - total_natural;
        int per = extra / num_tabs;
        int rem = extra - per * num_tabs;
        for (int i = 0; i < num_tabs; i++) widths[i] = natural[i] + per;
        widths[num_tabs - 1] += rem;
    } else {
        for (int i = 0; i < num_tabs; i++) {
            widths[i] = (int)(natural[i] * (float)tab_area_width / (float)total_natural);
            if (widths[i] < TAB_MIN_WIDTH) widths[i] = TAB_MIN_WIDTH;
        }
        int used = 0;
        for (int i = 0; i < num_tabs - 1; i++) used += widths[i];
        widths[num_tabs - 1] = tab_area_width - used;
    }

    platinum_draw_tabs(dl, left, top, right, bottom, num_tabs, selected, active, is_small, widths);

    int pane_offset = is_small ? SMALL_PANE_OFFSET : LARGE_PANE_OFFSET;
    ImU32 text_col = active
        ? cdef_u32(IM_COL32(0x00, 0x00, 0x00, 255), IM_COL32(0xEC, 0xEC, 0xF2, 255))
        : cdef_u32(IM_COL32(0x88, 0x88, 0x88, 255), IM_COL32(0x78, 0x78, 0x82, 255));
    int tab_x = left + TAB_H_INSET;
    for (int i = 0; i < num_tabs; i++) {
        const char* label = labels[i] ? labels[i] : "";
        ImVec2 sz = ImGui::CalcTextSize(label);
        float tx = floorf((float)tab_x + ((float)widths[i] - sz.x) * 0.5f + 0.5f);
        float ty = floorf((float)top + 3.0f + ((float)(pane_offset - 3) - sz.y) * 0.5f + 0.5f);
        dl->AddText(ImVec2(tx, ty), text_col, label);
        tab_x += widths[i];
    }
}

extern "C" void platinum_draw_group_box_titled(ImDrawList* dl,
                                                int left, int top, int right, int bottom,
                                                bool active, int variant, const char* title) {
    if (title == nullptr || title[0] == '\0') {
        platinum_draw_group_box(dl, left, top, right, bottom, active, variant, 0, 0);
        return;
    }
    ImVec2 sz = ImGui::CalcTextSize(title);
    int title_x = left + 10;
    int gap_start = title_x - 3;
    int gap_end = title_x + (int)sz.x + 3;
    platinum_draw_group_box(dl, left, top, right, bottom, active, variant, gap_start, gap_end);
    ImU32 col = active
        ? cdef_u32(IM_COL32(0x00, 0x00, 0x00, 255), IM_COL32(0xEC, 0xEC, 0xF2, 255))
        : cdef_u32(IM_COL32(0x88, 0x88, 0x88, 255), IM_COL32(0x78, 0x78, 0x82, 255));
    dl->AddText(ImVec2((float)title_x, (float)top - sz.y * 0.5f), col, title);
}

extern "C" void platinum_draw_scrollbar_value(ImDrawList* dl,
                                               int left, int top, int right, int bottom,
                                               int axis, float value, float min_val, float max_val,
                                               bool active, bool thumb_held, int arrow_pressed) {
    if (!active) {
        platinum_draw_scrollbar(dl, left, top, right, bottom, axis, 0.0f, 0.0f,
                                false, false, 0, false);
        return;
    }
    int track = (axis == 0) ? (bottom - top - ARROW_SIZE * 2)
                            : (right - left - ARROW_SIZE * 2);
    int thumb = track / 4;
    if (thumb < MIN_THUMB_SIZE) thumb = MIN_THUMB_SIZE;
    if (thumb > track) thumb = track;
    float range = max_val - min_val;
    float t = (range > 0.0f) ? (value - min_val) / range : 0.0f;
    if (t < 0.0f) t = 0.0f;
    if (t > 1.0f) t = 1.0f;
    float pos = t * (float)(track - thumb);
    float grab_min = (track > 0) ? pos / (float)track : 0.0f;
    float grab_max = (track > 0) ? (pos + (float)thumb) / (float)track : 1.0f;
    platinum_draw_scrollbar(dl, left, top, right, bottom, axis, grab_min, grab_max,
                            true, thumb_held, arrow_pressed, true);
}

// CDEF 6 — Little arrows (procedural fallback from cdef6_little_arrows.py)
extern "C" void platinum_draw_little_arrows(ImDrawList* dl,
                                             int left, int top, int right, int bottom,
                                             bool active, int pressed_part) {
    int mid_y = top + (bottom - top) / 2;
    const bool dark = PlatinumIsDarkMode();
    ImU32 border = active
        ? (dark ? IM_COL32(0x08, 0x08, 0x0A, 255) : IM_COL32(0x00, 0x00, 0x00, 255))
        : (dark ? IM_COL32(0x48, 0x48, 0x52, 255) : IM_COL32(0x88, 0x88, 0x88, 255));
    ImU32 fill_normal  = dark ? IM_COL32(0x3C, 0x3C, 0x44, 255) : IM_COL32(0xDD, 0xDD, 0xDD, 255);
    ImU32 fill_pressed = dark ? IM_COL32(0x22, 0x22, 0x28, 255) : IM_COL32(0x99, 0x99, 0x99, 255);
    ImU32 arrow = active
        ? (dark ? IM_COL32(0xEC, 0xEC, 0xF2, 255) : IM_COL32(0x00, 0x00, 0x00, 255))
        : (dark ? IM_COL32(0x74, 0x74, 0x7E, 255) : IM_COL32(0x88, 0x88, 0x88, 255));
    ImU32 shadow = dark ? IM_COL32(0x22, 0x22, 0x28, 255) : IM_COL32(0xAA, 0xAA, 0xAA, 255);

    draw_filled_rect(dl, left, top, right - 1, mid_y, (pressed_part == 1) ? fill_pressed : fill_normal);
    draw_outline_rect(dl, left, top, right - 1, mid_y, border);
    draw_filled_rect(dl, left, mid_y, right - 1, bottom - 1, (pressed_part == 2) ? fill_pressed : fill_normal);
    draw_outline_rect(dl, left, mid_y, right - 1, bottom - 1, border);

    draw_vline(dl, right - 2, top + 1, bottom - 2, shadow);
    draw_hline(dl, left + 1, right - 2, mid_y - 1, shadow);
    draw_hline(dl, left + 1, right - 2, bottom - 2, shadow);

    int cx = (left + right) / 2;
    int up_cy = top + (mid_y - top) / 2;
    for (int i = 0; i < 4; i++)
        draw_hline(dl, cx - i, cx + i, up_cy + i, arrow);
    int down_cy = mid_y + (bottom - mid_y) / 2;
    for (int i = 0; i < 4; i++)
        draw_hline(dl, cx - i, cx + i, down_cy - i, arrow);
}

// CDEF 7 — Chasing arrows (procedural 8-frame spinner; cdef_7.bin not bundled)
static const uint8_t CHASING_FRAMES[8][32] = {
    {0x00,0x00,0x0F,0xF0,0x1F,0xF8,0x2C,0x38,0x7F,0xFC,0x7C,0x2C,0x68,0x00,0x68,0x00,0xA8,0x1E,0x00,0x16,0x34,0x3E,0x3F,0xFE,0x1C,0x34,0x1F,0xF8,0x0F,0xF0,0x00,0x00},
    {0x00,0x00,0x0F,0xF0,0x1F,0xF8,0x1C,0x34,0x0F,0xFE,0x24,0x3F,0x60,0x16,0x70,0x1E,0x78,0x0E,0x68,0x06,0xFC,0x24,0x7F,0xF0,0x2C,0x38,0x1F,0xF8,0x0F,0xF0,0x00,0x00},
    {0x01,0x00,0x00,0xF0,0x0D,0xF8,0x3C,0x34,0x79,0xFE,0x7C,0x3E,0x68,0x16,0x68,0x16,0x68,0x16,0x68,0x16,0x7C,0x3E,0x7F,0x1E,0x2C,0xBC,0x1F,0xB0,0x0F,0x80,0x00,0x00},
    {0x04,0x00,0x0F,0xC0,0x1F,0xE0,0x2D,0x8C,0x7F,0x1E,0x7C,0x3E,0x68,0x16,0x68,0x16,0x68,0x16,0x68,0x16,0x7C,0x3E,0x78,0xFE,0x31,0xB4,0x07,0xF8,0x03,0xF0,0x00,0x20},
    {0x00,0x00,0x0F,0xF0,0x1F,0xF8,0x2C,0x38,0x7F,0xFC,0x7C,0x2C,0x68,0x00,0x68,0x0E,0xA8,0x16,0x00,0x16,0x34,0x3E,0x3F,0xFE,0x1C,0x34,0x1F,0xF8,0x0F,0xF0,0x00,0x00},
    {0x00,0x00,0x0F,0xF0,0x1F,0xF8,0x1C,0x34,0x0F,0xFE,0x24,0x3F,0x60,0x16,0x70,0x1E,0x78,0x0E,0x68,0x06,0xFC,0x24,0x7F,0xF0,0x2C,0x38,0x1F,0xF8,0x0F,0xF0,0x00,0x00},
    {0x01,0x00,0x00,0xF0,0x0D,0xF8,0x3C,0x34,0x79,0xFE,0x7C,0x3E,0x68,0x16,0x68,0x16,0x68,0x16,0x68,0x16,0x7C,0x3E,0x7F,0x1E,0x2C,0xBC,0x1F,0xB0,0x0F,0x80,0x00,0x00},
    {0x04,0x00,0x0F,0xC0,0x1F,0xE0,0x2D,0x8C,0x7F,0x1E,0x7C,0x3E,0x68,0x16,0x68,0x16,0x68,0x16,0x68,0x16,0x7C,0x3E,0x78,0xFE,0x31,0xB4,0x07,0xF8,0x03,0xF0,0x00,0x20},
};

extern "C" void platinum_draw_chasing_arrows(ImDrawList* dl,
                                              int left, int top, int right, int bottom,
                                              int frame, bool active) {
    ImU32 col = active
        ? cdef_u32(IM_COL32(0x00, 0x00, 0x00, 255), IM_COL32(0xE6, 0xE6, 0xEE, 255))
        : cdef_u32(IM_COL32(0x88, 0x88, 0x88, 255), IM_COL32(0x6E, 0x6E, 0x78, 255));
    const uint8_t* bits = CHASING_FRAMES[frame & 7];
    int cx = (left + right - 16) / 2;
    int cy = (top + bottom - 16) / 2;
    for (int row = 0; row < 16; row++) {
        uint16_t word = (uint16_t)((bits[row * 2] << 8) | bits[row * 2 + 1]);
        for (int col_i = 0; col_i < 16; col_i++) {
            if (word & (0x8000 >> col_i))
                draw_point(dl, cx + col_i, cy + row, col);
        }
    }
}

// CDEF 12 — Popup arrow (procedural fallback from cdef12_popup_arrow.py)
extern "C" void platinum_draw_popup_arrow(ImDrawList* dl,
                                           int left, int top, int right, int bottom,
                                           int direction, bool small, bool active, bool pressed) {
    ImU32 color;
    if (!active) color = cdef_u32(IM_COL32(0x77, 0x77, 0x77, 255), IM_COL32(0x74, 0x74, 0x7E, 255));
    else if (pressed) color = IM_COL32(0xFF, 0xFF, 0xFF, 255);
    else color = cdef_u32(IM_COL32(0x00, 0x00, 0x00, 255), IM_COL32(0xEC, 0xEC, 0xF2, 255));

    int cx = (left + right) / 2;
    int cy = (top + bottom) / 2;
    // Classic Mac OS 9 CDEF 12 45-degree pixel-art triangle:
    //   small:    7x4 (rows: 7, 5, 3, 1 px) — matches AppleShare IP toolbar popup arrows
    //   standard: 9x5 (rows: 9, 7, 5, 3, 1 px) — matches Finder sort / standard popup arrows
    const int max_span = small ? 3 : 4;
    const int thickness = max_span + 1;

    if (direction == 3) { // SOUTH (pointing down)
        int top_y = cy - thickness / 2;
        for (int row = 0; row <= max_span; row++) {
            int span = max_span - row;
            draw_hline(dl, cx - span, cx + span, top_y + row, color);
        }
    } else if (direction == 2) { // NORTH (pointing up)
        int bot_y = cy + thickness / 2;
        for (int row = 0; row <= max_span; row++) {
            int span = max_span - row;
            draw_hline(dl, cx - span, cx + span, bot_y - row, color);
        }
    } else if (direction == 0) { // EAST (pointing right)
        int left_x = cx - thickness / 2;
        for (int col = 0; col <= max_span; col++) {
            int span = max_span - col;
            draw_vline(dl, left_x + col, cy - span, cy + span, color);
        }
    } else { // WEST (pointing left)
        int right_x = cx + thickness / 2;
        for (int col = 0; col <= max_span; col++) {
            int span = max_span - col;
            draw_vline(dl, right_x - col, cy - span, cy + span, color);
        }
    }
}

extern "C" void platinum_draw_list_box_frame(ImDrawList* dl,
                                              int left, int top, int right, int bottom,
                                              bool active, bool focused) {
    platinum_draw_edit_text_frame(dl, left, top, right, bottom, active, focused);
}

extern "C" void platinum_draw_picture_frame(ImDrawList* dl,
                                             int left, int top, int right, int bottom) {
    draw_filled_rect(dl, left, top, right - 1, bottom - 1,
                     cdef_u32(IM_COL32(0xFF, 0xFF, 0xFF, 255), IM_COL32(0x1B, 0x1B, 0x1F, 255)));
}

extern "C" void platinum_draw_icon_frame(ImDrawList* dl,
                                          int left, int top, int right, int bottom) {
    draw_filled_rect(dl, left, top, right - 1, bottom - 1,
                     cdef_u32(IM_COL32(0xFF, 0xFF, 0xFF, 255), IM_COL32(0x1B, 0x1B, 0x1F, 255)));
}
