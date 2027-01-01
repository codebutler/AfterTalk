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

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static_assert(sizeof(CImGui_WasiWindowDesc) == 48, "CImGui_WasiWindowDesc ABI size must be 48 bytes");
static_assert(offsetof(CImGui_WasiWindowDesc, id) == 0, "CImGui_WasiWindowDesc.id offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, x) == 4, "CImGui_WasiWindowDesc.x offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, y) == 8, "CImGui_WasiWindowDesc.y offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, w) == 12, "CImGui_WasiWindowDesc.w offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, h) == 16, "CImGui_WasiWindowDesc.h offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, flags) == 20, "CImGui_WasiWindowDesc.flags offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, titlePtr) == 24, "CImGui_WasiWindowDesc.titlePtr offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, titleLen) == 28, "CImGui_WasiWindowDesc.titleLen offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, listIdxOffset) == 32, "CImGui_WasiWindowDesc.listIdxOffset offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, listIdxCount) == 36, "CImGui_WasiWindowDesc.listIdxCount offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, zOrder) == 40, "CImGui_WasiWindowDesc.zOrder offset mismatch");
static_assert(offsetof(CImGui_WasiWindowDesc, reserved) == 44, "CImGui_WasiWindowDesc.reserved offset mismatch");

static_assert(sizeof(CImGui_WasiWindowsHeader) == 16, "CImGui_WasiWindowsHeader ABI size must be 16 bytes");
static_assert(offsetof(CImGui_WasiWindowsHeader, windowCount) == 0, "CImGui_WasiWindowsHeader.windowCount offset mismatch");
static_assert(offsetof(CImGui_WasiWindowsHeader, windowsPtr) == 4, "CImGui_WasiWindowsHeader.windowsPtr offset mismatch");
static_assert(offsetof(CImGui_WasiWindowsHeader, listIndicesCount) == 8, "CImGui_WasiWindowsHeader.listIndicesCount offset mismatch");
static_assert(offsetof(CImGui_WasiWindowsHeader, listIndicesPtr) == 12, "CImGui_WasiWindowsHeader.listIndicesPtr offset mismatch");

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
ImVector<CImGui_WasiWindowDesc> g_windows;
ImVector<uint32_t> g_windowListIndices;
ImVector<char> g_windowTitles;
CImGui_WasiWindowsHeader g_windowsHeader = {};
ImVector<char> g_clipboardCache;

struct DrawListOwnerEntry {
    const ImDrawList* drawList;
    ImGuiWindow* rootWindow;
};

static ImGuiWindow* FindDrawListOwnerRoot(const ImVector<DrawListOwnerEntry>& owners, const ImDrawList* dl) {
    for (int i = 0; i < owners.Size; i++) {
        if (owners[i].drawList == dl) {
            return owners[i].rootWindow;
        }
    }
    return nullptr;
}

static bool IsExportableRootWindow(const ImGuiWindow* w) {
    if (!w) return false;
    // Root windows only (child windows are grouped into their owning RootWindow).
    if (w->RootWindow != w) return false;
    // Collapsed (WindowShade) Platinum windows set SkipItems = true while remaining
    // visible as a 22px titlebar (`w->Size.y == TitleBarHeight + 3`), so allow them
    // when Collapsed is true while still filtering hidden/inactive/fallback windows.
    if (!w->Active || w->Hidden || w->IsFallbackWindow) return false;
    if (w->SkipItems && !w->Collapsed) return false;
    if (w->Size.x <= 0.0f || w->Size.y <= 0.0f) return false;
    return true;
}

static int FindRootWindowIndex(const ImVector<ImGuiWindow*>& roots, const ImGuiWindow* target) {
    for (int i = 0; i < roots.Size; i++) {
        if (roots[i] == target) {
            return i;
        }
    }
    return -1;
}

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
    io.BackendFlags |= ImGuiBackendFlags_RendererHasVtxOffset;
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
    g_windows.clear();
    g_windowListIndices.clear();
    g_windowTitles.clear();
    g_windowsHeader = {};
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
    ImGuiContext* ctx = ImGui::GetCurrentContext();

    g_drawLists.clear();
    g_drawCmds.clear();
    g_windows.clear();
    g_windowListIndices.clear();
    g_windowTitles.clear();
    g_windowsHeader = {};

    if (dd && dd->Textures != nullptr) {
        for (ImTextureData* tex : *dd->Textures) {
            if (tex && tex->Status != ImTextureStatus_OK) {
                WasiUpdateTexture(tex);
            }
        }
    }

    // Build ImDrawList* -> RootWindow lookup from GImGui->Windows (already sorted in display order
    // by ImGui::EndFrame) so every emitted CImGui_WasiDrawListDesc maps cleanly to its root window.
    ImVector<DrawListOwnerEntry> drawListOwners;
    const ImDrawList* fgDrawList = nullptr;
    if (ctx) {
        drawListOwners.reserve(ctx->Windows.Size);
        for (int i = 0; i < ctx->Windows.Size; i++) {
            ImGuiWindow* w = ctx->Windows[i];
            if (w && w->DrawList && w->RootWindow) {
                DrawListOwnerEntry entry;
                entry.drawList = w->DrawList;
                entry.rootWindow = w->RootWindow;
                drawListOwners.push_back(entry);
            }
        }
        if (ctx->Viewports.Size > 0 && ctx->Viewports[0] != nullptr) {
            fgDrawList = ctx->Viewports[0]->BgFgDrawLists[1];
        }
    }

    ImVector<ImGuiWindow*> emittedListOwners;
    int32_t fgListIdx = -1;

    if (dd && dd->Valid) {
        g_drawLists.reserve(dd->CmdLists.Size);
        emittedListOwners.reserve(dd->CmdLists.Size);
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
            uint32_t outListIdx = (uint32_t)g_drawLists.Size;
            g_drawLists.push_back(desc);

            ImGuiWindow* ownerRoot = FindDrawListOwnerRoot(drawListOwners, list);
            if (!ownerRoot && fgDrawList != nullptr && list == fgDrawList) {
                fgListIdx = (int32_t)outListIdx;
            }
            emittedListOwners.push_back(ownerRoot);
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

    // Build per-window multi-viewport packet in exact back-to-front render order.
    // Because ImGui::Render() emits each root window + its children contiguously into Layer 0
    // (normal windows in g.Windows order, then top-most nav targets) followed by Layer 1
    // (tooltips), first-appearance order in `emittedListOwners` matches final Z-order 1:1
    // and guarantees every emitted root window owns at least one non-empty draw list.
    if (ctx && !emittedListOwners.empty()) {
        ImVector<ImGuiWindow*> orderedRoots;
        orderedRoots.reserve(ctx->Windows.Size);
        for (int li = 0; li < emittedListOwners.Size; li++) {
            ImGuiWindow* root = emittedListOwners[li];
            if (!IsExportableRootWindow(root)) continue;
            if (FindRootWindowIndex(orderedRoots, root) < 0) {
                orderedRoots.push_back(root);
            }
        }

        // Attach a non-empty foreground draw list to the active popup, focused root window,
        // topmost window, or (if no windows are visible) a synthetic topmost overlay.
        int fgTargetRootIdx = -1;
        if (fgListIdx >= 0) {
            if (ctx->OpenPopupStack.Size > 0) {
                ImGuiWindow* popupWin = ctx->OpenPopupStack.back().Window;
                if (popupWin && popupWin->RootWindow) {
                    fgTargetRootIdx = FindRootWindowIndex(orderedRoots, popupWin->RootWindow);
                }
            }
            if (fgTargetRootIdx < 0 && ctx->NavWindow && ctx->NavWindow->RootWindow) {
                fgTargetRootIdx = FindRootWindowIndex(orderedRoots, ctx->NavWindow->RootWindow);
            }
            if (fgTargetRootIdx < 0 && orderedRoots.Size > 0) {
                fgTargetRootIdx = orderedRoots.Size - 1;
            }
        }

        ImVector<uint32_t> titleOffsets;
        titleOffsets.reserve(orderedRoots.Size + 1);
        g_windows.reserve(orderedRoots.Size + 1);
        g_windowListIndices.reserve(emittedListOwners.Size);

        for (int ri = 0; ri < orderedRoots.Size; ri++) {
            ImGuiWindow* w = orderedRoots[ri];
            uint32_t listIdxStart = (uint32_t)g_windowListIndices.Size;
            for (int li = 0; li < emittedListOwners.Size; li++) {
                if (emittedListOwners[li] == w) {
                    g_windowListIndices.push_back((uint32_t)li);
                }
            }
            if (fgListIdx >= 0 && ri == fgTargetRootIdx) {
                g_windowListIndices.push_back((uint32_t)fgListIdx);
            }
            uint32_t listIdxCount = (uint32_t)g_windowListIndices.Size - listIdxStart;
            if (listIdxCount == 0) continue;

            // Strip Dear ImGui's ## / ### ID suffix into the per-frame title buffer.
            const char* rawName = w->Name ? w->Name : "";
            const char* titleEnd = ImGui::FindRenderedTextEnd(rawName);
            uint32_t titleLen = (uint32_t)(titleEnd - rawName);
            uint32_t titleOffset = (uint32_t)g_windowTitles.Size;
            if (titleLen > 0) {
                int oldSize = g_windowTitles.Size;
                g_windowTitles.resize(oldSize + (int)titleLen + 1);
                memcpy(g_windowTitles.Data + oldSize, rawName, titleLen);
                g_windowTitles.Data[oldSize + (int)titleLen] = '\0';
            } else {
                g_windowTitles.push_back('\0');
            }
            titleOffsets.push_back(titleOffset);

            const bool isPopup = (w->Flags & ImGuiWindowFlags_Popup) != 0;
            const bool isModal = (w->Flags & ImGuiWindowFlags_Modal) != 0;
            const bool isTooltip = (w->Flags & ImGuiWindowFlags_Tooltip) != 0;
            const bool isCollapsed = w->Collapsed;
            const bool isFocused = (ctx->NavWindow != nullptr && ctx->NavWindow->RootWindow == w);
            const bool noTaskbar = isPopup || isTooltip || ((w->Flags & ImGuiWindowFlags_NoTitleBar) != 0);

            uint32_t flags = 0;
            if (isPopup)     flags |= (1u << 0);
            if (isModal)     flags |= (1u << 1);
            if (isTooltip)   flags |= (1u << 2);
            if (isCollapsed) flags |= (1u << 3);
            if (isFocused)   flags |= (1u << 4);
            if (noTaskbar)   flags |= (1u << 5);

            // Platinum WDEF 64 outer borders & MDEF popup frames draw strictly inside
            // [w->Pos, w->Pos + w->Size], and collapsed Platinum windows already shrink
            // w->Size.y to the 22px WindowShade titlebar height (`TitleBarHeight + 3`).
            CImGui_WasiWindowDesc winDesc;
            winDesc.id = (uint32_t)w->ID;
            winDesc.x = w->Pos.x;
            winDesc.y = w->Pos.y;
            winDesc.w = w->Size.x;
            winDesc.h = w->Size.y;
            winDesc.flags = flags;
            winDesc.titlePtr = 0; // Patched below once g_windowTitles buffer is finalized
            winDesc.titleLen = titleLen;
            winDesc.listIdxOffset = listIdxStart;
            winDesc.listIdxCount = listIdxCount;
            winDesc.zOrder = (uint32_t)g_windows.Size;
            winDesc.reserved = 0;
            g_windows.push_back(winDesc);
        }

        // If GetForegroundDrawList() has geometry with no active visible root windows,
        // expose it as a topmost synthetic overlay so foreground drawing is never dropped.
        if (fgListIdx >= 0 && fgTargetRootIdx < 0) {
            uint32_t listIdxStart = (uint32_t)g_windowListIndices.Size;
            g_windowListIndices.push_back((uint32_t)fgListIdx);
            uint32_t titleOffset = (uint32_t)g_windowTitles.Size;
            g_windowTitles.push_back('\0');
            titleOffsets.push_back(titleOffset);

            CImGui_WasiWindowDesc overlayDesc;
            overlayDesc.id = 0xFFFFFFFEu;
            overlayDesc.x = g_frameHeader.displayPosX;
            overlayDesc.y = g_frameHeader.displayPosY;
            overlayDesc.w = g_frameHeader.displaySizeX;
            overlayDesc.h = g_frameHeader.displaySizeY;
            overlayDesc.flags = (1u << 5); // noTaskbar
            overlayDesc.titlePtr = 0;
            overlayDesc.titleLen = 0;
            overlayDesc.listIdxOffset = listIdxStart;
            overlayDesc.listIdxCount = 1;
            overlayDesc.zOrder = (uint32_t)g_windows.Size;
            overlayDesc.reserved = 0;
            g_windows.push_back(overlayDesc);
        }

        // Finalize title pointers now that g_windowTitles will not reallocate until next frame.
        const uintptr_t titleBase = g_windowTitles.empty() ? 0 : (uintptr_t)g_windowTitles.Data;
        for (int i = 0; i < g_windows.Size; i++) {
            g_windows[i].titlePtr = titleBase ? (uint32_t)(titleBase + titleOffsets[i]) : 0u;
        }

        g_windowsHeader.windowCount = (uint32_t)g_windows.Size;
        g_windowsHeader.windowsPtr = g_windows.empty() ? 0u : (uint32_t)(uintptr_t)g_windows.Data;
        g_windowsHeader.listIndicesCount = (uint32_t)g_windowListIndices.Size;
        g_windowsHeader.listIndicesPtr = g_windowListIndices.empty() ? 0u : (uint32_t)(uintptr_t)g_windowListIndices.Data;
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

const CImGui_WasiWindowsHeader* CImGui_WASI_GetWindowsPacket(void) {
    return &g_windowsHeader;
}

void CImGui_WASI_FocusWindowByID(uint32_t id) {
    if (!GImGui) return;
    ImGuiWindow* w = ImGui::FindWindowByID((ImGuiID)id);
    if (!w) return;
    ImGui::FocusWindow(w);
    ImGui::BringWindowToDisplayFront(w);
}

void CImGui_WASI_SetWindowPosByID(uint32_t id, float x, float y) {
    if (!GImGui) return;
    ImGuiWindow* w = ImGui::FindWindowByID((ImGuiID)id);
    if (!w) return;
    ImGui::SetWindowPos(w, ImVec2(x, y), ImGuiCond_Always);
}

int32_t CImGui_WASI_GetWindowNameByID(uint32_t id, char* outBuf, int32_t outCap) {
    if (!GImGui || !outBuf || outCap <= 0) return 0;
    ImGuiWindow* w = ImGui::FindWindowByID((ImGuiID)id);
    if (!w || !w->Name) {
        outBuf[0] = '\0';
        return 0;
    }
    size_t len = strlen(w->Name);
    size_t maxCopy = (size_t)(outCap - 1);
    size_t copyLen = len < maxCopy ? len : maxCopy;
    if (copyLen > 0) {
        memcpy(outBuf, w->Name, copyLen);
    }
    outBuf[copyLen] = '\0';
    return (int32_t)copyLen;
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
