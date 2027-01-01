// pixel_art.h
// Keeps icons sharp on high-density displays.

#pragma once

#include <stdint.h>
#include <string.h>
#include <vector>

/// Icons are drawn pixel by pixel, and Dear ImGui's renderers smooth every texture when they scale it. At two
/// device pixels per point that blurs each icon. With each pixel stored as a 2x2 block, the samples at one and at
/// two device pixels per point all fall inside blocks of one color, so nothing is blended.
struct PixelArtTexture {
    /// The largest side of a picture that is taken for an icon.
    static const int kMaxIconSize = 64;

    const void* pixels;
    int width;
    int height;

    PixelArtTexture(const void* source, int sourceWidth, int sourceHeight)
        : pixels(source), width(sourceWidth), height(sourceHeight) {
        if (!source || width <= 0 || height <= 0 || width > kMaxIconSize || height > kMaxIconSize) return;
        const size_t rowPixels = (size_t)width * 2;
        doubled.resize(rowPixels * (size_t)height * 2);
        for (int y = 0; y < height; y++) {
            uint32_t* row = doubled.data() + (size_t)y * 2 * rowPixels;
            for (int x = 0; x < width; x++) {
                uint32_t pixel;
                memcpy(&pixel, (const uint8_t*)source + ((size_t)y * width + x) * 4, 4);
                row[x * 2] = row[x * 2 + 1] = pixel;
            }
            memcpy(row + rowPixels, row, rowPixels * 4);
        }
        pixels = doubled.data();
        width *= 2;
        height *= 2;
    }

    PixelArtTexture(const PixelArtTexture&) = delete;
    PixelArtTexture& operator=(const PixelArtTexture&) = delete;

private:
    std::vector<uint32_t> doubled;
};
