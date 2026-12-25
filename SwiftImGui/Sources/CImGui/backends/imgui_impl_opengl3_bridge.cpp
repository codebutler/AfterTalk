// imgui_impl_opengl3_bridge.cpp
// C-callable OpenGL3 texture and libpng helpers for Linux SwiftImGui.

#if !defined(__APPLE__)

#include "imgui.h"
#include <GL/gl.h>
#include <png.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

static const int kMaxGLTextureDimension = 16384;

extern "C" {

ImTextureID CImGui_CreateTextureRGBA(const void* pixels, int width, int height) {
    if (!pixels || width <= 0 || height <= 0) return ImTextureID_Invalid;
    if (width > kMaxGLTextureDimension || height > kMaxGLTextureDimension) return ImTextureID_Invalid;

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
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels);

    glBindTexture(GL_TEXTURE_2D, (GLuint)prevTex);
    return (ImTextureID)(intptr_t)tex;
}

void CImGui_DestroyTexture(ImTextureID texID) {
    if (texID == ImTextureID_Invalid) return;
    GLuint tex = (GLuint)(intptr_t)texID;
    if (tex != 0) {
        glDeleteTextures(1, &tex);
    }
}

uint8_t* CImGui_DecodePNG(const void* data, size_t len, int* outWidth, int* outHeight) {
    if (!data || len == 0 || !outWidth || !outHeight) return nullptr;
    png_image image;
    memset(&image, 0, sizeof(image));
    image.version = PNG_IMAGE_VERSION;
    if (!png_image_begin_read_from_memory(&image, data, len)) {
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

} // extern "C"

#endif // !defined(__APPLE__)
