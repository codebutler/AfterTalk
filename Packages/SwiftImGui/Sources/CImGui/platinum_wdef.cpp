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
static bool g_platinum_next_window_has_zoom = false;
static bool g_platinum_window_zoom_clicked = false;
static bool g_platinum_dark_mode = false;
static uint32_t g_platinum_scheme_generation = 1;

static const PlatinumChromePalette kLightPlatinumChrome = {
    IM_COL32(0x00, 0x00, 0x00, 0xFF), // black
    IM_COL32(0xFF, 0xFF, 0xFF, 0xFF), // white
    IM_COL32(0xCC, 0xCC, 0xCC, 0xFF), // frame_fill
    IM_COL32(0xFF, 0xFF, 0xFF, 0xFF), // highlight
    IM_COL32(0x99, 0x99, 0x99, 0xFF), // shadow
    IM_COL32(0xFF, 0xFF, 0xFF, 0xFF), // stripe_light
    IM_COL32(0x77, 0x77, 0x77, 0xFF), // stripe_dark
    IM_COL32(0x00, 0x00, 0x00, 0xFF), // title_text
    IM_COL32(0xEE, 0xEE, 0xEE, 0xFF), // text_shadow
    IM_COL32(0xDD, 0xDD, 0xDD, 0xFF), // inactive_gray
    IM_COL32(0x99, 0x99, 0x99, 0xFF), // inactive_dark
    IM_COL32(0x55, 0x55, 0x55, 0xFF), // inactive_border
    IM_COL32(0x77, 0x77, 0x77, 0xFF), // inactive_title
    IM_COL32(0xAA, 0xAA, 0xAA, 0xFF), // terminator
    IM_COL32(0xFF, 0xFF, 0xFF, 0xFF), // mdef_hi
    IM_COL32(0xAA, 0xAA, 0xAA, 0xFF), // mdef_sh
    IM_COL32(0xCC, 0xCC, 0xCC, 0xFF), // inactive_sel_bg
    IM_COL32(0x44, 0x44, 0x44, 0xFF), // inactive_sel_text
};

static const PlatinumChromePalette kDarkPlatinumChrome = {
    IM_COL32(0x08, 0x08, 0x0A, 0xFF), // black (crisp outer frame)
    IM_COL32(0x58, 0x58, 0x62, 0xFF), // white (chrome highlight)
    IM_COL32(0x31, 0x31, 0x37, 0xFF), // frame_fill
    IM_COL32(0x52, 0x52, 0x5C, 0xFF), // highlight (top-left bevel)
    IM_COL32(0x1B, 0x1B, 0x1F, 0xFF), // shadow (bottom-right bevel)
    IM_COL32(0x4B, 0x4B, 0x55, 0xFF), // stripe_light
    IM_COL32(0x1D, 0x1D, 0x22, 0xFF), // stripe_dark
    IM_COL32(0xF0, 0xF0, 0xF6, 0xFF), // title_text
    IM_COL32(0x12, 0x12, 0x15, 0xFF), // text_shadow (emboss drop shadow)
    IM_COL32(0x27, 0x27, 0x2C, 0xFF), // inactive_gray
    IM_COL32(0x3A, 0x3A, 0x42, 0xFF), // inactive_dark
    IM_COL32(0x4A, 0x4A, 0x54, 0xFF), // inactive_border
    IM_COL32(0x7E, 0x7E, 0x88, 0xFF), // inactive_title
    IM_COL32(0x24, 0x24, 0x2A, 0xFF), // terminator
    IM_COL32(0x4E, 0x4E, 0x58, 0xFF), // mdef_hi
    IM_COL32(0x19, 0x19, 0x1E, 0xFF), // mdef_sh
    IM_COL32(0x3B, 0x3B, 0x44, 0xFF), // inactive_sel_bg
    IM_COL32(0xC6, 0xC6, 0xD0, 0xFF), // inactive_sel_text
};

const PlatinumChromePalette& PlatinumChrome(void)
{
    return g_platinum_dark_mode ? kDarkPlatinumChrome : kLightPlatinumChrome;
}

static void PlatinumComputeDarkAccentRGB(const uint8_t src[3], float maxLum, uint8_t minMaxChan, uint8_t* outR, uint8_t* outG, uint8_t* outB)
{
    bool achromatic = (platinum_scheme_c0[0] == platinum_scheme_c0[1] &&
                       platinum_scheme_c0[1] == platinum_scheme_c0[2]);
    if (achromatic)
    {
        // Silver vs Black & White: crisp cool graphite highlight visible on #1B1B1E with white text
        bool isBW = (platinum_scheme_c0[0] <= 0x90);
        uint8_t base = isBW ? 0x4E : 0x56;
        *outR = base;
        *outG = base;
        *outB = (uint8_t)(base + (isBW ? 4 : 8));
        return;
    }

    float r = (float)src[0];
    float g = (float)src[1];
    float b = (float)src[2];

    float maxC = (r > g) ? ((r > b) ? r : b) : ((g > b) ? g : b);
    if (maxC > 1.0f && maxC < (float)minMaxChan)
    {
        float boost = (float)minMaxChan / maxC;
        r *= boost;
        g *= boost;
        b *= boost;
    }

    float lum = 0.299f * r + 0.587f * g + 0.114f * b;
    if (lum > maxLum && lum > 1.0f)
    {
        float scale = maxLum / lum;
        r *= scale;
        g *= scale;
        b *= scale;
    }

    *outR = (uint8_t)(r > 255.0f ? 255.0f : (r < 0.0f ? 0.0f : r));
    *outG = (uint8_t)(g > 255.0f ? 255.0f : (g < 0.0f ? 0.0f : g));
    *outB = (uint8_t)(b > 255.0f ? 255.0f : (b < 0.0f ? 0.0f : b));
}

extern "C" void PlatinumSetDarkMode(bool dark)
{
    if (g_platinum_dark_mode == dark)
        return;
    g_platinum_dark_mode = dark;
    g_platinum_scheme_generation++;
    CImGui_ApplyCurrentPlatinumColorScheme();
}

extern "C" bool PlatinumIsDarkMode(void)
{
    return g_platinum_dark_mode;
}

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

    if (g_platinum_dark_mode)
    {
        style.Colors[ImGuiCol_Text]                  = ImVec4(0.925f, 0.925f, 0.950f, 1.0f); // #ECECF2
        style.Colors[ImGuiCol_TextDisabled]          = ImVec4(0.470f, 0.470f, 0.510f, 1.0f); // #787882
        style.Colors[ImGuiCol_TextLink]              = ImVec4(0.420f, 0.690f, 1.000f, 1.0f); // #6BB0FF
        style.Colors[ImGuiCol_WindowBg]              = ImVec4(0.169f, 0.169f, 0.184f, 1.0f); // #2B2B2F
        style.Colors[ImGuiCol_ChildBg]               = ImVec4(0.000f, 0.000f, 0.000f, 0.0f);
        style.Colors[ImGuiCol_PopupBg]               = ImVec4(0.169f, 0.169f, 0.184f, 1.0f); // #2B2B2F
        style.Colors[ImGuiCol_Border]                = ImVec4(0.031f, 0.031f, 0.039f, 1.0f); // #08080A
        style.Colors[ImGuiCol_BorderShadow]          = ImVec4(0.000f, 0.000f, 0.000f, 0.0f);
        style.Colors[ImGuiCol_FrameBg]               = ImVec4(0.102f, 0.102f, 0.118f, 1.0f); // #1A1A1E
        style.Colors[ImGuiCol_FrameBgHovered]        = ImVec4(0.125f, 0.125f, 0.145f, 1.0f);
        style.Colors[ImGuiCol_FrameBgActive]         = ImVec4(0.140f, 0.140f, 0.160f, 1.0f);
        style.Colors[ImGuiCol_TitleBg]               = ImVec4(0.153f, 0.153f, 0.173f, 1.0f); // #27272C
        style.Colors[ImGuiCol_TitleBgActive]         = ImVec4(0.192f, 0.192f, 0.216f, 1.0f); // #313137
        style.Colors[ImGuiCol_TitleBgCollapsed]      = ImVec4(0.153f, 0.153f, 0.173f, 1.0f);
        style.Colors[ImGuiCol_MenuBarBg]             = ImVec4(0.169f, 0.169f, 0.184f, 1.0f);
        style.Colors[ImGuiCol_ScrollbarBg]           = ImVec4(0.114f, 0.114f, 0.129f, 1.0f);
        style.Colors[ImGuiCol_ScrollbarGrab]         = ImVec4(0.298f, 0.298f, 0.333f, 1.0f);
        style.Colors[ImGuiCol_ScrollbarGrabHovered]  = ImVec4(0.350f, 0.350f, 0.390f, 1.0f);
        style.Colors[ImGuiCol_ScrollbarGrabActive]   = ImVec4(0.400f, 0.400f, 0.450f, 1.0f);
        style.Colors[ImGuiCol_CheckMark]             = ImVec4(0.950f, 0.950f, 0.980f, 1.0f);
        style.Colors[ImGuiCol_SliderGrab]            = ImVec4(0.380f, 0.380f, 0.430f, 1.0f);
        style.Colors[ImGuiCol_SliderGrabActive]      = ImVec4(0.500f, 0.500f, 0.560f, 1.0f);
        style.Colors[ImGuiCol_Button]                = ImVec4(0.243f, 0.243f, 0.275f, 1.0f); // #3E3E46
        style.Colors[ImGuiCol_ButtonHovered]         = ImVec4(0.280f, 0.280f, 0.315f, 1.0f);
        style.Colors[ImGuiCol_ButtonActive]          = ImVec4(0.122f, 0.122f, 0.141f, 1.0f);
        style.Colors[ImGuiCol_Separator]             = ImVec4(0.260f, 0.260f, 0.295f, 1.0f);
        style.Colors[ImGuiCol_SeparatorHovered]      = ImVec4(0.360f, 0.360f, 0.410f, 1.0f);
        style.Colors[ImGuiCol_SeparatorActive]       = ImVec4(0.460f, 0.460f, 0.520f, 1.0f);
        style.Colors[ImGuiCol_ResizeGrip]            = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
        style.Colors[ImGuiCol_ResizeGripHovered]     = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
        style.Colors[ImGuiCol_ResizeGripActive]      = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
        style.Colors[ImGuiCol_Tab]                   = ImVec4(0.149f, 0.149f, 0.169f, 1.0f); // #26262B
        style.Colors[ImGuiCol_TabHovered]            = ImVec4(0.180f, 0.180f, 0.204f, 1.0f);
        style.Colors[ImGuiCol_TabSelected]           = ImVec4(0.200f, 0.200f, 0.224f, 1.0f); // #333339
        style.Colors[ImGuiCol_TableHeaderBg]         = ImVec4(0.208f, 0.208f, 0.235f, 1.0f); // #35353C
        style.Colors[ImGuiCol_TableBorderStrong]     = ImVec4(0.270f, 0.270f, 0.310f, 1.0f);
        style.Colors[ImGuiCol_TableBorderLight]      = ImVec4(1.000f, 1.000f, 1.000f, 0.09f);
        style.Colors[ImGuiCol_TableRowBg]            = ImVec4(0.106f, 0.106f, 0.122f, 1.0f); // #1B1B1F
        style.Colors[ImGuiCol_TableRowBgAlt]         = ImVec4(0.129f, 0.129f, 0.149f, 1.0f); // #212126
        style.Colors[ImGuiCol_ModalWindowDimBg]      = ImVec4(0.000f, 0.000f, 0.000f, 0.35f);
        style.Colors[ImGuiCol_NavCursor]             = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);

        uint8_t hr, hg, hb;
        PlatinumComputeDarkAccentRGB(platinum_scheme_c2, 110.0f, 0x62, &hr, &hg, &hb);
        uint8_t hvr, hvg, hvb;
        PlatinumComputeDarkAccentRGB(platinum_scheme_c0, 126.0f, 0x76, &hvr, &hvg, &hvb);

        float sr = hr / 255.0f, sg = hg / 255.0f, sb = hb / 255.0f;
        float vr = hvr / 255.0f, vg = hvg / 255.0f, vb = hvb / 255.0f;
        style.Colors[ImGuiCol_Header]         = ImVec4(sr, sg, sb, 1.0f);
        style.Colors[ImGuiCol_HeaderHovered]  = ImVec4(vr, vg, vb, 1.0f);
        style.Colors[ImGuiCol_HeaderActive]   = ImVec4(sr, sg, sb, 1.0f);
        style.Colors[ImGuiCol_TextSelectedBg] = ImVec4(sr, sg, sb, 0.72f);
        style.Colors[ImGuiCol_DragDropTarget] = ImVec4(vr, vg, vb, 0.85f);
        return;
    }

    style.Colors[ImGuiCol_Text]                  = ImVec4(0.0f, 0.0f, 0.0f, 1.0f);
    style.Colors[ImGuiCol_TextDisabled]          = ImVec4(0.47f, 0.47f, 0.47f, 1.0f); // #777777
    style.Colors[ImGuiCol_TextLink]              = ImVec4(0.0f, 0.20f, 0.72f, 1.0f);  // #0033B8
    style.Colors[ImGuiCol_WindowBg]              = ImVec4(0.87f, 0.87f, 0.87f, 1.0f); // #DDDDDD
    style.Colors[ImGuiCol_ChildBg]               = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
    style.Colors[ImGuiCol_PopupBg]               = ImVec4(0.87f, 0.87f, 0.87f, 1.0f); // #DDDDDD
    style.Colors[ImGuiCol_Border]                = ImVec4(0.0f, 0.0f, 0.0f, 1.0f);
    style.Colors[ImGuiCol_BorderShadow]          = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
    style.Colors[ImGuiCol_FrameBg]               = ImVec4(1.0f, 1.0f, 1.0f, 1.0f);
    style.Colors[ImGuiCol_FrameBgHovered]        = ImVec4(0.96f, 0.96f, 0.96f, 1.0f);
    style.Colors[ImGuiCol_FrameBgActive]         = ImVec4(0.93f, 0.93f, 0.93f, 1.0f);
    style.Colors[ImGuiCol_TitleBg]               = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);
    style.Colors[ImGuiCol_TitleBgActive]         = ImVec4(0.80f, 0.80f, 0.80f, 1.0f);
    style.Colors[ImGuiCol_TitleBgCollapsed]      = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);
    style.Colors[ImGuiCol_MenuBarBg]             = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);
    style.Colors[ImGuiCol_ScrollbarBg]           = ImVec4(0.93f, 0.93f, 0.93f, 1.0f);
    style.Colors[ImGuiCol_ScrollbarGrab]         = ImVec4(0.73f, 0.73f, 0.73f, 1.0f);
    style.Colors[ImGuiCol_ScrollbarGrabHovered]  = ImVec4(0.67f, 0.67f, 0.67f, 1.0f);
    style.Colors[ImGuiCol_ScrollbarGrabActive]   = ImVec4(0.60f, 0.60f, 0.60f, 1.0f);
    style.Colors[ImGuiCol_CheckMark]             = ImVec4(0.0f, 0.0f, 0.0f, 1.0f);
    style.Colors[ImGuiCol_SliderGrab]            = ImVec4(0.60f, 0.60f, 0.60f, 1.0f);
    style.Colors[ImGuiCol_SliderGrabActive]      = ImVec4(0.40f, 0.40f, 0.40f, 1.0f);
    style.Colors[ImGuiCol_Button]                = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);
    style.Colors[ImGuiCol_ButtonHovered]         = ImVec4(0.80f, 0.80f, 0.80f, 1.0f);
    style.Colors[ImGuiCol_ButtonActive]          = ImVec4(0.60f, 0.60f, 0.60f, 1.0f);
    style.Colors[ImGuiCol_Separator]             = ImVec4(0.73f, 0.73f, 0.73f, 1.0f);
    style.Colors[ImGuiCol_SeparatorHovered]      = ImVec4(0.53f, 0.53f, 0.53f, 1.0f);
    style.Colors[ImGuiCol_SeparatorActive]       = ImVec4(0.33f, 0.33f, 0.33f, 1.0f);
    style.Colors[ImGuiCol_ResizeGrip]            = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
    style.Colors[ImGuiCol_ResizeGripHovered]     = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
    style.Colors[ImGuiCol_ResizeGripActive]      = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);
    style.Colors[ImGuiCol_Tab]                   = ImVec4(0.80f, 0.80f, 0.80f, 1.0f);
    style.Colors[ImGuiCol_TabHovered]            = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);
    style.Colors[ImGuiCol_TabSelected]           = ImVec4(0.93f, 0.93f, 0.93f, 1.0f);
    style.Colors[ImGuiCol_TableHeaderBg]         = ImVec4(0.87f, 0.87f, 0.87f, 1.0f);
    style.Colors[ImGuiCol_TableBorderStrong]     = ImVec4(0.60f, 0.60f, 0.60f, 1.0f);
    style.Colors[ImGuiCol_TableBorderLight]      = ImVec4(0.0f, 0.0f, 0.0f, 0.13f);
    style.Colors[ImGuiCol_TableRowBg]            = ImVec4(1.0f, 1.0f, 1.0f, 1.0f);
    style.Colors[ImGuiCol_TableRowBgAlt]         = ImVec4(0.97f, 0.97f, 0.97f, 1.0f);
    style.Colors[ImGuiCol_ModalWindowDimBg]      = ImVec4(0.0f, 0.0f, 0.0f, 0.12f);
    style.Colors[ImGuiCol_NavCursor]             = ImVec4(0.0f, 0.0f, 0.0f, 0.0f);

    float s4r = platinum_scheme_c4[0] / 255.0f, s4g = platinum_scheme_c4[1] / 255.0f, s4b = platinum_scheme_c4[2] / 255.0f;
    float s3r = platinum_scheme_c3[0] / 255.0f, s3g = platinum_scheme_c3[1] / 255.0f, s3b = platinum_scheme_c3[2] / 255.0f;
    float s1r = platinum_scheme_c1[0] / 255.0f, s1g = platinum_scheme_c1[1] / 255.0f, s1b = platinum_scheme_c1[2] / 255.0f;
    if (0.299f * s1r + 0.587f * s1g + 0.114f * s1b > 0.9f) {
        // Silver's light tone can't be seen behind text on white.
        s1r = platinum_scheme_c2[0] / 255.0f; s1g = platinum_scheme_c2[1] / 255.0f; s1b = platinum_scheme_c2[2] / 255.0f;
    }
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

ImVec2 CImGui_GetCurrentWindowIdealSize(void)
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

extern "C" void PlatinumSetNextWindowHasZoomButton(bool has_zoom)
{
    g_platinum_next_window_has_zoom = has_zoom;
    g_platinum_window_zoom_clicked = false;
}

bool PlatinumConsumeNextWindowHasZoomButton(void)
{
    const bool val = g_platinum_next_window_has_zoom;
    g_platinum_next_window_has_zoom = false;
    return val;
}

void PlatinumMarkWindowZoomClicked(void)
{
    g_platinum_window_zoom_clicked = true;
}

extern "C" bool PlatinumConsumeWindowZoomClicked(void)
{
    const bool clicked = g_platinum_window_zoom_clicked;
    g_platinum_window_zoom_clicked = false;
    // Also clear any unconsumed zoom-box request (e.g. if the window had ImGuiWindowFlags_NoTitleBar).
    g_platinum_next_window_has_zoom = false;
    return clicked;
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

extern "C" bool PlatinumIsWindowUnderPointer(const char* name)
{
    const ImGuiContext* g = ImGui::GetCurrentContext();
    const ImGuiWindow* window = name ? ImGui::FindWindowByName(name) : NULL;
    return window != NULL && g->HoveredWindow != NULL && g->HoveredWindow->RootWindow == window->RootWindow;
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
    if (g_platinum_dark_mode)
    {
        PlatinumComputeDarkAccentRGB(platinum_scheme_c2, 110.0f, 0x62, r, g, b);
        return;
    }
    *r = platinum_scheme_c4[0];
    *g = platinum_scheme_c4[1];
    *b = platinum_scheme_c4[2];
}

extern "C" void PlatinumGetFocusRingColor(uint8_t* r, uint8_t* g, uint8_t* b)
{
    const bool is_colored = (platinum_scheme_c0[0] != platinum_scheme_c0[1] ||
                             platinum_scheme_c0[1] != platinum_scheme_c0[2]);
    if (g_platinum_dark_mode)
    {
        if (!is_colored)
        {
            *r = 0x7A;
            *g = 0x9E;
            *b = 0xD8;
            return;
        }
        PlatinumComputeDarkAccentRGB(platinum_scheme_c1, 185.0f, 0xB4, r, g, b);
        return;
    }
    if (!is_colored)
    {
        *r = 0x55;
        *g = 0x66;
        *b = 0xAA;
        return;
    }
    float fr = (float)platinum_scheme_c2[0];
    float fg = (float)platinum_scheme_c2[1];
    float fb = (float)platinum_scheme_c2[2];
    const float lum = 0.299f * fr + 0.587f * fg + 0.114f * fb;
    if (lum > 142.0f)
    {
        const float scale = 142.0f / lum;
        fr *= scale;
        fg *= scale;
        fb *= scale;
    }
    *r = (uint8_t)(fr < 0.0f ? 0.0f : (fr > 255.0f ? 255.0f : fr));
    *g = (uint8_t)(fg < 0.0f ? 0.0f : (fg > 255.0f ? 255.0f : fg));
    *b = (uint8_t)(fb < 0.0f ? 0.0f : (fb > 255.0f ? 255.0f : fb));
}

extern "C" void PlatinumDrawFocusRing(ImDrawList* dl, ImVec2 minPt, ImVec2 maxPt, bool compact)
{
    if (!dl) return;
    uint8_t r = 0x66, g = 0x66, b = 0xCC;
    PlatinumGetFocusRingColor(&r, &g, &b);
    const ImU32 col = IM_COL32(r, g, b, 255);

    const float x1 = compact ? floorf(minPt.x) : (floorf(minPt.x) - 2.0f);
    const float y1 = compact ? floorf(minPt.y) : (floorf(minPt.y) - 2.0f);
    const float x2 = compact ? ceilf(maxPt.x)  : (ceilf(maxPt.x)  + 2.0f);
    const float y2 = compact ? ceilf(maxPt.y)  : (ceilf(maxPt.y)  + 2.0f);
    if (x2 - x1 < 4.0f || y2 - y1 < 4.0f) return;

    // 4 crisp 2px pixel-aligned strips (authentic Mac OS 8/9 Appearance Manager DrawThemeFocusRect)
    dl->AddRectFilled(ImVec2(x1, y1),        ImVec2(x2, y1 + 2.0f),        col); // top
    dl->AddRectFilled(ImVec2(x1, y2 - 2.0f), ImVec2(x2, y2),               col); // bottom
    dl->AddRectFilled(ImVec2(x1, y1 + 2.0f), ImVec2(x1 + 2.0f, y2 - 2.0f), col); // left
    dl->AddRectFilled(ImVec2(x2 - 2.0f, y1 + 2.0f), ImVec2(x2, y2 - 2.0f), col); // right
}

void PlatinumRenderNavCursor(ImGuiWindow* window, const ImRect& bb, ImGuiID id, ImGuiNavRenderCursorFlags flags)
{
    ImGuiContext& g = *GImGui;
    if (!window || id == 0 || id != g.NavId)
        return;
    if (!g.NavCursorVisible && !(flags & ImGuiNavRenderCursorFlags_AlwaysDraw))
        return;
    if (!PlatinumIsWindowActive())
        return;
    if (id == g.LastItemData.ID && (g.LastItemData.ItemFlags & (ImGuiItemFlags_NoNav | ImGuiItemFlags_Disabled)))
        return;
    if (window->DC.NavHideHighlightOneFrame)
        return;
    // Classic Mac OS 9 popup & combo menus highlight the keyboard-focused item with full
    // inverted accent fill rather than an outer focus ring.
    if ((window->Flags & ImGuiWindowFlags_Popup) != 0 && !(window->Flags & ImGuiWindowFlags_Modal))
        return;

    const bool compact = (flags & ImGuiNavRenderCursorFlags_Compact) != 0;
    if (compact)
    {
        ImRect display_rect = bb;
        display_rect.ClipWith(window->ClipRect);
        if (display_rect.GetWidth() >= 4.0f && display_rect.GetHeight() >= 4.0f)
            PlatinumDrawFocusRing(window->DrawList, display_rect.Min, display_rect.Max, true);
        return;
    }

    ImRect ring_rect(ImVec2(floorf(bb.Min.x) - 2.0f, floorf(bb.Min.y) - 2.0f),
                     ImVec2(ceilf(bb.Max.x) + 2.0f, ceilf(bb.Max.y) + 2.0f));
    const bool fully_visible = window->ClipRect.Contains(ring_rect);
    if (!fully_visible)
    {
        ImRect safe_clip = ring_rect;
        if (window->RootWindow)
        {
            ImRect root_bounds = window->RootWindow->OuterRectClipped;
            root_bounds.Expand(ImVec2(-2.0f, -2.0f));
            safe_clip.ClipWith(root_bounds);
        }
        window->DrawList->PushClipRect(safe_clip.Min, safe_clip.Max, false);
    }
    PlatinumDrawFocusRing(window->DrawList, bb.Min, bb.Max, false);
    if (!fully_visible)
        window->DrawList->PopClipRect();
}

extern "C" ImGuiID CImGui_GetNavId(void)
{
    return GImGui ? GImGui->NavId : 0;
}

extern "C" ImGuiID CImGui_GetActiveId(void)
{
    return GImGui ? GImGui->ActiveId : 0;
}

extern "C" bool CImGui_IsNavCursorVisible(void)
{
    return GImGui ? GImGui->NavCursorVisible : false;
}

extern "C" void CImGui_SetNavCursorVisible(bool visible)
{
    if (!GImGui) return;
    GImGui->NavCursorVisible = visible;
    GImGui->NavHighlightItemUnderNav = visible;
}

extern "C" void CImGui_SetNavID(ImGuiID id)
{
    if (!GImGui || id == 0) return;
    ImGuiContext& g = *GImGui;
    ImGuiWindow* window = g.CurrentWindow;
    if (!window) return;
    ImGui::SetNavID(id, g.NavLayer, g.CurrentFocusScopeId, ImRect());
    g.NavCursorVisible = true;
    g.NavHighlightItemUnderNav = true;
}

extern "C" bool CImGui_WasLastItemNavJustMovedByArrow(void)
{
    if (!GImGui) return false;
    ImGuiContext& g = *GImGui;
    return g.LastItemData.ID != 0
        && g.NavJustMovedToId == g.LastItemData.ID
        && !g.NavJustMovedToIsTabbing
        && !g.NavJustMovedToIsInit;
}

extern "C" bool CImGui_WasLastItemNavJustMovedByTab(void)
{
    if (!GImGui) return false;
    ImGuiContext& g = *GImGui;
    return g.LastItemData.ID != 0
        && g.NavJustMovedToId == g.LastItemData.ID
        && g.NavJustMovedToIsTabbing;
}

extern "C" bool CImGui_IsCurrentItemDisabled(void)
{
    return GImGui ? ((GImGui->CurrentItemFlags & ImGuiItemFlags_Disabled) != 0) : false;
}

extern "C" bool CImGui_HasVisibleNavFocusOnControl(void)
{
    if (!GImGui) return false;
    ImGuiContext& g = *GImGui;
    return g.NavCursorVisible && g.NavId != 0;
}

extern "C" bool CImGui_IsNavFocusOnItem(ImGuiID id)
{
    if (!GImGui || id == 0) return false;
    ImGuiContext& g = *GImGui;
    return g.NavCursorVisible && g.NavId == id;
}

extern "C" void CImGui_CancelNavMoveThisFrame(void)
{
    if (!GImGui) return;
    ImGuiContext& g = *GImGui;
    g.NavMoveSubmitted = false;
    g.NavMoveScoringItems = false;
    g.NavMoveDir = ImGuiDir_None;
    g.NavMoveFlags = 0;
    g.NavCursorVisible = false;
    g.NavId = 0;
}

extern "C" void CImGui_ClaimNavKey(ImGuiKey key)
{
    if (!GImGui) return;
    ImGuiContext& g = *GImGui;
    ImGuiID owner = g.CurrentWindow ? g.CurrentWindow->ID : (ImGuiID)1;
    // Claim ownership without LockThisFrame so ImGui's NavUpdate (which checks ImGuiKeyOwner_NoOwner)
    // skips this key on the next frame, while standard IsKeyPressed() shortcuts still read it.
    ImGui::SetKeyOwner(key, owner, 0);
}

extern "C" void CImGui_TriggerTabFromItem(ImGuiID fromItemID, bool forward)
{
    if (!GImGui) return;
    ImGuiContext& g = *GImGui;
    if (!g.NavWindow) return;
    g.NavId = fromItemID;
    g.NavCursorVisible = true;
    g.NavHighlightItemUnderNav = true;
    g.NavTabbingDir = forward ? +1 : -1;
    g.NavTabbingCounter = -1;
    ImGuiNavMoveFlags move_flags = ImGuiNavMoveFlags_IsTabbing | ImGuiNavMoveFlags_Activate;
    ImGuiScrollFlags scroll_flags = ImGuiScrollFlags_KeepVisibleEdgeX | ImGuiScrollFlags_KeepVisibleEdgeY;
    ImGuiDir clip_dir = forward ? ImGuiDir_Down : ImGuiDir_Up;
    ImGui::NavMoveRequestSubmit(ImGuiDir_None, clip_dir, move_flags, scroll_flags);
}

extern "C" void CImGui_FocusControlInCurrentScope(ImGuiID targetID)
{
    if (!GImGui || targetID == 0) return;
    ImGuiContext& g = *GImGui;
    if (g.CurrentWindow) {
        ImGuiWindow* navWin = g.CurrentWindow->RootWindowForNav ? g.CurrentWindow->RootWindowForNav : g.CurrentWindow;
        ImGui::FocusWindow(navWin);
        g.NavWindow = navWin;
    }
    g.NavMoveSubmitted = false;
    g.NavMoveScoringItems = false;
    g.NavMoveDir = ImGuiDir_None;
    g.NavMoveFlags = 0;
    ImGui::SetNavID(targetID, ImGuiNavLayer_Main, g.CurrentFocusScopeId, ImRect());
    g.NavCursorVisible = true;
    g.NavHighlightItemUnderNav = true;
}

extern "C" bool CImGui_IsMenuOpenAboveCurrentWindow(void)
{
    if (!GImGui) return false;
    ImGuiContext& g = *GImGui;
    // NewFrame() closes the menu before the window is drawn, so the key press is over by then.
    return g.OpenPopupStack.Size > g.BeginPopupStack.Size
        || (g.CancelClosedPopupFrame != 0 && g.CancelClosedPopupFrame == g.FrameCount);
}

extern "C" bool CImGui_IsCancelKeyPressed(void)
{
    if (!GImGui) return false;
    ImGuiContext& g = *GImGui;
    if (ImGui::IsKeyPressed(ImGuiKey_Escape, false))
        return true;
    // Classic Mac OS Cancel shortcut: Command + Period (Cmd+.).
    // Note: when ConfigMacOSXBehaviors is true (macOS), Dear ImGui swaps ImGuiMod_Super <-> ImGuiMod_Ctrl,
    // so the physical Command key sets io.KeyCtrl (and io.KeySuper on non-macOS).
    const bool cmd_only = g.IO.ConfigMacOSXBehaviors
        ? (g.IO.KeyCtrl && !g.IO.KeySuper)
        : (g.IO.KeySuper && !g.IO.KeyCtrl);
    if (cmd_only && !g.IO.KeyAlt && !g.IO.KeyShift && ImGui::IsKeyPressed(ImGuiKey_Period, false))
        return true;
    return false;
}

extern "C" void CImGui_PushItemFlagNoTabStop(void)
{
    ImGui::PushItemFlag(ImGuiItemFlags_NoTabStop, true);
}

extern "C" void CImGui_PopItemFlagNoTabStop(void)
{
    ImGui::PopItemFlag();
}

extern "C" void CImGui_InjectKeyPress(ImGuiKey key, bool shift, bool superMod)
{
    if (!GImGui) return;
    ImGuiIO& io = ImGui::GetIO();
    if (shift)    io.AddKeyEvent(ImGuiMod_Shift, true);
    if (superMod) io.AddKeyEvent(ImGuiMod_Super, true);
    io.AddKeyEvent(key, true);
    io.AddKeyEvent(key, false);
    if (shift)    io.AddKeyEvent(ImGuiMod_Shift, false);
    if (superMod) io.AddKeyEvent(ImGuiMod_Super, false);
}

extern "C" void CImGui_ReleaseHeldKeys(void)
{
    if (!GImGui) return;
    // As events, so that presses still waiting in the queue are released too. AddKeyEvent ignores
    // keys that are already up.
    ImGuiIO& io = ImGui::GetIO();
    for (int key = ImGuiKey_Keyboard_BEGIN; key < ImGuiKey_Keyboard_END; key++)
        io.AddKeyEvent((ImGuiKey)key, false);
    const ImGuiKey mods[] = { ImGuiMod_Ctrl, ImGuiMod_Shift, ImGuiMod_Alt, ImGuiMod_Super };
    for (ImGuiKey mod : mods)
        io.AddKeyEvent(mod, false);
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
        const ImU32 inactive_sep = PlatinumChrome().inactive_border;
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
            const ImU32 inactive_border = PlatinumChrome().inactive_border;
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
        const ImU32 mdef_black = PlatinumChrome().black;
        const ImU32 mdef_hi    = PlatinumChrome().mdef_hi;
        const ImU32 mdef_sh    = PlatinumChrome().mdef_sh;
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
            ? PlatinumChrome().inactive_border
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
