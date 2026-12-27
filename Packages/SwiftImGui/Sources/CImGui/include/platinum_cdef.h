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

// Appearance Manager — Platinum List View / Data Browser column header cell
void platinum_draw_list_header_cell(ImDrawList* dl, int left, int top, int right, int bottom,
                                    bool active, bool sorted, bool pressed,
                                    bool draw_top_border, bool draw_left_border, bool draw_right_border);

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

// CDEF 8 — Tabs with centered labels (widths computed from text)
void platinum_draw_tabs_labeled(ImDrawList* dl, int left, int top, int right, int bottom,
                                 const char* const* labels, int num_tabs, int selected,
                                 bool active, bool is_small);

// CDEF 10 — Group box with title gap + title text
void platinum_draw_group_box_titled(ImDrawList* dl, int left, int top, int right, int bottom,
                                     bool active, int variant, const char* title);

// CDEF 24 — Scrollbar from value/min/max (appearance-compatible thumb size)
void platinum_draw_scrollbar_value(ImDrawList* dl, int left, int top, int right, int bottom,
                                    int axis, float value, float min_val, float max_val,
                                    bool active, bool thumb_held, int arrow_pressed);

// CDEF 6 — Little arrows (stepper)
void platinum_draw_little_arrows(ImDrawList* dl, int left, int top, int right, int bottom,
                                  bool active, int pressed_part); // 0=none, 1=up, 2=down

// CDEF 7 — Chasing arrows
void platinum_draw_chasing_arrows(ImDrawList* dl, int left, int top, int right, int bottom,
                                   int frame, bool active);

// CDEF 12 — Popup arrow (direction: 0=E, 1=W, 2=N, 3=S)
void platinum_draw_popup_arrow(ImDrawList* dl, int left, int top, int right, int bottom,
                                int direction, bool small, bool active, bool pressed);

// CDEF 22 — List box frame (same bevel as CDEF 17)
void platinum_draw_list_box_frame(ImDrawList* dl, int left, int top, int right, int bottom,
                                   bool active, bool focused);

// CDEF 19 — Picture (EraseRect only)
void platinum_draw_picture_frame(ImDrawList* dl, int left, int top, int right, int bottom);

// CDEF 20 — Icon (EraseRect only)
void platinum_draw_icon_frame(ImDrawList* dl, int left, int top, int right, int bottom);

#ifdef __cplusplus
}
#endif
