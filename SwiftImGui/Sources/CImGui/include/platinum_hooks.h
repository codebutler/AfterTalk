#ifndef PLATINUM_HOOKS_H
#define PLATINUM_HOOKS_H

#include "imgui.h"
#include "imgui_internal.h"
#include <stdint.h>

// Shared Mac OS 9 Platinum WDEF 64 constants (state 0 grayscale window chrome)
static const ImU32 PLATINUM_BLACK         = IM_COL32(0x00, 0x00, 0x00, 0xFF);
static const ImU32 PLATINUM_WHITE         = IM_COL32(0xFF, 0xFF, 0xFF, 0xFF);
static const ImU32 PLATINUM_FRAME_FILL    = IM_COL32(0xCC, 0xCC, 0xCC, 0xFF);
static const ImU32 PLATINUM_HIGHLIGHT     = IM_COL32(0xFF, 0xFF, 0xFF, 0xFF);
static const ImU32 PLATINUM_SHADOW        = IM_COL32(0x99, 0x99, 0x99, 0xFF);
static const ImU32 PLATINUM_STRIPE_LIGHT  = IM_COL32(0xFF, 0xFF, 0xFF, 0xFF);
static const ImU32 PLATINUM_STRIPE_DARK   = IM_COL32(0x77, 0x77, 0x77, 0xFF);
static const ImU32 PLATINUM_TEXT_SHADOW   = IM_COL32(0xEE, 0xEE, 0xEE, 0xFF);
static const ImU32 PLATINUM_INACTIVE_GRAY = IM_COL32(0xDD, 0xDD, 0xDD, 0xFF);
static const ImU32 PLATINUM_INACTIVE_DARK = IM_COL32(0x99, 0x99, 0x99, 0xFF);
static const ImU32 PLATINUM_TERMINATOR    = IM_COL32(0xAA, 0xAA, 0xAA, 0xFF);

static const float PLATINUM_TITLEBAR_HEIGHT = 19.0f;
static const int   PLATINUM_STRIPE_COUNT    = 6;
static const float PLATINUM_WIDGET_SIZE     = 13.0f;

// WDEF 64 outer frame / MDEF 0 popup / child border renderer hook called from ImGui::RenderWindowOuterBorders.
// Returns true if Platinum handled border rendering, false to fall through to default ImGui border rendering.
bool PlatinumRenderWindowOuterBorders(ImGuiWindow* window);

// WDEF 64 diagonal grow-box corner renderer (used by full-bleed resizable children such as Finder Icon View).
void PlatinumRenderGrowBoxCorner(ImDrawList* dl, float sep_x, float sep_y, float cb_right, float cb_bottom, bool is_active);

// Consumes and resets the one-shot Platinum default-button flag set by PlatinumSetNextButtonDefault().
bool PlatinumConsumeNextButtonDefault(void);

#endif /* PLATINUM_HOOKS_H */
