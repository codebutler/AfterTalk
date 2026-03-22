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

static id<MTLDevice> g_MetalDevice = nil;

void ImGui_ImplMetal_Bridge_SetDevice(void* device) {
    g_MetalDevice = (__bridge id<MTLDevice>)device;
}

ImTextureID ImGui_ImplMetal_Bridge_CreateTextureRGBA(const void* pixels, int width, int height) {
    if (!g_MetalDevice) return ImTextureID_Invalid;

    MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                   width:width
                                                                                  height:height
                                                                               mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;

    id<MTLTexture> texture = [g_MetalDevice newTextureWithDescriptor:desc];
    if (!texture) return ImTextureID_Invalid;

    [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
               mipmapLevel:0
                 withBytes:pixels
               bytesPerRow:width * 4];

    // Retain so ARC doesn't release when we cast to integer
    return (ImTextureID)(intptr_t)CFBridgingRetain(texture);
}

void ImGui_ImplMetal_Bridge_DestroyTexture(ImTextureID texID) {
    if (texID == ImTextureID_Invalid) return;
    CFBridgingRelease((void*)(intptr_t)texID);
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
