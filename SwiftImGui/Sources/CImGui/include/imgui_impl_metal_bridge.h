// imgui_impl_metal_bridge.h
// C-callable wrappers for the ObjC imgui Metal/OSX backend functions.
// These allow Swift (via C++ interop) to call into the ObjC backends.

#pragma once

#ifdef __APPLE__

#include "imgui.h"

#ifdef __cplusplus
extern "C" {
#endif

// Metal backend
void ImGui_ImplMetal_Bridge_Init(void* device);
void ImGui_ImplMetal_Bridge_Shutdown(void);
void ImGui_ImplMetal_Bridge_NewFrame(void* renderPassDescriptor);
void ImGui_ImplMetal_Bridge_RenderDrawData(ImDrawData* drawData, void* commandBuffer, void* commandEncoder);

// Texture management
void ImGui_ImplMetal_Bridge_SetDevice(void* device);
ImTextureID ImGui_ImplMetal_Bridge_CreateTextureRGBA(const void* pixels, int width, int height);
void ImGui_ImplMetal_Bridge_DestroyTexture(ImTextureID texID);

// OSX backend
void ImGui_ImplOSX_Bridge_Init(void* view);
void ImGui_ImplOSX_Bridge_Shutdown(void);
void ImGui_ImplOSX_Bridge_NewFrame(void* view);

#ifdef __cplusplus
}
#endif

#endif // __APPLE__
