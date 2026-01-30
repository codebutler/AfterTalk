#ifndef CIMGUI_H
#define CIMGUI_H

#include "imgui.h"

#if __APPLE__
  #include "imgui_impl_metal_bridge.h"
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

#endif /* CIMGUI_H */
