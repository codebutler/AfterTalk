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
    // Each dot of the picture is a square of whole pixels, the same for all, so that it looks as on an old screen. The
    // picture is as near as that allows to the size of the font.
    const int scale = ImClamp((int)(baked->Size * density / size + 0.5f), 1, 16);
    const int edge = scale * size;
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

    ImVector<unsigned char>& pixels = atlas->Builder->TempBuffer;
    pixels.resize(edge * edge * 4);
    for (int y = 0; y < edge; y++)
        for (int x = 0; x < edge; x++)
            memcpy(pixels.Data + (y * edge + x) * 4, picture + (y / scale * size + x / scale) * 4, 4);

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
