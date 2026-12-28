#ifndef IMGUI_IMPL_WASI_BRIDGE_H
#define IMGUI_IMPL_WASI_BRIDGE_H

#if defined(__wasi__)

#include "imgui.h"
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Describes one Dear ImGui draw list inside WASM linear memory for zero-copy WebGL2 upload.
typedef struct CImGui_WasiDrawListDesc {
    uint32_t vtxPtr;      // Byte offset in WASM linear memory to ImDrawVert[] (20 bytes/vertex)
    uint32_t vtxByteSize; // Total vertex buffer size in bytes
    uint32_t idxPtr;      // Byte offset in WASM linear memory to ImDrawIdx[] (2 bytes/index)
    uint32_t idxByteSize; // Total index buffer size in bytes
    uint32_t cmdOffset;   // Starting index into the flattened CImGui_WasiDrawCmd[] array
    uint32_t cmdCount;    // Number of draw commands in this list
} CImGui_WasiDrawListDesc;

/// Describes one indexed WebGL2 draw call with scissor rect, texture handle, and sampler mode.
typedef struct CImGui_WasiDrawCmd {
    float clipMinX;
    float clipMinY;
    float clipMaxX;
    float clipMaxY;
    uint32_t textureId;
    uint32_t elemCount;
    uint32_t idxOffset;
    uint32_t vtxOffset;
    uint32_t samplerMode; // 0 = texture default, 1 = force nearest, 2 = force linear
} CImGui_WasiDrawCmd;

/// Top-level per-frame render packet returned to the browser WebGL2 host after ImGui::Render().
typedef struct CImGui_WasiFrameHeader {
    float displayPosX;
    float displayPosY;
    float displaySizeX;
    float displaySizeY;
    float fbScaleX;
    float fbScaleY;
    uint32_t listCount;
    uint32_t listsPtr;      // Pointer to CImGui_WasiDrawListDesc[listCount]
    uint32_t cmdCount;
    uint32_t cmdsPtr;       // Pointer to CImGui_WasiDrawCmd[cmdCount]
    uint32_t mouseCursor;   // ImGuiMouseCursor enum value
    uint32_t isDarkMode;    // 0 = Light Platinum, 1 = Dark Platinum
    uint32_t wantTextInput; // 1 when a text input has keyboard focus
    uint32_t idxSize;       // sizeof(ImDrawIdx), always 2
} CImGui_WasiFrameHeader;

/// Describes one active visible top-level Dear ImGui root window for multi-window hosts.
/// Fixed 4-byte-aligned 48-byte layout in WASM linear memory, ordered back-to-front by zOrder.
typedef struct CImGui_WasiWindowDesc {
    uint32_t id;             // Stable ImGuiWindow->ID (offset 0)
    float x;                 // Window Pos.x in desktop logical px (offset 4)
    float y;                 // Window Pos.y in desktop logical px (offset 8)
    float w;                 // Window Size.x in desktop logical px (offset 12)
    float h;                 // Window Size.y in desktop logical px (offset 16)
    uint32_t flags;          // bit0=isPopup, bit1=isModal, bit2=isTooltip, bit3=isCollapsed, bit4=isFocused, bit5=noTaskbar (offset 20)
    uint32_t titlePtr;       // UTF-8 clean display title (## suffix stripped) in WASM memory (offset 24)
    uint32_t titleLen;       // Byte length of title (offset 28)
    uint32_t listIdxOffset;  // Offset into uint32_t windowListIndices[] (offset 32)
    uint32_t listIdxCount;   // Number of CImGui_WasiDrawListDesc indices owned by this root window (offset 36)
    uint32_t zOrder;         // 0 = backmost, increasing toward frontmost (offset 40)
    uint32_t reserved;       // 0 (offset 44) -> total 48 bytes
} CImGui_WasiWindowDesc;

/// Per-frame multi-window packet mapping active visible root windows to draw-list indices
/// inside `CImGui_WasiFrameHeader.listsPtr`. Fixed 4-byte-aligned 16-byte layout.
typedef struct CImGui_WasiWindowsHeader {
    uint32_t windowCount;       // Number of active visible top-level root windows (offset 0)
    uint32_t windowsPtr;        // Pointer to CImGui_WasiWindowDesc[windowCount] (offset 4)
    uint32_t listIndicesCount;  // Total entries in windowListIndices[] (offset 8)
    uint32_t listIndicesPtr;    // Pointer to uint32_t[listIndicesCount] (offset 12) -> total 16 bytes
} CImGui_WasiWindowsHeader;

void CImGui_WASI_Init(float width, float height, float dpiScale, bool macOSBehaviors);
void CImGui_WASI_Shutdown(void);
void CImGui_WASI_NewFrame(float dt, float width, float height, float dpiScale);
const CImGui_WasiFrameHeader* CImGui_WASI_EndFrameAndBuildPacket(void);
const CImGui_WasiWindowsHeader* CImGui_WASI_GetWindowsPacket(void);
void CImGui_WASI_FocusWindowByID(uint32_t id);
void CImGui_WASI_SetWindowPosByID(uint32_t id, float x, float y);
int32_t CImGui_WASI_GetWindowNameByID(uint32_t id, char* outBuf, int32_t outCap);

void CImGui_WASI_AddMousePos(float x, float y);
void CImGui_WASI_AddMouseButton(int button, bool down);
void CImGui_WASI_AddMouseWheel(float dx, float dy);
void CImGui_WASI_AddKey(int imguiKey, bool down);
void CImGui_WASI_AddModifiers(bool ctrl, bool shift, bool alt, bool superMod);
void CImGui_WASI_AddTextUTF8(const char* utf8, int len);
void CImGui_WASI_SetClipboardCache(const char* utf8, int len);
void CImGui_WASI_SetFocused(bool focused);
bool CImGui_WASI_HitTest(float x, float y);
int CImGui_WASI_GetWindowRects(float* outXYWH, int maxRects);

#ifdef __cplusplus
}
#endif

#endif /* defined(__wasi__) */
#endif /* IMGUI_IMPL_WASI_BRIDGE_H */
