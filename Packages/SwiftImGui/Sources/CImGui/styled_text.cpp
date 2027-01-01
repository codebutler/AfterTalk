// styled_text.cpp
// CImGui
//
// Bold and italic text from a plain font, and where a text field shows its text.

#include "CImGui.h"
#include "imgui_internal.h"

extern "C" float CImGui_InputTextScrollX(ImGuiID fieldID)
{
    if (!GImGui || GImGui->ActiveId != fieldID)
        return 0.0f;
    const ImGuiInputTextState* state = ImGui::GetInputTextState(fieldID);
    return state ? state->Scroll.x : 0.0f;
}

extern "C" void CImGui_AddStyledText(ImDrawList* drawList, ImFont* font, float fontSize, float x, float y, ImU32 color, const char* text, bool bold, bool italic)
{
    // Pictures are drawn in white, whatever the color of the text (ImFontGlyph::Colored).
    const ImU32 rgb = ~(ImU32)IM_COL32_A_MASK;
    const bool tellsPictures = (color & rgb) != rgb;
    const int first = drawList->VtxBuffer.Size;
    drawList->AddText(font, fontSize, ImVec2(x, y), color, text);
    if (bold)
    {
        const int second = drawList->VtxBuffer.Size;
        drawList->AddText(font, fontSize, ImVec2(x, y), color, text);
        for (int i = second; i < drawList->VtxBuffer.Size; i++)
        {
            ImDrawVert& corner = drawList->VtxBuffer[i];
            corner.pos.x += 0.85f;
            if (tellsPictures && (corner.col & rgb) == rgb)
                corner.col &= rgb;
        }
    }
    if (italic)
    {
        const float baseline = y + fontSize * 0.8f;
        for (int i = first; i < drawList->VtxBuffer.Size; i++)
        {
            ImDrawVert& corner = drawList->VtxBuffer[i];
            if (!tellsPictures || (corner.col & rgb) != rgb)
                corner.pos.x += (baseline - corner.pos.y) * 0.22f;
        }
    }
}
