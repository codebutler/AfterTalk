// platinum_quickdraw.h
// Port of the 1984 Macintosh QuickDraw source code to C.
//
// Ported from the 68k assembly via the Python port at
// /Users/eric/Sources/Appearance/quickdraw.py
//
// Source assembly files: GrafTypes.a, Rects.a, Lines.a, DrawArc.a,
//                        RRects.a, Ovals.a, DrawLine.a, Util.a
//
// This renders to an ImGui ImDrawList instead of a pixel buffer.
// All coordinates and algorithms are identical to the original.

#pragma once

#include "imgui.h"
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// ===========================================================================
// Transfer modes — GrafTypes.a lines 25-40
// ===========================================================================
#define QD_SRC_COPY      0
#define QD_SRC_OR        1
#define QD_SRC_XOR       2
#define QD_SRC_BIC       3
#define QD_NOT_SRC_COPY  4
#define QD_NOT_SRC_OR    5
#define QD_NOT_SRC_XOR   6
#define QD_NOT_SRC_BIC   7
#define QD_PAT_COPY      8
#define QD_PAT_OR        9
#define QD_PAT_XOR      10
#define QD_PAT_BIC      11
#define QD_NOT_PAT_COPY 12
#define QD_NOT_PAT_OR   13
#define QD_NOT_PAT_XOR  14
#define QD_NOT_PAT_BIC  15

// ===========================================================================
// Verbs — GrafTypes.a lines 14-18
// ===========================================================================
#define QD_FRAME   0
#define QD_PAINT   1
#define QD_ERASE   2
#define QD_INVERT  3
#define QD_FILL    4

// ===========================================================================
// Pattern — GrafTypes.a line 164
// ===========================================================================
typedef struct {
    uint8_t data[8];  // 8 bytes, each = one row of 8 pixels, MSB-first
} QDPattern;

extern const QDPattern QD_PAT_BLACK;   // all 0xFF
extern const QDPattern QD_PAT_WHITE;   // all 0x00
extern const QDPattern QD_PAT_GRAY;    // aa 55 aa 55 ...
extern const QDPattern QD_PAT_LT_GRAY; // 88 22 88 22 ...
extern const QDPattern QD_PAT_DK_GRAY; // 77 dd 77 dd ...

// ===========================================================================
// Rect — (left, top, right, bottom)
// ===========================================================================
typedef struct {
    int16_t left, top, right, bottom;
} QDRect;

static inline QDRect qd_set_rect(int16_t l, int16_t t, int16_t r, int16_t b) {
    QDRect rc = {l, t, r, b};
    return rc;
}

static inline QDRect qd_inset_rect(QDRect r, int16_t dh, int16_t dv) {
    QDRect rc = {(int16_t)(r.left+dh), (int16_t)(r.top+dv),
                 (int16_t)(r.right-dh), (int16_t)(r.bottom-dv)};
    return rc;
}

static inline QDRect qd_offset_rect(QDRect r, int16_t dh, int16_t dv) {
    QDRect rc = {(int16_t)(r.left+dh), (int16_t)(r.top+dv),
                 (int16_t)(r.right+dh), (int16_t)(r.bottom+dv)};
    return rc;
}

static inline bool qd_empty_rect(QDRect r) {
    return r.top >= r.bottom || r.left >= r.right;
}

// ===========================================================================
// Color — RGB as (r, g, b) bytes
// ===========================================================================
typedef struct {
    uint8_t r, g, b;
} QDColor;

static inline QDColor qd_rgb(uint8_t r, uint8_t g, uint8_t b) {
    QDColor c = {r, g, b};
    return c;
}

static inline ImU32 qd_color_to_imu32(QDColor c) {
    return IM_COL32(c.r, c.g, c.b, 255);
}

// ===========================================================================
// OvalState — DrawArc.a lines 14-24
// ===========================================================================
typedef struct {
    int16_t  oval_top;
    int16_t  oval_bot;
    int16_t  oval_y;
    int32_t  rsq_y_sq;
    int64_t  square;    // 64-bit as in original (D2:D3)
    int64_t  odd_num;   // 64-bit (D4:D5)
    int64_t  odd_bump;  // 64-bit (D6:D7)
    int32_t  left_edge; // 16.16 fixed point
    int32_t  right_edge;// 16.16 fixed point
    int32_t  one_half;  // 16.16 = 0x00008000
} QDOvalState;

// ===========================================================================
// GrafPort — GrafTypes.a lines 157-186
// Renders to an ImDrawList instead of a pixel buffer.
// ===========================================================================
typedef struct {
    ImDrawList* draw_list;  // target for rendering

    // Pen state — GrafTypes.a lines 166-170
    int16_t  pn_loc_h, pn_loc_v;  // pnLoc
    int16_t  pn_size_w, pn_size_h; // pnSize
    int      pn_mode;              // pnMode (transfer mode)
    QDPattern pn_pat;              // pnPat
    int      pn_vis;               // pnVis (0 = visible)

    // Background — GrafTypes.a line 164
    QDPattern bk_pat;

    // Fill — GrafTypes.a line 165
    QDPattern fill_pat;

    // Colors — GrafTypes.a lines 176-178
    QDColor  fg_color;
    QDColor  bk_color;
} QDGrafPort;

// ===========================================================================
// API
// ===========================================================================

// Initialize a GrafPort that renders to an ImDrawList
void qd_init_port(QDGrafPort* port, ImDrawList* draw_list);

// Color setting
void qd_fore_color(QDGrafPort* port, QDColor color);
void qd_back_color(QDGrafPort* port, QDColor color);

// Pen operations
void qd_move_to(QDGrafPort* port, int16_t h, int16_t v);
void qd_move(QDGrafPort* port, int16_t dh, int16_t dv);
void qd_line_to(QDGrafPort* port, int16_t h, int16_t v);
void qd_line(QDGrafPort* port, int16_t dh, int16_t dv);
void qd_pen_size(QDGrafPort* port, int16_t w, int16_t h);
void qd_pen_mode(QDGrafPort* port, int mode);
void qd_pen_pat(QDGrafPort* port, QDPattern pat);
void qd_pen_normal(QDGrafPort* port);

// Rectangle operations
void qd_frame_rect(QDGrafPort* port, QDRect rect);
void qd_paint_rect(QDGrafPort* port, QDRect rect);
void qd_erase_rect(QDGrafPort* port, QDRect rect);
void qd_invert_rect(QDGrafPort* port, QDRect rect);

// RoundRect operations
void qd_frame_round_rect(QDGrafPort* port, QDRect rect, int16_t ov_wd, int16_t ov_ht);
void qd_erase_round_rect(QDGrafPort* port, QDRect rect, int16_t ov_wd, int16_t ov_ht);
void qd_paint_round_rect(QDGrafPort* port, QDRect rect, int16_t ov_wd, int16_t ov_ht);

// Oval operations
void qd_frame_oval(QDGrafPort* port, QDRect rect);
void qd_erase_oval(QDGrafPort* port, QDRect rect);
void qd_paint_oval(QDGrafPort* port, QDRect rect);

// Single pixel
void qd_draw_point(QDGrafPort* port, int16_t x, int16_t y, QDColor color);

#ifdef __cplusplus
}
#endif
