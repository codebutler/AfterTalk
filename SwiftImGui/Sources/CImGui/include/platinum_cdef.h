// platinum_cdef.h
// Mac OS 9 Platinum CDEF control renderer declarations.
// Direct port from Python CDEF renderers.

#pragma once
#include "imgui.h"
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// CDEF 23 — Push Button
void platinum_draw_push_button(ImDrawList* dl, int left, int top, int right, int bottom,
                                bool active, bool pressed, bool is_default);

// CDEF 9 — Separator
void platinum_draw_separator(ImDrawList* dl, int left, int top, int right, int bottom,
                              bool active);

// CDEF 17 — Edit Text Frame
void platinum_draw_edit_text_frame(ImDrawList* dl, int left, int top, int right, int bottom,
                                    bool active, bool focused);

// CDEF 5 — Progress Bar
void platinum_draw_progress_bar(ImDrawList* dl, int left, int top, int right, int bottom,
                                 int value, int max_value, int min_value,
                                 bool indeterminate, bool active, int frame);

// CDEF 25 — Popup Button
void platinum_draw_popup_button(ImDrawList* dl, int left, int top, int right, int bottom,
                                 bool active, bool pressed);

// CDEF 10 — Group Box
void platinum_draw_group_box(ImDrawList* dl, int left, int top, int right, int bottom,
                              bool active, int variant, int title_gap_start, int title_gap_end);

// CDEF 14 — Placard
void platinum_draw_placard(ImDrawList* dl, int left, int top, int right, int bottom,
                            bool active);

// CDEF 21 — Window Header
void platinum_draw_window_header(ImDrawList* dl, int left, int top, int right, int bottom,
                                  bool active, int variant);

// CDEF 11 — Image Well
void platinum_draw_image_well(ImDrawList* dl, int left, int top, int right, int bottom,
                               bool active, bool fill_center);

// CDEF 2 — Bevel Button
void platinum_draw_bevel_button(ImDrawList* dl, int left, int top, int right, int bottom,
                                 bool active, bool pressed, bool toggled, int variant);

// CDEF 24 — Scrollbar
void platinum_draw_scrollbar(ImDrawList* dl, int left, int top, int right, int bottom,
                              int axis, float grab_min, float grab_max,
                              bool active, bool thumb_held, int arrow_pressed,
                              bool window_focused);

// CDEF 4 — Disclosure Triangle (placeholder — P3)
void platinum_draw_disclosure_triangle(ImDrawList* dl, int left, int top, int right, int bottom,
                                        bool open, bool active, bool pressed);

// CDEF 3 — Slider (placeholder — P3)
void platinum_draw_slider(ImDrawList* dl, int left, int top, int right, int bottom,
                           float value, bool active, bool pressed, bool horizontal, int num_ticks);

// CDEF 8 — Tab Pane & Tabs
void platinum_draw_tab_pane(ImDrawList* dl, int left, int top, int right, int bottom, bool active);
void platinum_draw_tabs(ImDrawList* dl, int left, int top, int right, int bottom,
                        int num_tabs, int selected, bool active,
                        bool is_small, const int* tab_widths);

#ifdef __cplusplus
}
#endif
