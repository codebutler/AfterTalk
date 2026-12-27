// imgui_impl_wasi_bridge.cpp
// Dear ImGui v1.93.1 WebAssembly / WebGL2 bridge for wasm32-unknown-wasip1.
//
// Synchronizes ImGui's dynamic font atlas and custom RGBA textures with the browser's
// WebGL2 host via WASM imports ("aftertalk_gui"), routes browser input/clipboard events
// into ImGuiIO, and exposes zero-copy ImDrawData vertex/index/command packets in linear
// memory for 60 FPS Retina WebGL2 rendering.

#if defined(__wasi__)

#include "imgui.h"
#include "imgui_internal.h"
#include "imgui_impl_wasi_bridge.h"
#include "CImGui.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// MARK: - WASM Host Imports ("aftertalk_gui")

__attribute__((import_module("aftertalk_gui"), import_name("wasi_imgui_create_texture")))
extern uint32_t wasi_imgui_create_texture(const void* pixels, int32_t width, int32_t height, int32_t nearest);

__attribute__((import_module("aftertalk_gui"), import_name("wasi_imgui_update_texture")))
extern void wasi_imgui_update_texture(
    uint32_t texId,
    const void* pixels,
    int32_t fullWidth,
    int32_t fullHeight,
    int32_t rx,
    int32_t ry,
    int32_t rw,
    int32_t rh
);

__attribute__((import_module("aftertalk_gui"), import_name("wasi_imgui_destroy_texture")))
extern void wasi_imgui_destroy_texture(uint32_t texId);

__attribute__((import_module("aftertalk_gui"), import_name("wasi_imgui_set_clipboard")))
extern void wasi_imgui_set_clipboard(const char* text, int32_t len);

// MARK: - Internal State

namespace {

ImVector<CImGui_WasiDrawListDesc> g_drawLists;
ImVector<CImGui_WasiDrawCmd> g_drawCmds;
CImGui_WasiFrameHeader g_frameHeader = {};
ImVector<char> g_clipboardCache;

// Sentinel callbacks registered on ImGuiPlatformIO so CImGui_SetDrawListSamplerNearest()
// emits sampler-mode transitions into the exported WASI draw command stream.
void WasiDrawCallback_SetSamplerNearest(const ImDrawList*, const ImDrawCmd*) {}
void WasiDrawCallback_SetSamplerLinear(const ImDrawList*, const ImDrawCmd*) {}

const char* WasiGetClipboardText(ImGuiContext*) {
    return g_clipboardCache.empty() ? "" : g_clipboardCache.Data;
}

void WasiSetClipboardText(ImGuiContext*, const char* text) {
    g_clipboardCache.clear();
    if (!text || text[0] == '\0') {
        wasi_imgui_set_clipboard("", 0);
        return;
    }
    size_t len = strlen(text);
    g_clipboardCache.resize((int)(len + 1));
    memcpy(g_clipboardCache.Data, text, len);
    g_clipboardCache.Data[len] = '\0';
    wasi_imgui_set_clipboard(g_clipboardCache.Data, (int32_t)len);
}

void WasiUpdateTexture(ImTextureData* tex) {
    if (!tex) return;
    if (tex->Status == ImTextureStatus_WantCreate) {
        IM_ASSERT(tex->TexID == ImTextureID_Invalid);
        IM_ASSERT(tex->Format == ImTextureFormat_RGBA32);
        // Font atlas textures use linear sampling so scaled text stays smooth, while
        // explicit pixel-art icons uploaded via CImGui_CreateTextureRGBA default to nearest.
        uint32_t texId = wasi_imgui_create_texture(tex->GetPixels(), tex->Width, tex->Height, 0);
        tex->SetTexID((ImTextureID)(uintptr_t)texId);
        tex->SetStatus(ImTextureStatus_OK);
    } else if (tex->Status == ImTextureStatus_WantUpdates) {
        uint32_t texId = (uint32_t)(uintptr_t)tex->GetTexID();
        const ImTextureRect& r = tex->UpdateRect;
        wasi_imgui_update_texture(
            texId,
            tex->GetPixels(),
            tex->Width,
            tex->Height,
            (int32_t)r.x,
            (int32_t)r.y,
            (int32_t)r.w,
            (int32_t)r.h
        );
        tex->SetStatus(ImTextureStatus_OK);
    } else if (tex->Status == ImTextureStatus_WantDestroy && tex->UnusedFrames > 0) {
        uint32_t texId = (uint32_t)(uintptr_t)tex->GetTexID();
        if (texId != 0) {
            wasi_imgui_destroy_texture(texId);
        }
        tex->SetTexID(ImTextureID_Invalid);
        tex->SetStatus(ImTextureStatus_Destroyed);
    }
}

} // namespace

// MARK: - C ABI Exports

extern "C" {

ImTextureID CImGui_CreateTextureRGBA(const void* pixels, int width, int height) {
    if (!pixels || width <= 0 || height <= 0) return ImTextureID_Invalid;
    uint32_t texId = wasi_imgui_create_texture(pixels, (int32_t)width, (int32_t)height, 1);
    return texId != 0 ? (ImTextureID)(uintptr_t)texId : ImTextureID_Invalid;
}

void CImGui_DestroyTexture(ImTextureID texID) {
    if (texID == ImTextureID_Invalid) return;
    uint32_t id = (uint32_t)(uintptr_t)texID;
    if (id != 0) {
        wasi_imgui_destroy_texture(id);
    }
}

void CImGui_WASI_Init(float width, float height, float dpiScale, bool macOSBehaviors) {
    ImGuiIO& io = ImGui::GetIO();
    io.BackendPlatformName = "imgui_impl_wasi";
    io.BackendRendererName = "imgui_impl_webgl2";
    io.BackendFlags |= ImGuiBackendFlags_RendererHasTextures;
    io.BackendFlags |= ImGuiBackendFlags_HasMouseCursors;
    io.ConfigMacOSXBehaviors = macOSBehaviors;
    io.DisplaySize = ImVec2(width > 1.0f ? width : 1.0f, height > 1.0f ? height : 1.0f);
    float s = dpiScale >= 0.5f ? dpiScale : 1.0f;
    io.DisplayFramebufferScale = ImVec2(s, s);
    io.AppFocused = true;

    ImGuiPlatformIO& pio = ImGui::GetPlatformIO();
    pio.Renderer_TextureMaxWidth = 4096;
    pio.Renderer_TextureMaxHeight = 4096;
    pio.Platform_GetClipboardTextFn = WasiGetClipboardText;
    pio.Platform_SetClipboardTextFn = WasiSetClipboardText;
    pio.DrawCallback_SetSamplerNearest = WasiDrawCallback_SetSamplerNearest;
    pio.DrawCallback_SetSamplerLinear = WasiDrawCallback_SetSamplerLinear;
}

void CImGui_WASI_Shutdown(void) {
    ImGuiPlatformIO& pio = ImGui::GetPlatformIO();
    for (ImTextureData* tex : pio.Textures) {
        if (tex && tex->RefCount == 1) {
            uint32_t texId = (uint32_t)(uintptr_t)tex->GetTexID();
            if (texId != 0) {
                wasi_imgui_destroy_texture(texId);
            }
            tex->SetTexID(ImTextureID_Invalid);
            tex->SetStatus(ImTextureStatus_Destroyed);
        }
    }
    g_drawLists.clear();
    g_drawCmds.clear();
}

void CImGui_WASI_NewFrame(float dt, float width, float height, float dpiScale) {
    ImGuiIO& io = ImGui::GetIO();
    io.DeltaTime = (dt > 0.0001f && dt < 0.25f) ? dt : (1.0f / 60.0f);
    io.DisplaySize = ImVec2(width > 1.0f ? width : 1.0f, height > 1.0f ? height : 1.0f);
    float s = dpiScale >= 0.5f ? dpiScale : 1.0f;
    io.DisplayFramebufferScale = ImVec2(s, s);
}

const CImGui_WasiFrameHeader* CImGui_WASI_EndFrameAndBuildPacket(void) {
    ImGui::Render();
    ImDrawData* dd = ImGui::GetDrawData();

    g_drawLists.clear();
    g_drawCmds.clear();

    if (dd && dd->Textures != nullptr) {
        for (ImTextureData* tex : *dd->Textures) {
            if (tex && tex->Status != ImTextureStatus_OK) {
                WasiUpdateTexture(tex);
            }
        }
    }

    if (dd && dd->Valid) {
        g_drawLists.reserve(dd->CmdLists.Size);
        for (int n = 0; n < dd->CmdLists.Size; n++) {
            const ImDrawList* list = dd->CmdLists[n];
            uint32_t cmdStart = (uint32_t)g_drawCmds.Size;
            uint32_t activeSamplerMode = 0; // 0 = texture default

            for (int i = 0; i < list->CmdBuffer.Size; i++) {
                const ImDrawCmd& pcmd = list->CmdBuffer[i];
                if (pcmd.UserCallback != nullptr) {
                    if (pcmd.UserCallback == WasiDrawCallback_SetSamplerNearest) {
                        activeSamplerMode = 1;
                    } else if (pcmd.UserCallback == WasiDrawCallback_SetSamplerLinear) {
                        activeSamplerMode = 2;
                    } else if (pcmd.UserCallback == ImDrawCallback_ResetRenderState) {
                        activeSamplerMode = 0;
                    }
                    continue;
                }
                if (pcmd.ElemCount == 0) continue;

                CImGui_WasiDrawCmd outCmd;
                outCmd.clipMinX = pcmd.ClipRect.x;
                outCmd.clipMinY = pcmd.ClipRect.y;
                outCmd.clipMaxX = pcmd.ClipRect.z;
                outCmd.clipMaxY = pcmd.ClipRect.w;
                outCmd.textureId = (uint32_t)(uintptr_t)pcmd.GetTexID();
                outCmd.elemCount = pcmd.ElemCount;
                outCmd.idxOffset = pcmd.IdxOffset;
                outCmd.vtxOffset = pcmd.VtxOffset;
                outCmd.samplerMode = activeSamplerMode;
                g_drawCmds.push_back(outCmd);
            }

            uint32_t cmdCount = (uint32_t)g_drawCmds.Size - cmdStart;
            if (cmdCount == 0) continue;

            CImGui_WasiDrawListDesc desc;
            desc.vtxPtr = (uint32_t)(uintptr_t)list->VtxBuffer.Data;
            desc.vtxByteSize = (uint32_t)(list->VtxBuffer.Size * (int)sizeof(ImDrawVert));
            desc.idxPtr = (uint32_t)(uintptr_t)list->IdxBuffer.Data;
            desc.idxByteSize = (uint32_t)(list->IdxBuffer.Size * (int)sizeof(ImDrawIdx));
            desc.cmdOffset = cmdStart;
            desc.cmdCount = cmdCount;
            g_drawLists.push_back(desc);
        }

        g_frameHeader.displayPosX = dd->DisplayPos.x;
        g_frameHeader.displayPosY = dd->DisplayPos.y;
        g_frameHeader.displaySizeX = dd->DisplaySize.x;
        g_frameHeader.displaySizeY = dd->DisplaySize.y;
        g_frameHeader.fbScaleX = dd->FramebufferScale.x;
        g_frameHeader.fbScaleY = dd->FramebufferScale.y;
    } else {
        ImGuiIO& io = ImGui::GetIO();
        g_frameHeader.displayPosX = 0.0f;
        g_frameHeader.displayPosY = 0.0f;
        g_frameHeader.displaySizeX = io.DisplaySize.x;
        g_frameHeader.displaySizeY = io.DisplaySize.y;
        g_frameHeader.fbScaleX = io.DisplayFramebufferScale.x;
        g_frameHeader.fbScaleY = io.DisplayFramebufferScale.y;
    }

    g_frameHeader.listCount = (uint32_t)g_drawLists.Size;
    g_frameHeader.listsPtr = g_drawLists.empty() ? 0 : (uint32_t)(uintptr_t)g_drawLists.Data;
    g_frameHeader.cmdCount = (uint32_t)g_drawCmds.Size;
    g_frameHeader.cmdsPtr = g_drawCmds.empty() ? 0 : (uint32_t)(uintptr_t)g_drawCmds.Data;
    g_frameHeader.mouseCursor = (uint32_t)ImGui::GetMouseCursor();
    g_frameHeader.isDarkMode = PlatinumIsDarkMode() ? 1u : 0u;
    g_frameHeader.wantTextInput = ImGui::GetIO().WantTextInput ? 1u : 0u;
    g_frameHeader.idxSize = (uint32_t)sizeof(ImDrawIdx);

    return &g_frameHeader;
}

void CImGui_WASI_AddMousePos(float x, float y) {
    ImGui::GetIO().AddMousePosEvent(x, y);
}

void CImGui_WASI_AddMouseButton(int button, bool down) {
    if (button >= 0 && button < ImGuiMouseButton_COUNT) {
        ImGui::GetIO().AddMouseButtonEvent(button, down);
    }
}

void CImGui_WASI_AddMouseWheel(float dx, float dy) {
    ImGui::GetIO().AddMouseWheelEvent(dx, dy);
}

void CImGui_WASI_AddKey(int imguiKey, bool down) {
    if (imguiKey > ImGuiKey_None && imguiKey < ImGuiKey_NamedKey_END) {
        ImGui::GetIO().AddKeyEvent((ImGuiKey)imguiKey, down);
    }
}

void CImGui_WASI_AddModifiers(bool ctrl, bool shift, bool alt, bool superMod) {
    ImGuiIO& io = ImGui::GetIO();
    io.AddKeyEvent(ImGuiMod_Ctrl, ctrl);
    io.AddKeyEvent(ImGuiMod_Shift, shift);
    io.AddKeyEvent(ImGuiMod_Alt, alt);
    io.AddKeyEvent(ImGuiMod_Super, superMod);
}

void CImGui_WASI_AddTextUTF8(const char* utf8, int len) {
    if (!utf8 || len <= 0) return;
    ImVector<char> tmp;
    tmp.resize(len + 1);
    memcpy(tmp.Data, utf8, (size_t)len);
    tmp.Data[len] = '\0';
    ImGui::GetIO().AddInputCharactersUTF8(tmp.Data);
}

void CImGui_WASI_SetClipboardCache(const char* utf8, int len) {
    g_clipboardCache.clear();
    if (!utf8 || len <= 0) return;
    g_clipboardCache.resize(len + 1);
    memcpy(g_clipboardCache.Data, utf8, (size_t)len);
    g_clipboardCache.Data[len] = '\0';
}

void CImGui_WASI_SetFocused(bool focused) {
    ImGuiIO& io = ImGui::GetIO();
    io.AppFocused = focused;
    io.AddFocusEvent(focused);
}

bool CImGui_WASI_HitTest(float x, float y) {
    ImGuiContext* ctx = ImGui::GetCurrentContext();
    if (!ctx) return false;
    // Active widget drag, window move/resize, or open popup/modal always captures pointer events.
    if (ctx->ActiveId != 0 || ctx->MovingWindow != nullptr || ctx->OpenPopupStack.Size > 0) {
        return true;
    }
    const float borderPad = 4.0f;
    for (int i = 0; i < ctx->Windows.Size; i++) {
        ImGuiWindow* w = ctx->Windows[i];
        if (!w || !w->WasActive || w->Hidden || w->IsFallbackWindow) continue;
        if ((w->Flags & ImGuiWindowFlags_NoInputs) != 0) continue;
        if ((w->Flags & ImGuiWindowFlags_Tooltip) != 0) continue;
        if (w->ChildId != 0) continue;
        ImRect r = w->Rect();
        if (x >= (r.Min.x - borderPad) && x <= (r.Max.x + borderPad) &&
            y >= (r.Min.y - borderPad) && y <= (r.Max.y + borderPad)) {
            return true;
        }
    }
    return false;
}

int CImGui_WASI_GetWindowRects(float* outXYWH, int maxRects) {
    ImGuiContext* ctx = ImGui::GetCurrentContext();
    if (!ctx || !outXYWH || maxRects <= 0) return 0;
    int count = 0;
    for (int i = 0; i < ctx->Windows.Size && count < maxRects; i++) {
        ImGuiWindow* w = ctx->Windows[i];
        if (!w || !w->WasActive || w->Hidden || w->IsFallbackWindow) continue;
        if ((w->Flags & ImGuiWindowFlags_NoInputs) != 0) continue;
        if ((w->Flags & ImGuiWindowFlags_Tooltip) != 0) continue;
        if (w->ChildId != 0) continue;
        ImRect r = w->Rect();
        outXYWH[count * 4 + 0] = r.Min.x;
        outXYWH[count * 4 + 1] = r.Min.y;
        outXYWH[count * 4 + 2] = r.GetWidth();
        outXYWH[count * 4 + 3] = r.GetHeight();
        count++;
    }
    return count;
}

} // extern "C"

#endif // defined(__wasi__)
