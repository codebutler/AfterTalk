#ifndef CIMGUI_H
#define CIMGUI_H

#include "imgui.h"
#include "platinum_cdef.h"
#include <stdint.h>

#if __APPLE__
  #include "imgui_impl_metal_bridge.h"
#elif defined(__wasi__)
  #include "imgui_impl_wasi_bridge.h"
#else
  #include "imgui_impl_sdl3.h"
  #include "imgui_impl_opengl3.h"
#endif

// Load the default vector font at the given pixel size.
// Unlike the bitmap font, the vector font scales cleanly to any size,
// which is important for Retina/high-DPI displays.
inline void CImGui_LoadDefaultVectorFont(float sizePixels) {
    ImFontConfig config;
    config.SizePixels = sizePixels;
    ImGui::GetIO().Fonts->AddFontDefaultVector(&config);
}

// Load a TTF font from a file path at the given pixel size.
inline ImFont* CImGui_LoadFontFromFile(const char* path, float sizePixels) {
    return ImGui::GetIO().Fonts->AddFontFromFileTTF(path, sizePixels);
}

// Load a TTF font from an in-memory buffer at the given pixel size.
// Copies `data` into Dear ImGui-owned memory so the caller may free its buffer immediately.
inline ImFont* CImGui_LoadFontFromMemory(const void* data, int dataSize, float sizePixels) {
    if (!data || dataSize <= 0) return nullptr;
    void* copy = IM_ALLOC((size_t)dataSize);
    if (!copy) return nullptr;
    memcpy(copy, data, (size_t)dataSize);
    ImFontConfig cfg;
    cfg.FontDataOwnedByAtlas = true;
    return ImGui::GetIO().Fonts->AddFontFromMemoryTTF(copy, dataSize, sizePixels, &cfg);
}

// Merge supplementary Unicode glyphs (e.g. Menlo arrows/symbols into Classic Monaco)
// into the most recently added font.
inline ImFont* CImGui_MergeFontFromFile(const char* path, float sizePixels) {
    ImFontConfig cfg;
    cfg.MergeMode = true;
    return ImGui::GetIO().Fonts->AddFontFromFileTTF(path, sizePixels, &cfg);
}

// Characters that are colored pictures, such as emoji (picture_font.cpp).
enum {
    CImGui_PictureKind_None,     // The character has no picture.
    CImGui_PictureKind_Picture,
    CImGui_PictureKind_Hidden,   // The character only changes the one before it, and takes no room.
    CImGui_PictureSize = 12,     // Width and height of a picture in pixels.
};
typedef int  (*CImGui_PictureKindFn)(uint32_t codepoint);
// Writes the picture's pixels: red, green, blue and alpha, not multiplied. False if that fails.
typedef bool (*CImGui_PictureLoadFn)(uint32_t codepoint, uint8_t* pixels);
void CImGui_SetPictureFont(CImGui_PictureKindFn kind, CImGui_PictureLoadFn load);
// Lets `font` show the pictures of all characters that it lacks.
void CImGui_MergePictureFont(ImFont* font);

// Set the Platinum window chrome color scheme at runtime.
// Pass the 5 scheme colors (c0 through c4) as RGB bytes.
#ifdef __cplusplus
extern "C"
#endif
void PlatinumSetColorScheme(
    uint8_t c0r, uint8_t c0g, uint8_t c0b,
    uint8_t c1r, uint8_t c1g, uint8_t c1b,
    uint8_t c2r, uint8_t c2g, uint8_t c2b,
    uint8_t c3r, uint8_t c3g, uint8_t c3b,
    uint8_t c4r, uint8_t c4g, uint8_t c4b);

// Whether the top-level window `name` is the one under the mouse pointer, in front of all others.
// Stays true while an item of another window is active, as during a drag.
#ifdef __cplusplus
extern "C"
#endif
bool PlatinumIsWindowUnderPointer(const char* name);

// Check if the current ImGui window is focused (per-viewport)
// Used by CDEF renderers to draw inactive state for unfocused windows
#ifdef __cplusplus
extern "C"
#endif
bool PlatinumIsWindowActive(void);

// Current Platinum scheme colors (set by PlatinumSetColorScheme)
// Accessible from CDEF renderers for accent-colored controls
#ifdef __cplusplus
extern "C" {
#endif
extern uint8_t platinum_scheme_c0[3]; // base
extern uint8_t platinum_scheme_c1[3]; // highlight
extern uint8_t platinum_scheme_c2[3]; // shadow
extern uint8_t platinum_scheme_c3[3]; // dark
extern uint8_t platinum_scheme_c4[3]; // darkest
#ifdef __cplusplus
}
#endif

// Get the current Platinum highlight/accent color (mode-adapted for Light or Dark Platinum).
// Wraps the mutable global for safe access from Swift concurrency.
#ifdef __cplusplus
extern "C"
#endif
void PlatinumGetHighlightColor(uint8_t* r, uint8_t* g, uint8_t* b);

// Get the current Classic Mac OS 8/9 Appearance Manager Platinum keyboard focus ring color
// (mode-adapted for Light or Dark Platinum and all Platinum Variations).
#ifdef __cplusplus
extern "C"
#endif
void PlatinumGetFocusRingColor(uint8_t* r, uint8_t* g, uint8_t* b);

// Draw a crisp 2px Classic Mac OS 8/9 Platinum keyboard focus ring around [minPt, maxPt].
// When `compact` is false, draws 2px outset outside the control; when true, draws 2px inset.
#ifdef __cplusplus
extern "C"
#endif
void PlatinumDrawFocusRing(ImDrawList* dl, ImVec2 minPt, ImVec2 maxPt, bool compact);

// Keyboard navigation query & control helpers (safe C ABI for Swift without exposing GImGui).
#ifdef __cplusplus
extern "C" {
#endif
ImGuiID CImGui_GetNavId(void);
ImGuiID CImGui_GetActiveId(void);
bool CImGui_IsNavCursorVisible(void);
void CImGui_SetNavCursorVisible(bool visible);
void CImGui_SetNavID(ImGuiID id);
bool CImGui_WasLastItemNavJustMovedByArrow(void);
bool CImGui_WasLastItemNavJustMovedByTab(void);
bool CImGui_IsCurrentItemDisabled(void);
bool CImGui_HasVisibleNavFocusOnControl(void);
bool CImGui_IsNavFocusOnItem(ImGuiID id);
void CImGui_CancelNavMoveThisFrame(void);
void CImGui_ClaimNavKey(ImGuiKey key);
void CImGui_TriggerTabFromItem(ImGuiID fromItemID, bool forward);
void CImGui_FocusControlInCurrentScope(ImGuiID targetID);
bool CImGui_IsCancelKeyPressed(void);
/// Whether a menu or pop-up menu of the current window is open, or was until Escape or
/// Command-period closed it in this frame. Such a key press belongs to the menu, not to the window.
bool CImGui_IsMenuOpenAboveCurrentWindow(void);
/// How far the text of a single-line field is scrolled to the left. 0 while the field is not active, as it then shows its
/// beginning.
float CImGui_InputTextScrollX(ImGuiID fieldID);
/// Draws a line of text with styles made from the plain font, as QuickDraw does: bold is drawn twice, and italic leans
/// to the right. Neither changes the width. Pictures in the text stay as they are.
void CImGui_AddStyledText(ImDrawList* drawList, ImFont* font, float fontSize, float x, float y, ImU32 color, const char* text, bool bold, bool italic);
void CImGui_PushItemFlagNoTabStop(void);
void CImGui_PopItemFlagNoTabStop(void);
void CImGui_InjectKeyPress(ImGuiKey key, bool shift, bool superMod);
// Lets go of every key that is held in the current context. Needed when its window loses the keyboard:
// the releases then go to another window.
void CImGui_ReleaseHeldKeys(void);
#ifdef __cplusplus
}
#endif

// Enable or disable Dark Platinum mode at runtime across all ImGui contexts and CDEFs.
#ifdef __cplusplus
extern "C"
#endif
void PlatinumSetDarkMode(bool dark);

// Returns true when Dark Platinum mode is active.
#ifdef __cplusplus
extern "C"
#endif
bool PlatinumIsDarkMode(void);

// Mark the next ImGui::Button as a Mac OS 9 Platinum default button (CDEF 23 3px ring).
#ifdef __cplusplus
extern "C"
#endif
void PlatinumSetNextButtonDefault(bool is_default);

// Enable an authentic Mac OS 8/9 Platinum WDEF 64 Zoom Box on the next ImGui::Begin() titlebar.
#ifdef __cplusplus
extern "C"
#endif
void PlatinumSetNextWindowHasZoomButton(bool has_zoom);

// Consumes and resets whether the current window's Platinum WDEF 64 Zoom Box was clicked.
#ifdef __cplusplus
extern "C"
#endif
bool PlatinumConsumeWindowZoomClicked(void);

// Temporarily narrow the current ImGui window's WorkRect.Max.x (e.g. inside PlatinumTabView / PlatinumGroupBox)
// so Separator() and full-width controls never bleed past the container's inner right edge.
#ifdef __cplusplus
extern "C"
#endif
float PlatinumPushWorkRectMaxX(float max_x);

#ifdef __cplusplus
extern "C"
#endif
void PlatinumPopWorkRectMaxX(float prev_max_x);

// Returns true when rendering inside a white document/list/table surface or popup menu
// (where inactive text stays readable black), false on gray dialog/control-panel chrome.
#ifdef __cplusplus
extern "C"
#endif
bool PlatinumIsInDocumentSurface(void);

// Safe C++ helpers so Swift never dereferences non-trivial C++ structs via `.pointee`.
inline int CImGui_GetFontCount(void) {
    return ImGui::GetIO().Fonts->Fonts.Size;
}

inline ImFontAtlas* CImGui_CreateSharedFontAtlas(void) {
    return new ImFontAtlas();
}

inline void CImGui_DestroySharedFontAtlas(ImFontAtlas* atlas) {
    delete atlas;
}

inline ImGuiContext* CImGui_CreateContextWithAtlas(ImFontAtlas* sharedAtlas) {
    return ImGui::CreateContext(sharedAtlas);
}

inline ImFontAtlas* CImGui_GetCurrentFontAtlas(void) {
    return ImGui::GetIO().Fonts;
}

inline void CImGui_SetNativeWindowMode(bool enabled) {
    ImGui::GetIO().NativeWindowMode = enabled;
}

inline void CImGui_SetAppFocused(bool focused) {
    ImGui::GetIO().AppFocused = focused;
}

inline void CImGui_ClearMousePos(void) {
    ImGui::GetIO().AddMousePosEvent(-3.402823466e+38f, -3.402823466e+38f);
}

#ifdef __cplusplus
extern "C" {
#endif
void CImGui_UpdateSharedFontAtlasNewFrame(ImFontAtlas* atlas, int frameCount, bool rendererHasTextures);
uint32_t CImGui_GetPlatinumSchemeGeneration(void);
void CImGui_ApplyCurrentPlatinumColorScheme(void);
float CImGui_GetCurrentWindowTitleBarHeight(void);
bool CImGui_IsCurrentWindowCollapsed(void);
bool CImGui_RenderComboButton(const char* label, const char* previewValue, ImGuiComboFlags flags, bool popupOpen, ImVec2* outMin, ImVec2* outMax);
/// Sets the space between border and content for the next `ImGui::BeginPopup`. Without it, a
/// Platinum popup gets menu padding, which ignores `ImGuiStyleVar_WindowPadding`.
void CImGui_SetNextPopupPadding(ImVec2 padding);

bool CImGui_BeginNativeComboPopup(const char* name, float minWidth, float maxHeight);
void CImGui_EndNativeComboPopup(void);
void PlatinumDrawCloseBox(ImDrawList* dl, float minX, float minY, float size, bool depressed);
void PlatinumDrawTitleBarStripes(ImDrawList* dl, float minX, float minY, float maxX, float maxY, bool active);
ImU32 PlatinumGetTitleBarBgU32(bool active);
#ifdef __cplusplus
}
ImVec2 CImGui_GetCurrentWindowIdealSize(void);
#endif

// Switch the current window draw list between nearest-neighbor and linear texture sampling
// using Dear ImGui v1.93.1's standard backend sampler callbacks (no-op if backend has no callback).
inline void CImGui_SetDrawListSamplerNearest(bool nearest) {
    ImGuiPlatformIO& pio = ImGui::GetPlatformIO();
    ImDrawCallback cb = nearest ? pio.DrawCallback_SetSamplerNearest : pio.DrawCallback_SetSamplerLinear;
    if (cb) {
        ImGui::GetWindowDrawList()->AddCallback(cb, nullptr);
    }
}

// Queue a Cmd+<key> text-editing shortcut into Dear ImGui (for native macOS Edit menu forwarding).
inline void CImGui_SendTextEditShortcut(ImGuiKey key) {
    ImGuiIO& io = ImGui::GetIO();
    io.AddKeyEvent(ImGuiMod_Super, true);
    io.AddKeyEvent(key, true);
    io.AddKeyEvent(key, false);
    io.AddKeyEvent(ImGuiMod_Super, false);
}

// Cross-platform RGBA texture creation & destruction (Metal on macOS, OpenGL3 on Linux).
#ifdef __cplusplus
extern "C" {
#endif
ImTextureID CImGui_CreateTextureRGBA(const void* pixels, int width, int height);
void CImGui_DestroyTexture(ImTextureID texID);
#if !defined(__APPLE__) && !defined(__wasi__)
bool CImGui_InitOpenGLLoaderForSDL3(void);
const char* CImGui_GLGetVersionString(void);
void CImGui_GLClearViewport(int width, int height, float r, float g, float b, float a);
void CImGui_GLReadPixelsRGBA(int width, int height, void* outPixels);
uint8_t* CImGui_DecodePNG(const void* data, size_t len, size_t maxPixels, int* outWidth, int* outHeight);
void CImGui_FreeBuffer(void* ptr);
bool CImGui_WritePNG(const char* path, const void* rgba, int width, int height, bool flipVertical);
#endif
#ifdef __cplusplus
}
#endif

// The system clipboard. The app uses AppKit itself on macOS.
#if !defined(__APPLE__) && !defined(__wasi__)
// These go to SDL directly. Dear ImGui keeps its clipboard functions per context, every window has a context,
// and between two frames none of them is current, so text copied then went nowhere.
extern "C" void CImGui_SetClipboardText(const char* text);
// The text is valid until the next call. Null if there is none.
extern "C" const char* CImGui_GetClipboardText(void);
#else
inline void CImGui_SetClipboardText(const char* text) {
    ImGui::SetClipboardText(text);
}

inline const char* CImGui_GetClipboardText(void) {
    return ImGui::GetClipboardText();
}
#endif

#if !defined(__APPLE__) && !defined(__wasi__)
// Puts a PNG picture on the clipboard, together with `text` unless it is null. The data is copied.
extern "C" bool CImGui_SetClipboardImage(const char* text, const void* png, size_t pngSize);
#endif

// Draw a textured quad onto an ImDrawList with scalar coordinates (avoids Swift 6.3
// C++ interop SILGen addressable-parameter crashes when passing ImVec2 by const&).
inline void CImGui_DrawListAddImage(
    ImDrawList* dl,
    ImTextureID tex,
    float x0, float y0,
    float x1, float y1,
    ImU32 col
) {
    dl->AddImage(ImTextureRef(tex), ImVec2(x0, y0), ImVec2(x1, y1), ImVec2(0.0f, 0.0f), ImVec2(1.0f, 1.0f), col);
}

// Draw UTF-8 text onto an ImDrawList with explicit font and scalar coordinates.
inline void CImGui_DrawListAddText(
    ImDrawList* dl,
    ImFont* font,
    float fontSize,
    float x, float y,
    ImU32 col,
    const char* text
) {
    dl->AddText(font, fontSize, ImVec2(x, y), col, text, nullptr, 0.0f, nullptr);
}

// Draw a bounded UTF-8 byte slice [text, text + byteLength) onto an ImDrawList.
inline void CImGui_DrawListAddTextRange(
    ImDrawList* dl,
    ImFont* font,
    float fontSize,
    float x, float y,
    ImU32 col,
    const char* text,
    int byteLength
) {
    if (byteLength <= 0) return;
    dl->AddText(font, fontSize, ImVec2(x, y), col, text, text + byteLength, 0.0f, nullptr);
}

// Measure the pixel width of a bounded UTF-8 byte slice [text, text + byteLength).
inline float CImGui_CalcTextWidthRange(const char* text, int byteLength) {
    if (byteLength <= 0) return 0.0f;
    return ImGui::CalcTextSize(text, text + byteLength, false, -1.0f).x;
}

// Draw UTF-8 text onto an ImDrawList with explicit font and scalar coordinates, bypassing
// ImDrawList's CPU screen-space clip cull (used when vertices will be GPU-transformed into screen space).
inline void CImGui_DrawListAddTextUnclipped(
    ImDrawList* dl,
    ImFont* font,
    float fontSize,
    float x, float y,
    ImU32 col,
    const char* text
) {
    if (!dl || !text || text[0] == '\0' || (col & IM_COL32_A_MASK) == 0) return;
    if (!font) font = ImGui::GetFont();
    if (!font) return;
    if (fontSize <= 0.0f) fontSize = ImGui::GetFontSize();
    const ImVec4 infiniteClip(-1.0e6f, -1.0e6f, 1.0e6f, 1.0e6f);
    font->RenderText(dl, fontSize, ImVec2(x, y), col, infiniteClip, text, nullptr, 0.0f, 0);
}

// Current vertex buffer count for world-space GPU affine canvas transforms.
inline int CImGui_DrawListGetVtxCount(ImDrawList* dl) {
    return dl ? dl->VtxBuffer.Size : 0;
}

// Applies a single coherent 2D affine camera transform to every vertex in [startIdx, VtxBuffer.Size)
// so cards, icons, wires, LEDs, and text glyphs pan & zoom as one rigid high-DPI sheet with zero jitter.
inline void CImGui_DrawListTransformVertices(
    ImDrawList* dl,
    int startIdx,
    float originX,
    float originY,
    float panX,
    float panY,
    float zoom
) {
    if (!dl || startIdx < 0) return;
    const int count = dl->VtxBuffer.Size;
    ImDrawVert* verts = dl->VtxBuffer.Data;
    for (int i = startIdx; i < count; ++i) {
        verts[i].pos.x = originX + (verts[i].pos.x - panX) * zoom;
        verts[i].pos.y = originY + (verts[i].pos.y - panY) * zoom;
    }
}

// Push/pop a clip rectangle and draw filled rect/line with scalar coordinates (Swift 6.3 C++ interop safe).
inline void CImGui_DrawListPushClipRect(ImDrawList* dl, float minX, float minY, float maxX, float maxY, bool intersect) {
    dl->PushClipRect(ImVec2(minX, minY), ImVec2(maxX, maxY), intersect);
}

inline void CImGui_DrawListPopClipRect(ImDrawList* dl) {
    dl->PopClipRect();
}

inline void CImGui_DrawListAddRectFilled(ImDrawList* dl, float minX, float minY, float maxX, float maxY, ImU32 col) {
    dl->AddRectFilled(ImVec2(minX, minY), ImVec2(maxX, maxY), col);
}

inline void CImGui_DrawListAddLine(ImDrawList* dl, float x0, float y0, float x1, float y1, ImU32 col, float thickness) {
    dl->AddLine(ImVec2(x0, y0), ImVec2(x1, y1), col, thickness);
}

// Layout and draw-list overlay info for the most recently rendered InputTextMultiline,
// enabling pixel-exact syntax-highlighted text overlays without modifying Dear ImGui internals.
typedef struct CImGui_MultilineOverlayInfo {
    ImDrawList* drawList;
    float originX;
    float originY;
    float clipMinX;
    float clipMinY;
    float clipMaxX;
    float clipMaxY;
    float lineHeight;
    float scrollX;
    float scrollY;
    int cursorByteOffset;
    int selectionStart;
    int selectionEnd;
    bool valid;
} CImGui_MultilineOverlayInfo;

#ifdef __cplusplus
extern "C" {
#endif
bool CImGui_GetLastInputTextMultilineOverlayInfo(const char* label, CImGui_MultilineOverlayInfo* outInfo);
#ifdef __cplusplus
}
#endif

// Register callbacks for OS file drag-and-drop and native chrome event interception on macOS.
#ifdef __APPLE__
#ifdef __cplusplus
extern "C" {
#endif
void ImGui_ImplOSX_Bridge_SetFileDropCallback(void (*callback)(const char* path, void* userWindow));
void ImGui_ImplOSX_Bridge_SetFileDropWithPositionCallback(void (*callback)(const char* const* paths, int pathCount, float x, float y, void* userWindow));
void ImGui_ImplOSX_Bridge_SetFileDragHoverCallback(void (*callback)(bool active, float x, float y, const char* const* filenames, int filenameCount, bool hasDirectory, void* userWindow));
void ImGui_ImplOSX_Bridge_SetPreHandleEventCallback(bool (*callback)(void* nsEvent, void* nsView));
#ifdef __cplusplus
}
#endif
#endif

// Zero sensitive memory (e.g. password buffers) in a way the compiler will not elide.
static inline void CImGui_SecureZero(void* ptr, size_t len) {
    volatile unsigned char* p = (volatile unsigned char*)ptr;
    while (len--) {
        *p++ = 0;
    }
}

#endif /* CIMGUI_H */
