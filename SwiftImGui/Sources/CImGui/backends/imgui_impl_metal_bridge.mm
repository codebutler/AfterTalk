// imgui_impl_metal_bridge.mm
// C-callable wrappers for the ObjC imgui Metal/OSX backend functions.

#include "imgui_impl_metal_bridge.h"

#ifdef __APPLE__

#include "imgui_impl_metal.h"
#include "imgui_impl_osx.h"

#import <Metal/Metal.h>
#import <AppKit/AppKit.h>

extern "C" {

void ImGui_ImplMetal_Bridge_Init(void* device) {
    ImGui_ImplMetal_Init((__bridge id<MTLDevice>)device);
}

void ImGui_ImplMetal_Bridge_Shutdown(void) {
    ImGui_ImplMetal_Shutdown();
}

void ImGui_ImplMetal_Bridge_NewFrame(void* renderPassDescriptor) {
    ImGui_ImplMetal_NewFrame((__bridge MTLRenderPassDescriptor*)renderPassDescriptor);
}

void ImGui_ImplMetal_Bridge_RenderDrawData(ImDrawData* drawData, void* commandBuffer, void* commandEncoder) {
    ImGui_ImplMetal_RenderDrawData(drawData,
                                   (__bridge id<MTLCommandBuffer>)commandBuffer,
                                   (__bridge id<MTLRenderCommandEncoder>)commandEncoder);
}

void ImGui_ImplOSX_Bridge_Init(void* view) {
    ImGui_ImplOSX_Init((__bridge NSView*)view);
}

void ImGui_ImplOSX_Bridge_Shutdown(void) {
    ImGui_ImplOSX_Shutdown();
}

void ImGui_ImplOSX_Bridge_NewFrame(void* view) {
    ImGui_ImplOSX_NewFrame((__bridge NSView*)view);
}

}

#endif // __APPLE__
