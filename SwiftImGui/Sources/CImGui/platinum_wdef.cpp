// platinum_wdef.cpp
// CImGui
//
// Mac OS 9 Platinum WDEF 64 window frame & global theme state implementation.
// Extracted out of vendored imgui.cpp so upstream Dear ImGui upgrades stay surgical.

#include "include/platinum_hooks.h"
#include "include/CImGui.h"
#include <stdlib.h>

// Exported scheme color storage (read by CDEF renderers)
extern "C" uint8_t platinum_scheme_c0[3] = {0xCC, 0xCC, 0xCC};
extern "C" uint8_t platinum_scheme_c1[3] = {0xEE, 0xEE, 0xEE};
extern "C" uint8_t platinum_scheme_c2[3] = {0xAA, 0xAA, 0xAA};
extern "C" uint8_t platinum_scheme_c3[3] = {0x77, 0x77, 0x77};
extern "C" uint8_t platinum_scheme_c4[3] = {0x55, 0x55, 0x55};

static bool g_platinum_next_button_default = false;
static uint32_t g_platinum_scheme_generation = 1;

extern "C" void CImGui_UpdateSharedFontAtlasNewFrame(ImFontAtlas* atlas, int frameCount, bool rendererHasTextures)
{
    if (!atlas) return;
    ImFontAtlasUpdateNewFrame(atlas, frameCount, rendererHasTextures);
}

extern "C" uint32_t CImGui_GetPlatinumSchemeGeneration(void)
{
    return g_platinum_scheme_generation;
}

extern "C" void CImGui_ApplyCurrentPlatinumColorScheme(void)
{
    if (!GImGui) return;
    ImGuiStyle& style = ImGui::GetStyle();
    style.Colors[ImGuiCol_WindowBg]         = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);
    style.Colors[ImGuiCol_TitleBg]          = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);
    style.Colors[ImGuiCol_TitleBgActive]    = ImVec4(0.80f, 0.80f, 0.80f, 1.0f);
    style.Colors[ImGuiCol_TitleBgCollapsed] = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);

    float s4r = platinum_scheme_c4[0] / 255.0f, s4g = platinum_scheme_c4[1] / 255.0f, s4b = platinum_scheme_c4[2] / 255.0f;
    float s3r = platinum_scheme_c3[0] / 255.0f, s3g = platinum_scheme_c3[1] / 255.0f, s3b = platinum_scheme_c3[2] / 255.0f;
    float s1r = platinum_scheme_c1[0] / 255.0f, s1g = platinum_scheme_c1[1] / 255.0f, s1b = platinum_scheme_c1[2] / 255.0f;
    style.Colors[ImGuiCol_Header]         = ImVec4(s4r, s4g, s4b, 1.0f);
    style.Colors[ImGuiCol_HeaderHovered]  = ImVec4(s3r, s3g, s3b, 1.0f);
    style.Colors[ImGuiCol_HeaderActive]   = ImVec4(s4r, s4g, s4b, 1.0f);
    style.Colors[ImGuiCol_TextSelectedBg] = ImVec4(s1r, s1g, s1b, 0.85f);
    style.Colors[ImGuiCol_DragDropTarget] = ImVec4(s4r, s4g, s4b, 0.85f);
}

extern "C" float CImGui_GetCurrentWindowTitleBarHeight(void)
{
    ImGuiWindow* w = ImGui::GetCurrentWindow();
    return w ? w->TitleBarHeight : PLATINUM_TITLEBAR_HEIGHT;
}

extern "C" bool CImGui_IsCurrentWindowCollapsed(void)
{
    ImGuiWindow* w = ImGui::GetCurrentWindow();
    return w ? w->Collapsed : false;
}

extern "C" ImVec2 CImGui_GetCurrentWindowIdealSize(void)
{
    ImGuiWindow* w = ImGui::GetCurrentWindow();
    if (!w || !GImGui) return ImVec2(0.0f, 0.0f);
    ImGuiViewport* vp = ImGui::GetMainViewport();
    const ImVec2 saved_size = vp->Size;
    const ImVec2 saved_work_size = vp->WorkSize;
    vp->Size = ImVec2(16384.0f, 16384.0f);
    vp->WorkSize = ImVec2(16384.0f, 16384.0f);
    ImVec2 ideal = ImGui::CalcWindowNextAutoFitSize(w);
    vp->Size = saved_size;
    vp->WorkSize = saved_work_size;
    return ImVec2(ceilf(ideal.x), ceilf(ideal.y));
}

extern "C" void PlatinumSetNextButtonDefault(bool is_default)
{
    g_platinum_next_button_default = is_default;
}

bool PlatinumConsumeNextButtonDefault(void)
{
    const bool val = g_platinum_next_button_default;
    g_platinum_next_button_default = false;
    return val;
}

extern "C" bool PlatinumIsWindowActive(void)
{
    static const bool force_active = []() {
        const char* v = getenv("AFTERTALK_FORCE_ACTIVE");
        return v != NULL && v[0] == '1';
    }();
    if (force_active) return true;
    ImGuiContext& g = *GImGui;
    if (!g.IO.AppFocused) return false;
    if (g.IO.NativeWindowMode) return true;
    ImGuiWindow* window = g.CurrentWindow;
    if (!window) return true;
    if (g.NavWindow && window->RootWindowForTitleBarHighlight == g.NavWindow->RootWindowForTitleBarHighlight)
        return true;
    return false;
}

extern "C" void PlatinumSetColorScheme(
    uint8_t c0r, uint8_t c0g, uint8_t c0b,
    uint8_t c1r, uint8_t c1g, uint8_t c1b,
    uint8_t c2r, uint8_t c2g, uint8_t c2b,
    uint8_t c3r, uint8_t c3g, uint8_t c3b,
    uint8_t c4r, uint8_t c4g, uint8_t c4b)
{
    platinum_scheme_c0[0] = c0r; platinum_scheme_c0[1] = c0g; platinum_scheme_c0[2] = c0b;
    platinum_scheme_c1[0] = c1r; platinum_scheme_c1[1] = c1g; platinum_scheme_c1[2] = c1b;
    platinum_scheme_c2[0] = c2r; platinum_scheme_c2[1] = c2g; platinum_scheme_c2[2] = c2b;
    platinum_scheme_c3[0] = c3r; platinum_scheme_c3[1] = c3g; platinum_scheme_c3[2] = c3b;
    platinum_scheme_c4[0] = c4r; platinum_scheme_c4[1] = c4g; platinum_scheme_c4[2] = c4b;
    g_platinum_scheme_generation++;

    CImGui_ApplyCurrentPlatinumColorScheme();
}

extern "C" void PlatinumGetHighlightColor(uint8_t* r, uint8_t* g, uint8_t* b)
{
    *r = platinum_scheme_c4[0];
    *g = platinum_scheme_c4[1];
    *b = platinum_scheme_c4[2];
}

extern "C" float PlatinumPushWorkRectMaxX(float max_x)
{
    ImGuiWindow* w = ImGui::GetCurrentWindow();
    if (!w) return max_x;
    float prev = w->WorkRect.Max.x;
    if (max_x < prev)
        w->WorkRect.Max.x = max_x;
    return prev;
}

extern "C" void PlatinumPopWorkRectMaxX(float prev_max_x)
{
    ImGuiWindow* w = ImGui::GetCurrentWindow();
    if (w)
        w->WorkRect.Max.x = prev_max_x;
}

extern "C" bool PlatinumIsInDocumentSurface(void)
{
    ImGuiContext* ctx = GImGui;
    if (!ctx) return false;
    if (ctx->CurrentTable != NULL) return true;
    ImGuiWindow* w = ctx->CurrentWindow;
    if (!w) return false;
    if ((w->Flags & ImGuiWindowFlags_Popup) != 0) return true;
    if ((w->Flags & ImGuiWindowFlags_ChildWindow) != 0 && (w->ChildFlags & ImGuiChildFlags_Borders) != 0)
        return true;
    return false;
}

void PlatinumRenderGrowBoxCorner(ImDrawList* dl, float sep_x, float sep_y, float cb_right, float cb_bottom, bool is_active)
{
    const float ix1 = sep_x + 1.0f;
    const float iy1 = sep_y + 1.0f;
    const float ix2 = cb_right;
    const float iy2 = cb_bottom;

    if (!is_active)
    {
        const ImU32 inactive_sep = IM_COL32(0x55, 0x55, 0x55, 0xFF);
        dl->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(cb_right + 1.0f, cb_bottom + 1.0f), PLATINUM_INACTIVE_GRAY);
        dl->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(cb_right + 1.0f, sep_y + 1.0f), inactive_sep);
        dl->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(sep_x + 1.0f, cb_bottom + 1.0f), inactive_sep);
        return;
    }

    dl->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(cb_right + 1.0f, cb_bottom + 1.0f), PLATINUM_FRAME_FILL);
    dl->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(cb_right + 1.0f, sep_y + 1.0f), PLATINUM_BLACK);
    dl->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(sep_x + 1.0f, cb_bottom + 1.0f), PLATINUM_BLACK);

    dl->AddRectFilled(ImVec2(ix1, iy1), ImVec2(ix1 + 1.0f, iy2 + 1.0f), PLATINUM_HIGHLIGHT);
    dl->AddRectFilled(ImVec2(ix1, iy1), ImVec2(ix2 + 1.0f, iy1 + 1.0f), PLATINUM_HIGHLIGHT);

    const float ox = ix1 + 1.0f;
    const float oy = iy1 + 1.0f;
    for (int i = 0; i < 3; i++)
    {
        float hx_start = ox + 7.0f + i * 2.0f;
        float hy_start = oy + 2.0f + i * 2.0f;
        for (int step = 0; step < 6; step++)
        {
            dl->AddRectFilled(
                ImVec2(hx_start - step, hy_start + step),
                ImVec2(hx_start - step + 1.0f, hy_start + step + 1.0f),
                PLATINUM_HIGHLIGHT);
        }
        dl->AddRectFilled(
            ImVec2(hx_start + 1.0f, hy_start),
            ImVec2(hx_start + 2.0f, hy_start + 1.0f),
            PLATINUM_HIGHLIGHT);

        float sx_start = ox + 8.0f + i * 2.0f;
        float sy_start = oy + 3.0f + i * 2.0f;
        for (int step = 0; step < 6; step++)
        {
            dl->AddRectFilled(
                ImVec2(sx_start - step, sy_start + step),
                ImVec2(sx_start - step + 1.0f, sy_start + step + 1.0f),
                PLATINUM_STRIPE_DARK);
        }
        dl->AddRectFilled(
            ImVec2(ox + 2.0f + i * 2.0f, oy + 8.0f + i * 2.0f),
            ImVec2(ox + 3.0f + i * 2.0f, oy + 9.0f + i * 2.0f),
            PLATINUM_TERMINATOR);
    }
}

bool PlatinumRenderWindowOuterBorders(ImGuiWindow* window)
{
    ImGuiContext& g = *GImGui;
    const float border_size = window->WindowBorderSize;
    const ImU32 border_col = ImGui::GetColorU32(ImGuiCol_Border);
    const bool platinum_frame = (border_size > 0.0f && !(window->Flags & ImGuiWindowFlags_NoTitleBar) && !(window->Flags & ImGuiWindowFlags_ChildWindow) && (window->Flags & ImGuiWindowFlags_NoBackground) == 0);

    static const bool force_active = []() {
        const char* v = getenv("AFTERTALK_FORCE_ACTIVE");
        return v != NULL && v[0] == '1';
    }();
    bool is_active = force_active || (g.IO.AppFocused && (g.IO.NativeWindowMode || (window->RootWindowForTitleBarHighlight == g.NavWindow)));
    if (!is_active && g.IO.AppFocused)
    {
        if (g.NavWindow && window->RootWindowForTitleBarHighlight == g.NavWindow->RootWindowForTitleBarHighlight)
            is_active = true;
    }

    if (platinum_frame)
    {
        const ImVec2 p = window->Pos;
        const ImVec2 s = window->Size;
        const float ct = window->TitleBarHeight;
        const bool is_collapsed = window->Collapsed;

        if (!is_active)
        {
            const ImU32 inactive_border = IM_COL32(0x55, 0x55, 0x55, 255);
            window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + 1), ImVec2(p.x + s.x - 1, p.y + s.y - 1), PLATINUM_INACTIVE_GRAY);
            window->DrawList->AddRectFilled(ImVec2(p.x, p.y), ImVec2(p.x + s.x, p.y + 1), inactive_border);
            window->DrawList->AddRectFilled(ImVec2(p.x, p.y + s.y - 1), ImVec2(p.x + s.x, p.y + s.y), inactive_border);
            window->DrawList->AddRectFilled(ImVec2(p.x, p.y + 1), ImVec2(p.x + 1, p.y + s.y - 1), inactive_border);
            window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 1, p.y + 1), ImVec2(p.x + s.x, p.y + s.y - 1), inactive_border);
            if (!is_collapsed)
            {
                window->DrawList->AddRectFilled(ImVec2(p.x + 5, p.y + ct + 2), ImVec2(p.x + s.x - 6, p.y + ct + 3), inactive_border);
                window->DrawList->AddRectFilled(ImVec2(p.x + 5, p.y + ct + 3), ImVec2(p.x + 6, p.y + s.y - 7), inactive_border);
                window->DrawList->AddRectFilled(ImVec2(p.x + 5, p.y + s.y - 7), ImVec2(p.x + s.x - 6, p.y + s.y - 6), inactive_border);
                window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 7, p.y + ct + 3), ImVec2(p.x + s.x - 6, p.y + s.y - 7), inactive_border);
                window->DrawList->AddRectFilled(ImVec2(p.x + 6, p.y + ct + 3), ImVec2(p.x + s.x - 7, p.y + s.y - 7), ImGui::GetColorU32(ImGuiCol_WindowBg));
                if (!(window->Flags & ImGuiWindowFlags_NoResize))
                {
                    const float sep_x = p.x + s.x - 22;
                    const float sep_y = p.y + s.y - 22;
                    const float cb_left = p.x + 5;
                    const float cb_right = p.x + s.x - 7;
                    const float cb_bottom = p.y + s.y - 7;
                    window->DrawList->AddRectFilled(ImVec2(cb_left + 1, sep_y + 1), ImVec2(cb_right, cb_bottom), PLATINUM_INACTIVE_GRAY);
                    window->DrawList->AddRectFilled(ImVec2(cb_left, sep_y), ImVec2(cb_right + 1, sep_y + 1), inactive_border);
                    window->DrawList->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(sep_x + 1, cb_bottom + 1), inactive_border);
                }
            }
            return true;
        }

        window->DrawList->AddRectFilled(
            ImVec2(p.x + 1, p.y + 1),
            ImVec2(p.x + s.x - 1, is_collapsed ? (p.y + s.y - 1) : (p.y + ct)),
            PLATINUM_FRAME_FILL);

        if (!is_collapsed)
        {
            window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + ct), ImVec2(p.x + s.x - 1, p.y + s.y - 1), PLATINUM_FRAME_FILL);
            window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + ct), ImVec2(p.x + 2, p.y + s.y - 3), PLATINUM_HIGHLIGHT);
            window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 2, p.y + ct), ImVec2(p.x + s.x - 1, p.y + s.y - 1), PLATINUM_BLACK);
            window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 3, p.y + ct), ImVec2(p.x + s.x - 2, p.y + s.y - 1), PLATINUM_SHADOW);
            window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + s.y - 2), ImVec2(p.x + s.x - 1, p.y + s.y - 1), PLATINUM_BLACK);
            window->DrawList->AddRectFilled(ImVec2(p.x + 2, p.y + s.y - 3), ImVec2(p.x + s.x - 2, p.y + s.y - 2), PLATINUM_SHADOW);
            window->DrawList->AddRectFilled(ImVec2(p.x + 4, p.y + ct + 1), ImVec2(p.x + 5, p.y + s.y - 6), PLATINUM_SHADOW);
            window->DrawList->AddRectFilled(ImVec2(p.x + 4, p.y + ct + 1), ImVec2(p.x + s.x - 6, p.y + ct + 2), PLATINUM_SHADOW);
            window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 6, p.y + ct + 2), ImVec2(p.x + s.x - 5, p.y + s.y - 5), PLATINUM_HIGHLIGHT);
            window->DrawList->AddRectFilled(ImVec2(p.x + 5, p.y + s.y - 6), ImVec2(p.x + s.x - 5, p.y + s.y - 5), PLATINUM_HIGHLIGHT);
            window->DrawList->AddRectFilled(ImVec2(p.x + 5, p.y + ct + 2), ImVec2(p.x + s.x - 6, p.y + ct + 3), PLATINUM_BLACK);
            window->DrawList->AddRectFilled(ImVec2(p.x + 5, p.y + ct + 3), ImVec2(p.x + 6, p.y + s.y - 7), PLATINUM_BLACK);
            window->DrawList->AddRectFilled(ImVec2(p.x + 5, p.y + s.y - 7), ImVec2(p.x + s.x - 6, p.y + s.y - 6), PLATINUM_BLACK);
            window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 7, p.y + ct + 3), ImVec2(p.x + s.x - 6, p.y + s.y - 7), PLATINUM_BLACK);
            window->DrawList->AddRectFilled(ImVec2(p.x + 6, p.y + ct + 3), ImVec2(p.x + s.x - 7, p.y + s.y - 7), ImGui::GetColorU32(ImGuiCol_WindowBg));

            if (!(window->Flags & ImGuiWindowFlags_NoResize))
            {
                const float sep_x = p.x + s.x - 22;
                const float sep_y = p.y + s.y - 22;
                const float cb_left = p.x + 5;
                const float cb_right = p.x + s.x - 7;
                const float cb_bottom = p.y + s.y - 7;
                const float ix1 = sep_x + 1;
                const float iy1 = sep_y + 1;
                const float ix2 = cb_right;
                const float iy2 = cb_bottom;
                const float fill_right = p.x + s.x - 4;
                const float fill_bottom = p.y + s.y - 4;
                const float inner_bevel_x = p.x + s.x - 6;
                const float inner_bevel_y = p.y + s.y - 6;

                window->DrawList->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(fill_right + 1, fill_bottom + 1), PLATINUM_FRAME_FILL);
                window->DrawList->AddRectFilled(ImVec2(cb_left, sep_y), ImVec2(cb_right + 1, sep_y + 1), PLATINUM_BLACK);
                window->DrawList->AddRectFilled(ImVec2(sep_x, sep_y), ImVec2(sep_x + 1, cb_bottom + 1), PLATINUM_BLACK);
                window->DrawList->AddRectFilled(ImVec2(ix1, iy1), ImVec2(ix1 + 1, iy2 + 1), PLATINUM_HIGHLIGHT);
                window->DrawList->AddRectFilled(ImVec2(ix1, iy1), ImVec2(ix2 + 1, iy1 + 1), PLATINUM_HIGHLIGHT);
                window->DrawList->AddRectFilled(ImVec2(inner_bevel_x, sep_y), ImVec2(inner_bevel_x + 1, iy1 + 1), PLATINUM_HIGHLIGHT);
                window->DrawList->AddRectFilled(ImVec2(sep_x, inner_bevel_y), ImVec2(ix1 + 1, inner_bevel_y + 1), PLATINUM_HIGHLIGHT);

                const float ox = ix1 + 1;
                const float oy = iy1 + 1;
                for (int i = 0; i < 3; i++)
                {
                    float hx_start = ox + 7 + i * 2;
                    float hy_start = oy + 2 + i * 2;
                    for (int step = 0; step < 6; step++)
                    {
                        window->DrawList->AddRectFilled(
                            ImVec2(hx_start - step, hy_start + step),
                            ImVec2(hx_start - step + 1, hy_start + step + 1),
                            PLATINUM_HIGHLIGHT);
                    }
                    window->DrawList->AddRectFilled(
                        ImVec2(hx_start + 1, hy_start),
                        ImVec2(hx_start + 2, hy_start + 1),
                        PLATINUM_HIGHLIGHT);

                    float sx_start = ox + 8 + i * 2;
                    float sy_start = oy + 3 + i * 2;
                    for (int step = 0; step < 6; step++)
                    {
                        window->DrawList->AddRectFilled(
                            ImVec2(sx_start - step, sy_start + step),
                            ImVec2(sx_start - step + 1, sy_start + step + 1),
                            PLATINUM_STRIPE_DARK);
                    }
                    window->DrawList->AddRectFilled(
                        ImVec2(ox + 2 + i * 2, oy + 8 + i * 2),
                        ImVec2(ox + 3 + i * 2, oy + 9 + i * 2),
                        PLATINUM_TERMINATOR);
                }
            }
        }
        else
        {
            window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + 1), ImVec2(p.x + s.x - 3, p.y + 2), PLATINUM_HIGHLIGHT);
            window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + 1), ImVec2(p.x + 2, p.y + s.y - 3), PLATINUM_HIGHLIGHT);
            window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 3, p.y + 2), ImVec2(p.x + s.x - 2, p.y + s.y - 2), PLATINUM_SHADOW);
            window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 2, p.y + 1), ImVec2(p.x + s.x - 1, p.y + s.y - 1), PLATINUM_BLACK);
            window->DrawList->AddRectFilled(ImVec2(p.x + 2, p.y + s.y - 3), ImVec2(p.x + s.x - 2, p.y + s.y - 2), PLATINUM_SHADOW);
            window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + s.y - 2), ImVec2(p.x + s.x - 1, p.y + s.y - 1), PLATINUM_BLACK);
        }

        window->DrawList->AddRectFilled(ImVec2(p.x, p.y), ImVec2(p.x + s.x, p.y + 1), PLATINUM_BLACK);
        window->DrawList->AddRectFilled(ImVec2(p.x, p.y + s.y - 1), ImVec2(p.x + s.x, p.y + s.y), PLATINUM_BLACK);
        window->DrawList->AddRectFilled(ImVec2(p.x, p.y + 1), ImVec2(p.x + 1, p.y + s.y - 1), PLATINUM_BLACK);
        window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 1, p.y + 1), ImVec2(p.x + s.x, p.y + s.y - 1), PLATINUM_BLACK);
        return true;
    }

    if (g.Style.FrameBorderSize > 0.0f && (window->Flags & ImGuiWindowFlags_Popup) != 0 && !(window->Flags & (ImGuiWindowFlags_Modal | ImGuiWindowFlags_Tooltip)) && (window->Flags & ImGuiWindowFlags_NoBackground) == 0)
    {
        const ImVec2 p = window->Pos;
        const ImVec2 s = window->Size;
        const ImU32 mdef_black = IM_COL32(0x00, 0x00, 0x00, 255);
        const ImU32 mdef_hi    = IM_COL32(0xFF, 0xFF, 0xFF, 255);
        const ImU32 mdef_sh    = IM_COL32(0xAA, 0xAA, 0xAA, 255);
        window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + 1), ImVec2(p.x + s.x - 2, p.y + 2), mdef_hi);
        window->DrawList->AddRectFilled(ImVec2(p.x + 1, p.y + 1), ImVec2(p.x + 2, p.y + s.y - 2), mdef_hi);
        window->DrawList->AddRectFilled(ImVec2(p.x + 2, p.y + s.y - 2), ImVec2(p.x + s.x - 1, p.y + s.y - 1), mdef_sh);
        window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 2, p.y + 2), ImVec2(p.x + s.x - 1, p.y + s.y - 1), mdef_sh);
        window->DrawList->AddRectFilled(ImVec2(p.x, p.y), ImVec2(p.x + s.x, p.y + 1), mdef_black);
        window->DrawList->AddRectFilled(ImVec2(p.x, p.y + s.y - 1), ImVec2(p.x + s.x, p.y + s.y), mdef_black);
        window->DrawList->AddRectFilled(ImVec2(p.x, p.y + 1), ImVec2(p.x + 1, p.y + s.y - 1), mdef_black);
        window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 1, p.y + 1), ImVec2(p.x + s.x, p.y + s.y - 1), mdef_black);
        return true;
    }

    if (border_size > 0.0f && (window->Flags & ImGuiWindowFlags_NoBackground) == 0)
    {
        const ImU32 child_border_col = (g.Style.FrameBorderSize > 0.0f && !(window->Flags & ImGuiWindowFlags_Popup) && !PlatinumIsWindowActive())
            ? IM_COL32(0x55, 0x55, 0x55, 255)
            : border_col;
        const ImVec2 p = window->Pos;
        const ImVec2 s = window->Size;
        window->DrawList->AddRectFilled(ImVec2(p.x, p.y), ImVec2(p.x + s.x, p.y + 1), child_border_col);
        window->DrawList->AddRectFilled(ImVec2(p.x, p.y + s.y - 1), ImVec2(p.x + s.x, p.y + s.y), child_border_col);
        window->DrawList->AddRectFilled(ImVec2(p.x, p.y + 1), ImVec2(p.x + 1, p.y + s.y - 1), child_border_col);
        window->DrawList->AddRectFilled(ImVec2(p.x + s.x - 1, p.y + 1), ImVec2(p.x + s.x, p.y + s.y - 1), child_border_col);
        return true;
    }

    return false;
}
