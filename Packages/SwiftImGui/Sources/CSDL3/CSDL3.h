#ifndef CSDL3_H
#define CSDL3_H

#include <SDL3/SDL.h>
#include <SDL3/SDL_opengl.h>

// Inline accessors for SDL3 macro constants so Swift imports exact platform header values.
static inline SDL_WindowFlags CSDL3_WINDOW_OPENGL(void) { return SDL_WINDOW_OPENGL; }
static inline SDL_WindowFlags CSDL3_WINDOW_HIDDEN(void) { return SDL_WINDOW_HIDDEN; }
static inline SDL_WindowFlags CSDL3_WINDOW_BORDERLESS(void) { return SDL_WINDOW_BORDERLESS; }
static inline SDL_WindowFlags CSDL3_WINDOW_RESIZABLE(void) { return SDL_WINDOW_RESIZABLE; }
static inline SDL_WindowFlags CSDL3_WINDOW_HIGH_PIXEL_DENSITY(void) { return SDL_WINDOW_HIGH_PIXEL_DENSITY; }
static inline SDL_WindowFlags CSDL3_WINDOW_POPUP_MENU(void) { return SDL_WINDOW_POPUP_MENU; }
static inline SDL_WindowFlags CSDL3_WINDOW_TOOLTIP(void) { return SDL_WINDOW_TOOLTIP; }
static inline SDL_WindowFlags CSDL3_WINDOW_UTILITY(void) { return SDL_WINDOW_UTILITY; }
static inline SDL_WindowFlags CSDL3_WINDOW_INPUT_FOCUS(void) { return SDL_WINDOW_INPUT_FOCUS; }

static inline bool CSDL3_SetAppIDHint(const char* appId) {
    return SDL_SetHint(SDL_HINT_APP_ID, appId);
}

static inline bool CSDL3_IsWindowEvent(Uint32 type) {
    return type >= SDL_EVENT_WINDOW_FIRST && type <= SDL_EVENT_WINDOW_LAST;
}

// Inline accessors for SDL3 tray entry flags and RGBA32 surface creation.
static inline SDL_TrayEntryFlags CSDL3_TRAYENTRY_BUTTON(void) { return SDL_TRAYENTRY_BUTTON; }
static inline SDL_TrayEntryFlags CSDL3_TRAYENTRY_CHECKBOX(void) { return SDL_TRAYENTRY_CHECKBOX; }
static inline SDL_TrayEntryFlags CSDL3_TRAYENTRY_SUBMENU(void) { return SDL_TRAYENTRY_SUBMENU; }
static inline SDL_TrayEntryFlags CSDL3_TRAYENTRY_DISABLED(void) { return SDL_TRAYENTRY_DISABLED; }
static inline SDL_TrayEntryFlags CSDL3_TRAYENTRY_CHECKED(void) { return SDL_TRAYENTRY_CHECKED; }

static inline SDL_Surface* CSDL3_CreateSurfaceFromRGBA32(const void* rgba, int width, int height) {
    if (!rgba || width <= 0 || height <= 0) {
        return NULL;
    }
    SDL_Surface* surface = SDL_CreateSurface(width, height, SDL_PIXELFORMAT_RGBA32);
    if (!surface) {
        return NULL;
    }
    if (SDL_LockSurface(surface)) {
        const unsigned char* src = (const unsigned char*)rgba;
        unsigned char* dst = (unsigned char*)surface->pixels;
        int rowBytes = width * 4;
        for (int y = 0; y < height; y++) {
            SDL_memcpy(dst + y * surface->pitch, src + y * rowBytes, (size_t)rowBytes);
        }
        SDL_UnlockSurface(surface);
    }
    return surface;
}

#endif /* CSDL3_H */
