#ifndef CIMGUI_H
#define CIMGUI_H

#include "imgui.h"
#include "imgui_docking_stubs.h"

#if __APPLE__
  #include "imgui_impl_metal_bridge.h"
#else
  #include "imgui_impl_sdl3.h"
  #include "imgui_impl_opengl3.h"
#endif

#endif /* CIMGUI_H */
