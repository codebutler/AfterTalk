// imgui_impl_metal_bridge.mm
// C-callable wrappers for the ObjC imgui Metal/OSX backend functions.

#include "imgui_impl_metal_bridge.h"

#ifdef __APPLE__

#include "imgui_impl_metal.h"
#include "imgui_impl_osx.h"
#include "pixel_art.h"

#import <Metal/Metal.h>
#import <AppKit/AppKit.h>

static const int kMaxMetalTextureDimension = 16384;

extern "C" {

static id<MTLDevice> g_MetalDevice = nil;

void ImGui_ImplMetal_Bridge_Init(void* device) {
    if (!device) return;
    ImGui_ImplMetal_Init((__bridge id<MTLDevice>)device);
}

void ImGui_ImplMetal_Bridge_Shutdown(void) {
    ImGui_ImplMetal_Shutdown();
    // Do NOT clear g_MetalDevice here: in native multi-window mode, closing any single
    // ImGui window invokes ImGui_ImplMetal_Bridge_Shutdown() for that window's context,
    // while g_MetalDevice is the process-shared MTLDevice set once at startup for
    // CImGui_CreateTextureRGBA across all remaining and future windows.
}

void ImGui_ImplMetal_Bridge_NewFrame(void* renderPassDescriptor) {
    if (!renderPassDescriptor) return;
    ImGui_ImplMetal_NewFrame((__bridge MTLRenderPassDescriptor*)renderPassDescriptor);
}

void ImGui_ImplMetal_Bridge_RenderDrawData(ImDrawData* drawData, void* commandBuffer, void* commandEncoder) {
    if (!drawData || !commandBuffer || !commandEncoder) return;
    ImGui_ImplMetal_RenderDrawData(drawData,
                                   (__bridge id<MTLCommandBuffer>)commandBuffer,
                                   (__bridge id<MTLRenderCommandEncoder>)commandEncoder);
}

void ImGui_ImplMetal_Bridge_SetDevice(void* device) {
    g_MetalDevice = (__bridge id<MTLDevice>)device;
}

ImTextureID ImGui_ImplMetal_Bridge_CreateTextureRGBA(const void* pixels, int width, int height) {
    if (!g_MetalDevice || !pixels) return ImTextureID_Invalid;
    if (width <= 0 || height <= 0) return ImTextureID_Invalid;
    if (width > kMaxMetalTextureDimension || height > kMaxMetalTextureDimension) return ImTextureID_Invalid;

    NSUInteger uWidth = (NSUInteger)width;
    NSUInteger uHeight = (NSUInteger)height;
    NSUInteger bytesPerRow = uWidth * 4;
    if (bytesPerRow / 4 != uWidth) return ImTextureID_Invalid;

    MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                   width:uWidth
                                                                                  height:uHeight
                                                                               mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;

    id<MTLTexture> texture = [g_MetalDevice newTextureWithDescriptor:desc];
    if (!texture) return ImTextureID_Invalid;

    [texture replaceRegion:MTLRegionMake2D(0, 0, uWidth, uHeight)
               mipmapLevel:0
                 withBytes:pixels
               bytesPerRow:bytesPerRow];

    // Retain so ARC doesn't release when we cast to integer
    return (ImTextureID)(intptr_t)CFBridgingRetain(texture);
}

void ImGui_ImplMetal_Bridge_DestroyTexture(ImTextureID texID) {
    if (texID == ImTextureID_Invalid) return;
    CFBridgingRelease((void*)(intptr_t)texID);
}

ImTextureID CImGui_CreateTextureRGBA(const void* pixels, int width, int height) {
    const PixelArtTexture art(pixels, width, height);
    return ImGui_ImplMetal_Bridge_CreateTextureRGBA(art.pixels, art.width, art.height);
}

void CImGui_DestroyTexture(ImTextureID texID) {
    ImGui_ImplMetal_Bridge_DestroyTexture(texID);
}

void ImGui_ImplOSX_Bridge_Init(void* view) {
    if (!view) return;
    ImGui_ImplOSX_Init((__bridge NSView*)view);
}

void ImGui_ImplOSX_Bridge_Shutdown(void) {
    ImGui_ImplOSX_Shutdown();
}

void ImGui_ImplOSX_Bridge_NewFrame(void* view) {
    if (!view) return;
    ImGui_ImplOSX_NewFrame((__bridge NSView*)view);
}

}

#endif // __APPLE__
