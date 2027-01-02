// imgui_impl_opengl3_bridge.cpp
// C-callable OpenGL3 / OpenGL ES 3.0 loader, framebuffer, texture, and libpng helpers for Linux SwiftImGui.
//
// Routing all GL calls through Dear ImGui's imgl3w function table populated by SDL_GL_GetProcAddress
// ensures identical dispatch on both Desktop OpenGL 3.3 Core (GLX/EGL + libOpenGL/libGL) and
// OpenGL ES 3.0 fallback contexts (EGL + libGLESv2 on Raspberry Pi 4/5 V3D and similar GPUs).

#if !defined(__APPLE__)

#include "imgui.h"
#include "imgui_impl_opengl3_loader.h"
#include "pixel_art.h"
#include <SDL3/SDL.h>
#include <png.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

static const int kMaxGLTextureDimension = 16384;

// What this program has on the clipboard. Other programs read it later, in the form they ask for.
struct ClipboardContent {
    char* text;
    void* png;
    size_t pngSize;
};

static const char* const kImageClipboardTypes[] = {
    "image/png", "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT",
};

static const void* read_clipboard_content(void* userdata, const char* type, size_t* size) {
    const ClipboardContent* content = (const ClipboardContent*)userdata;
    *size = 0;
    if (!type) return nullptr;
    if (strcmp(type, "image/png") == 0) {
        *size = content->pngSize;
        return content->png;
    }
    *size = content->text ? strlen(content->text) : 0;
    return content->text;
}

static void free_clipboard_content(void* userdata) {
    ClipboardContent* content = (ClipboardContent*)userdata;
    free(content->text);
    free(content->png);
    free(content);
}

static GL3WglProc sdl3_gl_get_proc_address(const char* proc) {
    return (GL3WglProc)SDL_GL_GetProcAddress(proc);
}

static bool ensure_gl_loader_ready(void) {
    if (glGetIntegerv != nullptr) {
        return true;
    }
    return imgl3wInit2(sdl3_gl_get_proc_address) == GL3W_OK;
}

extern "C" {

bool CImGui_InitOpenGLLoaderForSDL3(void) {
    return imgl3wInit2(sdl3_gl_get_proc_address) == GL3W_OK;
}

const char* CImGui_GLGetVersionString(void) {
    if (!ensure_gl_loader_ready() || glGetString == nullptr) {
        return nullptr;
    }
    return (const char*)glGetString(GL_VERSION);
}

void CImGui_GLClearViewport(int width, int height, float r, float g, float b, float a) {
    if (!ensure_gl_loader_ready()) return;
    glViewport(0, 0, (GLsizei)width, (GLsizei)height);
    glClearColor(r, g, b, a);
    glClear(GL_COLOR_BUFFER_BIT);
}

void CImGui_GLReadPixelsRGBA(int width, int height, void* outPixels) {
    if (!outPixels || width <= 0 || height <= 0) return;
    if (!ensure_gl_loader_ready()) return;
    glReadPixels(0, 0, (GLsizei)width, (GLsizei)height, GL_RGBA, GL_UNSIGNED_BYTE, outPixels);
}

ImTextureID CImGui_CreateTextureRGBA(const void* pixels, int width, int height) {
    if (!pixels || width <= 0 || height <= 0) return ImTextureID_Invalid;
    if (width > kMaxGLTextureDimension || height > kMaxGLTextureDimension) return ImTextureID_Invalid;
    if (!ensure_gl_loader_ready()) return ImTextureID_Invalid;

    GLint prevTex = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &prevTex);

    GLuint tex = 0;
    glGenTextures(1, &tex);
    if (tex == 0) return ImTextureID_Invalid;

    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
    const PixelArtTexture art(pixels, width, height);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, art.width, art.height, 0, GL_RGBA, GL_UNSIGNED_BYTE, art.pixels);

    glBindTexture(GL_TEXTURE_2D, (GLuint)prevTex);
    return (ImTextureID)(intptr_t)tex;
}

void CImGui_DestroyTexture(ImTextureID texID) {
    if (texID == ImTextureID_Invalid) return;
    if (!ensure_gl_loader_ready()) return;
    GLuint tex = (GLuint)(intptr_t)texID;
    if (tex != 0) {
        glDeleteTextures(1, &tex);
    }
}

uint8_t* CImGui_DecodePNG(const void* data, size_t len, size_t maxPixels, int* outWidth, int* outHeight) {
    if (!data || len == 0 || !outWidth || !outHeight) return nullptr;
    png_image image;
    memset(&image, 0, sizeof(image));
    image.version = PNG_IMAGE_VERSION;
    if (!png_image_begin_read_from_memory(&image, data, len)) {
        return nullptr;
    }
    if (image.width == 0 || image.height == 0 || image.width > maxPixels / image.height) {
        png_image_free(&image);
        return nullptr;
    }
    image.format = PNG_FORMAT_RGBA;
    size_t bufSize = PNG_IMAGE_SIZE(image);
    uint8_t* buffer = (uint8_t*)malloc(bufSize);
    if (!buffer) {
        png_image_free(&image);
        return nullptr;
    }
    if (!png_image_finish_read(&image, nullptr, buffer, 0, nullptr)) {
        free(buffer);
        png_image_free(&image);
        return nullptr;
    }
    *outWidth = (int)image.width;
    *outHeight = (int)image.height;
    png_image_free(&image);
    return buffer;
}

void CImGui_FreeBuffer(void* ptr) {
    free(ptr);
}

bool CImGui_WritePNG(const char* path, const void* rgba, int width, int height, bool flipVertical) {
    if (!path || !rgba || width <= 0 || height <= 0) return false;
    png_image image;
    memset(&image, 0, sizeof(image));
    image.version = PNG_IMAGE_VERSION;
    image.width = (png_uint_32)width;
    image.height = (png_uint_32)height;
    image.format = PNG_FORMAT_RGBA;

    const uint8_t* src = (const uint8_t*)rgba;
    uint8_t* flipped = nullptr;
    if (flipVertical) {
        size_t rowBytes = (size_t)width * 4;
        flipped = (uint8_t*)malloc(rowBytes * (size_t)height);
        if (!flipped) return false;
        for (int y = 0; y < height; y++) {
            memcpy(flipped + (size_t)y * rowBytes, src + (size_t)(height - 1 - y) * rowBytes, rowBytes);
        }
        src = flipped;
    }
    int ok = png_image_write_to_file(&image, path, 0, src, 0, nullptr);
    free(flipped);
    png_image_free(&image);
    return ok != 0;
}

void CImGui_SetClipboardText(const char* text) {
    SDL_SetClipboardText(text);
}

const char* CImGui_GetClipboardText(void) {
    static char* current = nullptr;
    SDL_free(current);
    current = SDL_HasClipboardText() ? SDL_GetClipboardText() : nullptr;
    return current;
}

bool CImGui_SetClipboardImage(const char* text, const void* png, size_t pngSize) {
    if (!png || pngSize == 0) return false;
    ClipboardContent* content = (ClipboardContent*)calloc(1, sizeof(ClipboardContent));
    if (!content) return false;
    content->text = text ? strdup(text) : nullptr;
    content->png = malloc(pngSize);
    content->pngSize = pngSize;
    if (!content->png || (text && !content->text)) {
        free_clipboard_content(content);
        return false;
    }
    memcpy(content->png, png, pngSize);
    size_t typeCount = text ? sizeof(kImageClipboardTypes) / sizeof(kImageClipboardTypes[0]) : 1;
    // SDL frees the content itself once it has taken it, and that is also when the clipboard changes hands.
    return SDL_SetClipboardData(read_clipboard_content, free_clipboard_content, content,
                                (const char**)kImageClipboardTypes, typeCount);
}

} // extern "C"

#endif // !defined(__APPLE__)
