#ifndef PLATINUM_HOOKS_H
#define PLATINUM_HOOKS_H

#include "imgui.h"
#include "imgui_internal.h"
#include <stdint.h>

// Shared Mac OS 9 Platinum WDEF 64 chrome palette (supports Light & Dark Platinum modes)
struct PlatinumChromePalette {
    ImU32 black;
    ImU32 white;
    ImU32 frame_fill;
    ImU32 highlight;
    ImU32 shadow;
    ImU32 stripe_light;
    ImU32 stripe_dark;
    ImU32 title_text;
    ImU32 text_shadow;
    ImU32 inactive_gray;
    ImU32 inactive_dark;
    ImU32 inactive_border;
    ImU32 inactive_title;
    ImU32 terminator;
    ImU32 mdef_hi;
    ImU32 mdef_sh;
    ImU32 inactive_sel_bg;
    ImU32 inactive_sel_text;
};

const PlatinumChromePalette& PlatinumChrome(void);

#define PLATINUM_BLACK         (PlatinumChrome().black)
#define PLATINUM_WHITE         (PlatinumChrome().white)
#define PLATINUM_FRAME_FILL    (PlatinumChrome().frame_fill)
#define PLATINUM_HIGHLIGHT     (PlatinumChrome().highlight)
#define PLATINUM_SHADOW        (PlatinumChrome().shadow)
#define PLATINUM_STRIPE_LIGHT  (PlatinumChrome().stripe_light)
#define PLATINUM_STRIPE_DARK   (PlatinumChrome().stripe_dark)
#define PLATINUM_TITLE_TEXT    (PlatinumChrome().title_text)
#define PLATINUM_TEXT_SHADOW   (PlatinumChrome().text_shadow)
#define PLATINUM_INACTIVE_GRAY (PlatinumChrome().inactive_gray)
#define PLATINUM_INACTIVE_DARK (PlatinumChrome().inactive_dark)
#define PLATINUM_TERMINATOR    (PlatinumChrome().terminator)

static const float PLATINUM_TITLEBAR_HEIGHT = 19.0f;
static const int   PLATINUM_STRIPE_COUNT    = 6;
static const float PLATINUM_WIDGET_SIZE     = 13.0f;

// WDEF 64 outer frame / MDEF 0 popup / child border renderer hook called from ImGui::RenderWindowOuterBorders.
// Returns true if Platinum handled border rendering, false to fall through to default ImGui border rendering.
bool PlatinumRenderWindowOuterBorders(ImGuiWindow* window);

// WDEF 64 diagonal grow-box corner renderer (used by full-bleed resizable children such as Finder Icon View).
void PlatinumRenderGrowBoxCorner(ImDrawList* dl, float sep_x, float sep_y, float cb_right, float cb_bottom, bool is_active);

// Classic Mac OS 8/9 Appearance Manager 2px keyboard focus ring renderer hook called from ImGui::RenderNavCursor.
void PlatinumRenderNavCursor(ImGuiWindow* window, const ImRect& bb, ImGuiID id, ImGuiNavRenderCursorFlags flags);

// Consumes and resets the one-shot Platinum default-button flag set by PlatinumSetNextButtonDefault().
bool PlatinumConsumeNextButtonDefault(void);

// Consumes and resets the one-shot Platinum zoom-box flag set by PlatinumSetNextWindowHasZoomButton().
bool PlatinumConsumeNextWindowHasZoomButton(void);

// Records that the current window's WDEF 64 Zoom Box was clicked during RenderWindowTitleBarContents().
void PlatinumMarkWindowZoomClicked(void);

// Platinum widget rendering & behavior hooks called from vendored imgui.cpp / imgui_widgets.cpp
void PlatinumRenderCloseButton(ImGuiWindow* window, const ImRect& bb, ImGuiID id, bool depressed);
void PlatinumRenderCollapseButton(ImGuiWindow* window, const ImRect& bb, ImGuiID id, bool depressed);
void PlatinumRenderZoomButton(ImGuiWindow* window, const ImRect& bb, ImGuiID id, bool depressed);
bool PlatinumZoomButton(ImGuiWindow* window, ImGuiID id, const ImVec2& pos);
void PlatinumRenderPushButton(ImGuiWindow* window, const ImRect& bb, const char* label, const ImVec2& label_size, bool hovered, bool held, bool is_default_btn);

void PlatinumScrollbarAdjustTrack(ImRect& bb, ImGuiAxis axis);
void PlatinumScrollbarBeginArrowCheck(ImGuiAxis axis, const ImRect& bb_frame, bool held, bool& out_arrow_held, bool& out_started_on_arrow, int& out_arrow_dir);
void PlatinumScrollbarApplyArrowScroll(bool arrow_held, int arrow_dir, bool allow_interaction, float grab_h_norm, ImS64* p_scroll_v, ImS64 scroll_max, float scrollbar_size_v, float grab_h_pixels, float& scroll_ratio, float& grab_v_norm);
void PlatinumRenderScrollbar(ImGuiWindow* window, ImGuiAxis axis, const ImRect& bb, const ImRect& bb_frame, const ImRect& grab_rect, float grab_h_norm, bool held, int arrow_pressed);

void PlatinumRenderCheckbox(ImGuiWindow* window, const ImRect& check_bb, float square_sz, const char* label, const ImVec2& label_size, bool checked, bool mixed_value);
void PlatinumRenderRadioButton(ImGuiWindow* window, const ImRect& check_bb, float square_sz, const char* label, const ImVec2& label_size, bool active);
void PlatinumRenderProgressBar(ImGuiWindow* window, const ImRect& bb, float fraction, bool is_indeterminate, const char* overlay);
void PlatinumRenderMenuSeparator(ImGuiWindow* window);
void PlatinumRenderSeparator(ImGuiWindow* window, const ImRect& bb);
void PlatinumRenderComboButton(ImGuiWindow* window, const ImRect& bb, float value_x2, const char* label, const ImVec2& label_size, const char* preview_value, ImGuiComboFlags flags, bool popup_open);
void PlatinumPushComboPopupStyle(void);
void PlatinumPopComboPopupStyle(void);
void PlatinumRenderSlider(ImGuiWindow* window, const ImRect& frame_bb, const ImRect& grab_bb, bool is_active_id, bool horizontal);
void PlatinumRenderDisclosureTriangle(ImGuiWindow* window, const ImVec2& pos, float size, bool is_open, bool depressed);
void PlatinumRenderMultilineEditFrame(ImGuiWindow* window, const ImRect& frame_bb, ImGuiID id);
void PlatinumRenderSelectableText(ImGuiWindow* window, const ImVec2& pos, const ImVec2& size, const ImRect& bb, const char* label, const char* label_end, const ImVec2& label_size, bool is_platinum_combo_item, bool selected, bool show_highlight_text, bool disabled, bool sel_win_active);

#endif /* PLATINUM_HOOKS_H */
