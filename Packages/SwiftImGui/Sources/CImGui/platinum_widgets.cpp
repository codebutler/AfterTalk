// platinum_widgets.cpp
// CImGui
//
// Mac OS 9 Platinum CDEF widget & WDEF titlebar glyph hooks called from imgui_widgets.cpp.
// Extracted out of vendored imgui_widgets.cpp so upstream Dear ImGui upgrades stay surgical.

#define IMGUI_DEFINE_MATH_OPERATORS
#include "include/platinum_hooks.h"
#include "include/platinum_cdef.h"
#include "include/CImGui.h"

// Shared glyph renderer for 4bpp nibble-indexed bitmaps (checkboxes & radio buttons)
static void PlatinumRenderGlyph(
    ImDrawList* dl,
    ImVec2 pos,
    float scale,
    const uint8_t* data,
    int w,
    int h,
    bool is4bppLinear = true,
    bool dimmed = false)
{
    for (int y = 0; y < h; y++)
    {
        for (int x = 0; x < w; x++)
        {
            uint8_t val = data[y * w + x];
            if (val == 15 && is4bppLinear)
                continue; // 0xF = transparent
            uint8_t gray = is4bppLinear ? (val * 0x11) : val;
            if (dimmed)
                gray = (uint8_t)(0x77 + ((int)gray * (0xDD - 0x77)) / 255);
            ImU32 col = IM_COL32(gray, gray, gray, 0xFF);
            float px = pos.x + x * scale;
            float py = pos.y + y * scale;
            dl->AddRectFilled(ImVec2(px, py), ImVec2(px + scale, py + scale), col);
        }
    }
}

// Dark Platinum checkbox glyph renderer (preserves 3D bevels + bright checkmark ink)
static void PlatinumRenderDarkCheckboxGlyph(
    ImDrawList* dl,
    ImVec2 pos,
    float scale,
    const uint8_t* data,
    bool dimmed)
{
    for (int y = 0; y < 12; y++)
    {
        for (int x = 0; x < 12; x++)
        {
            uint8_t val = data[y * 12 + x];
            bool is_border = (x == 0 || x == 11 || y == 0 || y == 11);
            ImU32 col = 0;
            if (is_border)
            {
                col = dimmed ? IM_COL32(0x48, 0x48, 0x52, 0xFF) : IM_COL32(0x08, 0x08, 0x0A, 0xFF);
            }
            else if (val == 0)
            {
                // Checkmark or mixed-value dash stroke
                col = dimmed ? IM_COL32(0x7C, 0x7C, 0x86, 0xFF) : IM_COL32(0xF4, 0xF4, 0xFA, 0xFF);
            }
            else if (val == 15)
            {
                // Top-left interior highlight bevel
                col = dimmed ? IM_COL32(0x33, 0x33, 0x3B, 0xFF) : IM_COL32(0x52, 0x52, 0x5C, 0xFF);
            }
            else if (val == 13)
            {
                // Checkbox interior face
                col = dimmed ? IM_COL32(0x2B, 0x2B, 0x31, 0xFF) : IM_COL32(0x36, 0x36, 0x3E, 0xFF);
            }
            else if (val == 10)
            {
                // Subtle shadow beneath checkmark
                col = dimmed ? IM_COL32(0x26, 0x26, 0x2C, 0xFF) : IM_COL32(0x25, 0x25, 0x2C, 0xFF);
            }
            else if (val == 8)
            {
                // Bottom-right interior bevel shadow
                col = dimmed ? IM_COL32(0x25, 0x25, 0x2B, 0xFF) : IM_COL32(0x1D, 0x1D, 0x22, 0xFF);
            }
            else
            {
                // Checkmark drop-shadow (val == 5, 7)
                col = dimmed ? IM_COL32(0x22, 0x22, 0x28, 0xFF) : IM_COL32(0x17, 0x17, 0x1C, 0xFF);
            }
            float px = pos.x + x * scale;
            float py = pos.y + y * scale;
            dl->AddRectFilled(ImVec2(px, py), ImVec2(px + scale, py + scale), col);
        }
    }
}

// Dark Platinum radio button glyph renderer (dark circular bezel + bright center dot)
static void PlatinumRenderDarkRadioGlyph(
    ImDrawList* dl,
    ImVec2 pos,
    float scale,
    const uint8_t* data,
    bool selected,
    bool dimmed)
{
    for (int y = 0; y < 12; y++)
    {
        for (int x = 0; x < 12; x++)
        {
            uint8_t val = data[y * 12 + x];
            float dx = (float)x - 5.5f;
            float dy = (float)y - 5.5f;
            float r2 = dx * dx + dy * dy;

            if (val == 15 && r2 > 22.0f)
                continue; // Transparent outside circular mask

            ImU32 col;
            if (selected && val == 0 && r2 <= 9.5f)
            {
                // Bright selected center dot
                col = dimmed ? IM_COL32(0x7C, 0x7C, 0x86, 0xFF) : IM_COL32(0xF4, 0xF4, 0xFA, 0xFF);
            }
            else if (r2 >= 21.0f && val <= 5)
            {
                // Outer circular border & AA edge
                if (val == 0)
                    col = dimmed ? IM_COL32(0x48, 0x48, 0x52, 0xFF) : IM_COL32(0x08, 0x08, 0x0A, 0xFF);
                else
                    col = dimmed ? IM_COL32(0x3D, 0x3D, 0x46, 0xFF) : IM_COL32(0x18, 0x18, 0x1D, 0xFF);
            }
            else
            {
                // Monotonic dark bevel shading (preserves 3D spherical lighting)
                // val in 0..15 -> map into dark graphite range [0x18 .. 0x58]
                int t = (int)val;
                int base = dimmed ? (0x24 + (t * 0x10) / 15) : (0x18 + (t * 0x40) / 15);
                col = IM_COL32(base, base, base + 5, 0xFF);
            }
            float px = pos.x + x * scale;
            float py = pos.y + y * scale;
            dl->AddRectFilled(ImVec2(px, py), ImVec2(px + scale, py + scale), col);
        }
    }
}

static const uint8_t kWDEF64CloseGlyphInactive[13][13] = {
    {0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x1},
    {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x0},
    {0x7, 0x8, 0x0, 0x1, 0x1, 0x1, 0x1, 0x1, 0x1, 0x1, 0x1, 0x8, 0x0},
    {0x7, 0x8, 0x1, 0x2, 0x2, 0x6, 0x6, 0x5, 0x5, 0x1, 0x7, 0x8, 0x0},
    {0x7, 0x8, 0x1, 0x2, 0x6, 0x6, 0x5, 0x5, 0x1, 0x1, 0x7, 0x8, 0x0},
    {0x7, 0x8, 0x1, 0x6, 0x6, 0x5, 0x5, 0x1, 0x1, 0x4, 0x7, 0x8, 0x0},
    {0x7, 0x8, 0x1, 0x6, 0x5, 0x5, 0x1, 0x1, 0x4, 0x4, 0x7, 0x8, 0x0},
    {0x7, 0x8, 0x1, 0x5, 0x5, 0x1, 0x1, 0x4, 0x4, 0x3, 0x7, 0x8, 0x0},
    {0x7, 0x8, 0x1, 0x5, 0x1, 0x1, 0x4, 0x4, 0x3, 0x3, 0x7, 0x8, 0x0},
    {0x7, 0x8, 0x1, 0x1, 0x1, 0x4, 0x4, 0x3, 0x3, 0x0, 0x7, 0x8, 0x0},
    {0x7, 0x8, 0x1, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x8, 0x0},
    {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x0},
    {0x1, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0},
};

static const uint8_t kWDEF64CloseGlyphActive[13][13] = {
    {0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x1},
    {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x0},
    {0x6, 0xA, 0x9, 0x9, 0x8, 0x8, 0x3, 0x3, 0x7, 0x7, 0x6, 0xA, 0x0},
    {0x6, 0xA, 0x9, 0x8, 0x8, 0x3, 0x3, 0x7, 0x7, 0x6, 0x6, 0xA, 0x0},
    {0x6, 0xA, 0x8, 0x8, 0x3, 0x3, 0x7, 0x7, 0x6, 0x6, 0x2, 0xA, 0x0},
    {0x6, 0xA, 0x8, 0x3, 0x3, 0x7, 0x7, 0x6, 0x6, 0x2, 0x2, 0xA, 0x0},
    {0x6, 0xA, 0x3, 0x3, 0x7, 0x7, 0x6, 0x6, 0x2, 0x2, 0x2, 0xA, 0x0},
    {0x6, 0xA, 0x3, 0x7, 0x7, 0x6, 0x6, 0x2, 0x2, 0x5, 0x2, 0xA, 0x0},
    {0x6, 0xA, 0x7, 0x7, 0x6, 0x6, 0x2, 0x2, 0x5, 0x5, 0x2, 0xA, 0x0},
    {0x6, 0xA, 0x7, 0x6, 0x6, 0x2, 0x2, 0x5, 0x5, 0x4, 0x2, 0xA, 0x0},
    {0x6, 0xA, 0x6, 0x6, 0x2, 0x2, 0x2, 0x2, 0x2, 0x2, 0x2, 0xA, 0x0},
    {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x0},
    {0x1, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0},
};

static void PlatinumRenderTitlebarGlyphToDrawList(
    ImDrawList* dl,
    float gx,
    float gy,
    float size,
    bool depressed,
    const uint8_t glyph_inactive[13][13],
    const uint8_t glyph_active[13][13])
{
    if (!dl || size <= 0.0f) return;
    const float scale = size / 13.0f;

    static const ImU32 clut_inactive_light[9] = {
        IM_COL32(0xFF, 0xFF, 0xFF, 0xFF),  // 0x0
        IM_COL32(0xCC, 0xCC, 0xCC, 0xFF),  // 0x1
        IM_COL32(0x99, 0x99, 0x99, 0xFF),  // 0x2
        IM_COL32(0xEE, 0xEE, 0xEE, 0xFF),  // 0x3
        IM_COL32(0xDD, 0xDD, 0xDD, 0xFF),  // 0x4
        IM_COL32(0xBB, 0xBB, 0xBB, 0xFF),  // 0x5
        IM_COL32(0xAA, 0xAA, 0xAA, 0xFF),  // 0x6
        IM_COL32(0x88, 0x88, 0x88, 0xFF),  // 0x7
        IM_COL32(0x22, 0x22, 0x22, 0xFF),  // 0x8
    };

    static const ImU32 clut_active_light[11] = {
        IM_COL32(0xFF, 0xFF, 0xFF, 0xFF),  // 0x0
        IM_COL32(0xCC, 0xCC, 0xCC, 0xFF),  // 0x1
        IM_COL32(0x99, 0x99, 0x99, 0xFF),  // 0x2
        IM_COL32(0x66, 0x66, 0x66, 0xFF),  // 0x3
        IM_COL32(0xBB, 0xBB, 0xBB, 0xFF),  // 0x4
        IM_COL32(0xAA, 0xAA, 0xAA, 0xFF),  // 0x5
        IM_COL32(0x88, 0x88, 0x88, 0xFF),  // 0x6
        IM_COL32(0x77, 0x77, 0x77, 0xFF),  // 0x7
        IM_COL32(0x55, 0x55, 0x55, 0xFF),  // 0x8
        IM_COL32(0x44, 0x44, 0x44, 0xFF),  // 0x9
        IM_COL32(0x22, 0x22, 0x22, 0xFF),  // 0xA
    };

    static const ImU32 clut_inactive_dark[9] = {
        IM_COL32(0x58, 0x58, 0x63, 0xFF),  // 0x0 (highlight)
        IM_COL32(0x3C, 0x3C, 0x45, 0xFF),  // 0x1 (mid)
        IM_COL32(0x2A, 0x2A, 0x31, 0xFF),  // 0x2 (shadow)
        IM_COL32(0x4E, 0x4E, 0x58, 0xFF),  // 0x3 (bright inner)
        IM_COL32(0x45, 0x45, 0x4F, 0xFF),  // 0x4 (inner face)
        IM_COL32(0x36, 0x36, 0x3E, 0xFF),  // 0x5
        IM_COL32(0x30, 0x30, 0x38, 0xFF),  // 0x6
        IM_COL32(0x1D, 0x1D, 0x22, 0xFF),  // 0x7 (outer top-left groove)
        IM_COL32(0x0B, 0x0B, 0x0E, 0xFF),  // 0x8 (crisp dark box frame)
    };

    static const ImU32 clut_active_dark[11] = {
        IM_COL32(0x54, 0x54, 0x5F, 0xFF),  // 0x0 (bottom-right outer highlight)
        IM_COL32(0x36, 0x36, 0x3E, 0xFF),  // 0x1
        IM_COL32(0x2C, 0x2C, 0x33, 0xFF),  // 0x2
        IM_COL32(0x1D, 0x1D, 0x22, 0xFF),  // 0x3
        IM_COL32(0x42, 0x42, 0x4B, 0xFF),  // 0x4
        IM_COL32(0x38, 0x38, 0x41, 0xFF),  // 0x5
        IM_COL32(0x22, 0x22, 0x28, 0xFF),  // 0x6
        IM_COL32(0x1F, 0x1F, 0x25, 0xFF),  // 0x7
        IM_COL32(0x18, 0x18, 0x1D, 0xFF),  // 0x8
        IM_COL32(0x14, 0x14, 0x19, 0xFF),  // 0x9
        IM_COL32(0x08, 0x08, 0x0A, 0xFF),  // 0xA (crisp dark frame)
    };

    const bool dark = PlatinumIsDarkMode();
    const uint8_t (*glyph)[13] = depressed ? glyph_active : glyph_inactive;
    const ImU32* clut = dark
        ? (depressed ? clut_active_dark : clut_inactive_dark)
        : (depressed ? clut_active_light : clut_inactive_light);

    for (int y = 0; y < 13; y++)
    {
        for (int x = 0; x < 13; x++)
        {
            uint8_t idx = glyph[y][x];
            ImU32 col = clut[idx];
            float px = gx + x * scale;
            float py = gy + y * scale;
            dl->AddRectFilled(ImVec2(px, py), ImVec2(px + scale, py + scale), col);
        }
    }
}

extern "C" void PlatinumDrawCloseBox(ImDrawList* dl, float minX, float minY, float size, bool depressed)
{
    PlatinumRenderTitlebarGlyphToDrawList(dl, minX, minY, size, depressed, kWDEF64CloseGlyphInactive, kWDEF64CloseGlyphActive);
}

extern "C" ImU32 PlatinumGetTitleBarBgU32(bool active)
{
    return active ? PLATINUM_FRAME_FILL : PLATINUM_INACTIVE_GRAY;
}

extern "C" void PlatinumDrawTitleBarStripes(ImDrawList* dl, float minX, float minY, float maxX, float maxY, bool active)
{
    if (!dl || maxX <= minX || maxY <= minY) return;
    const ImU32 bgCol = active ? PLATINUM_FRAME_FILL : PLATINUM_INACTIVE_GRAY;
    dl->AddRectFilled(ImVec2(minX, minY), ImVec2(maxX, maxY), bgCol);

    if (active)
    {
        // WDEF 64 top & left highlight bevel, right shadow bevel
        dl->AddRectFilled(ImVec2(minX, minY), ImVec2(maxX - 1.0f, minY + 1.0f), PLATINUM_HIGHLIGHT);
        dl->AddRectFilled(ImVec2(minX, minY), ImVec2(minX + 1.0f, maxY), PLATINUM_HIGHLIGHT);
        dl->AddRectFilled(ImVec2(maxX - 1.0f, minY + 1.0f), ImVec2(maxX, maxY), PLATINUM_SHADOW);

        // Authentic WDEF 64 6-pair horizontal pinstripes vertically centered inside the bar
        const float stripeMinX = minX + 4.0f;
        const float stripeMaxX = maxX - 5.0f;
        const float barH = maxY - minY;
        const float totalStripeH = (float)(PLATINUM_STRIPE_COUNT * 2);
        const float stripeYStart = floorf(minY + (barH - totalStripeH) * 0.5f);

        if (stripeMaxX > stripeMinX + 2.0f)
        {
            for (int i = 0; i < PLATINUM_STRIPE_COUNT; i++)
            {
                const float yLight = stripeYStart + (float)(i * 2);
                const float yDark = yLight + 1.0f;
                if (yDark >= maxY - 2.0f) break;
                dl->AddRectFilled(ImVec2(stripeMinX, yLight), ImVec2(stripeMaxX, yLight + 1.0f), PLATINUM_STRIPE_LIGHT);
                dl->AddRectFilled(ImVec2(stripeMinX + 1.0f, yDark), ImVec2(stripeMaxX + 1.0f, yDark + 1.0f), PLATINUM_STRIPE_DARK);
            }
        }
    }

    // Crisp bottom hairline divider separating the header strip from preview content
    const ImU32 dividerCol = active ? PLATINUM_BLACK : PlatinumChrome().inactive_border;
    dl->AddRectFilled(ImVec2(minX, maxY - 1.0f), ImVec2(maxX, maxY), dividerCol);
}

// Shared WDEF 64 13x13 titlebar widget glyph renderer (Close & Collapse boxes)
static void PlatinumRenderTitlebarGlyph(
    ImGuiWindow* window,
    const ImRect& bb,
    ImGuiID id,
    bool depressed,
    const uint8_t glyph_inactive[13][13],
    const uint8_t glyph_active[13][13])
{
    ImGui::RenderNavCursor(bb, id, ImGuiNavRenderCursorFlags_Compact);
    PlatinumRenderTitlebarGlyphToDrawList(window->DrawList, bb.Min.x, bb.Min.y, bb.GetWidth(), depressed, glyph_inactive, glyph_active);
}

void PlatinumRenderCloseButton(ImGuiWindow* window, const ImRect& bb, ImGuiID id, bool depressed)
{
    PlatinumRenderTitlebarGlyph(window, bb, id, depressed, kWDEF64CloseGlyphInactive, kWDEF64CloseGlyphActive);
}

void PlatinumRenderCollapseButton(ImGuiWindow* window, const ImRect& bb, ImGuiID id, bool depressed)
{
    // WDEF 64 Widget index 2 = Collapse / WindowShade (actual pixel data from wdef_64.bin)
    static const uint8_t glyph_inactive[13][13] = {
        {0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x1},
        {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x0},
        {0x7, 0x8, 0x0, 0x1, 0x1, 0x1, 0x1, 0x1, 0x1, 0x1, 0x1, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x2, 0x2, 0x6, 0x6, 0x5, 0x5, 0x1, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x2, 0x6, 0x6, 0x5, 0x5, 0x1, 0x1, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x6, 0x5, 0x5, 0x1, 0x1, 0x4, 0x4, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x5, 0x1, 0x1, 0x4, 0x4, 0x3, 0x3, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x1, 0x1, 0x4, 0x4, 0x3, 0x3, 0x0, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x0},
        {0x1, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0},
    };
    static const uint8_t glyph_active[13][13] = {
        {0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x1},
        {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x0},
        {0x6, 0xA, 0x9, 0x9, 0x8, 0x8, 0x3, 0x3, 0x7, 0x7, 0x6, 0xA, 0x0},
        {0x6, 0xA, 0x9, 0x8, 0x8, 0x3, 0x3, 0x7, 0x7, 0x6, 0x6, 0xA, 0x0},
        {0x6, 0xA, 0x8, 0x8, 0x3, 0x3, 0x7, 0x7, 0x6, 0x6, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x0},
        {0x6, 0xA, 0x3, 0x3, 0x7, 0x7, 0x6, 0x6, 0x2, 0x2, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x0},
        {0x6, 0xA, 0x7, 0x7, 0x6, 0x6, 0x2, 0x2, 0x5, 0x5, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0x7, 0x6, 0x6, 0x2, 0x2, 0x5, 0x5, 0x4, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0x6, 0x6, 0x2, 0x2, 0x2, 0x2, 0x2, 0x2, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x0},
        {0x1, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0},
    };
    PlatinumRenderTitlebarGlyph(window, bb, id, depressed, glyph_inactive, glyph_active);
}

void PlatinumRenderZoomButton(ImGuiWindow* window, const ImRect& bb, ImGuiID id, bool depressed)
{
    // WDEF 64 Widget index 1 = Zoom Box (classic 13x13 beveled square with top-left inset square)
    // Uses the shared WDEF 64 Light & Dark Platinum titlebar CLUTs and RenderNavCursor focus ring.
    static const uint8_t glyph_inactive[13][13] = {
        {0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x1},
        {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x0},
        {0x7, 0x8, 0x0, 0x1, 0x1, 0x1, 0x1, 0x8, 0x0, 0x1, 0x1, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x2, 0x6, 0x5, 0x7, 0x8, 0x1, 0x1, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x6, 0x5, 0x1, 0x7, 0x8, 0x1, 0x4, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x5, 0x1, 0x4, 0x7, 0x8, 0x4, 0x4, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x7, 0x7, 0x7, 0x7, 0x8, 0x4, 0x3, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x3, 0x3, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x0, 0x1, 0x1, 0x4, 0x4, 0x3, 0x3, 0x3, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x1, 0x4, 0x4, 0x3, 0x3, 0x3, 0x0, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x1, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x7, 0x8, 0x0},
        {0x7, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x8, 0x0},
        {0x1, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0},
    };
    static const uint8_t glyph_active[13][13] = {
        {0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x6, 0x1},
        {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x0},
        {0x6, 0xA, 0x9, 0x9, 0x8, 0x8, 0x3, 0xA, 0x7, 0x7, 0x6, 0xA, 0x0},
        {0x6, 0xA, 0x9, 0x8, 0x8, 0x3, 0x3, 0xA, 0x7, 0x6, 0x6, 0xA, 0x0},
        {0x6, 0xA, 0x8, 0x8, 0x3, 0x3, 0x2, 0xA, 0x6, 0x6, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0x8, 0x3, 0x3, 0x7, 0x2, 0xA, 0x6, 0x2, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0x3, 0x3, 0x2, 0x2, 0x2, 0xA, 0x2, 0x2, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x2, 0x5, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0x7, 0x7, 0x6, 0x6, 0x2, 0x2, 0x5, 0x5, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0x7, 0x6, 0x6, 0x2, 0x2, 0x5, 0x5, 0x4, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0x6, 0x6, 0x2, 0x2, 0x2, 0x2, 0x2, 0x2, 0x2, 0xA, 0x0},
        {0x6, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0xA, 0x0},
        {0x1, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0},
    };
    PlatinumRenderTitlebarGlyph(window, bb, id, depressed, glyph_inactive, glyph_active);
}

bool PlatinumZoomButton(ImGuiWindow* window, ImGuiID id, const ImVec2& pos)
{
    ImGuiContext& g = *GImGui;
    ImRect bb(pos, pos + ImVec2(g.FontSize, g.FontSize));
    bool is_clipped = !ImGui::ItemAdd(bb, id);
    bool hovered, held;
    bool pressed = ImGui::ButtonBehavior(bb, id, &hovered, &held, ImGuiButtonFlags_None);
    if (is_clipped)
        return pressed;

    PlatinumRenderZoomButton(window, bb, id, held && hovered);

    // Match CollapseButton: allow dragging window if mouse moves beyond drag threshold
    if (ImGui::IsItemActive() && ImGui::IsMouseDragging(0))
        ImGui::StartMouseMovingWindow(window);

    return pressed;
}

void PlatinumRenderPushButton(
    ImGuiWindow* window,
    const ImRect& bb,
    const char* label,
    const ImVec2& label_size,
    bool hovered,
    bool held,
    bool is_default_btn)
{
    ImGuiContext& g = *GImGui;
    const ImGuiStyle& style = g.Style;
    const bool btn_active = !(g.CurrentItemFlags & ImGuiItemFlags_Disabled) && PlatinumIsWindowActive();
    platinum_draw_push_button(
        window->DrawList,
        (int)bb.Min.x, (int)bb.Min.y, (int)bb.Max.x, (int)bb.Max.y,
        btn_active, (held && hovered), is_default_btn);

    const bool dark = PlatinumIsDarkMode();
    ImGui::PushStyleColor(
        ImGuiCol_Text,
        !btn_active ? (dark ? ImVec4(0.46f, 0.46f, 0.50f, 1.0f) : ImVec4(0.53f, 0.53f, 0.53f, 1.0f)) :
        (held && hovered) ? ImVec4(1.0f, 1.0f, 1.0f, 1.0f) :
        (dark ? ImVec4(0.925f, 0.925f, 0.950f, 1.0f) : ImVec4(0.0f, 0.0f, 0.0f, 1.0f)));
    ImGui::RenderTextClipped(
        bb.Min + style.FramePadding,
        bb.Max - style.FramePadding,
        label, NULL, &label_size, style.ButtonTextAlign, &bb);
    ImGui::PopStyleColor();
}

void PlatinumScrollbarAdjustTrack(ImRect& bb, ImGuiAxis axis)
{
    const float arrow_sz = 16.0f;
    if (axis == ImGuiAxis_Y)
        bb.Max.y -= arrow_sz * 2.0f;
    else
        bb.Max.x -= arrow_sz * 2.0f;
}

// The rectangle a scrollbar is drawn in. It shares its 1px outline with the frame around it, so it can
// reach 1px past Dear ImGui's own scrollbar rectangle. Arrow presses are tested against it too.
// Sets *expand_clip when drawing must not be clipped to the window's current clip rectangle.
static ImRect PlatinumScrollbarRect(ImGuiWindow* window, ImGuiAxis axis, const ImRect& bb_frame, bool* expand_clip)
{
    *expand_clip = false;
    int sb_left = (int)bb_frame.Min.x;
    int sb_top = (int)bb_frame.Min.y;
    int sb_right = (int)bb_frame.Max.x;
    int sb_bottom = (int)bb_frame.Max.y;

    const bool is_child = (window->Flags & ImGuiWindowFlags_ChildWindow) != 0;
    const bool bordered_child = is_child && window->WindowBorderSize > 0.0f;
    ImGuiWindow* root = window->RootWindow;
    const bool touches_root_right = is_child && window->WindowBorderSize == 0.0f && root != NULL
        && root->WindowBorderSize > 0.0f
        && fabsf((window->Pos.x + window->Size.x) - root->InnerRect.Max.x) <= 1.0f;
    const bool touches_root_bottom = is_child && window->WindowBorderSize == 0.0f && root != NULL
        && root->WindowBorderSize > 0.0f
        && fabsf((window->Pos.y + window->Size.y) - root->InnerRect.Max.y) <= 1.0f;
    const bool flush_root_child = touches_root_right || touches_root_bottom;
    const bool inset_borderless_child = is_child && window->WindowBorderSize == 0.0f && !flush_root_child;

    if (bordered_child)
    {
        // Share all outer 1px black scrollbar borders with the child's own 1px frame
        // so top, bottom, left, and right edges never double up to 2px.
        if (axis == ImGuiAxis_Y)
        {
            sb_top -= 1;
            sb_right += 1;
            sb_bottom += 1;
        }
        else
        {
            sb_left -= 1;
            sb_right += 1;
            sb_bottom += 1;
        }
        *expand_clip = true;
    }
    else if (flush_root_child)
    {
        // Full-bleed child touching WDEF 64's inner black window frame (e.g. Finder Icon/List View):
        // share outer 1px borders with WDEF 64 frame, StatusBar, and grow-box separators.
        if (axis == ImGuiAxis_Y)
        {
            if (window->DC.CurrentTableIdx == -1)
                sb_top -= 1;
            sb_right += 1;
            // Without a horizontal scrollbar the bar ends on the line above WDEF 64's bottom bar.
            if (window->ScrollbarX || touches_root_bottom) sb_bottom += 1;
        }
        else
        {
            sb_left -= 1;
            if (window->ScrollbarY) sb_right += 1;
            sb_bottom += 1;
        }
        *expand_clip = true;
    }
    else if (inset_borderless_child)
    {
        // Inset borderless child (e.g. scrolling ImGui Table with BordersOuter):
        // bb_frame's top, right, and bottom already coincide with the table's outer 1px black border.
        // Shift the inner edge by 1px to fit the 16px CDEF 24 arrow bitmaps inside the outer border.
        if (axis == ImGuiAxis_Y)
        {
            sb_left -= 1;
            if (window->ScrollbarX) sb_bottom += 1;
        }
        else
        {
            sb_top -= 1;
            if (window->ScrollbarY) sb_right += 1;
        }
        *expand_clip = true;
    }
    else
    {
        // Top-level root window scrollbar
        if (axis == ImGuiAxis_Y)
        {
            sb_right += 1;
            if (window->ScrollbarX) sb_bottom += 1;
        }
        else
        {
            if (window->ScrollbarY) sb_right += 1;
            sb_bottom += 1;
        }
    }

    return ImRect((float)sb_left, (float)sb_top, (float)sb_right, (float)sb_bottom);
}

void PlatinumScrollbarBeginArrowCheck(
    ImGuiAxis axis,
    const ImRect& bb_frame,
    bool held,
    bool& out_arrow_held,
    bool& out_started_on_arrow,
    int& out_arrow_dir)
{
    ImGuiContext& g = *GImGui;
    // Only one scrollbar can be active at a time
    static int platinum_initial_arrow = 0; // 0=none, 1=up/left, 2=down/right
    out_arrow_held = false;
    out_arrow_dir = 0;

    if (held)
    {
        const float mouse_v = g.IO.MousePos[axis];
        bool expand_clip = false;
        const float sb_end = PlatinumScrollbarRect(g.CurrentWindow, axis, bb_frame, &expand_clip).Max[axis];
        const float arrow_sz = 16.0f;
        // The two arrows share the 1px line between them (`_draw_vertical_scrollbar`).
        const float pair_start = sb_end - (arrow_sz * 2.0f - 1.0f);

        if (g.ActiveIdIsJustActivated)
        {
            if (mouse_v >= pair_start)
                platinum_initial_arrow = (mouse_v < sb_end - arrow_sz) ? 1 : 2;
            else
                platinum_initial_arrow = 0;
        }

        if (platinum_initial_arrow != 0 && mouse_v >= pair_start)
        {
            int current_arrow = (mouse_v < sb_end - arrow_sz) ? 1 : 2;
            if (current_arrow == platinum_initial_arrow)
            {
                out_arrow_held = true;
                out_arrow_dir = current_arrow;
            }
        }
    }

    out_started_on_arrow = (platinum_initial_arrow != 0);
}

void PlatinumScrollbarApplyArrowScroll(
    bool arrow_held,
    int arrow_dir,
    bool allow_interaction,
    float grab_h_norm,
    ImS64* p_scroll_v,
    ImS64 scroll_max,
    float scrollbar_size_v,
    float grab_h_pixels,
    float& scroll_ratio,
    float& grab_v_norm)
{
    if (!arrow_held || !allow_interaction || grab_h_norm >= 1.0f)
        return;

    if (ImGui::IsMouseClicked(ImGuiMouseButton_Left, ImGuiInputFlags_Repeat))
    {
        const ImS64 line_scroll = 20;
        if (arrow_dir == 1)
            *p_scroll_v = ImMax(*p_scroll_v - line_scroll, (ImS64)0);
        else
            *p_scroll_v = ImMin(*p_scroll_v + line_scroll, scroll_max);
    }
    scroll_ratio = ImSaturate((float)*p_scroll_v / (float)scroll_max);
    grab_v_norm = scroll_ratio * (scrollbar_size_v - grab_h_pixels) / scrollbar_size_v;
}

void PlatinumRenderScrollbar(
    ImGuiWindow* window,
    ImGuiAxis axis,
    const ImRect& bb,
    const ImRect& bb_frame,
    const ImRect& grab_rect,
    float grab_h_norm,
    bool held,
    int arrow_pressed)
{
    const bool window_focused = PlatinumIsWindowActive();
    const bool scrollbar_active = window_focused && (grab_h_norm < 1.0f);

    float grab_min_norm = 0.0f;
    float grab_max_norm = 0.0f;
    if (axis == ImGuiAxis_Y)
    {
        float track_range = bb.Max.y - bb.Min.y;
        if (track_range > 0.0f)
        {
            grab_min_norm = ImClamp((grab_rect.Min.y - bb.Min.y) / track_range, 0.0f, 1.0f);
            grab_max_norm = ImClamp((grab_rect.Max.y - bb.Min.y) / track_range, 0.0f, 1.0f);
        }
    }
    else
    {
        float track_range = bb.Max.x - bb.Min.x;
        if (track_range > 0.0f)
        {
            grab_min_norm = ImClamp((grab_rect.Min.x - bb.Min.x) / track_range, 0.0f, 1.0f);
            grab_max_norm = ImClamp((grab_rect.Max.x - bb.Min.x) / track_range, 0.0f, 1.0f);
        }
    }

    bool expand_clip = false;
    const ImRect sb = PlatinumScrollbarRect(window, axis, bb_frame, &expand_clip);

    if (expand_clip)
        window->DrawList->PushClipRect(sb.Min, sb.Max, false);
    platinum_draw_scrollbar(
        window->DrawList,
        (int)sb.Min.x, (int)sb.Min.y, (int)sb.Max.x, (int)sb.Max.y,
        (axis == ImGuiAxis_Y) ? 0 : 1,
        grab_min_norm, grab_max_norm,
        scrollbar_active, held, arrow_pressed, window_focused);
    if (expand_clip)
        window->DrawList->PopClipRect();
}

void PlatinumRenderCheckbox(
    ImGuiWindow* window,
    const ImRect& check_bb,
    float square_sz,
    const char* label,
    const ImVec2& label_size,
    bool checked,
    bool mixed_value)
{
    ImGuiContext& g = *GImGui;
    const ImGuiStyle& style = g.Style;

    // 12x12 4bpp checkbox glyphs (CDEF 23 variant 1) — nibble N -> gray N*0x11, 15 = transparent
    static const uint8_t cb_unchecked[12][12] = {
        { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
        { 0,15,15,15,15,15,15,15,15,15,13, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,13, 8, 8, 8, 8, 8, 8, 8, 8, 8, 0},
        { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
    };
    static const uint8_t cb_checked[12][12] = {
        { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
        { 0,15,15,15,15,15,15,15,15,15,13, 0},
        { 0,15,13,13,13,13,13,13,13,13, 0, 0},
        { 0,15,13,13,13,13,13,13,13, 0, 0, 0},
        { 0,15,13,13,13,13,13,13, 0, 0, 5, 0},
        { 0,15, 0, 0,13,13,13, 0, 0, 7, 7, 0},
        { 0,15,13, 0, 0,13, 0, 0, 7,10, 8, 0},
        { 0,15,13,10, 0, 0, 0, 7,10,13, 8, 0},
        { 0,15,13,13,10, 0, 7,10,13,13, 8, 0},
        { 0,15,13,13,13, 7,10,13,13,13, 8, 0},
        { 0,13, 8, 8, 8, 8, 8, 8, 8, 8, 8, 0},
        { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
    };
    static const uint8_t cb_mixed[12][12] = {
        { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
        { 0,15,15,15,15,15,15,15,15,15,13, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13, 0, 0, 0, 0, 0, 0,10, 8, 0},
        { 0,15,13, 0, 0, 0, 0, 0, 0,10, 8, 0},
        { 0,15,13,13,10,10,10,10,10,10, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,15,13,13,13,13,13,13,13,13, 8, 0},
        { 0,13, 8, 8, 8, 8, 8, 8, 8, 8, 8, 0},
        { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
    };

    const uint8_t* glyph = &cb_unchecked[0][0];
    if (checked) glyph = &cb_checked[0][0];
    if (mixed_value) glyph = &cb_mixed[0][0];

    const bool cb_active = !(g.CurrentItemFlags & ImGuiItemFlags_Disabled) && PlatinumIsWindowActive();
    const bool dark = PlatinumIsDarkMode();
    const float native_sz = 12.0f;
    const float offset_x = (square_sz - native_sz) * 0.5f;
    const float offset_y = (square_sz - native_sz) * 0.5f;
    if (dark)
    {
        PlatinumRenderDarkCheckboxGlyph(
            window->DrawList,
            ImVec2(check_bb.Min.x + offset_x, check_bb.Min.y + offset_y),
            1.0f, glyph, !cb_active);
    }
    else
    {
        PlatinumRenderGlyph(
            window->DrawList,
            ImVec2(check_bb.Min.x + offset_x, check_bb.Min.y + offset_y),
            1.0f, glyph, 12, 12, true, !cb_active);
    }

    if (label_size.x > 0.0f)
    {
        if (!cb_active) ImGui::PushStyleColor(ImGuiCol_Text, dark ? IM_COL32(0x78, 0x78, 0x82, 255) : IM_COL32(0x77, 0x77, 0x77, 255));
        ImGui::RenderText(
            ImVec2(check_bb.Min.x + native_sz + style.ItemInnerSpacing.x + offset_x, check_bb.Min.y + style.FramePadding.y),
            label);
        if (!cb_active) ImGui::PopStyleColor();
    }
}

void PlatinumRenderRadioButton(
    ImGuiWindow* window,
    const ImRect& check_bb,
    float square_sz,
    const char* label,
    const ImVec2& label_size,
    bool active)
{
    ImGuiContext& g = *GImGui;
    const ImGuiStyle& style = g.Style;

    // 12x12 4bpp radio button glyphs (CDEF 23 variant 2)
    static const uint8_t rb_unsel[12][12] = {
        {15,15,15,15, 4, 0, 0, 4,15,15,15,15},
        {15,15, 0, 5,13,13,13,11, 4, 0,15,15},
        {15, 0,11,13,14,15,15,15,13, 8, 0,15},
        {15, 5,13,14,15,15,14,14,13,11, 4,15},
        { 4,13,14,15,15,14,14,13,13,11, 8, 4},
        { 0,13,15,15,14,14,13,13,11,11, 8, 0},
        { 0,13,15,14,14,13,13,11,11,10, 8, 0},
        { 4,11,15,14,13,13,11,11,10,10, 8, 4},
        {15, 5,13,13,13,11,11,10,10, 8, 4,15},
        {15, 0, 8,11,11,11,10,10, 8, 8, 0,15},
        {15,15, 0, 5, 8, 8, 8, 8, 4, 0,15,15},
        {15,15,15,15, 4, 0, 0, 4,15,15,15,15},
    };
    static const uint8_t rb_sel[12][12] = {
        {15,15,15,15, 2, 0, 0, 2,15,15,15,15},
        {15,15, 2, 0, 4, 5, 5, 5, 4, 0,15,15},
        {15, 2, 4, 5, 7, 7, 7, 8, 8, 9, 0,15},
        {15, 0, 5, 7, 0, 0, 0, 0, 9, 9, 4,15},
        { 2, 4, 7, 0, 0, 0, 0, 0, 0, 9,11, 4},
        { 0, 5, 7, 0, 0, 0, 0, 0, 0,11,11, 0},
        { 0, 5, 7, 0, 0, 0, 0, 0, 0,11,13, 0},
        { 2, 5, 8, 0, 0, 0, 0, 0, 0,13,15, 4},
        {15, 2, 8, 9, 0, 0, 0, 0,13,15, 4,15},
        {15, 2, 9, 9, 9,11,11,13,15,15, 0,15},
        {15,15, 2, 4,11,11,13,15, 4, 0,15,15},
        {15,15,15,15, 4, 0, 0, 4,15,15,15,15},
    };

    const bool rb_active = !(g.CurrentItemFlags & ImGuiItemFlags_Disabled) && PlatinumIsWindowActive();
    const bool dark = PlatinumIsDarkMode();
    const uint8_t* glyph = active ? &rb_sel[0][0] : &rb_unsel[0][0];
    const float native_sz = 12.0f;
    const float offset_x = (square_sz - native_sz) * 0.5f;
    const float offset_y = (square_sz - native_sz) * 0.5f;
    const ImVec2 glyph_pos(check_bb.Min.x + offset_x, check_bb.Min.y + offset_y);
    if (dark)
        PlatinumRenderDarkRadioGlyph(window->DrawList, glyph_pos, 1.0f, glyph, active, !rb_active);
    else
        PlatinumRenderGlyph(window->DrawList, glyph_pos, 1.0f, glyph, 12, 12, true, !rb_active);

    if (label_size.x > 0.0f)
    {
        if (!rb_active) ImGui::PushStyleColor(ImGuiCol_Text, dark ? IM_COL32(0x78, 0x78, 0x82, 255) : IM_COL32(0x77, 0x77, 0x77, 255));
        ImGui::RenderText(
            ImVec2(glyph_pos.x + native_sz + style.ItemInnerSpacing.x + 2.0f, check_bb.Min.y + style.FramePadding.y),
            label);
        if (!rb_active) ImGui::PopStyleColor();
    }
}

void PlatinumRenderProgressBar(
    ImGuiWindow* window,
    const ImRect& bb,
    float fraction,
    bool is_indeterminate,
    const char* overlay)
{
    ImGuiContext& g = *GImGui;
    const ImGuiStyle& style = g.Style;

    int val = is_indeterminate ? 0 : (int)(ImClamp(fraction, 0.0f, 1.0f) * 100);
    int anim_frame = (int)(ImGui::GetTime() * 10.0) % 4;
    platinum_draw_progress_bar(
        window->DrawList,
        (int)bb.Min.x, (int)bb.Min.y, (int)bb.Max.x, (int)bb.Max.y,
        val, 100, 0, is_indeterminate, PlatinumIsWindowActive(), anim_frame);

    char overlay_buf[32];
    if (!is_indeterminate || overlay != NULL)
    {
        if (!overlay)
        {
            ImFormatString(overlay_buf, IM_COUNTOF(overlay_buf), "%.0f%%", fraction * 100 + 0.01f);
            overlay = overlay_buf;
        }
        ImVec2 overlay_size = ImGui::CalcTextSize(overlay, NULL);
        if (overlay_size.x > 0.0f)
        {
            float text_x = (bb.Min.x + bb.Max.x - overlay_size.x) * 0.5f;
            ImGui::RenderTextClipped(
                ImVec2(ImClamp(text_x, bb.Min.x, bb.Max.x - overlay_size.x - style.ItemInnerSpacing.x), bb.Min.y),
                bb.Max, overlay, NULL, &overlay_size, ImVec2(0.0f, 0.5f), &bb);
        }
    }
}

void PlatinumRenderMenuSeparator(ImGuiWindow* window)
{
    const float x1 = window->Pos.x + 2.0f;
    const float x2 = window->Pos.x + window->Size.x - 2.0f;
    const float sep_h = 6.0f;
    const ImRect bb(ImVec2(x1, window->DC.CursorPos.y), ImVec2(x2, window->DC.CursorPos.y + sep_h));
    ImGui::ItemSize(ImVec2(0.0f, sep_h));
    if (ImGui::ItemAdd(bb, 0))
    {
        const float y = IM_TRUNC(bb.Min.y + 2.0f);
        const bool dark = PlatinumIsDarkMode();
        window->DrawList->AddRectFilled(ImVec2(x1, y), ImVec2(x2, y + 1.0f), dark ? IM_COL32(0x16, 0x16, 0x1A, 255) : IM_COL32(0xAA, 0xAA, 0xAA, 255));
        window->DrawList->AddRectFilled(ImVec2(x1, y + 1.0f), ImVec2(x2, y + 2.0f), dark ? IM_COL32(0x42, 0x42, 0x4A, 255) : IM_COL32(0xFF, 0xFF, 0xFF, 255));
    }
}

void PlatinumRenderSeparator(ImGuiWindow* window, const ImRect& bb)
{
    platinum_draw_separator(
        window->DrawList,
        (int)bb.Min.x, (int)bb.Min.y, (int)bb.Max.x, (int)bb.Max.y, true);
}

void PlatinumRenderComboButton(
    ImGuiWindow* window,
    const ImRect& bb,
    float value_x2,
    const char* label,
    const ImVec2& label_size,
    const char* preview_value,
    ImGuiComboFlags flags,
    bool popup_open)
{
    ImGuiContext& g = *GImGui;
    const ImGuiStyle& style = g.Style;

    bool combo_active = !(g.CurrentItemFlags & ImGuiItemFlags_Disabled) && PlatinumIsWindowActive();
    platinum_draw_popup_button(
        window->DrawList,
        (int)bb.Min.x, (int)bb.Min.y, (int)bb.Max.x, (int)bb.Max.y,
        combo_active, popup_open);

    const bool dark = PlatinumIsDarkMode();
    ImVec4 text_col = !combo_active ? (dark ? ImVec4(0.46f, 0.46f, 0.50f, 1.0f) : ImVec4(0.53f, 0.53f, 0.53f, 1.0f)) :
                      popup_open ? ImVec4(1.0f, 1.0f, 1.0f, 1.0f) :
                      (dark ? ImVec4(0.925f, 0.925f, 0.950f, 1.0f) : ImVec4(0.0f, 0.0f, 0.0f, 1.0f));
    if (preview_value != NULL && !(flags & ImGuiComboFlags_NoPreview))
    {
        ImGui::PushStyleColor(ImGuiCol_Text, text_col);
        const float combo_pad_x = ImMax(style.FramePadding.x, 8.0f);
        ImGui::RenderTextClipped(
            ImVec2(bb.Min.x + combo_pad_x, bb.Min.y + style.FramePadding.y),
            ImVec2(value_x2 - 2.0f, bb.Max.y),
            preview_value, NULL, NULL);
        ImGui::PopStyleColor();
    }
    if (label_size.x > 0.0f)
    {
        ImVec4 lbl_col = !combo_active ? (dark ? ImVec4(0.46f, 0.46f, 0.50f, 1.0f) : ImVec4(0.53f, 0.53f, 0.53f, 1.0f))
                                       : (dark ? ImVec4(0.925f, 0.925f, 0.950f, 1.0f) : ImVec4(0.0f, 0.0f, 0.0f, 1.0f));
        ImGui::PushStyleColor(ImGuiCol_Text, lbl_col);
        ImGui::RenderText(ImVec2(bb.Max.x + style.ItemInnerSpacing.x, bb.Min.y + style.FramePadding.y), label);
        ImGui::PopStyleColor();
    }
}

void PlatinumPushComboPopupStyle(void)
{
    const bool dark = PlatinumIsDarkMode();
    ImGui::PushStyleColor(ImGuiCol_PopupBg, dark ? ImVec4(0.169f, 0.169f, 0.184f, 1.0f) : ImVec4(0.87f, 0.87f, 0.87f, 1.0f));
    ImGui::PushStyleColor(ImGuiCol_Border,  dark ? ImVec4(0.031f, 0.031f, 0.039f, 1.0f) : ImVec4(0.0f, 0.0f, 0.0f, 1.0f));
    ImGui::PushStyleColor(ImGuiCol_Text,    dark ? ImVec4(0.925f, 0.925f, 0.950f, 1.0f) : ImVec4(0.0f, 0.0f, 0.0f, 1.0f));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(2.0f, 3.0f));
    ImGui::PushStyleVar(ImGuiStyleVar_PopupBorderSize, 1.0f);
    ImGui::PushStyleVar(ImGuiStyleVar_PopupRounding, 0.0f);
}

void PlatinumPopComboPopupStyle(void)
{
    ImGui::PopStyleVar(3);
    ImGui::PopStyleColor(3);
}

extern "C" bool CImGui_RenderComboButton(
    const char* label,
    const char* previewValue,
    ImGuiComboFlags flags,
    bool popupOpen,
    ImVec2* outMin,
    ImVec2* outMax)
{
    ImGuiContext& g = *GImGui;
    ImGuiWindow* window = ImGui::GetCurrentWindow();
    if (!window || window->SkipItems)
        return false;

    const ImGuiStyle& style = g.Style;
    const ImGuiID id = window->GetID(label);
    const float arrow_size = (flags & ImGuiComboFlags_NoArrowButton) ? 0.0f : ImGui::GetFrameHeight();
    const char* label_end = ImGui::FindRenderedTextEnd(label);
    const ImVec2 label_size = ImGui::CalcTextSize(label, label_end, false);
    const float preview_width = ((flags & ImGuiComboFlags_WidthFitPreview) && (previewValue != NULL))
        ? ImGui::CalcTextSize(previewValue, NULL, false).x : 0.0f;
    const float w = (flags & ImGuiComboFlags_NoPreview)
        ? arrow_size
        : ((flags & ImGuiComboFlags_WidthFitPreview)
            ? (arrow_size + preview_width + style.FramePadding.x * 2.0f)
            : ImGui::CalcItemWidth());

    const ImRect bb(window->DC.CursorPos, ImVec2(window->DC.CursorPos.x + w, window->DC.CursorPos.y + label_size.y + style.FramePadding.y * 2.0f));
    const ImRect total_bb(bb.Min, ImVec2(bb.Max.x + (label_size.x > 0.0f ? style.ItemInnerSpacing.x + label_size.x : 0.0f), bb.Max.y));
    ImGui::ItemSize(total_bb, style.FramePadding.y);
    if (!ImGui::ItemAdd(total_bb, id, &bb))
        return false;

    bool hovered = false, held = false;
    bool pressed = ImGui::ButtonBehavior(bb, id, &hovered, &held);
    if (!pressed && !popupOpen && !(g.CurrentItemFlags & ImGuiItemFlags_Disabled)
        && g.NavId == id && g.NavCursorVisible
        && (ImGui::IsKeyPressed(ImGuiKey_DownArrow, false) || ImGui::IsKeyPressed(ImGuiKey_UpArrow, false)))
    {
        pressed = true;
    }

    if (outMin) *outMin = bb.Min;
    if (outMax) *outMax = bb.Max;

    const float value_x2 = ImMax(bb.Min.x, bb.Max.x - arrow_size);
    PlatinumRenderComboButton(window, bb, value_x2, label, label_size, previewValue, flags, popupOpen);
    ImGui::RenderNavCursor(bb, id);
    return pressed;
}

extern "C" bool CImGui_BeginNativeComboPopup(const char* name, float minWidth, float maxHeight)
{
    if (!ImGui::IsPopupOpen(name, ImGuiPopupFlags_None))
        ImGui::OpenPopup(name, ImGuiPopupFlags_None);
    PlatinumPushComboPopupStyle();
    ImGui::SetNextWindowPos(ImVec2(0.0f, 0.0f), ImGuiCond_Always);
    ImGui::SetNextWindowSizeConstraints(ImVec2(minWidth, 0.0f), ImVec2(FLT_MAX, maxHeight));
    ImGuiWindowFlags window_flags = ImGuiWindowFlags_AlwaysAutoResize | ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoMove;
    bool open = ImGui::BeginPopup(name, window_flags);
    if (!open)
        PlatinumPopComboPopupStyle();
    return open;
}

extern "C" void CImGui_EndNativeComboPopup(void)
{
    ImGui::EndPopup();
    PlatinumPopComboPopupStyle();
}

void PlatinumRenderSlider(
    ImGuiWindow* window,
    const ImRect& frame_bb,
    const ImRect& grab_bb,
    bool is_active_id,
    bool horizontal)
{
    ImGuiContext& g = *GImGui;
    const bool slider_active = !(g.CurrentItemFlags & ImGuiItemFlags_Disabled);
    float value_norm = 0.0f;
    if (horizontal)
    {
        float grab_center = grab_bb.Min.x + (grab_bb.Max.x - grab_bb.Min.x) * 0.5f;
        float range = frame_bb.Max.x - frame_bb.Min.x;
        value_norm = (range > 0.0f) ? (grab_center - frame_bb.Min.x) / range : 0.0f;
    }
    else
    {
        float grab_center = grab_bb.Min.y + (grab_bb.Max.y - grab_bb.Min.y) * 0.5f;
        float range = frame_bb.Max.y - frame_bb.Min.y;
        value_norm = (range > 0.0f) ? 1.0f - (grab_center - frame_bb.Min.y) / range : 0.0f;
    }
    value_norm = ImClamp(value_norm, 0.0f, 1.0f);

    platinum_draw_slider(
        window->DrawList,
        (int)frame_bb.Min.x, (int)frame_bb.Min.y, (int)frame_bb.Max.x, (int)frame_bb.Max.y,
        value_norm, slider_active && PlatinumIsWindowActive(), is_active_id, horizontal, 0);
}

void PlatinumRenderDisclosureTriangle(
    ImGuiWindow* window,
    const ImVec2& pos,
    float size,
    bool is_open,
    bool depressed)
{
    platinum_draw_disclosure_triangle(
        window->DrawList,
        (int)pos.x, (int)pos.y,
        (int)(pos.x + size), (int)(pos.y + size),
        is_open, PlatinumIsWindowActive(), depressed);
}

void PlatinumRenderMultilineEditFrame(ImGuiWindow* window, const ImRect& frame_bb, ImGuiID id)
{
    ImGuiContext& g = *GImGui;
    const bool is_disabled = (g.CurrentItemFlags & ImGuiItemFlags_Disabled) != 0;
    const bool is_focused = !is_disabled &&
                            ((g.ActiveId == id) ||
                             (g.NavId == id && g.NavCursorVisible));
    platinum_draw_edit_text_frame(
        window->DrawList,
        (int)frame_bb.Min.x, (int)frame_bb.Min.y,
        (int)frame_bb.Max.x, (int)frame_bb.Max.y,
        PlatinumIsWindowActive() && !is_disabled,
        is_focused);
}

void PlatinumRenderSelectableText(
    ImGuiWindow* window,
    const ImVec2& pos,
    const ImVec2& size,
    const ImRect& bb,
    const char* label,
    const char* label_end,
    const ImVec2& label_size,
    bool is_platinum_combo_item,
    bool selected,
    bool show_highlight_text,
    bool disabled,
    bool sel_win_active)
{
    ImGuiContext& g = *GImGui;
    const ImGuiStyle& style = g.Style;

    const bool platinum_invert = !disabled && show_highlight_text && sel_win_active;
    const bool platinum_inactive_sel = !disabled && show_highlight_text && !sel_win_active;
    if (platinum_invert)
        ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(1.0f, 1.0f, 1.0f, 1.0f));
    else if (platinum_inactive_sel)
        ImGui::PushStyleColor(ImGuiCol_Text, PlatinumChrome().inactive_sel_text);

    if (is_platinum_combo_item)
    {
        if (selected)
        {
            const float check_sz = g.FontSize * 0.62f;
            const ImVec2 check_pos(window->Pos.x + 5.0f, pos.y + IM_TRUNC((size.y - check_sz) * 0.5f));
            ImGui::RenderCheckMark(window->DrawList, check_pos, ImGui::GetColorU32(ImGuiCol_Text), check_sz);
        }
        const ImVec2 text_min(window->Pos.x + 20.0f, pos.y + IM_TRUNC((size.y - label_size.y) * 0.5f));
        const ImVec2 text_max(bb.Max.x - 10.0f, pos.y + size.y);
        ImGui::RenderTextClipped(text_min, text_max, label, label_end, &label_size, style.SelectableTextAlign, &bb);
    }
    else
    {
        ImGui::RenderTextClipped(
            pos,
            ImVec2(ImMin(pos.x + size.x, window->WorkRect.Max.x), pos.y + size.y),
            label, label_end, &label_size, style.SelectableTextAlign, &bb);
    }

    if (platinum_invert || platinum_inactive_sel)
        ImGui::PopStyleColor();
}

extern "C" bool CImGui_GetLastInputTextMultilineOverlayInfo(
    const char* label,
    CImGui_MultilineOverlayInfo* outInfo)
{
    if (!outInfo || !GImGui)
        return false;
    outInfo->valid = false;
    outInfo->drawList = nullptr;

    ImGuiContext& g = *GImGui;
    ImGuiWindow* parent = g.CurrentWindow;
    if (!parent || !label)
        return false;

    const ImGuiID id = parent->GetID(label);
    ImGuiWindow* child = nullptr;
    for (int i = parent->DC.ChildWindows.Size - 1; i >= 0; i--)
    {
        ImGuiWindow* candidate = parent->DC.ChildWindows[i];
        if (candidate && candidate->ChildId == id)
        {
            child = candidate;
            break;
        }
    }
    if (!child || !child->DrawList)
        return false;

    ImGuiInputTextState* state = ImGui::GetInputTextState(id);
    const float scrollX = (state && g.ActiveId == id) ? state->Scroll.x : 0.0f;
    const float scrollY = child->Scroll.y;

    const float bezelInset = (g.Style.FrameBorderSize > 0.0f) ? 2.0f : 0.0f;
    outInfo->drawList = child->DrawList;
    outInfo->originX = child->Pos.x + ImMax(0.0f, g.Style.FramePadding.x - bezelInset) - scrollX;
    outInfo->originY = child->Pos.y + ImMax(0.0f, g.Style.FramePadding.y - bezelInset) - scrollY;
    outInfo->clipMinX = child->InnerClipRect.Min.x;
    outInfo->clipMinY = child->InnerClipRect.Min.y;
    outInfo->clipMaxX = child->InnerClipRect.Max.x;
    outInfo->clipMaxY = child->InnerClipRect.Max.y;
    outInfo->lineHeight = g.FontSize;
    outInfo->scrollX = scrollX;
    outInfo->scrollY = scrollY;
    outInfo->cursorByteOffset = (state && g.ActiveId == id) ? state->GetCursorPos() : -1;
    outInfo->selectionStart = (state && g.ActiveId == id) ? state->GetSelectionStart() : -1;
    outInfo->selectionEnd = (state && g.ActiveId == id) ? state->GetSelectionEnd() : -1;
    outInfo->valid = true;
    return true;
}
