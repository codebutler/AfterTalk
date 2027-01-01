// picture_font.cpp
// CImGui
//
// Characters that are small colored pictures, such as emoji. Dear ImGui lets a font take glyphs from more than one
// source (docs/FONTS.md, "Merge mode"), and each source can have its own ImFontLoader, so this one gets its glyphs as
// pixels from the app, one at a time, when a text first needs them.

#include "CImGui.h"
#include "imgui_internal.h"

static CImGui_PictureKindFn  g_PictureKind = nullptr;
static CImGui_PictureLoadFn  g_PictureLoad = nullptr;

// Dear ImGui takes the glyph from the first source of the font that answers with something other than 0.
static int PictureFont_GetGlyphIndex(ImFontAtlas*, ImFontConfig*, ImWchar codepoint)
{
    return (g_PictureKind && g_PictureKind((uint32_t)codepoint) != CImGui_PictureKind_None) ? (int)codepoint : 0;
}

static bool PictureFont_LoadGlyph(ImFontAtlas* atlas, ImFontConfig* src, ImFontBaked* baked, void*, int glyph_index, ImFontGlyph* out_glyph, float* out_advance_x)
{
    const int size = CImGui_PictureSize;
    const float density = src->RasterizerDensity * baked->RasterizerDensity;
    // A bit larger than the letters, in whole pixels of the screen, so that nothing blurs.
    const int edge = ImClamp((int)(baked->Size * 1.12f * density + 0.5f), 1, 256);
    const bool visible = g_PictureKind((uint32_t)glyph_index) == CImGui_PictureKind_Picture;
    const float advance = visible ? (edge + density) / density : 0.0f;
    if (out_advance_x != NULL)
    {
        *out_advance_x = advance;
        return true;
    }
    out_glyph->AdvanceX = advance;
    if (!visible)
        return true;

    static unsigned char picture[size * size * 4];
    if (!g_PictureLoad((uint32_t)glyph_index, picture))
        return false;

    ImFontAtlasRectId pack_id = ImFontAtlasPackAddRect(atlas, edge, edge);
    if (pack_id == ImFontAtlasRectId_Invalid)
        return false;
    ImTextureRect* r = ImFontAtlasPackGetRect(atlas, pack_id);

    // Each pixel is the average of the part of the picture that it covers. Clear pixels have no say in the color.
    ImVector<unsigned char>& pixels = atlas->Builder->TempBuffer;
    pixels.resize(edge * edge * 4);
    const float step = (float)size / edge;
    for (int y = 0; y < edge; y++)
        for (int x = 0; x < edge; x++)
        {
            const float left = x * step, top = y * step, right = left + step, bottom = top + step;
            float red = 0, green = 0, blue = 0, alpha = 0, area = 0;
            for (int v = (int)top; v < size && v < bottom; v++)
                for (int u = (int)left; u < size && u < right; u++)
                {
                    const float part = (ImMin(right, u + 1.0f) - ImMax(left, (float)u)) * (ImMin(bottom, v + 1.0f) - ImMax(top, (float)v));
                    if (part <= 0.0f)
                        continue;
                    const unsigned char* p = picture + (v * size + u) * 4;
                    const float weight = part * p[3];
                    red += weight * p[0]; green += weight * p[1]; blue += weight * p[2];
                    alpha += weight; area += part;
                }
            unsigned char* out = pixels.Data + (y * edge + x) * 4;
            const float scale = alpha > 0.0f ? 1.0f / alpha : 0.0f;
            out[0] = (unsigned char)(red * scale + 0.5f);
            out[1] = (unsigned char)(green * scale + 0.5f);
            out[2] = (unsigned char)(blue * scale + 0.5f);
            out[3] = (unsigned char)(area > 0.0f ? alpha / area + 0.5f : 0.0f);
        }

    // In the middle of the line.
    const float height = edge / density;
    out_glyph->X0 = 0.0f;
    out_glyph->Y0 = ImFloor((baked->Size - height) * 0.5f * density + 0.5f) / density;
    out_glyph->X1 = height;
    out_glyph->Y1 = out_glyph->Y0 + height;
    out_glyph->Visible = true;
    out_glyph->Colored = true; // Drawn in its own colors, not in that of the text.
    out_glyph->PackId = pack_id;
    ImFontAtlasBakedSetFontGlyphBitmap(atlas, baked, src, out_glyph, r, pixels.Data, ImTextureFormat_RGBA32, edge * 4);
    return true;
}

void CImGui_SetPictureFont(CImGui_PictureKindFn kind, CImGui_PictureLoadFn load)
{
    g_PictureKind = kind;
    g_PictureLoad = load;
}

void CImGui_MergePictureFont(ImFont* font)
{
    static ImFontLoader loader;
    loader.Name = "pictures";
    loader.FontSrcGetGlyphIndexFromCodepoint = PictureFont_GetGlyphIndex;
    loader.FontBakedLoadGlyph = PictureFont_LoadGlyph;

    if (!font || !g_PictureKind || !g_PictureLoad)
        return;
    ImFontConfig cfg;
    cfg.MergeMode = true;
    cfg.DstFont = font;
    cfg.FontLoader = &loader;
    cfg.SizePixels = font->LegacySize;
    cfg.PixelSnapH = true;
    ImFormatString(cfg.Name, IM_COUNTOF(cfg.Name), "Pictures");
    font->OwnerAtlas->AddFont(&cfg);
}
